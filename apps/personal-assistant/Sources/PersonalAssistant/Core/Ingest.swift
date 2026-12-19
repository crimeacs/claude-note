import Foundation
import Darwin

enum Ingest {
    // MARK: dual-stream transcription

    struct TranscriptSegment {
        let startMs: Int
        let endMs: Int
        let text: String
        var speakerID: String? = nil
    }

    struct DualResult {
        let you: [TranscriptSegment]
        let them: [TranscriptSegment]
        let combinedTranscriptURL: URL
    }

    /// Pre-processes each captured WAV (48 kHz native → 16 kHz mono), runs ElevenLabs Scribe v2 on each
    /// independently, then interleaves segments by timestamp into a labeled transcript.
    /// Skips empty sides cleanly. At least one side must have audio.
    static func transcribeDual(sessionDir: URL, beforeUpload: () throws -> Void = {}) throws -> DualResult {
        let system = sessionDir.appendingPathComponent("audio_system.wav")
        let mic = sessionDir.appendingPathComponent("audio_mic.wav")

        let haveSystem = isNonEmptyFile(system)
        let haveMic = isNonEmptyFile(mic)
        guard haveSystem || haveMic else {
            // Surface the capture-side story instead of a bare "no audio" (the cause is in
            // capture.log — TCC denial, stream death, or a start that never happened).
            let log = (try? String(contentsOf: sessionDir.appendingPathComponent("capture.log"), encoding: .utf8)) ?? ""
            let tail = log.isEmpty
                ? "(capture.log is empty — the capture stream never logged anything; it likely never started)"
                : String(log.suffix(2000))
            throw CLIError.runtime("""
            no audio captured (audio_system.wav and audio_mic.wav both missing or empty).
            capture.log:
            \(tail)
            """)
        }

        var youSegs: [TranscriptSegment] = []
        var themSegs: [TranscriptSegment] = []

        if haveMic {
            let prepped = try prepTranscriptionInput(input: mic, sessionDir: sessionDir, label: "mic")
            youSegs = try transcribeGated(audio: prepped, sessionDir: sessionDir, stemName: "transcript_you", label: "mic", beforeUpload: beforeUpload)
        }
        if haveSystem {
            let prepped = try prepTranscriptionInput(input: system, sessionDir: sessionDir, label: "system")
            themSegs = try transcribeGated(audio: prepped, sessionDir: sessionDir, stemName: "transcript_them", label: "system", beforeUpload: beforeUpload)
        }

        let offsets = try CaptureAudioOffsets.load(sessionDir: sessionDir)
        youSegs = try alignToRecordingClock(youSegs, kind: .you, offsets: offsets)
        themSegs = try alignToRecordingClock(themSegs, kind: .them, offsets: offsets)
        // Without headphones the other side's voice reaches the mic from the speakers: drop
        // those copies so each line appears once, attributed to whoever actually spoke.
        youSegs = dropSpeakerEcho(you: youSegs, them: themSegs)
        let combined = interleave(you: youSegs, them: themSegs)
        let combinedURL = sessionDir.appendingPathComponent("transcript.txt")
        try beforeUpload()
        try combined.write(to: combinedURL, atomically: true, encoding: .utf8)

        return DualResult(you: youSegs, them: themSegs, combinedTranscriptURL: combinedURL)
    }

    /// Batch timestamps are relative to each independent WAV. Older recordings have
    /// no measured origins; leave them unchanged rather than invent historical timing.
    static func alignToRecordingClock(_ segments: [TranscriptSegment], kind: LiveStreamKind,
                                      offsets: CaptureAudioOffsets?) throws -> [TranscriptSegment] {
        guard let offsets, !segments.isEmpty else { return segments }
        guard let stream = offsets.streams[kind.rawValue] else {
            throw CLIError.runtime("Missing \(kind.rawValue) audio origin in recording metadata; original audio retained.")
        }
        return segments.map { TranscriptSegment(startMs: $0.startMs + stream.offsetMs,
                                                 endMs: $0.endMs + stream.offsetMs,
                                                 text: $0.text, speakerID: $0.speakerID) }
    }

    // MARK: silence gating

    /// Whisper hallucinates stock phrases ("Thank you.", "Thanks for watching!") on silent or
    /// near-silent audio, so transcription is gated on measured energy, not model output:
    /// a stream whose peak never rises above `silentStreamMaxDb` skips transcription entirely, and
    /// segments whose span lies wholly inside detected silence are dropped afterwards.
    /// Levels are measured natively (`NativeAudio`) with ffmpeg volumedetect/silencedetect semantics.
    private static let silentStreamMaxDb = -60.0
    private static let silenceNoiseFloorDb = -45.0
    private static let minSilenceSec = 0.75
    private static let segmentPadSec = 0.25

    /// Peak level of the file in dBFS; nil if it can't be measured
    /// (callers fail open and transcribe anyway).
    private static func maxVolumeDb(of audio: URL) -> Double? {
        (try? analyzeLevels(audio))?.peakDb
    }

