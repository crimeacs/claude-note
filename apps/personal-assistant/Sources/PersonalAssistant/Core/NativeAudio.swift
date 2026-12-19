import Foundation
import AVFoundation
import Darwin

/// Audio work the meeting pipeline used to shell out to ffmpeg for, done with Core Audio so a
/// Mac without Homebrew can transcribe: decode, downmix and resample to 16 kHz mono 16-bit
/// WAV, peak level (ffmpeg `volumedetect` semantics) and silence detection (`silencedetect`).
enum NativeAudio {
    static let targetSampleRate = 16_000.0
    /// What ffmpeg `volumedetect` reports for digital silence.
    static let silentPeakDb = -91.0

    struct Analysis: Equatable {
        /// Peak level in dBFS, rounded to 0.1 dB like volumedetect's `max_volume`.
        let peakDb: Double
        let durationSec: Double
        /// Silent stretches (seconds) at least `minSilenceSec` long, in order.
        let silences: [Silence]
    }

    struct Silence: Equatable {
        let start: Double
        let end: Double
    }

    // MARK: conversion

    /// Writes `input` as a 16 kHz mono 16-bit PCM WAV at `output` (which must not exist, like
    /// `ffmpeg -n`). Channels are averaged, as `-ac 1` does. Returns the frames written.
    /// When every native decoder fails and `ffmpegFallback` is set, an installed ffmpeg is
    /// used; without one the error tells the user how to proceed.
    @discardableResult
    static func convertTo16kMonoWAV(input: URL, output: URL, ffmpegFallback: Bool = false) throws -> Int {
        let reader: MonoReader
        do {
            reader = try MonoReader.open(input)
        } catch {
            guard ffmpegFallback else { throw error }
            return try convertWithFFmpeg(input: input, output: output, nativeError: error)
        }
        do {
            return try convert(reader: reader, output: output)
        } catch let error as NativeAudioError where ffmpegFallback && error.isDecodeFailure {
            try? FileManager.default.removeItem(at: output)
            return try convertWithFFmpeg(input: input, output: output, nativeError: error)
        }
    }

