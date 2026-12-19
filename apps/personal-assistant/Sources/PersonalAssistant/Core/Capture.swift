import Foundation
import ScreenCaptureKit
import AVFoundation
import CoreMedia
import CoreGraphics
import Darwin

/// Appends a timestamped line to <sessionDir>/capture.log (open-append-close, same pattern as
/// the frames.log heartbeat). Lets the GUI in-process path leave the same on-disk trail as the
/// CLI child, whose stderr the parent already redirects into capture.log.
enum CaptureLog {
    static func append(_ sessionDir: URL, _ s: String) {
        let line = "[\(CaptureRunner.iso8601(Date()))] [capture] \(s)\n"
        let url = sessionDir.appendingPathComponent("capture.log")
        let data = Data(line.utf8)
        // O_APPEND makes each line an atomic append across capture callbacks, live
        // sockets, sync tasks, and the CLI child. seekToEnd + write races and loses lines.
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard descriptor >= 0 else { return }
        defer { Darwin.close(descriptor) }
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var result: Int
            repeat { result = Darwin.write(descriptor, base, bytes.count) } while result < 0 && errno == EINTR
        }
    }
}

/// WAV sample zero belongs to each channel's first written buffer, which may arrive
/// seconds apart. Keep that origin separate from the audio so batch results can share
/// the recording clock without padding or modifying the original capture WAVs.
struct CaptureAudioOffsets: Codable {
    struct Stream: Codable {
        let offsetMs: Int
        let timestampSource: String
    }
    var version = 1
    let sessionStartedAt: Date
    var streams: [String: Stream] = [:]

    static func load(sessionDir: URL) throws -> CaptureAudioOffsets? {
        let file = sessionDir.appendingPathComponent("audio_offsets.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let offsets = try decoder.decode(Self.self, from: Data(contentsOf: file))
        guard offsets.version == 1, offsets.streams.values.allSatisfy({ $0.offsetMs >= 0 && $0.offsetMs < 86_400_000 }) else {
            throw CLIError.runtime("Invalid audio timeline metadata; original recording retained.")
        }
        return offsets
    }

    func save(sessionDir: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: sessionDir.appendingPathComponent("audio_offsets.json"), options: .atomic)
    }
}

final class CaptureAudioTimeline {
    private let anchorHostSeconds: Double
    private let anchorElapsedSeconds: Double
    private let persist: (CaptureAudioOffsets) throws -> Void
    private let log: (String) -> Void
    private let retryClock: () -> TimeInterval
    private var offsets: CaptureAudioOffsets
    private var dirty = false
    private var saveFailures = 0
    private var nextSaveAttempt: TimeInterval = 0

    init(sessionDir: URL, startedAt: Date,
         persist: ((CaptureAudioOffsets) throws -> Void)? = nil,
         log: ((String) -> Void)? = nil,
         retryClock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.persist = persist ?? { try $0.save(sessionDir: sessionDir) }
        self.log = log ?? { CaptureLog.append(sessionDir, $0) }
        self.retryClock = retryClock
        anchorHostSeconds = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
        anchorElapsedSeconds = Date().timeIntervalSince(startedAt)
        offsets = CaptureAudioOffsets(sessionStartedAt: startedAt)
    }

    /// Called only on the capture I/O queue after every successful WAV append. Measure
    /// each origin once; later callbacks retry a failed checkpoint without rebasing it.
    func record(_ sampleBuffer: CMSampleBuffer, kind: LiveStreamKind, sampleRate: Double) {
        guard offsets.streams[kind.rawValue] == nil else {
            flush()
            return
        }
        let now = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
        let presentation = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        let duration = sampleRate > 0 ? Double(CMSampleBufferGetNumSamples(sampleBuffer)) / sampleRate : 0
        // SCK audio presentation timestamps use the host clock. If a future device
        // supplies a different clock, use the callback estimate and label it explicitly.
        let validHostTimestamp = presentation.isFinite && presentation >= 0
            && presentation <= now + 1 && now - presentation <= 60
        let firstSample = validHostTimestamp ? presentation : now - duration
        let elapsed = anchorElapsedSeconds + firstSample - anchorHostSeconds
        let offset = CaptureAudioOffsets.Stream(offsetMs: max(0, Int((elapsed * 1000).rounded())),
                                                timestampSource: validHostTimestamp ? "host_presentation_time" : "callback_estimate")
        recordOrigin(offset, kind: kind)
    }

