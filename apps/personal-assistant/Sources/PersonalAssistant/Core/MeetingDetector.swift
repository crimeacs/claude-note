import AppKit
import CoreAudio
import Foundation

/// Decides when a Google Meet, Zoom or Teams call is live, so recording can start and stop
/// without anyone pressing a button. A call is live only when two independent signals
/// agree: a meeting window is open AND that same app has the microphone open. Either
/// signal alone is too noisy (a Meet tab left open; a voice memo using the mic).
enum MeetingDetector {
    enum Platform: String, Codable, Equatable {
        case googleMeet = "Google Meet"
        case zoom = "Zoom"
        case teams = "Microsoft Teams"
    }

    struct Window: Equatable {
        let bundleID: String
        let title: String
    }

    struct Signals: Equatable {
        /// Bundle identifiers of other processes currently capturing microphone input.
        var micBundleIDs: Set<String>
        var windows: [Window]
    }

    struct Meeting: Equatable {
        let platform: Platform
        let bundleID: String
    }

    static let browserBundleIDs: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "company.thebrowser.Browser",
        "com.apple.Safari", "org.mozilla.firefox", "com.brave.Browser", "com.microsoft.edgemac",
    ]
    static let zoomBundleID = "us.zoom.xos"
    /// Teams (new and classic) opens the microphone only for calls, so its holding the mic
    /// with any Teams window open counts as a call.
    static let teamsBundleIDs: Set<String> = ["com.microsoft.teams2", "com.microsoft.teams"]

    /// Meet tab titles are "Meet – abc-defg-hij" (en dash or hyphen), "Meet" plus the
    /// meeting name, or in Arc just the code "abc-defg-hij". Zoom's desktop meeting window is titled "Zoom Meeting" / "Zoom Webinar".
    static func platform(of window: Window) -> Platform? {
        let title = window.title.trimmingCharacters(in: .whitespaces)
        if browserBundleIDs.contains(window.bundleID) {
            if title.range(of: #"^Meet\s[–-]\s"#, options: .regularExpression) != nil { return .googleMeet }
            // Arc titles a Meet call with the bare meeting code: "yiv-jckk-pxo".
            if title.range(of: #"^[a-z]{3}-[a-z]{4}-[a-z]{3}$"#, options: .regularExpression) != nil { return .googleMeet }
            if title.range(of: #"\b[a-z]{3}-[a-z]{4}-[a-z]{3}\b"#, options: .regularExpression) != nil,
               title.localizedCaseInsensitiveContains("meet") { return .googleMeet }
            return nil
        }
        if window.bundleID == zoomBundleID,
           title.hasPrefix("Zoom Meeting") || title.hasPrefix("Zoom Webinar") { return .zoom }
        if teamsBundleIDs.contains(window.bundleID) { return .teams }
        return nil
    }

    /// Browsers capture audio in helper processes whose bundle identifiers extend the
    /// app's own ("com.google.Chrome.helper"). Zoom's helpers do not ("us.zoom.CptHost"),
    /// so Zoom matches on its whole "us.zoom." family.
    /// Case-insensitive: Arc is "company.thebrowser.Browser" but its audio helper is
    /// "company.thebrowser.browser.helper".
    static func ownsMic(_ window: Window, micBundleIDs: Set<String>) -> Bool {
        let app = window.bundleID.lowercased()
        let family = window.bundleID == zoomBundleID ? "us.zoom."
            : teamsBundleIDs.contains(window.bundleID) ? "com.microsoft.teams" : app + "."
        return micBundleIDs.contains { let id = $0.lowercased(); return id == app || id.hasPrefix(family) }
    }

    static func liveMeeting(in signals: Signals) -> Meeting? {
        for window in signals.windows {
            guard let platform = platform(of: window), ownsMic(window, micBundleIDs: signals.micBundleIDs) else { continue }
            return Meeting(platform: platform, bundleID: window.bundleID)
        }
        return nil
    }

    /// The meeting code in a Meet window title ("Meet – abc-defg-hij" or Arc's bare code).
    static func meetCode(in title: String) -> String? {
        guard let range = title.range(of: #"\b[a-z]{3}-[a-z]{4}-[a-z]{3}\b"#, options: .regularExpression) else { return nil }
        return String(title[range])
    }

    /// A browser window titled with the current calendar event's name, in a browser that holds
    /// the microphone. Arc (and Meet for scheduled meetings) titles the call with the event name,
    /// not "Meet – code".
    static func calendarMeeting(in signals: Signals, calendarTitle: String?) -> Meeting? {
        let wanted = normalizedTitle(calendarTitle ?? "")
        guard wanted.count >= 4 else { return nil }
        for window in signals.windows where browserBundleIDs.contains(window.bundleID) {
            let title = normalizedTitle(window.title)
            guard !title.isEmpty, title.contains(wanted) || (title.count >= 4 && wanted.contains(title)),
                  ownsMic(window, micBundleIDs: signals.micBundleIDs) else { continue }
            return Meeting(platform: .googleMeet, bundleID: window.bundleID)
        }
        return nil
    }

    static func normalizedTitle(_ title: String) -> String {
        title.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    static func liveMeeting(in signals: Signals, calendarTitle: String?) -> Meeting? {
        calendarMeeting(in: signals, calendarTitle: calendarTitle) ?? liveMeeting(in: signals)
    }

    /// Hysteresis around the raw signal. Only recordings this policy started are ever
    /// stopped by it; a manual recording is left alone. If someone stops an automatic
    /// recording while the call is still live, it stays stopped until that call ends.
    struct Policy: Equatable {
        enum Phase: Equatable {
            case idle
            case pending(since: Date)
            case recording(lastLive: Date)
            case suppressed
        }

        var startDelay: TimeInterval = 10
        // Five minutes, not 45 s: a live call can look absent for minutes (muted, so Meet releases
        // the mic; another tab selected, so the window title changes). 45 s cut a call on
        // 2026-09-28 19:10. A recording that runs a few minutes long costs nothing; a cut one
        // splits the meeting.
        var stopGrace: TimeInterval = 300
        private(set) var phase: Phase = .idle

        enum Action: Equatable { case none, start, stop }

        mutating func step(live: Bool, now: Date, recorderBusy: Bool, ownRecordingActive: Bool) -> Action {
            switch phase {
            case .idle:
                guard live, !recorderBusy else { return .none }
                phase = .pending(since: now)
                return startDelay <= 0 ? promote(now) : .none
            case .pending(let since):
                guard live, !recorderBusy else { phase = .idle; return .none }
                return now.timeIntervalSince(since) >= startDelay ? promote(now) : .none
            case .recording(let lastLive):
                guard ownRecordingActive else {
                    // Stopped by someone else (Finish button, crash, quit) while live.
                    phase = live ? .suppressed : .idle
                    return .none
                }
                if live { phase = .recording(lastLive: now); return .none }
                guard now.timeIntervalSince(lastLive) >= stopGrace else { return .none }
                phase = .idle
                return .stop
            case .suppressed:
                if !live { phase = .idle }
                return .none
            }
        }

        private mutating func promote(_ now: Date) -> Action {
            phase = .recording(lastLive: now)
            return .start
        }
    }
}

/// Reads the two signals from the running system. Both calls are local and cheap:
/// CoreAudio's process list and the window server's window list. Window titles need
/// the Screen & System Audio Recording permission the recorder already requires.
enum MeetingSignalReader {
    static func read(excludingPID ownPID: pid_t = getpid()) -> MeetingDetector.Signals {
        let mic = micBundleIDs(excludingPID: ownPID)
        // Titles are only needed when some other process is using the mic.
        let windows = mic.isEmpty ? [] : meetingCandidateWindows()
        return .init(micBundleIDs: mic, windows: windows)
    }

    static func micBundleIDs(excludingPID ownPID: pid_t) -> Set<String> {
        var result = Set<String>()
        for object in processObjects() {
            guard let pid: pid_t = property(object, kAudioProcessPropertyPID), pid != ownPID,
                  let running: UInt32 = property(object, kAudioProcessPropertyIsRunningInput), running != 0 else { continue }
            if let bundle = bundleID(object), !bundle.isEmpty {
                result.insert(bundle)
            } else if let app = NSRunningApplication(processIdentifier: pid), let bundle = app.bundleIdentifier {
                result.insert(bundle)
            } else {
                // Command-line tools have no bundle; keep them visible to diagnostics.
                var name = [CChar](repeating: 0, count: 256)
                result.insert(proc_name(pid, &name, UInt32(name.count)) > 0 ? "process:" + String(cString: name) : "pid:\(pid)")
            }
        }
        return result
    }

    static func meetingCandidateWindows() -> [MeetingDetector.Window] {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var bundles: [pid_t: String] = [:]
        return list.compactMap { info in
            guard let title = info[kCGWindowName as String] as? String, !title.isEmpty,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t else { return nil }
            let bundle = bundles[pid] ?? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            bundles[pid] = bundle
            let window = MeetingDetector.Window(bundleID: bundle, title: title)
            // Every browser window is a candidate: a call titled with its calendar event is only
            // recognizable against that title (MeetingDetector.calendarMeeting).
            return MeetingDetector.platform(of: window) == nil && !MeetingDetector.browserBundleIDs.contains(bundle) ? nil : window
        }
    }

    private static func processObjects() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { pointer.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, pointer) == noErr else { return nil }
        return pointer.load(as: T.self)
    }

    private static func bundleID(_ object: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
              let string = value?.takeRetainedValue() else { return nil }
        return string as String
    }
}