    static func convert(reader: MonoReader, output: URL) throws -> Int {
        let writer = try PCM16WAVWriter(url: output, sampleRate: Int(targetSampleRate))
        var finished = false
        defer { if !finished { writer.abandon() } }

        if reader.sampleRate == targetSampleRate {
            while let chunk = try reader.next() { try writer.append(chunk) }
        } else {
            guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: reader.sampleRate,
                                             channels: 1, interleaved: false),
                  let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetSampleRate,
                                             channels: 1, interleaved: false),
                  let converter = AVAudioConverter(from: source, to: target) else {
                throw NativeAudioError.decode("cannot resample \(reader.sampleRate) Hz audio to 16 kHz")
            }
            converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            let capacity: AVAudioFrameCount = 16_384
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
                throw NativeAudioError.decode("cannot allocate a conversion buffer")
            }
            var readError: Error?
            var exhausted = false
            while true {
                var conversionError: NSError?
                let status = converter.convert(to: out, error: &conversionError) { _, inputStatus in
                    if exhausted { inputStatus.pointee = .endOfStream; return nil }
                    do {
                        guard let chunk = try reader.next(), !chunk.isEmpty,
                              let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(chunk.count)) else {
                            exhausted = true
                            inputStatus.pointee = .endOfStream
                            return nil
                        }
                        buffer.frameLength = AVAudioFrameCount(chunk.count)
                        chunk.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: chunk.count) }
                        inputStatus.pointee = .haveData
                        return buffer
                    } catch {
                        readError = error
                        exhausted = true
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                }
                if let readError { throw readError }
                if status == .error {
                    throw NativeAudioError.decode("resampling failed: \(conversionError?.localizedDescription ?? "unknown error")")
                }
                if out.frameLength > 0 {
                    try writer.append(Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength))))
                }
                if status == .endOfStream { break }
                if status == .inputRanDry && exhausted { break }
            }
        }
        guard writer.frames > 0 else {
            throw NativeAudioError.decode("no audio samples could be decoded")
        }
        try writer.finish()
        finished = true
        return writer.frames
    }

    // MARK: analysis

    /// Peak level and silent stretches of an audio file. `noiseFloorDb` and `minSilenceSec`
    /// are silencedetect's `noise` and `d`. Meant for the 16 kHz mono files this module writes;
    /// multichannel input is averaged first.
    static func analyze(_ url: URL, noiseFloorDb: Double, minSilenceSec: Double) throws -> Analysis {
        let reader = try MonoReader.open(url)
        var analyzer = LevelAnalyzer(sampleRate: reader.sampleRate, noiseFloorDb: noiseFloorDb, minSilenceSec: minSilenceSec)
        while let chunk = try reader.next() { analyzer.feed(chunk) }
        return analyzer.finish()
    }

    /// Streaming peak + silence detector. A sample is silent when |x| < 10^(noiseFloorDb/20);
    /// a silence is a run of silent samples at least `minSilenceSec` long, reported from its
    /// first silent sample to the first loud one (or the end of the audio).
    struct LevelAnalyzer {
        let sampleRate: Double
        let threshold: Float
        let minSilenceFrames: Int
        private(set) var frames = 0
        private var peak: Float = 0
        private var runStart: Int?
        private var silenceFrames: [(Int, Int)] = []

        init(sampleRate: Double, noiseFloorDb: Double, minSilenceSec: Double) {
            self.sampleRate = sampleRate
            threshold = Float(pow(10, noiseFloorDb / 20))
            minSilenceFrames = max(1, Int((minSilenceSec * sampleRate).rounded()))
        }

        mutating func feed(_ samples: [Float]) {
            for sample in samples {
                let magnitude = abs(sample)
                if magnitude > peak { peak = magnitude }
                if magnitude < threshold {
                    if runStart == nil { runStart = frames }
                } else if let start = runStart {
                    if frames - start >= minSilenceFrames { silenceFrames.append((start, frames)) }
                    runStart = nil
                }
                frames += 1
            }
        }

        func finish() -> Analysis {
            var runs = silenceFrames
            if let start = runStart, frames - start >= minSilenceFrames { runs.append((start, frames)) }
            return Analysis(peakDb: NativeAudio.peakDb(peak),
                            durationSec: Double(frames) / sampleRate,
                            silences: runs.map { Silence(start: Double($0.0) / sampleRate, end: Double($0.1) / sampleRate) })
        }
    }

    /// volumedetect's `max_volume`: 20·log10(peak) to one decimal, -91.0 for digital silence.
    static func peakDb(_ peak: Float) -> Double {
        guard peak > 0 else { return silentPeakDb }
        return max(silentPeakDb, (20 * log10(Double(peak)) * 10).rounded() / 10)
    }

    /// Complement of `silences` within [0, duration]: the stretches that may contain speech.
    static func speechIntervals(silences: [Silence], duration: Double) -> [(start: Double, end: Double)] {
        var speech: [(start: Double, end: Double)] = []
        var cursor = 0.0
        for silence in silences.sorted(by: { $0.start < $1.start }) {
            if silence.start > cursor { speech.append((cursor, silence.start)) }
            cursor = max(cursor, silence.end)
        }
        if cursor < duration { speech.append((cursor, duration)) }
        return speech
    }

    // MARK: ffmpeg fallback (imports only)

    private static func convertWithFFmpeg(input: URL, output: URL, nativeError: Error) throws -> Int {
        let ext = input.pathExtension.isEmpty ? "this" : ".\(input.pathExtension.lowercased())"
        guard let ffmpeg = ffmpegPath() else {
            throw CLIError.runtime("""
            macOS can't decode \(ext) audio (\(nativeError)), and ffmpeg is not installed to convert it. \
            Export the recording as M4A, MP3 or WAV (QuickTime Player: File > Export As > Audio Only) and import \
            that file instead, or install ffmpeg (`brew install ffmpeg`) and import again.
            """)
        }
        try Shell.run(ffmpeg, args: ["-hide_banner", "-loglevel", "warning", "-n",
                                     "-i", input.path, "-ar", "16000", "-ac", "1", output.path])
        let size = (try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return max(0, size - 44) / 2
    }

    static func ffmpegPath(environmentPATH: String? = ProcessInfo.processInfo.environment["PATH"]) -> String? {
        Shell.augmentedPATH(base: environmentPATH).split(separator: ":")
            .map { "\($0)/ffmpeg" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

enum NativeAudioError: Error, CustomStringConvertible {
    case decode(String)
    case write(String)

    var isDecodeFailure: Bool { if case .decode = self { return true } else { return false } }
    var description: String {
        switch self {
        case .decode(let message): return "audio decode failed: \(message)"
        case .write(let message): return "audio write failed: \(message)"
        }
    }
}

// MARK: - decoding

/// Mono Float32 frames at the source's own sample rate, read in chunks.
final class MonoReader {
    let sampleRate: Double
    private let pull: () throws -> [Float]?

    init(sampleRate: Double, pull: @escaping () throws -> [Float]?) {
        self.sampleRate = sampleRate
        self.pull = pull
    }

    /// Next chunk of mono samples, nil at the end.
    func next() throws -> [Float]? {
        while let chunk = try pull() {
            if !chunk.isEmpty { return chunk }
        }
        return nil
    }

    static let chunkFrames = 32_768

    /// Tries, in order: a RIFF/WAVE reader that tolerates the unfinalized header an interrupted
    /// capture leaves (data size 0, read to end of file, as ffmpeg does), AVAudioFile, and
    /// AVAssetReader for containers such as mp4/mov.
    static func open(_ url: URL) throws -> MonoReader {
        if let wav = try RIFFWave.reader(url) { return wav }
        if let file = try? audioFileReader(url) { return file }
        return try assetReader(url)
    }

    static func downmix(interleaved: UnsafeBufferPointer<Float>, channels: Int) -> [Float] {
        guard channels > 1 else { return Array(interleaved) }
        let frames = interleaved.count / channels
        var mono = [Float](repeating: 0, count: frames)
        let scale = 1 / Float(channels)
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channels { sum += interleaved[frame * channels + channel] }
            mono[frame] = sum * scale
        }
        return mono
    }

    private static func audioFileReader(_ url: URL) throws -> MonoReader {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0 else { throw NativeAudioError.decode("\(url.lastPathComponent) has no audio frames") }
        let format = file.processingFormat
        let channels = Int(format.channelCount)
        guard channels > 0, format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames)) else {
            throw NativeAudioError.decode("unsupported processing format for \(url.lastPathComponent)")
        }
        return MonoReader(sampleRate: format.sampleRate) {
            guard file.framePosition < file.length else { return nil }
            try file.read(into: buffer, frameCount: AVAudioFrameCount(chunkFrames))
            let count = Int(buffer.frameLength)
            guard count > 0, let data = buffer.floatChannelData else { return nil }
            if channels == 1 { return Array(UnsafeBufferPointer(start: data[0], count: count)) }
            var mono = [Float](repeating: 0, count: count)
            let scale = 1 / Float(channels)
            for channel in 0..<channels {
                let samples = data[channel]
                for i in 0..<count { mono[i] += samples[i] }
            }
            for i in 0..<count { mono[i] *= scale }
            return mono
        }
    }

    private static func assetReader(_ url: URL) throws -> MonoReader {
        let asset = AVURLAsset(url: url)
        let tracks = try blocking { try await asset.loadTracks(withMediaType: .audio) }
        guard let track = tracks.first else {
            throw NativeAudioError.decode("\(url.lastPathComponent) has no audio track macOS can read")
        }
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch {
            throw NativeAudioError.decode("cannot read \(url.lastPathComponent): \(error.localizedDescription)")
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw NativeAudioError.decode("cannot decode the audio track of \(url.lastPathComponent)") }
        reader.add(output)
        guard reader.startReading() else {
            throw NativeAudioError.decode("cannot decode \(url.lastPathComponent): \(reader.error?.localizedDescription ?? "unknown error")")
        }
        // The sample rate is only known once the first decoded buffer arrives.
        var pending: (samples: [Float], rate: Double)?
        func nextBuffer() throws -> (samples: [Float], rate: Double)? {
            while true {
                guard let sample = output.copyNextSampleBuffer() else {
                    if reader.status == .failed {
                        throw NativeAudioError.decode("decoding \(url.lastPathComponent) failed: \(reader.error?.localizedDescription ?? "unknown error")")
                    }
                    return nil
                }
                guard let description = CMSampleBufferGetFormatDescription(sample),
                      let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                      let block = CMSampleBufferGetDataBuffer(sample) else { continue }
                let channels = max(1, Int(asbd.mChannelsPerFrame))
                var length = 0
                var pointer: UnsafeMutablePointer<CChar>?
                var contiguous: CMBlockBuffer = block
                if !CMBlockBufferIsRangeContiguous(block, atOffset: 0, length: 0) {
                    var copy: CMBlockBuffer?
                    guard CMBlockBufferCreateContiguous(allocator: nil, sourceBuffer: block, blockAllocator: nil,
                                                        customBlockSource: nil, offsetToData: 0, dataLength: 0,
                                                        flags: 0, blockBufferOut: &copy) == noErr, let copy else { continue }
                    contiguous = copy
                }
                guard CMBlockBufferGetDataPointer(contiguous, atOffset: 0, lengthAtOffsetOut: nil,
                                                  totalLengthOut: &length, dataPointerOut: &pointer) == noErr,
                      let pointer else { continue }
                let count = length / MemoryLayout<Float>.size
                let mono = pointer.withMemoryRebound(to: Float.self, capacity: count) {
                    downmix(interleaved: UnsafeBufferPointer(start: $0, count: count - count % channels), channels: channels)
                }
                return (mono, asbd.mSampleRate)
            }
        }
        guard let first = try nextBuffer(), first.rate > 0 else {
            throw NativeAudioError.decode("\(url.lastPathComponent) contains no decodable audio")
        }
        pending = first
        return MonoReader(sampleRate: first.rate) {
            if let buffered = pending { pending = nil; return buffered.samples }
            return try nextBuffer()?.samples
        }
    }

    /// Runs an async AVFoundation loader from synchronous code (callers already run off the
    /// main thread: ingest and import are background work).
    private static func blocking<T>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        let box = BlockingResult<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.result = .success(try await work()) } catch { box.result = .failure(error) }
            done.signal()
        }
        done.wait()
        return try box.result!.get()
    }
}

