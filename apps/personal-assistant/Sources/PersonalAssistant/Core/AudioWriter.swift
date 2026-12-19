import Foundation
import AVFoundation
import CoreMedia

/// Thread-safe writer that turns CMSampleBuffers from ScreenCaptureKit into a WAV file.
/// Lazily initializes the underlying AVAudioFile from the first buffer's stream description,
/// so the writer adapts to whatever sample rate / channel count SCK gives us.
final class WAVWriter {
    private let url: URL
    private let lock = NSLock()
    /// Optional diagnostics sink (set by CaptureRunner so writer errors reach capture.log,
    /// not just stderr — which is invisible in the GUI in-process path). Falls back to stderr.
    var logSink: ((String) -> Void)?
    private var audioFile: AVAudioFile?
    private(set) var framesWritten: AVAudioFramePosition = 0
    private(set) var sampleRate: Double = 0
    private(set) var channelCount: AVAudioChannelCount = 0
    private var failed = false
    private var missingFormatDescriptionLogged = false

    init(url: URL) {
        self.url = url
    }

    func append(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { return }
        guard sampleBuffer.dataReadiness == .ready else { return }

        if audioFile == nil {
            do {
                try initFile(from: sampleBuffer)
            } catch {
                if isMissingFormatDescription(error) {
                    if !missingFormatDescriptionLogged {
                        logErr("first buffer had no stream description; waiting for audio format")
                        missingFormatDescriptionLogged = true
                    }
                    return
                }
                logErr("init failed: \(error)")
                failed = true
                return
            }
        }
        guard let audioFile = audioFile else { return }

        guard let pcm = pcmBuffer(from: sampleBuffer, format: audioFile.processingFormat) else {
            return
        }
        do {
            try audioFile.write(from: pcm)
            framesWritten = audioFile.length
        } catch {
            logErr("write failed: \(error)")
        }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        audioFile = nil
    }

    private func initFile(from sampleBuffer: CMSampleBuffer) throws {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            throw NSError(
                domain: "WAVWriter",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "no ASBD on first buffer"])
        }
        var asbd = asbdPtr.pointee
        guard let format = AVAudioFormat(streamDescription: &asbd) else {
            throw NSError(
                domain: "WAVWriter",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "could not build AVAudioFormat from ASBD"])
        }

        sampleRate = format.sampleRate
        channelCount = format.channelCount

        // Write a 16-bit little-endian PCM WAV at the source's sample rate + channel count.
        // NativeAudio downsamples it to 16 kHz mono before transcription.
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: Int(format.channelCount),
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]

        try? FileManager.default.removeItem(at: url)
        // Tell AVAudioFile we will deliver buffers in the source's processing format
        // (typically non-interleaved Float32). It will convert to 16-bit on disk.
        audioFile = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved
        )
    }

    /// Convert a CMSampleBuffer's PCM payload into an AVAudioPCMBuffer matching the audio file's
    /// processing format. Uses CMSampleBufferCopyPCMDataIntoAudioBufferList for a clean copy.
    private func pcmBuffer(from sb: CMSampleBuffer, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sb))
        guard frames > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            return nil
        }
        buf.frameLength = frames

        let abl = buf.mutableAudioBufferList
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sb,
            at: 0,
            frameCount: Int32(frames),
            into: abl
        )
        if status != noErr {
            logErr("CMSampleBufferCopyPCMDataIntoAudioBufferList status=\(status)")
            return nil
        }
        return buf
    }

    private func logErr(_ s: String) {
        let line = "[WAVWriter:\(url.lastPathComponent)] \(s)"
        if let sink = logSink {
            sink(line)
        } else {
            FileHandle.standardError.write(Data((line + "\n").utf8))
        }
    }

    private func isMissingFormatDescription(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == "WAVWriter" && ns.code == 1
    }
}
