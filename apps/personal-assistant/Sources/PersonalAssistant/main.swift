import AppKit
import Foundation

/// `personal-assistant <command>` from a terminal; no arguments (or Finder's -psn) opens the app.
enum CLI {
    static let usage = """
    Personal Assistant: records meetings, transcribes them with ElevenLabs and writes a summary
    note with Claude.

      personal-assistant                      open the app
      personal-assistant list                 recordings and where each one is
      personal-assistant process [<folder>]   finish pending recordings now (or one folder)
      personal-assistant redo <folder> summary|transcript
      personal-assistant configure-elevenlabs [--stdin]
      personal-assistant check                ElevenLabs key, claude CLI, gws calendar
      personal-assistant echo-test            plays a sentence on the speakers; measures echo cancellation
    """

    static func run(_ args: [String]) -> Int32 {
        do {
            switch args.first {
            case "list":
                let dirs = (try? FileManager.default.contentsOfDirectory(at: Session.sessionsRoot, includingPropertiesForKeys: nil)) ?? []
                for dir in dirs.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
                    guard let meta = Session.loadMeta(dir: dir), Session.loadRecordingIntent(dir: dir) != nil else { continue }
                    let title = Pipeline.displayTitle(meta: meta, calendar: Pipeline.calendar(dir), summary: MeetingSummary.load(dir), dir: dir)
                    print("\(meta.startedAt.formatted(date: .numeric, time: .shortened))  \(Pipeline.stage(dir).rawValue.padding(toLength: 12, withPad: " ", startingAt: 0))  \(title)\n    \(dir.path)")
                }
            case "process":
                let dirs = args.count > 1 ? [URL(fileURLWithPath: args[1])] : Pipeline.pending(now: .distantFuture, activeDir: Session.loadState()?.sessionDir)
                if dirs.isEmpty { print("Nothing pending.") }
                var failed = false
                for dir in dirs {
                    print("==> \(dir.lastPathComponent)")
                    do {
                        if let note = try Pipeline.process(dir, progress: { print("    \($0.rawValue)") }) { print("    note: \(note.path)") }
                        else { print("    busy in another process; skipped") }
                    } catch { failed = true; print("    failed: \(error)") }
                }
                return failed ? 1 : 0
            case "redo":
                guard args.count == 3, let stage: Pipeline.Stage = ["summary": .summarizing, "transcript": .transcribing][args[2]] else {
                    throw CLIError.usage("personal-assistant redo <folder> summary|transcript")
                }
                Pipeline.redo(URL(fileURLWithPath: args[1]), from: stage)
                return run(["process", args[1]])
            case "configure-elevenlabs":
                let key: String
                if args.contains("--stdin") { key = readLine(strippingNewline: true) ?? "" }
                else { key = String(cString: getpass("ElevenLabs API key (hidden): ")) }
                try ElevenLabsConfig.saveAPIKey(key)
                print("Saved in Keychain.")
            case "check":
                print("ElevenLabs key: \(ElevenLabsConfig.hasOwnKey() ? "saved" : "MISSING (run configure-elevenlabs)")")
                print("claude CLI:     \(ToolLocator.find("claude")?.path ?? "MISSING")")
                print("gws CLI:        \(CalendarLookup.executable()?.path ?? "missing (calendar titles off)")")
                do { print("calendar now:   \(try CalendarLookup.current()?.title ?? "(nothing)")") }
                catch { print("calendar:       \(error)") }
                print("recordings:     \(Session.sessionsRoot.path)")
                print("notes:          \(NoteWriter.folder.path)")
            case "echo-test":
                try EchoTest.run()
            case "help", "-h", "--help":
                print(usage)
            default:
                throw CLIError.usage(usage)
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            return 1
        }
    }
}

var arguments = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn_") && !$0.hasPrefix("-NS") && !$0.hasPrefix("-Apple") }
if let i = arguments.firstIndex(of: "--debug") { arguments.remove(at: i); Debug.enabled = true }
if arguments.isEmpty {
    PersonalAssistantApp.main()
} else {
    exit(CLI.run(arguments))
}
