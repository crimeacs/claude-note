import Foundation
import SwiftUI
import CoreMedia

/// Starts and stops a recording in this process: ScreenCaptureKit writes the two WAVs (your
/// microphone, the meeting's audio) and feeds two live Scribe v2 sockets. After Stop, the
/// pipeline (transcribe, summarize, write the note) runs in the background.
@MainActor
final class RecorderModel: ObservableObject {
    enum Mode: Equatable {
        case idle
        case recording(SessionState)
        case finishing(String)
        case failed(String)
    }

    @Published private(set) var mode: Mode = .idle
    @Published private(set) var elapsed = 0
    @Published private(set) var systemFrames: Int64 = 0
    @Published private(set) var micFrames: Int64 = 0
    @Published private(set) var failedSettingsURL: URL?
    /// The calendar event the current recording was matched to, if any.
    @Published private(set) var calendarEvent: CalendarLookup.Event?
    /// One line about background work ("Summarizing Weekly sync…"), or empty.
    @Published private(set) var pipelineStatus = ""
    let liveStore = LiveTranscriptStore()
    /// Called after a recording finishes processing (to refresh the library).
    var onLibraryChanged: () -> Void = {}

    private var timer: Timer?
    private var pipelineTimer: Timer?
    private var pipelineRunning = false
    private var capture: LiveCapture?
    private var live: LiveTranscriber?

    var isRecording: Bool { if case .recording = mode { return true }; return false }
    var isFinishing: Bool { if case .finishing = mode { return true }; return false }
    var activeDir: String? { if case .recording(let s) = mode { return s.sessionDir }; return nil }

    var activeTitle: String? {
        switch mode {
        case .recording(let state): return state.slug.hasPrefix("meeting-") ? "Meeting in progress" : state.slug
        case .finishing(let title): return title
        default: return nil
        }
    }

    // MARK: start / stop

    /// `title` nil: named after the calendar event happening now (looked up in the background
    /// so a slow Google call never delays the start), else "meeting-HHMM".
    func start(title: String? = nil) {
        guard !isRecording, !isFinishing else { return }
        let typed = title.flatMap(MeetingTitleOverride.normalized)
        let slug = typed ?? "meeting-\(NoteWriter.stamp(Date()).suffix(4))"
        do {
            let started = try startCapture(slug: slug)
            if let typed { try? MeetingTitleOverride.save(typed, in: started.sessionDir) }
            calendarEvent = nil
            mode = .recording(started.state)
            failedSettingsURL = nil
            startTimer()
            if UserDefaults.standard.object(forKey: "useCalendar") as? Bool ?? true {
                let dir = started.sessionDir
                Task {
                    let event = await Task.detached { () -> CalendarLookup.Event? in
                        do { return try CalendarLookup.current() } catch {
                            CaptureLog.append(dir, "calendar: \(error)"); return nil
                        }
                    }.value
                    guard let event, self.activeDir == dir.path else { return }
                    Pipeline.saveCalendar(event, in: dir)
                    self.calendarEvent = event
                    CaptureLog.append(dir, "calendar: matched \"\(event.title)\"")
                    if typed == nil { self.rename(to: event.title, typed: false) }
                }
            }
        } catch {
            live?.stop(); live = nil
            fail(with: error)
        }
    }

    func stop() {
        guard case .recording(let state) = mode else { return }
        let dir = URL(fileURLWithPath: state.sessionDir)
        let stoppedAt = Date()
        // Persist intent first: whatever happens next, the pipeline will pick this folder up.
        try? Pipeline.markStopped(dir, at: stoppedAt)
        let capture = self.capture, live = self.live
        self.capture = nil; self.live = nil
        mode = .finishing(activeTitle ?? state.slug)
        stopTimer()
        Task {
            do {
                if let capture { try await Task.detached { try capture.stopAndWait() }.value }
                await live?.finish()
            } catch {
                CaptureLog.append(dir, "stop: \(error)")
            }
            mode = .idle
            calendarEvent = nil
            onLibraryChanged()
            runPipeline()
        }
    }