    /// Retaining the first measurement is independent of saving it. This also makes
    /// a failed second-channel write recoverable from either channel's next callback.
    func recordOrigin(_ origin: CaptureAudioOffsets.Stream, kind: LiveStreamKind) {
        let firstMeasurement = offsets.streams[kind.rawValue] == nil
        if firstMeasurement {
            offsets.streams[kind.rawValue] = origin
            dirty = true
            log("audio timeline \(kind.rawValue): first WAV sample measured at \(origin.offsetMs)ms (\(origin.timestampSource))")
        }
        flush(force: firstMeasurement)
    }

    /// Queue-confined. Shutdown forces a final attempt after draining audio callbacks,
    /// even if the most recent failure's retry delay has not elapsed yet.
    func flush(force: Bool = false) {
        guard dirty else { return }
        let now = retryClock()
        guard force || now >= nextSaveAttempt else { return }
        do {
            try persist(offsets)
            if saveFailures > 0 { log("audio timeline checkpoint recovered after \(saveFailures) failed save(s)") }
            dirty = false
            saveFailures = 0
            nextSaveAttempt = 0
        } catch {
            saveFailures += 1
            let delay = min(30.0, pow(2.0, Double(min(saveFailures - 1, 5))))
            nextSaveAttempt = now + delay
            log("audio timeline save failed; retaining measured origins and retrying in \(Int(delay))s: \(error)")
        }
    }
}

/// TCC preflight + actionable failure messages (macOS 15 pane names).
/// Screen capture is a hard requirement — deny means fail fast. Microphone is best-effort:
/// SCStream's mic output can capture without a kTCCServiceMicrophone grant (verified live —
/// it rides the ScreenCaptureKit/replayd attribution), so a non-granted mic only warns here
/// and the runtime degrades to system-audio-only if the stream refuses to start with the mic.
enum Permissions {
    static let screenSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
    static let micSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!

    struct PermissionError: Error, CustomStringConvertible {
        let message: String
        let settingsURL: URL
        var description: String { message }
    }

    static let screenDeniedMessage = """
    Personal Assistant does not have Screen & System Audio Recording permission.

    Open System Settings -> Privacy & Security -> Screen & System Audio Recording, enable Personal Assistant, then try again.
    (or run: open "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    """

    static let micNotGrantedHint = """
    Microphone permission is not granted. Recording will fall back to system audio only if the mic stream fails.
    Grant it: System Settings -> Privacy & Security -> Microphone
    (or run: open "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    """

    /// Returns true when screen capture is granted. Triggers the system prompt when undetermined
    /// (the user must then relaunch — macOS does not grant screen capture mid-process).
    static func ensureScreenCapture() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        return CGRequestScreenCaptureAccess()
    }

    enum MicPreflight: String {
        case granted
        case denied
        case promptTimedOut = "undetermined (prompt timed out)"
    }

    /// Checks mic authorization; requests it (bounded) when undetermined. Never blocks
    /// longer than `timeout`.
    static func preflightMicrophone(timeout: TimeInterval = 30) -> MicPreflight {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return .granted
        case .notDetermined:
            let sema = DispatchSemaphore(value: 0)
            var granted = false
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                granted = ok
                sema.signal()
            }
            if sema.wait(timeout: .now() + timeout) == .timedOut {
                return .promptTimedOut
            }
            return granted ? .granted : .denied
        default:
            return .denied
        }
    }
}

final class CaptureRunner: NSObject, SCStreamOutput, SCStreamDelegate {
    let sessionDir: URL
    let systemWriter: WAVWriter
    let micWriter: WAVWriter

    /// Whether to add the microphone output (macOS 15+). Cleared when the stream refuses to
    /// start with the mic enabled, so a mic-only problem degrades to system-audio-only
    /// instead of failing the whole session.
    private(set) var captureMic: Bool
    /// Invoked (from the stream's delegate queue) when the stream dies without requestStop()
    /// having been called — i.e. a mid-session death the owner would otherwise never see.
    var onStreamStopped: ((Error) -> Void)?
    /// Optional tee for live transcription (called on ioQueue after the WAV write; must be
    /// cheap and never throw). mic → .you, system audio → .them.
    var liveSink: ((CMSampleBuffer, LiveStreamKind) -> Void)?

