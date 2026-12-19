import AppKit
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()
    let recorder = RecorderModel()
    let library = Library()
    lazy var auto = AutoRecorder(recorder: recorder)

    private init() {
        recorder.onLibraryChanged = { [weak library] in library?.reload() }
    }

    func launch() {
        library.reload()
        recorder.startPipelineTimer()
        auto.startWatching()
        LoginItem.refresh()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { AppState.shared.launch() }
    }

    /// Quitting mid-recording finishes the recording first so the WAVs close cleanly.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let recorder = AppState.shared.recorder
            guard recorder.isRecording else { return .terminateNow }
            recorder.stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { NSApp.reply(toApplicationShouldTerminate: true) }
            return .terminateLater
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

struct PersonalAssistantApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var recorder = AppState.shared.recorder
    @ObservedObject private var library = AppState.shared.library
    @ObservedObject private var auto = AppState.shared.auto

    var body: some Scene {
        Window("Personal Assistant", id: "library") {
            LibraryWindow(recorder: recorder, library: library)
        }
        .defaultSize(width: 1080, height: 720)
        .commands {
            CommandGroup(after: .newItem) {
                Button(recorder.isRecording ? "Stop Recording" : "Start Recording") {
                    recorder.isRecording ? recorder.stop() : recorder.start()
                }.keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }

        MenuBarExtra {
            MenuBarContent(recorder: recorder, auto: auto)
        } label: {
            MenuBarLabel(recorder: recorder)
        }

        Settings {
            SettingsView(auto: auto)
        }
    }
}

/// Open at login through a LaunchAgent that runs `open -g -j` on the app (hidden, in the
/// background, so auto-record is on duty). Chosen over SMAppService because a self-signed app
/// shows there as an unidentified background item.
enum LoginItem {
    static let label = "personal.assistant.launch-at-login"
    static var plist: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static let enabledKey = "openAtLogin"
    static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    static func set(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: enabledKey)
        refresh()
    }

    /// Writes (or removes) the agent to match the setting, pointing at wherever the app is now.
    static func refresh() {
        guard isEnabled else { try? FileManager.default.removeItem(at: plist); return }
        let app = Bundle.main.bundleURL
        guard app.pathExtension == "app", !app.path.hasPrefix("/Volumes/"), !app.path.contains("AppTranslocation") else { return }
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": ["/usr/bin/open", "-g", "-j", app.path],
            "RunAtLoad": true,
        ]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) else { return }
        if (try? Data(contentsOf: plist)) != data {
            try? FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: plist, options: .atomic)
        }
    }
}
