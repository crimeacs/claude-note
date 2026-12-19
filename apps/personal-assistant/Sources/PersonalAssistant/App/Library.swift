import Foundation
import SwiftUI

/// One recording as the library shows it, read from its folder.
struct Recording: Identifiable, Equatable {
    let dir: URL
    let title: String
    let startedAt: Date
    let durationSec: Int?
    let stage: Pipeline.Stage
    let summary: MeetingSummary?
    let calendar: CalendarLookup.Event?
    let notePath: String?
    let error: String?
    let nextAttemptAt: Date?

    var id: String { dir.path }

    static func load(_ dir: URL) -> Recording? {
        guard Session.loadRecordingIntent(dir: dir) != nil, let meta = Session.loadMeta(dir: dir) else { return nil }
        let summary = MeetingSummary.load(dir)
        let calendar = Pipeline.calendar(dir)
        let stopped = Pipeline.load(Pipeline.Stopped.self, dir, "stopped.json")
        let status = Pipeline.load(Pipeline.Status.self, dir, "pipeline.json")
        return Recording(dir: dir, title: Pipeline.displayTitle(meta: meta, calendar: calendar, summary: summary, dir: dir),
                         startedAt: meta.startedAt,
                         durationSec: stopped.map { max(0, Int($0.stoppedAt.timeIntervalSince(meta.startedAt))) },
                         stage: Pipeline.stage(dir), summary: summary, calendar: calendar,
                         notePath: Pipeline.load(Pipeline.NoteRef.self, dir, "note.json")?.path,
                         error: status?.lastError, nextAttemptAt: status?.nextAttemptAt)
    }

    var transcript: String? { try? String(contentsOf: dir.appendingPathComponent("transcript.txt"), encoding: .utf8) }
    var liveTranscript: String? { try? String(contentsOf: dir.appendingPathComponent("transcript_live.txt"), encoding: .utf8) }
}

@MainActor
final class Library: ObservableObject {
    @Published private(set) var recordings: [Recording] = []
    @Published var search = ""
    private var loading = false
    private var again = false

    func reload() {
        guard !loading else { again = true; return }
        loading = true
        Task {
            let items = await Task.detached { () -> [Recording] in
                let dirs = (try? FileManager.default.contentsOfDirectory(at: Session.sessionsRoot, includingPropertiesForKeys: nil)) ?? []
                return dirs.compactMap(Recording.load).sorted { $0.startedAt > $1.startedAt }
            }.value
            if items != recordings { recordings = items }
            loading = false
            if again { again = false; reload() }
        }
    }

    /// Moves each recording's folder and its note to the Trash (recoverable from there).
    /// A recording still in progress is never deleted.
    func delete(_ items: [Recording]) {
        let active = Session.loadState()?.sessionDir
        for item in items where item.dir.path != active {
            if let note = item.notePath, FileManager.default.fileExists(atPath: note) {
                try? FileManager.default.trashItem(at: URL(fileURLWithPath: note), resultingItemURL: nil)
            }
            do { try FileManager.default.trashItem(at: item.dir, resultingItemURL: nil) }
            catch { AppLog.write("delete \(item.dir.lastPathComponent) failed: \(error)") }
        }
        recordings.removeAll { r in items.contains { $0.id == r.id } && r.dir.path != active }
        reload()
    }

    var filtered: [Recording] {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return recordings }
        return recordings.filter { r in
            r.title.localizedCaseInsensitiveContains(query)
                || (r.summary?.summary.localizedCaseInsensitiveContains(query) ?? false)
                || (r.summary?.participants.contains { $0.localizedCaseInsensitiveContains(query) } ?? false)
        }
    }

    /// Recordings grouped under "Today", "Yesterday", or a date.
    var grouped: [(String, [Recording])] {
        let calendar = Calendar.current
        let formatter = DateFormatter(); formatter.dateStyle = .medium
        var order: [String] = []
        var groups: [String: [Recording]] = [:]
        for r in filtered {
            let key = calendar.isDateInToday(r.startedAt) ? "Today"
                : calendar.isDateInYesterday(r.startedAt) ? "Yesterday" : formatter.string(from: r.startedAt)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(r)
        }
        return order.map { ($0, groups[$0]!) }
    }
}
