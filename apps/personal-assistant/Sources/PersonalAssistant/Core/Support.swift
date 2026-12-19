import Foundation

enum CLIError: Error, CustomStringConvertible {
    case usage(String)
    case runtime(String)

    var description: String {
        switch self {
        case .usage(let message): return "usage: \(message)"
        case .runtime(let message): return message
        }
    }
}

/// Verbose command logging, off unless `--debug` is passed on the command line.
enum Debug {
    nonisolated(unsafe) static var enabled = false
    static func log(_ line: String) {
        guard enabled else { return }
        FileHandle.standardError.write(Data("[debug] \(line)\n".utf8))
    }
}

/// The app's own log: ~/Library/Logs/Personal Assistant/app.log. Failures that happen away from a
/// recording folder (permissions, live transcription, pipeline retries) land here.
enum AppLog {
    static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Personal Assistant", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("app.log")
    }()
    private static let lock = NSLock()

    static func write(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        let text = "\(ISO8601DateFormatter().string(from: Date())) \(line)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(text.utf8))
        } else {
            try? Data(text.utf8).write(to: url)
        }
    }
}

/// Error breadcrumbs written to the local log only.
enum Diagnostics {
    enum Area: String { case recorder, transcription, pipeline }
    static func record(_ area: Area, _ error: Error, code: String? = nil, context: [String: Any] = [:]) {
        let extra = context.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
        AppLog.write("[\(area.rawValue)]\(code.map { " \($0)" } ?? "") \(error) \(extra)")
    }
}

/// Which "you" lines in the live pane are the mic's copy of the other side (hidden, never
/// deleted from transcript_live.jsonl). The rule is `SpeakerEcho`'s.
enum LiveSpeakers {
    static func segment(_ line: LiveLine) -> Ingest.TranscriptSegment {
        Ingest.TranscriptSegment(startMs: line.absMs, endMs: max(line.absMs, line.endMs), text: line.text)
    }

    private static func theirSegments(_ lines: [LiveLine]) -> [Ingest.TranscriptSegment] {
        lines.filter { $0.speaker == .them }.map { segment($0) }.sorted { $0.startMs < $1.startMs }
    }

    private static func isEcho(_ line: LiveLine, them: [Ingest.TranscriptSegment]) -> Bool {
        line.speaker == .you && SpeakerEcho.isEcho(startMs: line.absMs, endMs: max(line.absMs, line.endMs), text: line.text,
                                                   them: them, slackMs: SpeakerEcho.liveSlackMs)
    }

    /// Re-decides only the "you" lines a newly committed line can change.
    static func updatingEchoIDs(_ current: Set<Int>, lines: [LiveLine], added: LiveLine) -> Set<Int> {
        let slack = SpeakerEcho.liveSlackMs
        let affected = added.speaker == .you ? [added] : lines.filter {
            $0.speaker == .you && $0.absMs <= max(added.absMs, added.endMs) + slack && max($0.absMs, $0.endMs) >= added.absMs - slack
        }
        guard !affected.isEmpty else { return current }
        let them = theirSegments(lines)
        var result = current
        for line in affected {
            if isEcho(line, them: them) { result.insert(line.id) } else { result.remove(line.id) }
        }
        return result
    }
}

func compactDuration(_ seconds: Int) -> String {
    let h = seconds / 3600
    let m = (seconds % 3600) / 60
    let s = seconds % 60
    if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
    return String(format: "%d:%02d", m, s)
}

/// Runs a process with a real wall-clock deadline (a pipe read timeout is not one): stdin is
/// written from a file, stdout and stderr are collected up to `outputLimit`, and the process
/// group is killed when the deadline passes.
enum BoundedProcess {
    struct Result { let status: Int32; let stdout: Data; let stderr: Data }

    static func run(_ executable: URL, _ arguments: [String], stdin: Data? = nil, cwd: URL? = nil,
                    environment: [String: String]? = nil, timeout: TimeInterval, outputLimit: Int = 8_000_000) throws -> Result {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = cwd ?? FileManager.default.temporaryDirectory
        if let environment { process.environment = environment }
        let out = Pipe(), err = Pipe(), input = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = stdin == nil ? FileHandle.nullDevice : input
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        if let stdin {
            DispatchQueue.global(qos: .utility).async {
                try? input.fileHandleForWriting.write(contentsOf: stdin)
                try? input.fileHandleForWriting.close()
            }
        }
        let collected = Collected()
        let readers = DispatchGroup()
        for (pipe, isOut) in [(out, true), (err, false)] {
            readers.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { readers.leave() }
                while true {
                    let chunk = pipe.fileHandleForReading.readData(ofLength: 65_536)
                    if chunk.isEmpty { break }
                    if !collected.append(chunk, out: isOut, limit: outputLimit) { kill(process.processIdentifier, SIGKILL); break }
                }
            }
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 2) == .timedOut { kill(process.processIdentifier, SIGKILL) }
            _ = readers.wait(timeout: .now() + 2)
            throw CLIError.runtime("\(executable.lastPathComponent) did not finish within \(Int(timeout)) s")
        }
        _ = readers.wait(timeout: .now() + 2)
        return Result(status: process.terminationStatus, stdout: collected.out, stderr: collected.err)
    }

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var outData = Data(), errData = Data(), total = 0
        func append(_ data: Data, out: Bool, limit: Int) -> Bool {
            lock.lock(); defer { lock.unlock() }
            total += data.count
            guard total <= limit else { return false }
            if out { outData.append(data) } else { errData.append(data) }
            return true
        }
        var out: Data { lock.lock(); defer { lock.unlock() }; return outData }
        var err: Data { lock.lock(); defer { lock.unlock() }; return errData }
    }
}

/// Finds a command-line tool the way a terminal would, though Finder-launched apps get
/// launchd's bare PATH: the usual install locations and every nvm Node version, newest first.
enum ToolLocator {
    static func find(_ name: String, extra: [String] = []) -> URL? {
        let home = NSHomeDirectory()
        var dirs = extra + ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.claude/local", "\(home)/.cargo/bin"]
        let nvm = "\(home)/.nvm/versions/node"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvm) {
            dirs += versions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }.map { "\(nvm)/\($0)/bin" }
        }
        dirs += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in dirs {
            let path = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }
}