private final class BlockingResult<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}

/// Minimal RIFF/WAVE (and RF64) PCM reader. Core Audio reports an unfinalized WAV (the header
/// AVAudioFile leaves when capture is interrupted, data size 0) as empty; ffmpeg reads such
/// a file to its end, and so does this.
enum RIFFWave {
    private enum Encoding { case int16, int24, int32, float32 }

    /// nil when `url` is not a WAV this reader handles (the caller then tries Core Audio).
    static func reader(_ url: URL) throws -> MonoReader? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: 0)
        guard let header = try? handle.read(upToCount: 12), header.count == 12 else { try? handle.close(); return nil }
        let magic = String(decoding: header.prefix(4), as: UTF8.self)
        guard magic == "RIFF" || magic == "RF64", String(decoding: header[8..<12], as: UTF8.self) == "WAVE" else {
            try? handle.close(); return nil
        }
        var offset: UInt64 = 12
        var encoding: Encoding?
        var channels = 0
        var sampleRate = 0.0
        var rf64DataSize: UInt64?
        while offset + 8 <= fileSize {
            try handle.seek(toOffset: offset)
            guard let chunkHeader = try handle.read(upToCount: 8), chunkHeader.count == 8 else { break }
            let id = String(decoding: chunkHeader.prefix(4), as: UTF8.self)
            let size = UInt64(le32(chunkHeader, 4))
            let body = offset + 8
            switch id {
            case "fmt ":
                guard size >= 16, let fmt = try handle.read(upToCount: Int(min(size, 40))), fmt.count >= 16 else {
                    try? handle.close(); return nil
                }
                var tag = le16(fmt, 0)
                if tag == 0xFFFE, fmt.count >= 26 { tag = le16(fmt, 24) } // WAVE_FORMAT_EXTENSIBLE sub-format
                channels = Int(le16(fmt, 2))
                sampleRate = Double(le32(fmt, 4))
                switch (tag, le16(fmt, 14)) {
                case (1, 16): encoding = .int16
                case (1, 24): encoding = .int24
                case (1, 32): encoding = .int32
                case (3, 32): encoding = .float32
                default: try? handle.close(); return nil
                }
            case "ds64":
                if let ds64 = try handle.read(upToCount: 16), ds64.count == 16 {
                    rf64DataSize = UInt64(le32(ds64, 8)) | UInt64(le32(ds64, 12)) << 32
                }
            case "data":
                guard let encoding, channels > 0, sampleRate > 0 else { try? handle.close(); return nil }
                // A zero (unfinalized) or 0xFFFFFFFF (RF64) size means "to the end of the file".
                var length = size == 0xFFFF_FFFF ? (rf64DataSize ?? 0) : size
                if length == 0 || body + length > fileSize { length = fileSize - body }
                return makeReader(handle: handle, start: body, length: length, encoding: encoding,
                                  channels: channels, sampleRate: sampleRate)
            default:
                break
            }
            offset = body + size + (size & 1)
        }
        try? handle.close()
        return nil
    }

    private static func makeReader(handle: FileHandle, start: UInt64, length: UInt64, encoding: Encoding,
                                   channels: Int, sampleRate: Double) -> MonoReader {
        let bytesPerSample: Int
        switch encoding {
        case .int16: bytesPerSample = 2
        case .int24: bytesPerSample = 3
        case .int32, .float32: bytesPerSample = 4
        }
        let frameBytes = bytesPerSample * channels
        var remaining = length - length % UInt64(frameBytes)
        var positioned = false
        return MonoReader(sampleRate: sampleRate) {
            guard remaining > 0 else { try? handle.close(); return nil }
            if !positioned { try handle.seek(toOffset: start); positioned = true }
            let want = Int(min(remaining, UInt64(MonoReader.chunkFrames * frameBytes)))
            guard let data = try handle.read(upToCount: want), !data.isEmpty else {
                remaining = 0; try? handle.close(); return nil
            }
            let usable = data.count - data.count % frameBytes
            remaining -= UInt64(data.count)
            if data.count < want { remaining = 0 }
            let samples = usable / bytesPerSample
            var interleaved = [Float](repeating: 0, count: samples)
            data.withUnsafeBytes { raw in
                switch encoding {
                case .int16:
                    for i in 0..<samples {
                        interleaved[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32_768
                    }
                case .int24:
                    for i in 0..<samples {
                        let b = i * 3
                        let value = Int32(raw[b]) | Int32(raw[b + 1]) << 8 | Int32(Int8(bitPattern: raw[b + 2])) << 16
                        interleaved[i] = Float(value) / 8_388_608
                    }
                case .int32:
                    for i in 0..<samples {
                        interleaved[i] = Float(Int32(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: Int32.self))) / 2_147_483_648
                    }
                case .float32:
                    for i in 0..<samples {
                        interleaved[i] = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)))
                    }
                }
            }
            return interleaved.withUnsafeBufferPointer { MonoReader.downmix(interleaved: $0, channels: channels) }
        }
    }

    private static func le16(_ data: Data, _ at: Int) -> UInt16 {
        let i = data.startIndex + at
        return UInt16(data[i]) | UInt16(data[i + 1]) << 8
    }

    private static func le32(_ data: Data, _ at: Int) -> UInt32 {
        let i = data.startIndex + at
        return UInt32(data[i]) | UInt32(data[i + 1]) << 8 | UInt32(data[i + 2]) << 16 | UInt32(data[i + 3]) << 24
    }
}