    /// Non-silent intervals (seconds); nil if the audio can't be read.
    private static func speechIntervals(of audio: URL) -> [(start: Double, end: Double)]? {
        guard let analysis = try? analyzeLevels(audio) else { return nil }
        return NativeAudio.speechIntervals(silences: analysis.silences, duration: analysis.durationSec)
    }

    static func analyzeLevels(_ audio: URL) throws -> NativeAudio.Analysis {
        try NativeAudio.analyze(audio, noiseFloorDb: silenceNoiseFloorDb, minSilenceSec: minSilenceSec)
    }

    /// Runs Scribe only when the stream has measurable audio, then drops segments the model
    /// placed inside detected silence. Gate results are recorded in capture.log.
    private static func transcribeGated(audio: URL, sessionDir: URL, stemName: String, label: String,
                                        beforeUpload: () throws -> Void) throws -> [TranscriptSegment] {
        if let maxDb = maxVolumeDb(of: audio), maxDb < silentStreamMaxDb {
            CaptureLog.append(sessionDir, "[ingest] \(label) stream is silent (max \(maxDb) dB < \(silentStreamMaxDb) dB) — skipping transcription")
            let stem = sessionDir.appendingPathComponent(stemName).path
            for ext in ["json", "txt", "srt"] {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: "\(stem).\(ext)"))
            }
            return []
        }

        let segs = try ElevenLabsBatch.transcribe(audio: audio, sessionDir: sessionDir, stemName: stemName, beforeUpload: beforeUpload)
        guard let speech = speechIntervals(of: audio) else {
            CaptureLog.append(sessionDir, "[ingest] \(label): silencedetect unavailable — keeping all \(segs.count) segments")
            return segs
        }
        let kept = segs.filter { seg in
            let s = Double(seg.startMs) / 1000 - segmentPadSec
            let e = Double(seg.endMs) / 1000 + segmentPadSec
            return speech.contains { $0.start < e && s < $0.end }
        }
        if kept.count != segs.count {
            CaptureLog.append(sessionDir, "[ingest] \(label): dropped \(segs.count - kept.count)/\(segs.count) segments inside detected silence (silence guard)")
        }
        return kept
    }

    /// Resamples one WAV to 16 kHz mono for predictable upload size and inference.
    static func prepTranscriptionInput(input: URL, sessionDir: URL, label: String,
                                       convert supplied: ((URL, URL) throws -> Void)? = nil) throws -> URL {
        let output = sessionDir.appendingPathComponent("audio_\(label)_16k.wav")
        if let outputDate = try? output.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           let inputDate = try? input.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           outputDate >= inputDate, hasPCMData(output) { return output }
        // Never publish the converter's growing file as a reusable cache. A killed
        // converter may leave this unique temporary behind, but retries ignore it.
        let temporary = sessionDir.appendingPathComponent(".audio_\(label)_16k-\(UUID().uuidString).tmp.wav")
        defer { try? FileManager.default.removeItem(at: temporary) }
        if let supplied {
            try supplied(input, temporary)
        } else {
            // Native decode + resample (no ffmpeg/Homebrew needed); reads capture WAVs whose
            // header an interrupted recording left unfinalized.
            try NativeAudio.convertTo16kMonoWAV(input: input, output: temporary)
        }
        guard hasPCMData(temporary) else {
            throw CLIError.runtime("Audio conversion produced no PCM audio for \(input.lastPathComponent)")
        }
        // Both paths are in the same directory. POSIX rename replaces an old
        // cache atomically only after successful conversion and validation.
        guard rename(temporary.path, output.path) == 0 else {
            throw CLIError.runtime("Could not publish converted audio: \(String(cString: strerror(errno)))")
        }
        return output
    }

    private static func hasPCMData(_ url: URL) -> Bool {
        ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 44
    }

    /// Removes mic segments that repeat what the system audio (the other participants) said at
    /// the same time: speaker sound picked up by the mic. The rule is `SpeakerEcho`'s (at least
    /// 80% of a segment's words, in order, in the system segments overlapping it ±3 s; short
    /// confirmations and segments mixing echo with the user's own speech are kept).
    static func dropSpeakerEcho(you: [TranscriptSegment], them: [TranscriptSegment]) -> [TranscriptSegment] {
        guard !you.isEmpty, !them.isEmpty else { return you }
        let theirs = them.sorted { $0.startMs < $1.startMs }
        return you.filter { !SpeakerEcho.isEcho(startMs: $0.startMs, endMs: $0.endMs, text: $0.text, them: theirs) }
    }

    /// Merges two timestamped segment lists into a single labeled transcript, grouping consecutive
    /// segments by the same speaker so the output reads like a dialog rather than ping-pong.
    /// `names` maps a Scribe speaker id to a Meet participant name (`[Liron]`); an unnamed
    /// speaker keeps its stable anonymous label (`[them/speaker_0]`).
    static func interleave(you: [TranscriptSegment], them: [TranscriptSegment], names: [String: String] = [:]) -> String {
        struct Line { let start: Int; let label: String; let text: String }
        var lines: [Line] = []
        lines += you.map { Line(start: $0.startMs, label: "you", text: $0.text) }
        lines += them.map { seg in
            Line(start: seg.startMs, label: seg.speakerID.map { names[$0] ?? "them/" + $0 } ?? "them", text: seg.text)
        }
        lines.sort { $0.start < $1.start }

        var out = ""
        var currentSpeaker: String?
        var groupStart = 0
        var groupTexts: [String] = []

        func flush() {
            guard let speaker = currentSpeaker, !groupTexts.isEmpty else { return }
            let ts = formatTimestamp(ms: groupStart)
            out += "[\(ts)] [\(speaker)] \(groupTexts.joined(separator: " "))\n\n"
        }

        for line in lines {
            if line.label != currentSpeaker {
                flush()
                currentSpeaker = line.label
                groupStart = line.start
                groupTexts = [line.text]
            } else {
                groupTexts.append(line.text)
            }
        }
        flush()

        if out.isEmpty {
            out = "(no speech detected)\n"
        }
        return out
    }

    /// True for a transcript line spoken by the other side: `[mm:ss] [label]` where the label is
    /// anything but `you` (`them`, `them/speaker_0`, or a Meet name such as `Liron`).
    static func isOtherSideLine<S: StringProtocol>(_ line: S) -> Bool {
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return false }
        let rest = line[line.index(after: close)...].drop(while: { $0 == " " })
        guard rest.hasPrefix("["), let end = rest.firstIndex(of: "]") else { return false }
        let label = rest[rest.index(after: rest.startIndex)..<end]
        return !label.isEmpty && label != "you"
    }

    private static func formatTimestamp(ms: Int) -> String {
        let totalSec = ms / 1000
        let h = totalSec / 3600
        let m = (totalSec % 3600) / 60
        let s = totalSec % 60
        if h > 0 {
            return String(format: "%02d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    // MARK: helpers

    private static func isNonEmptyFile(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int else { return false }
        return size > 0
    }
}

enum Shell {
    /// GUI-launched apps inherit launchd's stock PATH (/usr/bin:/bin:/usr/sbin:/sbin), which is
    /// missing homebrew tools, ~/.local/bin CLIs (like claude/gws), and nvm-managed node binaries.
    /// Append the known tool locations so `/usr/bin/env <tool>` resolves the same from Finder and
    /// from a terminal.
    static func augmentedPATH(base: String?) -> String {
        var parts = (base ?? "").split(separator: ":").map(String.init)
        let home = NSHomeDirectory()
        var extras = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin"]
        let nvmBase = "\(home)/.nvm/versions/node"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvmBase) {
            // Newest version first so `env node` resolves to the latest install.
            extras += versions
                .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                .map { "\(nvmBase)/\($0)/bin" }
        }
        for e in extras where !parts.contains(e) && FileManager.default.fileExists(atPath: e) {
            parts.append(e)
        }
        return parts.joined(separator: ":")
    }

    /// Runs a process to completion. Streams stdout/stderr inline. Throws on non-zero exit.
    static func run(_ exe: String, args: [String], cwd: URL? = nil) throws {
        let displayed = "\(exe) \(args.map(quoteIfNeeded).joined(separator: " "))"
        let cwdNote = cwd.map { " (cwd=\($0.path))" } ?? ""
        Debug.log("$ \(displayed)\(cwdNote)")
        let t0 = Date()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = augmentedPATH(base: env["PATH"])
        p.environment = env
        if let cwd = cwd {
            p.currentDirectoryURL = cwd
        }
        try p.run()
        p.waitUntilExit()
        let elapsed = Date().timeIntervalSince(t0)
        Debug.log("→ exit=\(p.terminationStatus) duration=\(String(format: "%.2fs", elapsed))")
        if p.terminationStatus != 0 {
            throw CLIError.runtime("\(displayed) — exited \(p.terminationStatus)")
        }
    }

    /// Like run(), but returns combined stdout+stderr instead of streaming it inline.
    /// Reads the pipe to EOF before waitUntilExit to avoid pipe-buffer deadlock.
    static func runCapture(_ exe: String, args: [String], cwd: URL? = nil) throws -> String {
        let displayed = "\(exe) \(args.map(quoteIfNeeded).joined(separator: " "))"
        Debug.log("$ \(displayed) (captured)")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = augmentedPATH(base: env["PATH"])
        p.environment = env
        if let cwd = cwd {
            p.currentDirectoryURL = cwd
        }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let out = String(data: data, encoding: .utf8) ?? ""
        Debug.log("→ exit=\(p.terminationStatus) (\(out.count) chars captured)")
        if p.terminationStatus != 0 {
            throw CLIError.runtime("\(displayed) — exited \(p.terminationStatus)\n\(out.suffix(1000))")
        }
        return out
    }

    private static func quoteIfNeeded(_ s: String) -> String {
        if s.isEmpty { return "''" }
        if s.contains(where: { $0 == " " || $0 == "\t" || $0 == "'" || $0 == "\"" }) {
            return "'\(s.replacingOccurrences(of: "'", with: "'\\''"))'"
        }
        return s
    }
}
