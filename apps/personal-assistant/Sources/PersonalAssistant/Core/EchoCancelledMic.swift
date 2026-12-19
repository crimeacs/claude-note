import AVFoundation
import Darwin
import Foundation

/// The microphone through Apple's voice-processing I/O, the echo canceller FaceTime uses. When the
/// call plays through the Mac's speakers, the mic hears it too, and the transcript gets the other
/// side twice. Voice processing subtracts what the Mac is playing from what the mic hears.
/// Other apps' volume is ducked as little as macOS allows.
///
/// Writes audio_mic.wav (16-bit mono) itself and feeds the live transcriber, in place of the
/// ScreenCaptureKit microphone. If it cannot start, the caller falls back to that microphone.
final class EchoCancelledMic: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let url: URL
    private let startedAt: Date
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var frames: Int64 = 0
    private var originRecorded = false
    private var writeFailed = false

    /// Mono buffers, after they are written (for the live transcript).
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    /// The first sample's position on the recording clock, in ms.
    var onOrigin: ((Int) -> Void)?
    var log: (String) -> Void = { _ in }

    var framesWritten: Int64 { lock.lock(); defer { lock.unlock() }; return frames }

    init(sessionDir: URL, startedAt: Date) {
        url = sessionDir.appendingPathComponent("audio_mic.wav")
        self.startedAt = startedAt
    }

    func start() throws {
        let input = engine.inputNode
        try input.setVoiceProcessingEnabled(true)
        if #available(macOS 14.0, *) {
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        }
        // The engine needs an output graph to run; nothing is routed to the speakers.
        engine.mainMixerNode.outputVolume = 0
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw CLIError.runtime("voice processing reported no input format")
        }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: format.sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        lock.lock(); self.file = file; lock.unlock()
        log("echo-cancelled mic: voice processing on, \(Int(format.sampleRate)) Hz, \(format.channelCount) ch (channel 1 kept)")
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, when in
            self?.handle(buffer, when: when)
        }
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            lock.lock(); self.file = nil; lock.unlock()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        lock.lock(); file = nil; lock.unlock()   // releasing the file finalizes the WAV header
    }

    private func handle(_ buffer: AVAudioPCMBuffer, when: AVAudioTime) {
        guard let mono = Self.firstChannel(buffer) else { return }
        lock.lock()
        let first = !originRecorded
        do {
            try file?.write(from: mono)
            frames += Int64(mono.frameLength)
            originRecorded = true
        } catch {
            if !writeFailed { writeFailed = true; lock.unlock(); log("echo-cancelled mic: write failed: \(error)"); lock.lock() }
        }
        lock.unlock()
        if first, originRecorded {
            // Where the first sample sits on the recording clock: the buffer's host time, measured
            // against "now" on both clocks.
            var age = 0.0
            if when.isHostTimeValid {
                age = AVAudioTime.seconds(forHostTime: mach_absolute_time()) - AVAudioTime.seconds(forHostTime: when.hostTime)
                if !age.isFinite || age < 0 || age > 60 { age = Double(mono.frameLength) / mono.format.sampleRate }
            }
            onOrigin?(Int(((Date().timeIntervalSince(startedAt) - age) * 1000).rounded()))
        }
        onBuffer?(mono)
    }

    /// Voice processing can report several channels on a Mac; the processed voice is channel 1.
    static func firstChannel(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let source = buffer.floatChannelData, buffer.frameLength > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: buffer.format.sampleRate, channels: 1, interleaved: false),
              let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength),
              let target = mono.floatChannelData else { return nil }
        mono.frameLength = buffer.frameLength
        if buffer.format.isInterleaved {
            let channels = Int(buffer.format.channelCount)
            for i in 0..<Int(buffer.frameLength) { target[0][i] = source[0][i * channels] }
        } else {
            memcpy(target[0], source[0], Int(buffer.frameLength) * MemoryLayout<Float>.size)
        }
        return mono
    }
}

/// `personal-assistant echo-test`: plays a sentence through the speakers twice, recording the mic
/// raw the first time and through voice processing the second, and compares how loud the
/// speakers were in each recording. Use it on speakers, not headphones, outside a call.
enum EchoTest {
    static func run() throws {
        let phrase = "This is a test of echo cancellation. The other side of the call is speaking through the speakers right now."
        let raw = try level(voiceProcessing: false, phrase: phrase)
        let processed = try level(voiceProcessing: true, phrase: phrase)
        print(String(format: "mic level while the speakers play — raw: %.1f dBFS, echo-cancelled: %.1f dBFS (%.1f dB quieter)",
                     raw, processed, raw - processed))
        print(raw - processed >= 10 ? "Echo cancellation works on this Mac." :
              "Little difference: check that sound comes from the speakers (not headphones) and the volume is up.")
    }

    private static func level(voiceProcessing: Bool, phrase: String) throws -> Double {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        try input.setVoiceProcessingEnabled(voiceProcessing)
        if voiceProcessing, #available(macOS 14.0, *) {
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        }
        engine.mainMixerNode.outputVolume = 0
        let lock = NSLock()
        var sum = 0.0, count = 0
        input.installTap(onBus: 0, bufferSize: 4096, format: input.outputFormat(forBus: 0)) { buffer, _ in
            guard let mono = EchoCancelledMic.firstChannel(buffer), let data = mono.floatChannelData else { return }
            var s = 0.0
            for i in 0..<Int(mono.frameLength) { s += Double(data[0][i] * data[0][i]) }
            lock.lock(); sum += s; count += Int(mono.frameLength); lock.unlock()
        }
        engine.prepare()
        try engine.start()
        Thread.sleep(forTimeInterval: 1)  // let voice processing settle
        lock.lock(); sum = 0; count = 0; lock.unlock()
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = [phrase]
        try say.run()
        say.waitUntilExit()
        input.removeTap(onBus: 0)
        engine.stop()
        lock.lock(); defer { lock.unlock() }
        guard count > 0 else { throw CLIError.runtime("the microphone delivered no audio (permission?)") }
        return 10 * log10(max(sum / Double(count), 1e-12))
    }
}
