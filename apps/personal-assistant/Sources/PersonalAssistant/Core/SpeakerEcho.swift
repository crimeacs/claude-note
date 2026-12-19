import Foundation

/// Without headphones the other side's voice reaches the mic from the speakers, so the mic
/// ("you") channel repeats what the system audio ("them") channel said. One rule decides
/// which mic segments are such echoes, for the saved transcript (`Ingest.dropSpeakerEcho`,
/// which removes them) and for the live pane (`LiveSpeakers`, which only hides them).
///
/// A mic segment is an echo only when at least 80% of its words occur, in order, in the
/// system segments overlapping it (± a slack). Deliberately conservative, because a false
/// positive loses the user's own words:
/// - under five words it is kept ("yeah, exactly", a short confirmation that repeats them);
/// - a segment mixing echo with the user's own speech falls under 80% and is kept whole
///   (a duplicated phrase is better than lost speech).
enum SpeakerEcho {
    static let minWords = 5
    static let minShare = 0.8
    /// Time slack around a mic segment in the saved (batch) transcript.
    static let slackMs = 3_000
    /// The live view adds a little: its two sockets commit on their own voice-activity
    /// boundaries, so the copy on one channel can start or end a moment apart from the other.
    static let liveSlackMs = slackMs + 2_000

    static func tokens(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// Length of the longest common subsequence: words shared in the same order.
    static func orderedMatches(_ a: [String], _ b: [String]) -> Int {
        var previous = [Int](repeating: 0, count: b.count + 1)
        for word in a {
            var current = [0]
            current.reserveCapacity(b.count + 1)
            for (j, other) in b.enumerated() {
                current.append(word == other ? previous[j] + 1 : max(previous[j + 1], current[j]))
            }
            previous = current
        }
        return previous[b.count]
    }

    /// Whether the mic segment `[startMs, endMs]` saying `text` repeats the system segments
    /// near it. `them` must be sorted by start time.
    static func isEcho(startMs: Int, endMs: Int, text: String,
                       them: [Ingest.TranscriptSegment], slackMs: Int = slackMs) -> Bool {
        let words = tokens(text)
        guard words.count >= minWords else { return false }
        let nearby = them.filter { $0.startMs <= endMs + slackMs && $0.endMs >= startMs - slackMs }
            .flatMap { tokens($0.text) }
        guard !nearby.isEmpty else { return false }
        return Double(orderedMatches(words, nearby)) / Double(words.count) >= minShare
    }
}
