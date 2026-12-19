import AVFoundation
import Foundation
import Darwin

/// What happens after Stop, one checkpointed stage at a time, each stage's output saved in the
/// recording folder so a finished stage is never repeated:
///
///   stopped.json   the recording ended (or a crashed one was recovered)
///   transcript.txt final ElevenLabs Scribe v2 transcript of both channels
///   summary.json   Claude's summary (title, decisions, action items, …)
///   note.json      where the markdown note was written in your notes folder
///
/// Failures are recorded in pipeline.json with an exponential backoff (1 min … 1 h) and retried
/// by the app every minute while it runs. Audio is never deleted.
enum Pipeline {
    struct Stopped: Codable { let stoppedAt: Date; let recovered: Bool }
    struct NoteRef: Codable { let path: String; let writtenAt: Date }
    struct Status: Codable {
        var attempts: Int
        var lastError: String?
        var nextAttemptAt: Date?
        var stage: String?
    }

    enum Stage: String { case recording, transcribing, summarizing, writingNote, done, failed }

    // MARK: files

    static func url(_ dir: URL, _ name: String) -> URL { dir.appendingPathComponent(name) }

    static func load<T: Decodable>(_ type: T.Type, _ dir: URL, _ name: String) -> T? {
        guard let data = try? Data(contentsOf: url(dir, name)) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }

