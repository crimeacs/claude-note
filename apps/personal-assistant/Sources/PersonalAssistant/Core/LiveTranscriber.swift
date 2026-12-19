import Foundation
import AVFoundation
import CoreMedia

/// Separate capture channels preserve attribution without guessing which side spoke.
enum LiveStreamKind: String, CaseIterable {
    case you
    case them
}

struct LiveLine: Identifiable, Equatable {
    let id: Int
    let absMs: Int
    var endMs: Int
    let speaker: LiveStreamKind
    let text: String

    init(id: Int, absMs: Int, endMs: Int? = nil, speaker: LiveStreamKind, text: String) {
        self.id = id
        self.absMs = absMs
        self.endMs = max(absMs, endMs ?? absMs)
        self.speaker = speaker
        self.text = text
    }
}

@MainActor
final class LiveTranscriptStore: ObservableObject {
    /// Every committed segment, as persisted in `transcript_live.jsonl`.
    @Published private(set) var lines: [LiveLine] = []
    @Published private(set) var partials: [LiveStreamKind: String] = [:]
    @Published private(set) var status = ""
    @Published private(set) var isActive = false
    /// "you" lines that are the mic's copy of the other side (hidden in the pane only).
    @Published private(set) var hiddenEchoes: Set<Int> = []
    private var nextID = 0

    /// The lines the pane shows: echoes of the other side left out.
    var visibleLines: [LiveLine] { lines.filter { !hiddenEchoes.contains($0.id) } }

    func label(for line: LiveLine) -> String { line.speaker == .you ? "You" : "Them" }

    /// The in-progress text for one side, or nil when there is none to show. Your side's text is
    /// hidden while it repeats what the other side said in the last 30 s (speaker echo); the
    /// same rule hides committed echo lines.
    func visiblePartial(_ kind: LiveStreamKind) -> String? {
        guard let text = partials[kind], !text.isEmpty else { return nil }
        guard kind == .you else { return text }
        let words = SpeakerEcho.tokens(text)
        guard words.count >= SpeakerEcho.minWords else { return text }
        let lastMs = lines.last?.endMs ?? 0
        let recent = lines.filter { $0.speaker == .them && $0.endMs >= lastMs - 30_000 }.map(\.text) + [partials[.them] ?? ""]
        let theirs = recent.flatMap(SpeakerEcho.tokens)
        guard !theirs.isEmpty else { return text }
        let share = Double(SpeakerEcho.orderedMatches(words, theirs)) / Double(words.count)
        return share >= SpeakerEcho.minShare ? nil : text
    }

    func reset() {
        lines = []
        partials = [:]
        status = ""
        isActive = false
        hiddenEchoes = []
        nextID = 0
    }

    func setStatus(_ text: String, active: Bool) {
        status = text
        isActive = active
    }

    func setPartial(_ text: String, speaker: LiveStreamKind) { partials[speaker] = text }

    func append(absMs: Int, endMs: Int? = nil, speaker: LiveStreamKind, text: String) {
        let line = LiveLine(id: nextID, absMs: absMs, endMs: endMs, speaker: speaker, text: text)
        nextID += 1
        let index = lines.firstIndex(where: { $0.absMs > absMs }) ?? lines.endIndex
        lines.insert(line, at: index)
        partials[speaker] = ""
        let echoes = LiveSpeakers.updatingEchoIDs(hiddenEchoes, lines: lines, added: line)
        if echoes != hiddenEchoes { hiddenEchoes = echoes }
    }
}

/// Two Scribe v2 Realtime sockets, fed from the same capture buffers as the local WAVs.
/// Network failures affect the live view only; the recording remains available for the
/// final diarized pass. Nothing here deletes or rewrites capture audio.
final class LiveTranscriber {
    static let sampleRate = 16_000
    private let stopped = NSLockedFlag()
    private let started = NSLockedFlag()
    private let output: LiveTranscriptOutput
    private let chunkers: [LiveStreamKind: StreamChunker]
    private let streams: [ScribeRealtimeStream]
    private let taskLock = NSLock()
    private var tasks: [Task<Void, Never>] = []

