import Foundation
import Darwin

struct SessionMeta: Codable {
    var id: String? = UUID().uuidString.lowercased()
    let slug: String
    let startedAt: Date
    let person: String?
    let sessionDir: String
}

struct SessionState: Codable, Equatable {
    let pid: Int32
    let slug: String
    let startedAt: Date
    let sessionDir: String
    var isGUI: Bool? = nil
}


enum Session {
    /// Every recording gets its own directory, even when its title and day repeat.
    static func makeSessionDir(slug: String, startedAt: Date = Date()) throws -> URL {
        let name = "\(dateString(for: startedAt))-\(safeSlug(slug))-\(UUID().uuidString.lowercased())"
        let dir = sessionsRoot.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }

    static func safeSlug(_ slug: String) -> String {
        let latin = (slug.applyingTransform(.toLatin, reverse: false) ?? slug)
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
        let parts = latin.components(separatedBy: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789").inverted)
            .filter { !$0.isEmpty }
        let safe = String(parts.joined(separator: "-").prefix(90))
        return safe.isEmpty ? "meeting" : safe
    }

    static let stateDir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("Personal Assistant", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static var stateFile: URL { stateDir.appendingPathComponent("session.json") }

    static let sessionsRoot: URL = {
        if let override = ProcessInfo.processInfo.environment["PERSONAL_ASSISTANT_RECORDINGS"], !override.isEmpty {
            let dir = URL(fileURLWithPath: override, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dir = home.appendingPathComponent("Documents/Personal Assistant/recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func loadState() -> SessionState? {
        guard let data = try? Data(contentsOf: stateFile) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(SessionState.self, from: data)
    }

    static func saveState(_ s: SessionState) throws {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(s).write(to: stateFile, options: .atomic)
    }

    /// Marks a folder as a recording this app made, so a crash mid-recording is recovered
    /// (transcribed from the WAVs) on the next launch instead of being forgotten.
    static func saveRecordingIntent(_ state: SessionState) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let file = URL(fileURLWithPath: state.sessionDir).appendingPathComponent("recording.json")
        try encoder.encode(state).write(to: file, options: .atomic)
    }

    static func loadRecordingIntent(dir: URL) -> SessionState? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("recording.json")) else { return nil }
        return try? decoder.decode(SessionState.self, from: data)
    }

    static func clearState() {
        try? FileManager.default.removeItem(at: stateFile)
    }

    static func loadMeta(dir: URL) -> SessionMeta? {
        let f = dir.appendingPathComponent("meta.json")
        guard let data = try? Data(contentsOf: f) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(SessionMeta.self, from: data)
    }

    static func saveMeta(_ m: SessionMeta) throws {
        let f = URL(fileURLWithPath: m.sessionDir).appendingPathComponent("meta.json")
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(m).write(to: f, options: .atomic)
    }

    /// A recorder process: alive, and running this app's binary. A PID alone is not enough —
    /// after a crash mid-recording macOS can hand the same number to an unrelated process, and
    /// the app would then show a recording that never ends, refuse new ones and never update.
    static func isAlive(pid: Int32) -> Bool {
        guard pid > 0, kill(pid, 0) == 0 else { return false }
        return isRecorderExecutable(pid: pid)
    }

    /// The recorder that wrote `state`: alive, this app's binary, and started no later than the
    /// recording did. A later Personal Assistant that happens to get the crashed recorder's pid
    /// started after it, so it does not keep the dead recording alive.
    static func isAlive(_ state: SessionState) -> Bool {
        guard isAlive(pid: state.pid), let started = processStart(pid: state.pid) else { return false }
        return started <= state.startedAt.addingTimeInterval(5)
    }

    static func processStart(pid: Int32) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
    }

    static func isRecorderExecutable(pid: Int32) -> Bool {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return false }
        let name = URL(fileURLWithPath: String(cString: buffer)).lastPathComponent
        return recorderExecutableNames.contains(name)
    }

    /// Executables that can hold a recording. Tests add their runner, whose pid they record.
    nonisolated(unsafe) static var recorderExecutableNames: Set<String> = ["Personal Assistant", "PersonalAssistant"]

    static func dateString(for date: Date = Date()) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
}

/// A title the user typed for a meeting (title.json in the session folder). It wins over the
/// calendar and summary titles in the app.
enum MeetingTitleOverride {
    static let fileName = "title.json"
    static let maxLength = 100
    private struct Record: Codable { let title: String; let renamedAt: Date }

    /// Trimmed, whitespace collapsed, at most 100 characters; nil when nothing is left.
    static func normalized(_ raw: String) -> String? {
        let collapsed = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(maxLength))
    }

    static func load(_ dir: URL) -> String? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(fileName)) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Record.self, from: data)).flatMap { normalized($0.title) }
    }

    static func save(_ title: String, in dir: URL) throws {
        guard let title = normalized(title) else { throw CLIError.runtime("A meeting name cannot be empty.") }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(Record(title: title, renamedAt: Date()))
            .write(to: dir.appendingPathComponent(fileName), options: .atomic)
    }
}
