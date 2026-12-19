import Foundation
import Security

enum ElevenLabsConfig {
    static let service = "personal.assistant.elevenlabs"
    static let account = "api-key"

    private static var keychainQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    private static func environmentKey() -> String? {
        guard let key = ProcessInfo.processInfo.environment["ELEVENLABS_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else { return nil }
        return key
    }

    /// The person's own key: ELEVENLABS_API_KEY, else the one configure-elevenlabs saved.
    static func ownKey() -> String? {
        if let key = environmentKey() { return key }
        var item: CFTypeRef?
        let query = keychainQuery.merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { _, new in new }
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    /// Whether the person saved a key, without reading it (no Keychain prompt): the setup
    /// checklist asks on every redraw.
    static func hasOwnKey() -> Bool {
        if environmentKey() != nil { return true }
        let query = keychainQuery.merging([kSecMatchLimit as String: kSecMatchLimitOne]) { _, new in new }
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    static func apiKey() throws -> String {
        if let key = ownKey() { return key }
        throw CLIError.runtime("No ElevenLabs key is saved. Add one in Settings, or run: personal-assistant configure-elevenlabs")
    }

    static func credential() throws -> ElevenLabsAuth { .apiKey(try apiKey()) }

    static func saveAPIKey(_ value: String) throws {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !key.contains(where: { $0.isWhitespace }) else { throw CLIError.runtime("API key must be nonempty and contain no whitespace.") }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account]
        let update = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(update) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CLIError.runtime("Could not save ElevenLabs key in Keychain (\(status)).") }
    }
}

enum ElevenLabsBatch {
    struct Word: Decodable {
        let text: String
        let type: String
        let start: Double?
        let end: Double?
        let speaker_id: String?
    }
    struct Transcript: Decodable {
        let text: String
        let words: [Word]
    }

    /// Preserve diarized speaker changes and pauses, rather than grouping an entire channel.
    static func segments(from data: Data) throws -> [Ingest.TranscriptSegment] {
        let transcript = try JSONDecoder().decode(Transcript.self, from: data)
        var result: [Ingest.TranscriptSegment] = []
        var words: [String] = []
        var start = 0.0, end = 0.0
        var speaker: String?
        func flush() {
            guard !words.isEmpty else { return }
            result.append(.init(startMs: Int(start * 1000), endMs: Int(end * 1000),
                                text: words.joined(separator: " "), speakerID: speaker))
            words.removeAll()
        }
        for word in transcript.words where word.type == "word" {
            guard let s = word.start, let e = word.end, s.isFinite, e.isFinite, s >= 0, e >= s else {
                throw CLIError.runtime("ElevenLabs returned a word without valid timestamps; retrying is required.")
            }
            if !words.isEmpty && (speaker != word.speaker_id || s - end > 1.5 || e - start > 20) { flush() }
            if words.isEmpty { start = s; speaker = word.speaker_id }
            end = e
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { words.append(text) }
        }
        flush()
        if result.isEmpty && !transcript.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw CLIError.runtime("ElevenLabs returned text without timed speech; retaining audio for retry.")
        }
        return result
    }

    static func transcribe(audio: URL, sessionDir: URL, stemName: String,
                           beforeUpload: () throws -> Void = {}) throws -> [Ingest.TranscriptSegment] {
        try beforeUpload()
        let output = sessionDir.appendingPathComponent(stemName + "_scribe_v2.json")
        // Only reuse a result produced after the source audio finished changing.
        if let cached = try? Data(contentsOf: output),
           let outputDate = try? output.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           let audioDate = try? audio.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           outputDate >= audioDate { return try segments(from: cached) }
        let boundary = "PersonalAssistant-\(UUID().uuidString)"
        let bodyURL = sessionDir.appendingPathComponent(".upload-\(UUID().uuidString).multipart")
        FileManager.default.createFile(atPath: bodyURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        defer { try? FileManager.default.removeItem(at: bodyURL) }
        let handle = try FileHandle(forWritingTo: bodyURL)
        func write(_ value: String) throws { try handle.write(contentsOf: Data(value.utf8)) }
        for (name, value) in [("model_id", "scribe_v2"), ("diarize", "true"), ("timestamps_granularity", "word"), ("tag_audio_events", "false")] {
            try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n")
        let input = try FileHandle(forReadingFrom: audio)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty { try handle.write(contentsOf: chunk) }
        try write("\r\n--\(boundary)--\r\n")
        try handle.close()
                let auth = try ElevenLabsConfig.credential()
        var request = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!)
        request.httpMethod = "POST"
        auth.authorize(&request)
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 1800
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 1800
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let done = DispatchSemaphore(value: 0)
        var responseData: Data?
        var responseCode = 0
        var failure: Error?
        let task = session.uploadTask(with: request, fromFile: bodyURL) { data, response, error in
            responseData = data; responseCode = (response as? HTTPURLResponse)?.statusCode ?? 0; failure = error
            done.signal()
        }
        // Recheck after preparing a potentially large multipart body, immediately
        // before any audio leaves the machine. The next stream checks again.
        try beforeUpload()
        task.resume()
        guard done.wait(timeout: .now() + 1805) == .success else { task.cancel(); throw CLIError.runtime("ElevenLabs transcription timed out; audio is saved and sync will retry.") }
        if let failure { throw failure }
        guard responseCode == 200, let data = responseData else {
            throw CLIError.runtime("ElevenLabs transcription HTTP \(responseCode). Check the ElevenLabs key, Scribe access and quota; audio is saved for retry.")
        }
        try beforeUpload()
        let segments = try segments(from: data)
        try beforeUpload()
        try data.write(to: output, options: .atomic)
        return segments
    }
}

enum ElevenLabsAuth: Equatable {
    case apiKey(String)

    func authorize(_ request: inout URLRequest) {
        switch self {
        case .apiKey(let key): request.setValue(key, forHTTPHeaderField: "xi-api-key")
        }
    }
}
