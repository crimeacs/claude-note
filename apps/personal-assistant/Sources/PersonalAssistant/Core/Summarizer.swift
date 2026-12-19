import Foundation

/// A meeting's summary, written by Claude through the `claude` CLI on your own subscription
/// (no API key, no metered spend). Saved as summary.json in the recording folder.
struct MeetingSummary: Codable, Equatable {
    struct ActionItem: Codable, Equatable {
        var owner: String?
        var task: String
    }
    var title: String
    var summary: String
    var decisions: [String]
    var actionItems: [ActionItem]
    var openQuestions: [String]
    var topics: [String]
    var participants: [String]
    var model: String?
    var createdAt: Date?

    enum CodingKeys: String, CodingKey {
        case title, summary, decisions, topics, participants, model
        case actionItems = "action_items", openQuestions = "open_questions", createdAt = "created_at"
    }

    init(title: String, summary: String, decisions: [String] = [], actionItems: [ActionItem] = [],
         openQuestions: [String] = [], topics: [String] = [], participants: [String] = [],
         model: String? = nil, createdAt: Date? = nil) {
        self.title = title; self.summary = summary; self.decisions = decisions; self.actionItems = actionItems
        self.openQuestions = openQuestions; self.topics = topics; self.participants = participants
        self.model = model; self.createdAt = createdAt
    }

    /// Lenient: a missing list is an empty list, so one omitted field never loses the rest.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Meeting"
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        decisions = try c.decodeIfPresent([String].self, forKey: .decisions) ?? []
        actionItems = try c.decodeIfPresent([ActionItem].self, forKey: .actionItems) ?? []
        openQuestions = try c.decodeIfPresent([String].self, forKey: .openQuestions) ?? []
        topics = try c.decodeIfPresent([String].self, forKey: .topics) ?? []
        participants = try c.decodeIfPresent([String].self, forKey: .participants) ?? []
        model = try c.decodeIfPresent(String.self, forKey: .model)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt)
    }

    static let fileName = "summary.json"

    static func load(_ dir: URL) -> MeetingSummary? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(fileName)) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(MeetingSummary.self, from: data)
    }

    func save(_ dir: URL) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: dir.appendingPathComponent(Self.fileName), options: .atomic)
    }
}

enum Summarizer {
    static let modelKey = "summaryModel"
    static var model: String { UserDefaults.standard.string(forKey: modelKey).flatMap { $0.isEmpty ? nil : $0 } ?? "sonnet" }

    static let systemPrompt = """
    You summarize a recorded meeting for the person who recorded it ("You" in the transcript; \
    everyone else is "Them", or "them/speaker_N" when several people spoke on the other side). \
    Write for that person's own notes: plain, specific, no filler, no praise.

    Reply with ONE JSON object and nothing else, with these keys:
    - "title": a short descriptive title (max 8 words). If a calendar title is given and fits, use it.
    - "summary": 2 to 5 sentences of what the meeting was about and what came out of it.
    - "decisions": things actually agreed. Proposals or vague assent are not decisions.
    - "action_items": [{"owner": "You" | a person's name | "Them" | null, "task": "..."}] only for explicit \
    commitments. Never use a transcript label such as "them/speaker_0" as an owner or anywhere else: use the \
    person's name when the conversation makes it clear, otherwise "Them".
    - "open_questions": questions left unanswered.
    - "topics": 2 to 6 short topic tags.
    - "participants": names of people in the meeting or listed as attendees (not "You", not transcript labels).
    Use empty lists when there is nothing. Write in the language most of the meeting was in.
    """

    static func summarize(transcript: String, calendar: CalendarLookup.Event?, startedAt: Date, durationSec: Int) throws -> MeetingSummary {
        guard let claude = ToolLocator.find("claude") else {
            throw CLIError.runtime("The claude CLI was not found. Install Claude Code and sign in (claude auth login); summaries retry automatically.")
        }
        var context = "Recorded: \(ISO8601DateFormatter().string(from: startedAt)), length \(compactDuration(durationSec)).\n"
        if let calendar {
            context += "Calendar event: \(calendar.title)\n"
            if !calendar.attendees.isEmpty { context += "Invited: \(calendar.attendees.joined(separator: ", "))\n" }
        }
        let prompt = context + "\nTranscript:\n\n" + transcript
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = [claude.deletingLastPathComponent().path, env["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        env["CLAUDE_CODE_HOOKS_ENABLED"] = "false"
        env.removeValue(forKey: "ANTHROPIC_API_KEY")  // the subscription, never a metered key
        let result = try BoundedProcess.run(claude, [
            "-p", "--model", model, "--tools", "", "--strict-mcp-config", "--no-session-persistence",
            "--system-prompt", systemPrompt,
        ], stdin: Data(prompt.utf8), cwd: Session.stateDir, environment: env, timeout: 300)
        let output = String(decoding: result.stdout, as: UTF8.self)
        guard result.status == 0 else {
            let why = String(decoding: result.stderr.suffix(400), as: UTF8.self) + output.suffix(200)
            throw CLIError.runtime("claude exited \(result.status): \(why.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        guard var summary = parse(output) else {
            throw CLIError.runtime("claude did not return a JSON summary: \(output.prefix(200))")
        }
        summary.model = model
        summary.createdAt = Date()
        return summary
    }

    /// The JSON object in the reply, tolerating a code fence or a sentence around it.
    static func parse(_ text: String) -> MeetingSummary? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard var summary = try? decoder.decode(MeetingSummary.self, from: Data(text[start...end].utf8)) else { return nil }
        summary.title = summary.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if summary.title.isEmpty { summary.title = "Meeting" }
        return summary
    }
}
