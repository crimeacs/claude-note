import CoreGraphics
import Foundation

/// Starts and stops recording for Google Meet, Zoom and Teams calls on its own, using
/// `MeetingDetector`: a call is live when a meeting window is open AND that same app holds the
/// microphone. It starts after 10 s of a live call and stops 5 minutes after the call is gone
/// (muting or switching tabs can hide a call for minutes). It only ever stops recordings it
/// started; a recording you started by hand is yours to stop.
@MainActor
final class AutoRecorder: ObservableObject {
    static let enabledKey = "autoRecordMeetings"

    @Published var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.enabledKey) }
    }
    /// The call being recorded automatically, for the menu bar.
    @Published private(set) var meeting: MeetingDetector.Meeting?
    /// Set when a call was detected but Screen & System Audio Recording is not granted yet.
    /// Auto-record never raises the permission prompt itself (it would pop up mid-call);
    /// pressing Record once does.
    @Published private(set) var needsPermission = false

    private let recorder: RecorderModel
    private var policy = MeetingDetector.Policy()
    private var autoSessionDir: String?
    private var timer: Timer?
    private var reading = false
    private var calendarTitle: String?
    private var calendarCheckedAt = Date.distantPast
    private var calendarRunning = false

    init(recorder: RecorderModel) {
        self.recorder = recorder
        enabled = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    func startWatching() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    /// The current event's title, refreshed every 2 minutes in the background: browsers often
    /// title a scheduled call with the event name instead of "Meet – abc-defg-hij".
    private func refreshCalendar() {
        guard !calendarRunning, Date().timeIntervalSince(calendarCheckedAt) > 120,
              UserDefaults.standard.object(forKey: "useCalendar") as? Bool ?? true else { return }
        calendarRunning = true
        calendarCheckedAt = Date()
        Task {
            let title = await Task.detached { (try? CalendarLookup.current())?.title }.value
            calendarTitle = title
            calendarRunning = false
        }
    }

    private func tick() {
        guard !reading else { return }
        guard enabled || autoSessionDir != nil else { policy = MeetingDetector.Policy(); meeting = nil; return }
        refreshCalendar()
        reading = true
        let eventTitle = calendarTitle
        let callApp = meeting?.bundleID
        let recording = recorder.isRecording
        Task {
            let live = await Task.detached { () -> MeetingDetector.Meeting? in
                let signals = MeetingSignalReader.read()
                if let found = MeetingDetector.liveMeeting(in: signals, calendarTitle: eventTitle) { return found }
                // Once seen, a call lasts while its app still holds the microphone: the window
                // title follows the selected tab, so switching tabs must not end it.
                if recording, let callApp,
                   MeetingDetector.ownsMic(.init(bundleID: callApp, title: ""), micBundleIDs: signals.micBundleIDs) {
                    return MeetingDetector.Meeting(platform: .googleMeet, bundleID: callApp)
                }
                return nil
            }.value
            reading = false
            apply(live: live, now: Date())
        }
    }

    private func apply(live: MeetingDetector.Meeting?, now: Date) {
        var ownActive = false
        if case .recording(let state) = recorder.mode, let autoSessionDir { ownActive = state.sessionDir == autoSessionDir }
        if !ownActive { autoSessionDir = nil }
        if let live, meeting == nil || !ownActive { meeting = live }
        switch policy.step(live: live != nil, now: now, recorderBusy: recorder.isRecording || recorder.isFinishing,
                           ownRecordingActive: ownActive) {
        case .start:
            guard enabled else { policy = MeetingDetector.Policy(); return }
            guard CGPreflightScreenCaptureAccess() else {
                if !needsPermission { AppLog.write("auto-record: call detected but Screen & System Audio Recording is not granted; skipped") }
                needsPermission = true
                policy = MeetingDetector.Policy()
                return
            }
            needsPermission = false
            AppLog.write("auto-record: \(meeting?.platform.rawValue ?? "call") detected, starting")
            recorder.start()
            if case .recording(let state) = recorder.mode { autoSessionDir = state.sessionDir }
        case .stop:
            AppLog.write("auto-record: call ended, stopping")
            autoSessionDir = nil
            meeting = nil
            recorder.stop()
        case .none:
            break
        }
    }
}