// MARK: - writing

/// Canonical 44-byte-header 16-bit PCM mono WAV, created exclusively (never overwrites, like
/// `ffmpeg -n`). Sizes are patched in at `finish()`; until then the file is a temporary the
/// caller publishes by rename.
final class PCM16WAVWriter {
    private let url: URL
    private let handle: FileHandle
    private let sampleRate: Int
    private(set) var frames = 0

    init(url: URL, sampleRate: Int) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else {
            throw NativeAudioError.write("cannot create \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        self.url = url
        self.sampleRate = sampleRate
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: Self.header(sampleRate: sampleRate, dataBytes: 0))
    }

    func append(_ samples: [Float]) throws {
        guard !samples.isEmpty else { return }
        guard UInt64(frames + samples.count) * 2 + 36 <= UInt64(UInt32.max) else {
            throw NativeAudioError.write("recording is too long for a 16 kHz WAV")
        }
        var bytes = Data(count: samples.count * 2)
        bytes.withUnsafeMutableBytes { raw in
            for (i, sample) in samples.enumerated() {
                // ffmpeg's float→s16: lrintf(x * 32768) clipped to Int16.
                let scaled = (sample * 32_768).rounded(.toNearestOrEven)
                let clipped = Int16(max(-32_768, min(32_767, scaled.isNaN ? 0 : scaled)))
                raw.storeBytes(of: clipped.littleEndian, toByteOffset: i * 2, as: Int16.self)
            }
        }
        try handle.write(contentsOf: bytes)
        frames += samples.count
    }

    func finish() throws {
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Self.header(sampleRate: sampleRate, dataBytes: UInt32(frames * 2)))
        try handle.synchronize()
        try handle.close()
    }

    /// Closes and deletes a partial file.
    func abandon() {
        try? handle.close()
        try? FileManager.default.removeItem(at: url)
    }

    static func header(sampleRate: Int, dataBytes: UInt32) -> Data {
        var data = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(1); u16(1); u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        data.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        return data
    }
}
