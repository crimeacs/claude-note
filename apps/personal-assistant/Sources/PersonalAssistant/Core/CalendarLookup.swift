import Foundation

/// The meeting on your Google Calendar right now, read with the Google Workspace CLI (`gws`)
/// and its existing keyring sign-in. Read-only: it lists events, never changes them.
/// Used to name a recording after the event and to list who was invited.
enum CalendarLookup {
    struct Event: Codable, Equatable {
        let title: String
        let start: Date
        let end: Date
        let attendees: [String]
        let calendarID: String
    }

    enum Failure: Error, CustomStringConvertible {
        case gwsMissing, notSignedIn, failed(String)
        var description: String {
            switch self {
            case .gwsMissing: return "The Google Workspace CLI (gws) is not installed. Install it with: npm i -g @googleworkspace/cli"
            case .notSignedIn: return "gws is not signed in to Google Calendar. Run: cd /tmp && gws auth login --readonly -s calendar"
            case .failed(let why): return "Google Calendar lookup failed: \(why)"
            }
        }
    }

    static let calendarsKey = "calendarIDs"

    /// Calendars to look in; "primary" unless the user listed others in Settings.
    static var calendarIDs: [String] {
        let raw = UserDefaults.standard.string(forKey: calendarsKey) ?? ""
        let ids = raw.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init).filter { !$0.isEmpty }
        return ids.isEmpty ? ["primary"] : Array(ids.prefix(5))
    }

    /// The event happening at `now` (± 5 minutes), preferring the one that started most recently.
    /// Declined, cancelled and all-day events never count.
    static func current(now: Date = Date()) throws -> Event? {
        var found: [Event] = []
        for id in calendarIDs { found += try events(calendarID: id, now: now) }
        let live = found.filter { $0.start <= now.addingTimeInterval(300) && $0.end >= now.addingTimeInterval(-60) }
        return live.sorted { abs($0.start.timeIntervalSince(now)) < abs($1.start.timeIntervalSince(now)) }.first
    }

    static func events(calendarID: String, now: Date) throws -> [Event] {
        let formatter = ISO8601DateFormatter()
        let params: [String: Any] = [
            "calendarId": calendarID,
            "timeMin": formatter.string(from: now.addingTimeInterval(-300)),
            "timeMax": formatter.string(from: now.addingTimeInterval(300)),
            "singleEvents": true, "showDeleted": false, "maxResults": 50,
            "fields": "items(summary,status,eventType,start(dateTime,date),end(dateTime,date),attendees(email,displayName,self,responseStatus,resource))",
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: params, options: [.sortedKeys]), as: UTF8.self)
        let data = try gws(["calendar", "events", "list", "--params", json])
        return try parse(data, calendarID: calendarID)
    }

    static func parse(_ data: Data, calendarID: String) throws -> [Event] {
        struct Time: Decodable { let dateTime: String?; let date: String? }
        struct Attendee: Decodable {
            let email: String?; let displayName: String?; let isSelf: Bool?; let responseStatus: String?; let resource: Bool?
            enum CodingKeys: String, CodingKey { case email, displayName, isSelf = "self", responseStatus, resource }
        }
        struct Item: Decodable {
            let summary: String?; let status: String?; let eventType: String?
            let start: Time?; let end: Time?; let attendees: [Attendee]?
        }
        struct Response: Decodable { let items: [Item]? }
        // gws can print a keyring notice before its JSON.
        guard let brace = data.firstIndex(of: UInt8(ascii: "{")),
              let response = try? JSONDecoder().decode(Response.self, from: data[brace...]) else {
            throw Failure.failed("unreadable response")
        }
        return (response.items ?? []).compactMap { item in
            guard item.status != "cancelled", item.eventType == nil || item.eventType == "default",
                  let start = date(item.start?.dateTime), let end = date(item.end?.dateTime) else { return nil }
            let attendees = item.attendees ?? []
            if attendees.contains(where: { $0.isSelf == true && $0.responseStatus == "declined" }) { return nil }
            let names = attendees.compactMap { a -> String? in
                guard a.isSelf != true, a.resource != true, a.responseStatus != "declined" else { return nil }
                return a.displayName ?? a.email
            }
            let title = (item.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return Event(title: title.isEmpty ? "Meeting" : title, start: start, end: end, attendees: names, calendarID: calendarID)
        }
    }

    private static func date(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: value)
    }

    static func gws(_ arguments: [String]) throws -> Data {
        guard let exe = executable() else { throw Failure.gwsMissing }
        // Always the ordinary keyring account, never an inherited token override.
        var env = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("GOOGLE_WORKSPACE_CLI_") && !$0.key.hasPrefix("GWS_") && $0.key != "GOOGLE_APPLICATION_CREDENTIALS"
        }
        env["PATH"] = [exe.deletingLastPathComponent().path, "/usr/bin", "/bin"].joined(separator: ":")
        let result = try BoundedProcess.run(exe, arguments, environment: env, timeout: 15, outputLimit: 2_000_000)
        guard result.status == 0 else {
            if result.status == 2 { throw Failure.notSignedIn }
            throw Failure.failed(String(decoding: result.stderr.suffix(300), as: UTF8.self))
        }
        return result.stdout
    }

    /// The npm package's native binary rather than its Node wrapper (Finder has no shell PATH,
    /// and killing a wrapper on timeout would leave its child running).
    static func executable() -> URL? {
        guard let found = ToolLocator.find("gws") else { return nil }
        let resolved = found.resolvingSymlinksInPath()
        if isNative(resolved) { return resolved }
        if resolved.lastPathComponent == "run.js" {
            let native = resolved.deletingLastPathComponent().appendingPathComponent("bin/gws")
            if isNative(native) { return native }
        }
        return found
    }

    private static func isNative(_ url: URL) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: url.path), let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        let magic = (try? file.read(upToCount: 4)) ?? Data()
        return [Data([0xcf, 0xfa, 0xed, 0xfe]), Data([0xfe, 0xed, 0xfa, 0xcf]),
                Data([0xca, 0xfe, 0xba, 0xbe]), Data([0xbe, 0xba, 0xfe, 0xca])].contains(magic)
    }
}