    init(sessionDir: URL, store: LiveTranscriptStore) {
        let output = LiveTranscriptOutput(sessionDir: sessionDir, store: store)
        self.output = output
        let origin = ProcessInfo.processInfo.systemUptime
        var chunkers: [LiveStreamKind: StreamChunker] = [:]
        var streams: [ScribeRealtimeStream] = []
        for kind in LiveStreamKind.allCases {
            let chunker = StreamChunker(targetRate: Double(Self.sampleRate), chunkSamples: Self.sampleRate / 10,
                                        maxBufferedSamples: Self.sampleRate * 30, originUptime: origin)
            chunkers[kind] = chunker
            streams.append(ScribeRealtimeStream(kind: kind, chunker: chunker, output: output))
        }
        self.chunkers = chunkers
        self.streams = streams
    }

    func start() {
        guard started.setIfUnset(), !stopped.isSet else { return }
        // A missing key turns live text off for that stream; the recording never depends on it.
        for stream in streams {
            let task = Task.detached(priority: .utility) {
                await stream.run(credential: { try ElevenLabsConfig.credential() })
            }
            taskLock.lock()
            tasks.append(task)
            taskLock.unlock()
        }
    }

    /// Called on capture's I/O queue. Conversion and a bounded queue are the only work.
    func ingest(_ sampleBuffer: CMSampleBuffer, kind: LiveStreamKind) {
        guard !stopped.isSet else { return }
        chunkers[kind]?.ingest(sampleBuffer)
    }

    func ingestPCM(_ buffer: AVAudioPCMBuffer, kind: LiveStreamKind) {
        guard !stopped.isSet else { return }
        chunkers[kind]?.ingest(pcm: buffer)
    }

    /// Call after capture stops. Drain the final PCM chunk and wait for committed text.
    func finish() async {
        stopped.set()
        for chunker in chunkers.values { chunker.finishInput() }
        for stream in streams { await stream.requestFinish() }
        let pending = taskSnapshot()
        let watchdog = Task { [streams] in
            do { try await Task.sleep(nanoseconds: 14_000_000_000) } catch { return }
            for stream in streams { await stream.cancel() }
        }
        for task in pending { await task.value }
        watchdog.cancel()
    }

    /// Immediate cancellation for failed starts, stream death, and app shutdown.
    func stop() {
        stopped.set()
        for task in taskSnapshot() { task.cancel() }
        for stream in streams { Task { await stream.cancel() } }
    }

    private func taskSnapshot() -> [Task<Void, Never>] {
        taskLock.lock()
        defer { taskLock.unlock() }
        return tasks
    }