    /// Set when the microphone is recorded outside the stream (`EchoCancelledMic`): its frame
    /// count for the heartbeat. The stream then runs with `captureMic: false`.
    var externalMicFrames: (() -> Int64)?
    private var micFrameCount: Int64 { externalMicFrames?() ?? micWriter.framesWritten }

    private var stream: SCStream?
    private let audioTimeline: CaptureAudioTimeline?
    /// Guards the stream-start bookkeeping below. A start attempt that outlives its 30s
    /// timeout is "abandoned": it must never assign `stream` and its buffers must never
    /// reach the shared WAV writers — otherwise a wedged daemon that wakes up later leaves
    /// an ownerless live recorder, and the mic-degradation retry can end up with TWO live
    /// streams interleaving audio into the same files.
    private let startLock = NSLock()
    private var startGeneration = 0
    private var abandonedGenerations: Set<Int> = []
    private var streamGenerations: [ObjectIdentifier: Int] = [:]
    private var heartbeatTimer: DispatchSourceTimer?
    private var signalSources: [DispatchSourceSignal] = []
    private let stopSignal = DispatchSemaphore(value: 0)
    private var stopRequested = false
    private let ioQueue = DispatchQueue(label: "personal.assistant.recorder.audio.io")
    /// False when stderr already IS capture.log (CLI child: the parent redirected it, or
    /// _capture freopen'd it) — avoids double-writing every line in that path.
    private let mirrorLogToFile: Bool

    init(sessionDir: URL, captureMic: Bool = true) {
        self.sessionDir = sessionDir
        self.captureMic = captureMic
        self.audioTimeline = Session.loadMeta(dir: sessionDir).map {
            CaptureAudioTimeline(sessionDir: sessionDir, startedAt: $0.startedAt)
        }
        self.systemWriter = WAVWriter(url: sessionDir.appendingPathComponent("audio_system.wav"))
        self.micWriter = WAVWriter(url: sessionDir.appendingPathComponent("audio_mic.wav"))
        var stderrStat = stat()
        var logStat = stat()
        let logPath = sessionDir.appendingPathComponent("capture.log").path
        self.mirrorLogToFile = !(fstat(fileno(stderr), &stderrStat) == 0
            && stat(logPath, &logStat) == 0
            && stderrStat.st_dev == logStat.st_dev
            && stderrStat.st_ino == logStat.st_ino)
        super.init()
        // Route WAVWriter diagnostics through the same log so they reach capture.log too.
        systemWriter.logSink = { [weak self] in self?.log($0) }
        micWriter.logSink = { [weak self] in self?.log($0) }
    }

    func start(installSignals: Bool = true) throws {
        if installSignals {
            installSignalHandlers()
        }
        installHeartbeat()
        do {
            try startStreamSync()
        } catch {
            guard captureMic else {
                log("startCapture failed: \(error)")
                Diagnostics.record(.recorder, error, context: ["phase": "start_capture", "mic": false])
                throw error
            }
            // A mic-side failure must not kill the (granted) system-audio side:
            // retry once without the microphone output.
            log("startCapture failed with mic enabled: \(error) — retrying system-audio-only")
            Diagnostics.record(.recorder, error, context: ["phase": "start_capture", "mic": true, "fallback": "system_audio_only"])
            captureMic = false
            do {
                try startStreamSync()
                log("WARNING: degraded capture — microphone disabled, recording system audio only")
            } catch {
                log("startCapture failed (system-audio-only retry): \(error)")
                throw error
            }
        }
        log("capture started, pid=\(getpid())\(captureMic ? "" : " (system audio only, no mic)")")
    }

    /// The first sample of an externally recorded microphone, on the recording clock.
    func recordExternalMicOrigin(offsetMs: Int) {
        ioQueue.async { [weak self] in
            self?.audioTimeline?.recordOrigin(.init(offsetMs: max(0, offsetMs), timestampSource: "voice_processing_host_time"), kind: .you)
        }
    }

    func waitForStop() {
        stopSignal.wait()
    }

    func requestStop() {
        stopRequested = true
        stopSignal.signal()
    }