    /// `typed`: the person named it (wins over every other title); false for the calendar's name.
    func rename(to raw: String, typed: Bool = true) {
        guard case .recording(let state) = mode, let title = MeetingTitleOverride.normalized(raw) else { return }
        let dir = URL(fileURLWithPath: state.sessionDir)
        if typed { try? MeetingTitleOverride.save(title, in: dir) }
        let renamed = SessionState(pid: state.pid, slug: title, startedAt: state.startedAt, sessionDir: state.sessionDir, isGUI: true)
        try? Session.saveState(renamed)
        if let meta = Session.loadMeta(dir: dir) {
            try? Session.saveMeta(SessionMeta(id: meta.id, slug: title, startedAt: meta.startedAt, person: nil, sessionDir: meta.sessionDir))
        }
        mode = .recording(renamed)
    }

    func clearError() {
        if case .failed = mode { mode = .idle; failedSettingsURL = nil }
    }

    // MARK: background pipeline

    func startPipelineTimer() {
        guard pipelineTimer == nil else { return }
        runPipeline()
        pipelineTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.runPipeline() }
        }
    }

    func runPipeline(force dir: URL? = nil) {
        guard !pipelineRunning else { return }
        pipelineRunning = true
        let active = activeDir
        Task {
            let dirs = await Task.detached { dir.map { [$0] } ?? Pipeline.pending(activeDir: active) }.value
            for dir in dirs {
                let name = Session.loadMeta(dir: dir).map { Pipeline.displayTitle(meta: $0, calendar: Pipeline.calendar(dir), summary: nil, dir: dir) } ?? dir.lastPathComponent
                _ = await Task.detached { [weak self] in
                    try? Pipeline.process(dir) { stage in
                        let text: String
                        switch stage {
                        case .transcribing: text = "Transcribing \(name)…"
                        case .summarizing: text = "Summarizing \(name)…"
                        case .writingNote: text = "Saving the note for \(name)…"
                        default: text = ""
                        }
                        Task { @MainActor in self?.pipelineStatus = text; self?.onLibraryChanged() }
                    }
                }.value
                onLibraryChanged()
            }
            pipelineStatus = ""
            pipelineRunning = false
        }
    }

    // MARK: capture

    private func startCapture(slug: String) throws -> (state: SessionState, sessionDir: URL) {
        if let existing = Session.loadState() {
            if Session.isAlive(existing), existing.pid != getpid() {
                throw CLIError.runtime("Another recording is running: \(existing.slug) (PID \(existing.pid)).")
            }
            Session.clearState()
        }
        // Permission check before the folder exists, so a start that cannot record leaves nothing behind.
        if !Permissions.ensureScreenCapture() {
            throw Permissions.PermissionError(message: Permissions.screenDeniedMessage, settingsURL: Permissions.screenSettingsURL)
        }
        let now = Date()
        let dir = try Session.makeSessionDir(slug: slug, startedAt: now)
        try Session.saveMeta(SessionMeta(slug: slug, startedAt: now, person: nil, sessionDir: dir.path))
        FileManager.default.createFile(atPath: dir.appendingPathComponent("capture.log").path, contents: nil)
        let mic = Permissions.preflightMicrophone()
        CaptureLog.append(dir, "preflight: screen capture granted, microphone \(mic.rawValue)")

        // Echo cancellation: the mic through voice processing, so a call on the speakers is not
        // transcribed twice. Falls back to the plain ScreenCaptureKit mic if it will not start.
        var echoMic: EchoCancelledMic?
        var capture = LiveCapture(sessionDir: dir, captureMic: true)
        if UserDefaults.standard.object(forKey: "echoCancellation") as? Bool ?? true {
            let mic = EchoCancelledMic(sessionDir: dir, startedAt: now)
            let withoutMic = LiveCapture(sessionDir: dir, captureMic: false)
            mic.log = { CaptureLog.append(dir, $0) }
            mic.onOrigin = { [weak withoutMic] in withoutMic?.recordExternalMicOrigin(offsetMs: $0) }
            withoutMic.attach(mic)
            do {
                try mic.start()
                echoMic = mic
                capture = withoutMic
            } catch {
                CaptureLog.append(dir, "echo-cancelled mic unavailable, using the plain mic: \(error)")
            }
        }
        capture.onStreamStopped = { [weak self] error in
            Task { @MainActor in
                guard let self, self.activeDir == dir.path else { return }
                CaptureLog.append(dir, "capture ended on its own; finishing with the audio we have: \(error)")
                self.stop()
            }
        }
        // Live text is best-effort: it never blocks or fails the recording.
        liveStore.reset()
        let live = LiveTranscriber(sessionDir: dir, store: liveStore)
        if UserDefaults.standard.object(forKey: "liveTranscript") as? Bool ?? true { live.start() }
        capture.liveSink = { [weak live] buffer, kind in live?.ingest(buffer, kind: kind) }
        echoMic?.onBuffer = { [weak live] buffer in live?.ingestPCM(buffer, kind: .you) }
        self.live = live
        do { try capture.start() } catch { echoMic?.stop(); throw error }
        let state = SessionState(pid: getpid(), slug: slug, startedAt: now, sessionDir: dir.path, isGUI: true)
        do {
            try Session.saveState(state)
            try Session.saveRecordingIntent(state)
        } catch {
            try? capture.stopAndWait(); live.stop(); throw error
        }
        self.capture = capture
        return (state, dir)
    }

    private func fail(with error: Error) {
        Diagnostics.record(.recorder, error, context: ["phase": "start"])
        if let permission = error as? Permissions.PermissionError {
            mode = .failed(permission.message); failedSettingsURL = permission.settingsURL; return
        }
        let raw = String(describing: error)
        if raw.contains("-3801") || raw.contains("declined TCC") {
            mode = .failed(Permissions.screenDeniedMessage); failedSettingsURL = Permissions.screenSettingsURL; return
        }
        mode = .failed((error as? CLIError)?.description ?? error.localizedDescription)
        failedSettingsURL = nil
    }

    private func startTimer() {
        guard timer == nil else { return }
        refreshCounters()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshCounters() }
        }
    }

    private func stopTimer() { timer?.invalidate(); timer = nil }

    private func refreshCounters() {
        guard case .recording(let state) = mode else { return }
        elapsed = max(0, Int(Date().timeIntervalSince(state.startedAt)))
        let frames = URL(fileURLWithPath: state.sessionDir).appendingPathComponent("frames.log")
        guard let text = try? String(contentsOf: frames, encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).last.map(String.init) else { return }
        func value(_ marker: String) -> Int64 {
            guard let range = line.range(of: marker) else { return 0 }
            return Int64(line[range.upperBound...].prefix { $0.isNumber }) ?? 0
        }
        systemFrames = value("system_frames=")
        micFrames = value("mic_frames=")
    }
}