    static func mmss(_ ms: Int) -> String {
        let total = max(0, ms) / 1000
        if total >= 3600 {
            return String(format: "%02d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60)
        }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

/// The receive loop can run while the send loop awaits a write. Connection IDs keep late
/// callbacks out of a replacement socket; each side has its own independent connection.
private actor ScribeRealtimeStream {
    private let kind: LiveStreamKind
    private let chunker: StreamChunker
    private let output: LiveTranscriptOutput
    private var socket: URLSessionWebSocketTask?
    private var connectionID = 0
    private var ready = false
    private var connectionError: StreamFailure?
    private var cancelled = false
    private var finishRequested: Date?
    private var baseSample = 0
    private var sentThroughSample = 0
    private var lastCommitAt: Date?
    private var transcript = RealtimeTranscriptAccumulator()

    init(kind: LiveStreamKind, chunker: StreamChunker, output: LiveTranscriptOutput) {
        self.kind = kind
        self.chunker = chunker
        self.output = output
    }

    func requestFinish() { if finishRequested == nil { finishRequested = Date() } }
    func cancel() {
        cancelled = true
        socket?.cancel(with: .goingAway, reason: nil)
    }
    private var shouldStop: Bool {
        cancelled || Task.isCancelled || (finishRequested.map { Date().timeIntervalSince($0) >= 12 } ?? false)
    }

    func run(credential: @escaping @Sendable () async throws -> ElevenLabsAuth) async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration)
        defer {
            socket?.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
            flushPending()
            output.partial("", kind: kind)
        }
        var attempt = 0
        var heldChunk: StreamChunker.Chunk?
        while !shouldStop {
            let auth: ElevenLabsAuth
            do {
                auth = try await credential()
            } catch {
                if shouldStop { break }
                let message = String(describing: error)
                output.log("\(kind.rawValue): no transcription credential: \(message)")
                Diagnostics.record(.transcription, error, code: "live_credential", context: ["stream": kind.rawValue])
                // No key: a person has to act. The recording continues and is
                // transcribed once a key is saved.
                output.status("live off: \(message)", kind: kind, active: false)
                return
            }
            connectionID += 1
            let generation = connectionID
            ready = false
            connectionError = nil
            lastCommitAt = nil
            transcript = RealtimeTranscriptAccumulator()
            var request = URLRequest(url: URL(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime?model_id=scribe_v2_realtime&audio_format=pcm_16000&commit_strategy=vad&include_timestamps=true")!)
            auth.authorize(&request)
            let connection = session.webSocketTask(with: request)
            socket = connection
            output.status(attempt == 0 ? "connecting to Scribe v2…" : "reconnecting to Scribe v2…", kind: kind, active: false)
            connection.resume()
            let receiver = Task { await self.receive(connection, generation: generation) }
            var hasSentAudio = false
            var finalCommitAt: Date?
            do {
                let connectionDeadline = Date().addingTimeInterval(12)
                while !ready, !shouldStop {
                    if let connectionError { throw connectionError }
                    if Date() >= connectionDeadline { throw StreamFailure("connection timed out") }
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
                while !shouldStop {
                    if let connectionError { throw connectionError }
                    let dropped = chunker.takeDroppedSamples()
                    if dropped > 0 {
                        output.log("\(kind.rawValue): live queue discarded \(dropped * 1000 / LiveTranscriber.sampleRate)ms after a network delay; local WAV retained")
                    }
                    if heldChunk == nil { heldChunk = chunker.nextChunk(flush: finishRequested != nil) }
                    if let chunk = heldChunk {
                        // A queue overflow is a gap. A new socket rebases its word times.
                        if hasSentAudio, chunk.startSample != sentThroughSample {
                            throw StreamFailure("reconnecting after an audio queue gap")
                        }
                        if !hasSentAudio {
                            baseSample = chunk.startSample
                            sentThroughSample = chunk.startSample
                        }
                        try await send(chunk.samples, commit: false, over: connection)
                        if !hasSentAudio {
                            output.log("\(kind.rawValue): sending PCM at 16000Hz, first chunk \(chunk.samples.count) samples, offset \(chunk.startSample * 1000 / LiveTranscriber.sampleRate)ms")
                        }
                        sentThroughSample = chunk.startSample + chunk.samples.count
                        heldChunk = nil
                        hasSentAudio = true
                        attempt = 0
                        // Limit catch-up to 5x realtime to avoid flooding the service.
                        try await Task.sleep(nanoseconds: 20_000_000)
                    } else if finishRequested != nil {
                        if !hasSentAudio { break }
                        if finalCommitAt == nil {
                            try await send([], commit: true, over: connection)
                            finalCommitAt = Date()
                            output.status("finishing transcript…", kind: kind, active: true)
                        }
                        if let finalCommitAt {
                            let waited = Date().timeIntervalSince(finalCommitAt)
                            if waited >= 5 || (lastCommitAt.map { $0 >= finalCommitAt } == true && !transcript.hasPending && waited >= 0.35) { break }
                        }
                        try await Task.sleep(nanoseconds: 50_000_000)
                    } else {
                        try await Task.sleep(nanoseconds: 30_000_000)
                    }
                }
                connection.cancel(with: .normalClosure, reason: nil)
                receiver.cancel()
                flushPending()
                output.status(shouldStop ? "live stopped; recording saved" : "live transcript saved", kind: kind, active: false)
                return
            } catch {
                connection.cancel(with: .goingAway, reason: nil)
                receiver.cancel()
                flushPending()
                output.partial("", kind: kind)
                if shouldStop { break }
                let failure = (error as? StreamFailure) ?? StreamFailure(error.localizedDescription)
                Diagnostics.record(.transcription, error, code: "live_stream", context: ["stream": "\(kind)"])
                output.log("\(kind.rawValue): \(failure.message)")
                if failure.fatal {
                    output.status("live off: \(failure.message)", kind: kind, active: false)
                    return
                }
                attempt += 1
                let delay = min(30.0, pow(2, Double(min(attempt - 1, 5))))
                output.status("connection interrupted; retrying…", kind: kind, active: false)
                let retryAt = Date().addingTimeInterval(delay)
                while Date() < retryAt, !shouldStop {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
        }
        output.status("live stopped; recording saved", kind: kind, active: false)
    }

    private func send(_ samples: [Float], commit: Bool, over connection: URLSessionWebSocketTask) async throws {
        let payload: [String: Any] = ["message_type": "input_audio_chunk",
                                      "audio_base_64": Self.pcm16(samples).base64EncodedString(),
                                      "commit": commit, "sample_rate": LiveTranscriber.sampleRate]
        let data = try JSONSerialization.data(withJSONObject: payload)
        try await connection.send(.string(String(decoding: data, as: UTF8.self)))
    }

    private func receive(_ connection: URLSessionWebSocketTask, generation: Int) async {
        do {
            while !Task.isCancelled, !cancelled, generation == connectionID {
                let message = try await connection.receive()
                guard generation == connectionID, !Task.isCancelled else { return }
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: continue
                }
                let event = try JSONDecoder().decode(ScribeRealtimeEvent.self, from: data)
                switch event.message_type {
                case "session_started":
                    ready = true
                    output.status("live · Scribe v2", kind: kind, active: true)
                    output.log("\(kind.rawValue): Scribe v2 Realtime connected")
                case "partial_transcript":
                    output.partial(event.text ?? "", kind: kind)
                case "committed_transcript", "committed_transcript_with_timestamps":
                    let segments = transcript.consume(event, baseMs: baseSample * 1000 / LiveTranscriber.sampleRate,
                                                      fallbackMs: sentThroughSample * 1000 / LiveTranscriber.sampleRate)
                    for segment in segments { output.append(segment, kind: kind) }
                    if event.message_type == "committed_transcript" { output.partial("", kind: kind) }
                    lastCommitAt = Date()
                default:
                    if Self.errorTypes.contains(event.message_type) {
                        let detail = event.error ?? event.message ?? event.message_type
                        connectionError = StreamFailure("\(event.message_type): \(String(detail.prefix(300)))",
                                                        fatal: Self.fatalTypes.contains(event.message_type))
                        return
                    }
                }
            }
        } catch {
            if generation == connectionID, !Task.isCancelled, !cancelled {
                connectionError = StreamFailure(error.localizedDescription)
            }
        }
    }

    private func flushPending() { for segment in transcript.flush() { output.append(segment, kind: kind) } }
    private static let fatalTypes: Set<String> = ["auth_error", "quota_exceeded", "input_error", "invalid_request", "unaccepted_terms", "chunk_size_exceeded"]
    private static let errorTypes: Set<String> = fatalTypes.union(["transcriber_error", "error", "commit_throttled", "rate_limited", "queue_overflow", "resource_exhausted", "session_time_limit_exceeded", "insufficient_audio_activity"])

    private static func pcm16(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let finite = sample.isFinite ? sample : 0
            var value = Int16(max(-1, min(1, finite)) * Float(Int16.max)).littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        return data
    }
    private struct StreamFailure: Error {
        let message: String
        let fatal: Bool
        init(_ message: String, fatal: Bool = false) { self.message = message; self.fatal = fatal }
    }
}

struct ScribeRealtimeEvent: Decodable {
    let message_type: String
    let text: String?
    let words: [ScribeRealtimeWord]?
    let error: String?
    let message: String?
}
struct ScribeRealtimeWord: Codable {
    let text: String
    let start: Double?
    let end: Double?
    let type: String?
}
struct RealtimeCommittedSegment {
    let startMs: Int
    let endMs: Int
    let text: String
    let timestamped: Bool
}

/// Plain committed events are followed by their timestamped counterparts. Pair them
/// before persisting, preserving repeated phrases. If a socket dies before timestamps
/// arrive, its stable plain text is still persisted with an estimated capture time.
struct RealtimeTranscriptAccumulator {
    private struct Pending { let text: String; let fallbackMs: Int }
    private var pending: [Pending] = []
    private var seen = Set<String>()
    private var seenOrder: [String] = []
    var hasPending: Bool { !pending.isEmpty }

    mutating func consume(_ event: ScribeRealtimeEvent, baseMs: Int, fallbackMs: Int) -> [RealtimeCommittedSegment] {
        let text = (event.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        if event.message_type == "committed_transcript" {
            pending.append(Pending(text: text, fallbackMs: fallbackMs))
            return []
        }
        guard event.message_type == "committed_transcript_with_timestamps" else { return [] }
        let pairedIndex = pending.firstIndex(where: { $0.text == text })
        let estimate = pairedIndex.map { pending[$0].fallbackMs } ?? fallbackMs
        if let pairedIndex { pending.remove(at: pairedIndex) }
        let words = (event.words ?? []).filter { $0.type != "spacing" }
        let starts = words.compactMap(\.start).filter { $0.isFinite && $0 >= 0 }
        let ends = words.compactMap(\.end).filter { $0.isFinite && $0 >= 0 }
        let startMs = starts.min().map { baseMs + Int($0 * 1000) } ?? estimate
        let endMs = ends.max().map { max(startMs, baseMs + Int($0 * 1000)) } ?? startMs
        let fingerprint = "\(startMs):\(endMs):\(text)"
        guard seen.insert(fingerprint).inserted else { return [] }
        seenOrder.append(fingerprint)
        if seenOrder.count > 512 { seen.remove(seenOrder.removeFirst()) }
        return [RealtimeCommittedSegment(startMs: startMs, endMs: endMs, text: text, timestamped: !starts.isEmpty)]
    }

    mutating func flush() -> [RealtimeCommittedSegment] {
        let result = pending.map { RealtimeCommittedSegment(startMs: $0.fallbackMs, endMs: $0.fallbackMs,
                                                           text: $0.text, timestamped: false) }
        pending.removeAll()
        return result
    }
}

/// Serializes writers so the two sockets cannot overwrite each other's durable trail.
private final class LiveTranscriptOutput {
    private let sessionDir: URL
    private let store: LiveTranscriptStore
    private let lock = NSLock()
    private var statuses: [LiveStreamKind: (String, Bool)] = [:]
    init(sessionDir: URL, store: LiveTranscriptStore) { self.sessionDir = sessionDir; self.store = store }

    func partial(_ text: String, kind: LiveStreamKind) {
        Task { @MainActor [store] in store.setPartial(text, speaker: kind) }
    }
    func status(_ text: String, kind: LiveStreamKind, active: Bool) {
        lock.lock()
        statuses[kind] = (text, active)
        let all = LiveStreamKind.allCases.compactMap { statuses[$0] }
        let label = all.count == 2 && all[0].0 == all[1].0 ? text : LiveStreamKind.allCases.compactMap { side in
            statuses[side].map { "\(side.rawValue): \($0.0)" }
        }.joined(separator: " · ")
        let anyActive = all.contains(where: { $0.1 })
        lock.unlock()
        Task { @MainActor [store] in store.setStatus(label, active: anyActive) }
    }
    func append(_ segment: RealtimeCommittedSegment, kind: LiveStreamKind) {
        lock.lock()
        defer { lock.unlock() }
        let text = "[\(LiveTranscriber.mmss(segment.startMs))] [\(kind.rawValue)] \(segment.text)\n"
        appendFile(Data(text.utf8), name: "transcript_live.txt")
        let record: [String: Any] = ["start_ms": segment.startMs, "end_ms": segment.endMs,
                                     "speaker": kind.rawValue, "text": segment.text,
                                     "timestamp_source": segment.timestamped ? "words" : "estimated",
                                     "model": "scribe_v2_realtime"]
        if var json = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) {
            json.append(0x0A)
            appendFile(json, name: "transcript_live.jsonl")
        }
        Task { @MainActor [store] in store.append(absMs: segment.startMs, endMs: segment.endMs, speaker: kind, text: segment.text) }
    }
    private func appendFile(_ data: Data, name: String) {
        let url = sessionDir.appendingPathComponent(name)
        do {
            if !FileManager.default.fileExists(atPath: url.path) { try Data().write(to: url) }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch { log("could not persist \(name): \(error.localizedDescription)") }
    }
    func log(_ text: String) { CaptureLog.append(sessionDir, "[live] \(text)") }
}

private final class NSLockedFlag {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { _ = setIfUnset() }
    func setIfUnset() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !value else { return false }
        value = true
        return true
    }
}

/// Resamples to mono Float32 and queues contiguous 100ms chunks. Discarded live audio
/// remains present in the separately written capture WAV files.
final class StreamChunker {
    struct Chunk { let startSample: Int; let samples: [Float] }
    private let targetRate: Double
    private let chunkSamples: Int
    private let maxBufferedSamples: Int
    private let originUptime: TimeInterval
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var outFormat: AVAudioFormat?
    private var buffer: [Float] = []
    private var bufferStart = 0
    private var initializedTimeline = false
    private var droppedSamples = 0
    private var inputFinished = false

    init(targetRate: Double, chunkSamples: Int, maxBufferedSamples: Int, originUptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.targetRate = targetRate
        self.chunkSamples = chunkSamples
        self.maxBufferedSamples = maxBufferedSamples
        self.originUptime = originUptime
    }
    func ingest(_ sampleBuffer: CMSampleBuffer) {
        guard sampleBuffer.dataReadiness == .ready, let pcm = Self.pcmBuffer(from: sampleBuffer) else { return }
        ingest(pcm: pcm)
    }
    func ingest(pcm: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        if converter == nil || converter?.inputFormat != pcm.format {
            guard let out = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 1, interleaved: false),
                  let converter = AVAudioConverter(from: pcm.format, to: out) else { return }
            outFormat = out
            self.converter = converter
        }
        guard let converter, let outFormat else { return }
        guard !inputFinished else { return }
        var readFrames: AVAudioFrameCount = 0
        convertAvailable(converter: converter, format: outFormat) { requested, inputStatus in
            let remaining = pcm.frameLength - readFrames
            guard remaining > 0 else { inputStatus.pointee = .noDataNow; return nil }
            let count = min(remaining, requested)
            let input: AVAudioPCMBuffer
            if readFrames == 0 && count == pcm.frameLength {
                input = pcm
            } else {
                guard let slice = AVAudioPCMBuffer(pcmFormat: pcm.format, frameCapacity: count) else {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                slice.frameLength = count
                let bytesPerFrame = Int(pcm.format.streamDescription.pointee.mBytesPerFrame)
                let source = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
                let destination = UnsafeMutableAudioBufferListPointer(slice.mutableAudioBufferList)
                for index in source.indices {
                    if let from = source[index].mData, let to = destination[index].mData {
                        memcpy(to, from.advanced(by: Int(readFrames) * bytesPerFrame), Int(count) * bytesPerFrame)
                    }
                }
                input = slice
            }
            readFrames += count
            inputStatus.pointee = .haveData
            return input
        }
    }

    /// AVAudioConverter can retain resampling latency and can emit at most one internal
    /// block per convert call. Drain every available block, including its tail on stop.
    func finishInput() {
        lock.lock()
        defer { lock.unlock() }
        guard !inputFinished else { return }
        inputFinished = true
        guard let converter, let outFormat else { return }
        convertAvailable(converter: converter, format: outFormat) { _, inputStatus in
            inputStatus.pointee = .endOfStream
            return nil
        }
    }

    private func convertAvailable(converter: AVAudioConverter, format: AVAudioFormat,
                                  input: @escaping AVAudioConverterInputBlock) {
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else { return }
        while true {
            out.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: out, error: &error, withInputFrom: input)
            guard status != .error, error == nil else { return }
            if out.frameLength > 0, let channel = out.floatChannelData?[0] {
                if !initializedTimeline {
                    let elapsed = ProcessInfo.processInfo.systemUptime - originUptime
                    bufferStart = max(0, Int(elapsed * targetRate) - Int(out.frameLength))
                    initializedTimeline = true
                }
                buffer.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
                if buffer.count > maxBufferedSamples {
                    let drop = buffer.count - maxBufferedSamples
                    buffer.removeFirst(drop)
                    bufferStart += drop
                    droppedSamples += drop
                }
            }
            if status != .haveData || out.frameLength == 0 { return }
        }
    }
    func nextChunk(flush: Bool = false) -> Chunk? {
        lock.lock()
        defer { lock.unlock() }
        guard !buffer.isEmpty, flush || buffer.count >= chunkSamples else { return nil }
        let count = min(chunkSamples, buffer.count)
        let chunk = Chunk(startSample: bufferStart, samples: Array(buffer.prefix(count)))
        buffer.removeFirst(count)
        bufferStart += count
        return chunk
    }
    func takeDroppedSamples() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let dropped = droppedSamples
        droppedSamples = 0
        return dropped
    }
    private static func pcmBuffer(from sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let streamDescription = CMAudioFormatDescriptionGetStreamBasicDescription(description) else { return nil }
        var asbd = streamDescription.pointee
        guard let format = AVAudioFormat(streamDescription: &asbd) else { return nil }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sample))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList) == noErr else { return nil }
        return buffer
    }
}