    static func save<T: Encodable>(_ value: T, _ dir: URL, _ name: String) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: url(dir, name), options: .atomic)
    }

    static func markStopped(_ dir: URL, at date: Date = Date(), recovered: Bool = false) throws {
        guard load(Stopped.self, dir, "stopped.json") == nil else { return }
        try save(Stopped(stoppedAt: date, recovered: recovered), dir, "stopped.json")
    }

    static func saveCalendar(_ event: CalendarLookup.Event, in dir: URL) { try? save(event, dir, "calendar.json") }
    static func calendar(_ dir: URL) -> CalendarLookup.Event? { load(CalendarLookup.Event.self, dir, "calendar.json") }

    static func stage(_ dir: URL) -> Stage {
        if load(NoteRef.self, dir, "note.json") != nil { return .done }
        if load(Stopped.self, dir, "stopped.json") == nil { return .recording }
        if let status = load(Status.self, dir, "pipeline.json"), status.lastError != nil { return .failed }
        if !FileManager.default.fileExists(atPath: url(dir, "transcript.txt").path) { return .transcribing }
        if MeetingSummary.load(dir) == nil { return .summarizing }
        return .writingNote
    }

    // MARK: running

    /// Every recording folder that still has work to do and is due for an attempt. A folder whose
    /// recorder is gone (a crash or force quit mid-recording) is recovered from its WAVs.
    static func pending(now: Date = Date(), activeDir: String?) -> [URL] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: Session.sessionsRoot, includingPropertiesForKeys: nil)) ?? []
        return dirs.filter { dir in
            guard dir.path != activeDir, let state = Session.loadRecordingIntent(dir: dir) else { return false }
            if load(NoteRef.self, dir, "note.json") != nil { return false }
            guard recoverIfNeeded(dir, state: state) else { return false }
            if let next = load(Status.self, dir, "pipeline.json")?.nextAttemptAt, next > now { return false }
            return true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// True when the recording has ended. A folder whose recorder is gone (crash, force quit)
    /// without stopped.json is marked stopped at the end of its audio.
    @discardableResult
    static func recoverIfNeeded(_ dir: URL, state: SessionState? = nil) -> Bool {
        guard load(Stopped.self, dir, "stopped.json") == nil else { return true }
        guard let state = state ?? Session.loadRecordingIntent(dir: dir), !Session.isAlive(state) else { return false }
        let end = audioEnd(dir, startedAt: state.startedAt) ?? lastAudioActivity(dir) ?? state.startedAt
        try? markStopped(dir, at: end, recovered: true)
        CaptureLog.append(dir, "recovered a recording whose recorder exited without stopping")
        return true
    }

    /// When the audio ends on the recording clock: each WAV's length plus the offset its first
    /// sample had. Exact even when file dates are not (a copied or restored folder).
    static func audioEnd(_ dir: URL, startedAt: Date) -> Date? {
        let offsets = try? CaptureAudioOffsets.load(sessionDir: dir)
        let ends: [Double] = [("audio_mic.wav", LiveStreamKind.you), ("audio_system.wav", LiveStreamKind.them)].compactMap { name, kind in
            guard let file = try? AVAudioFile(forReading: url(dir, name)), file.fileFormat.sampleRate > 0 else { return nil }
            let seconds = Double(file.length) / file.fileFormat.sampleRate
            let offset = Double(offsets?.streams[kind.rawValue]?.offsetMs ?? 0) / 1000
            return seconds > 0 ? seconds + offset : nil
        }
        return ends.max().map { startedAt.addingTimeInterval($0) }
    }

    /// The last time audio was written: the newer of the heartbeat log and the WAVs.
    static func lastAudioActivity(_ dir: URL) -> Date? {
        ["frames.log", "audio_mic.wav", "audio_system.wav"].compactMap {
            try? url(dir, $0).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }.max()
    }

    /// Runs every remaining stage for one recording. Returns the note path when done.
    /// Holds an exclusive lock so the GUI timer and the CLI never work on one folder at once.
    @discardableResult
    static func process(_ dir: URL, progress: (Stage) -> Void = { _ in }) throws -> URL? {
        let lockPath = url(dir, ".pipeline.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw CLIError.runtime("Could not open \(lockPath)") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }  // someone else is on it
        defer { flock(fd, LOCK_UN) }

        var stage = "transcribe"
        do {
            guard let meta = Session.loadMeta(dir: dir) else { throw CLIError.runtime("meta.json is missing or unreadable") }
            guard recoverIfNeeded(dir) else { throw CLIError.runtime("This recording is still in progress.") }
            let stopped = load(Stopped.self, dir, "stopped.json")
            let duration = max(0, Int((stopped?.stoppedAt ?? Date()).timeIntervalSince(meta.startedAt)))
            let transcriptURL = url(dir, "transcript.txt")
            if !FileManager.default.fileExists(atPath: transcriptURL.path) {
                progress(.transcribing)
                CaptureLog.append(dir, "[pipeline] transcribing with Scribe v2")
                _ = try Ingest.transcribeDual(sessionDir: dir)
            }
            let transcript = try String(contentsOf: transcriptURL, encoding: .utf8)

            stage = "summarize"
            var summary = MeetingSummary.load(dir)
            if summary == nil {
                progress(.summarizing)
                let calendar = calendar(dir)
                if transcript.trimmingCharacters(in: .whitespacesAndNewlines) == "(no speech detected)" {
                    summary = MeetingSummary(title: displayTitle(meta: meta, calendar: calendar, summary: nil, dir: dir),
                                             summary: "No speech was detected in this recording.", createdAt: Date())
                } else {
                    CaptureLog.append(dir, "[pipeline] summarizing with claude (\(Summarizer.model))")
                    summary = try Summarizer.summarize(transcript: transcript, calendar: calendar,
                                                       startedAt: meta.startedAt, durationSec: duration)
                }
                try summary!.save(dir)
            }

            stage = "note"
            progress(.writingNote)
            let note = try NoteWriter.write(dir: dir, meta: meta, summary: summary!, transcript: transcript,
                                            durationSec: duration, calendar: calendar(dir))
            try save(NoteRef(path: note.path, writtenAt: Date()), dir, "note.json")
            try? FileManager.default.removeItem(at: url(dir, "pipeline.json"))
            CaptureLog.append(dir, "[pipeline] note written: \(note.path)")
            progress(.done)
            return note
        } catch {
            var status = load(Status.self, dir, "pipeline.json") ?? Status(attempts: 0)
            status.attempts += 1
            status.lastError = String(describing: error)
            status.stage = stage
            let delay = min(3600.0, 60 * pow(2, Double(min(status.attempts - 1, 6))))
            status.nextAttemptAt = Date().addingTimeInterval(delay)
            try? save(status, dir, "pipeline.json")
            CaptureLog.append(dir, "[pipeline] \(stage) failed (attempt \(status.attempts), retry in \(Int(delay / 60)) min): \(error)")
            Diagnostics.record(.pipeline, error, context: ["stage": stage, "dir": dir.lastPathComponent])
            throw error
        }
    }

    /// Re-run from scratch for one stage: deletes that stage's output and everything after it.
    static func redo(_ dir: URL, from stage: Stage) {
        var names = ["note.json", "pipeline.json"]
        if stage == .summarizing || stage == .transcribing { names.append(MeetingSummary.fileName) }
        if stage == .transcribing { names += ["transcript.txt", "transcript_you_scribe_v2.json", "transcript_them_scribe_v2.json"] }
        for name in names { try? FileManager.default.removeItem(at: url(dir, name)) }
    }

    /// The name shown for a recording: one you typed, else the summary's, else the calendar's, else the slug.
    static func displayTitle(meta: SessionMeta, calendar: CalendarLookup.Event?, summary: MeetingSummary?, dir: URL) -> String {
        if let typed = MeetingTitleOverride.load(dir) { return typed }
        if let calendar, !calendar.title.isEmpty { return calendar.title }
        if let summary, !summary.title.isEmpty { return summary.title }
        return meta.slug.hasPrefix("meeting-") ? "Meeting" : meta.slug
    }
}

/// Writes the finished meeting as one markdown note in your notes folder (default
/// ~/Documents/claude-notes/meetings, which qmd already indexes). A note that already exists for
/// this recording is updated in place only if you have not edited it since it was written.
enum NoteWriter {
    static let folderKey = "notesFolder"
    static var folder: URL {
        if let path = ProcessInfo.processInfo.environment["PERSONAL_ASSISTANT_NOTES"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        if let path = UserDefaults.standard.string(forKey: folderKey), !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/claude-notes/meetings", isDirectory: true)
    }

    static func write(dir: URL, meta: SessionMeta, summary: MeetingSummary, transcript: String,
                      durationSec: Int, calendar: CalendarLookup.Event?) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let title = Pipeline.displayTitle(meta: meta, calendar: calendar, summary: summary, dir: dir)
        let target: URL
        if let existing = Pipeline.load(Pipeline.NoteRef.self, dir, "note.json") {
            target = URL(fileURLWithPath: existing.path)
            if let modified = try? target.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               modified > existing.writtenAt.addingTimeInterval(2) {
                return target  // edited by hand: leave it alone
            }
        } else {
            target = uniqueURL(base: "\(stamp(meta.startedAt))-\(Session.safeSlug(title))")
        }
        try render(meta: meta, title: title, summary: summary, transcript: transcript, durationSec: durationSec,
                   calendar: calendar, dir: dir).write(to: target, atomically: true, encoding: .utf8)
        return target
    }

    static func uniqueURL(base: String) -> URL {
        var candidate = folder.appendingPathComponent("\(base).md")
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(base)-\(n).md"); n += 1
        }
        return candidate
    }

    static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd-HHmm"
        return f.string(from: date)
    }

    static func yamlString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ") + "\""
    }

    static func render(meta: SessionMeta, title: String, summary: MeetingSummary, transcript: String,
                       durationSec: Int, calendar: CalendarLookup.Event?, dir: URL) -> String {
        let iso = ISO8601DateFormatter()
        let day = DateFormatter(); day.locale = Locale(identifier: "en_US_POSIX"); day.dateFormat = "yyyy-MM-dd"
        let human = DateFormatter(); human.dateStyle = .full; human.timeStyle = .short
        let people = Array(NSOrderedSet(array: summary.participants + (calendar?.attendees ?? []))) as? [String] ?? []
        var md = "---\n"
        md += "type: meeting\n"
        md += "title: \(yamlString(title))\n"
        md += "date: \(day.string(from: meta.startedAt))\n"
        md += "started: \(iso.string(from: meta.startedAt))\n"
        md += "duration_min: \(Int((Double(durationSec) / 60).rounded()))\n"
        if !people.isEmpty { md += "participants: [\(people.map(yamlString).joined(separator: ", "))]\n" }
        if !summary.topics.isEmpty { md += "tags: [\(summary.topics.map(yamlString).joined(separator: ", "))]\n" }
        if let calendar { md += "calendar_event: \(yamlString(calendar.title))\n" }
        md += "source: personal-assistant\n"
        md += "recording: \(yamlString(dir.path))\n"
        md += "---\n\n"
        md += "# \(title)\n\n"
        md += "\(human.string(from: meta.startedAt)) · \(compactDuration(durationSec))"
        if !people.isEmpty { md += " · with \(people.joined(separator: ", "))" }
        md += "\n\n## Summary\n\n\(summary.summary)\n"
        if !summary.decisions.isEmpty { md += "\n## Decisions\n\n" + summary.decisions.map { "- \($0)" }.joined(separator: "\n") + "\n" }
        if !summary.actionItems.isEmpty {
            md += "\n## Action items\n\n" + summary.actionItems.map { item in
                "- [ ] " + (item.owner.map { "**\($0)**: " } ?? "") + item.task
            }.joined(separator: "\n") + "\n"
        }
        if !summary.openQuestions.isEmpty { md += "\n## Open questions\n\n" + summary.openQuestions.map { "- \($0)" }.joined(separator: "\n") + "\n" }
        md += "\n## Transcript\n\n" + transcript.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        return md
    }
}