/// The capture runner on its own thread: `stopAndWait` returns once the WAVs are closed.
final class LiveCapture: @unchecked Sendable {
    private let runner: CaptureRunner
    private let done = DispatchSemaphore(value: 0)
    private let sessionDir: URL
    private var mic: EchoCancelledMic?

    init(sessionDir: URL, captureMic: Bool) {
        self.sessionDir = sessionDir
        runner = CaptureRunner(sessionDir: sessionDir, captureMic: captureMic)
    }

    /// Records the mic outside the stream; stopped together with it.
    func attach(_ mic: EchoCancelledMic) {
        self.mic = mic
        runner.externalMicFrames = { [weak mic] in mic?.framesWritten ?? 0 }
    }

    func recordExternalMicOrigin(offsetMs: Int) { runner.recordExternalMicOrigin(offsetMs: offsetMs) }

    var onStreamStopped: ((Error) -> Void)? {
        get { runner.onStreamStopped }
        set { runner.onStreamStopped = newValue }
    }

    var liveSink: ((CMSampleBuffer, LiveStreamKind) -> Void)? {
        get { runner.liveSink }
        set { runner.liveSink = newValue }
    }

    func start() throws {
        try runner.start(installSignals: false)
        DispatchQueue.global(qos: .userInitiated).async { [runner, done, sessionDir] in
            runner.waitForStop()
            runner.shutdown()
            if Session.loadState()?.sessionDir == sessionDir.path { Session.clearState() }
            done.signal()
        }
    }

    func stopAndWait() throws {
        mic?.stop()
        runner.requestStop()
        guard done.wait(timeout: .now() + 10) == .success else {
            throw CLIError.runtime("Audio capture is still shutting down; the audio is kept and will be processed once the files close.")
        }
    }
}