    func shutdown() {
        log("shutdown begin")
        heartbeatTimer?.cancel()
        heartbeatTimer = nil

        if let s = stream {
            let sema = DispatchSemaphore(value: 0)
            Task {
                do {
                    try await s.stopCapture()
                } catch {
                    self.log("stopCapture error: \(error)")
                }
                sema.signal()
            }
            _ = sema.wait(timeout: .now() + 5)
            stream = nil
        }

        // Drain all callbacks, then retry any dirty timing checkpoint before closing.
        ioQueue.sync { audioTimeline?.flush(force: true) }

        systemWriter.close()
        micWriter.close()
        log("capture stopped (system_frames=\(systemWriter.framesWritten), mic_frames=\(micFrameCount))")
    }

    // MARK: setup

    private func installSignalHandlers() {
        // Background queue: the main thread blocks in stopSignal.wait(), so a .main-bound
        // signal source would never get a chance to fire its handler.
        let q = DispatchQueue(label: "personal.assistant.recorder.signals")
        for sig in [SIGINT, SIGTERM] {
            // Disable default handler so DispatchSourceSignal can observe.
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: q)
            src.setEventHandler { [weak self] in
                self?.log("signal \(sig) received")
                self?.stopSignal.signal()
            }
            src.resume()
            signalSources.append(src)
        }
    }

    private func installHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "personal.assistant.recorder.heartbeat"))
        timer.schedule(deadline: .now() + 5, repeating: 5)
        let url = sessionDir.appendingPathComponent("frames.log")
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            let line = "\(Self.iso8601(Date())) system_frames=\(self.systemWriter.framesWritten) mic_frames=\(self.micFrameCount)\n"
            let data = Data(line.utf8)
            if let h = try? FileHandle(forWritingTo: url) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func startStreamSync() throws {
        startLock.lock()
        startGeneration += 1
        let gen = startGeneration
        startLock.unlock()

        let sema = DispatchSemaphore(value: 0)
        var startError: Error?
        Task { [weak self] in
            do {
                try await self?.startStream(generation: gen)
            } catch {
                startError = error
            }
            sema.signal()
        }
        // Bounded: SCShareableContent/startCapture can hang indefinitely when the
        // screen-capture daemon or TCC is wedged — a silent beachball in the GUI path.
        if sema.wait(timeout: .now() + 30) == .timedOut {
            // Abandon this generation atomically: if the wedged call completes later it
            // must not assign self.stream or feed the writers (see startStream and
            // didOutputSampleBuffer). If it completed in the same instant the timeout
            // fired and already assigned the stream, take it back and stop it.
            startLock.lock()
            abandonedGenerations.insert(gen)
            var orphan: SCStream?
            if let s = stream, streamGenerations[ObjectIdentifier(s)] == gen {
                orphan = s
                stream = nil
            }
            startLock.unlock()
            if let orphan {
                log("stream start raced the 30s timeout — stopping the orphan stream")
                Task { try? await orphan.stopCapture() }
            }
            throw CLIError.runtime("stream start timed out after 30s (screen-capture daemon or TCC may be wedged)")
        }
        if let e = startError { throw e }
    }

    /// True only for the stream belonging to the current, non-abandoned start generation.
    /// Buffers and delegate callbacks from a timed-out (abandoned) attempt are ignored.
    private func isLiveStream(_ stream: SCStream) -> Bool {
        startLock.lock()
        defer { startLock.unlock() }
        guard let gen = streamGenerations[ObjectIdentifier(stream)] else { return false }
        return gen == startGeneration && !abandonedGenerations.contains(gen)
    }

    /// Synchronous (lock-scoped) helpers so async startStream never touches NSLock directly.
    private func registerStream(_ stream: SCStream, generation: Int) {
        startLock.lock()
        defer { startLock.unlock() }
        streamGenerations[ObjectIdentifier(stream)] = generation
    }

    /// Accepts a just-started stream as the runner's live stream, unless its generation was
    /// abandoned (timeout) or superseded in the meantime. Returns false when rejected.
    private func acceptStartedStream(_ stream: SCStream, generation: Int) -> Bool {
        startLock.lock()
        defer { startLock.unlock() }
        if abandonedGenerations.contains(generation) || generation != startGeneration {
            return false
        }
        self.stream = stream
        return true
    }

    private func startStream(generation: Int) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else {
            throw CLIError.runtime("no display available for SCStream content filter")
        }
        let filter = SCContentFilter(
            display: display,
            excludingApplications: [],
            exceptingWindows: [])

        let cfg = SCStreamConfiguration()
        cfg.capturesAudio = true
        cfg.sampleRate = 48000
        cfg.channelCount = 2
        cfg.excludesCurrentProcessAudio = true
        // Minimize video overhead — SCStream requires a video output channel even when we only
        // care about audio. 2x2 @ 1fps is the cheapest configuration.
        cfg.width = 2
        cfg.height = 2
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        if #available(macOS 15.0, *), captureMic {
            cfg.captureMicrophone = true
        }

        let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
        registerStream(stream, generation: generation)

        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: ioQueue)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: ioQueue)
        if #available(macOS 15.0, *), captureMic {
            try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: ioQueue)
        }

        try await stream.startCapture()

        if !acceptStartedStream(stream, generation: generation) {
            log("stream start (generation \(generation)) completed after being abandoned by the 30s timeout — stopping it")
            try? await stream.stopCapture()
            throw CLIError.runtime("stream start abandoned after timeout")
        }
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream,
                didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer), isLiveStream(stream) else { return }
        switch type {
        case .audio:
            let previousFrames = systemWriter.framesWritten
            systemWriter.append(sampleBuffer)
            if systemWriter.framesWritten > previousFrames {
                audioTimeline?.record(sampleBuffer, kind: .them, sampleRate: systemWriter.sampleRate)
            }
            liveSink?(sampleBuffer, .them)
        case .screen:
            // Discard — we only requested it because SCStream needs at least one video output.
            return
        default:
            if #available(macOS 15.0, *), type == .microphone {
                let previousFrames = micWriter.framesWritten
                micWriter.append(sampleBuffer)
                if micWriter.framesWritten > previousFrames {
                    audioTimeline?.record(sampleBuffer, kind: .you, sampleRate: micWriter.sampleRate)
                }
                liveSink?(sampleBuffer, .you)
            }
        }
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard isLiveStream(stream) else {
            log("ignoring stop from abandoned stream: \(error)")
            return
        }
        log("stream stopped with error: \(error)")
        let spontaneous = !stopRequested
        guard spontaneous else { stopSignal.signal(); return }
        // macOS ends capture on its own now and then ("Stream was stopped by the system",
        // -3821): 13 of 200 recordings through 2026-09-28, often minutes in, with nothing
        // changed on the Mac. Ending the recording there split one meeting into several.
        // Start a new stream into the same WAV writers instead; only give up (and finalize)
        // when that keeps failing.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            if self.resumeAfterSystemStop() { return }
            self.stopSignal.signal()
            self.onStreamStopped?(error)
        }
    }

    private var resumeCount = 0
    private static let maxResumes = 20

    /// A new stream in a new generation (the stopped one's late buffers are ignored), feeding
    /// the same writers, so the meeting continues in the same files. The gap is ~1 s of audio.
    private func resumeAfterSystemStop() -> Bool {
        guard resumeCount < Self.maxResumes else {
            log("resume: \(Self.maxResumes) resumes already in this recording; finalizing")
            return false
        }
        resumeCount += 1
        let stoppedAt = Date()
        for attempt in 1...3 {
            if stopRequested { return true }   // the user finished meanwhile: their stop wins
            Thread.sleep(forTimeInterval: attempt == 1 ? 0.3 : 1.5)
            do {
                try startStreamSync()
                log("resume: capture resumed after a system stop (attempt \(attempt), gap \(String(format: "%.1f", Date().timeIntervalSince(stoppedAt))) s, resume \(resumeCount))")
                return true
            } catch {
                log("resume attempt \(attempt) failed: \(error)")
                Diagnostics.record(.recorder, error, context: ["phase": "resume", "attempt": attempt])
                if captureMic {
                    captureMic = false
                    do {
                        try startStreamSync()
                        log("resume: capture resumed system-audio-only after a system stop")
                        return true
                    } catch { log("resume system-audio-only failed: \(error)"); captureMic = true }
                }
            }
        }
        return false
    }

    // MARK: util

    private func log(_ s: String) {
        let line = "[\(Self.iso8601(Date()))] [capture] \(s)\n"
        FileHandle.standardError.write(Data(line.utf8))
        if mirrorLogToFile {
            CaptureLog.append(sessionDir, s)
        }
    }

    static func iso8601(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }
}
