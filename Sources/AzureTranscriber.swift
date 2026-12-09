import AVFoundation
import Foundation
import Security

struct AzureCredentials: Equatable {
    var key: String
    var resource: String
}

enum AzureCredentialStore {
    private static let service = "site.xilong.apple.echodeck.azure"
    private static let account = "speech-key"
    private static let resourceDefaultsKey = "azure.resource"

    static func load() -> AzureCredentials? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty,
              let resource = UserDefaults.standard.string(forKey: resourceDefaultsKey), !resource.isEmpty
        else { return nil }
        return AzureCredentials(key: key, resource: resource)
    }

    @discardableResult
    static func save(_ c: AzureCredentials) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(c.key.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { return false }
        UserDefaults.standard.set(c.resource, forKey: resourceDefaultsKey)
        return true
    }

    static func clear() {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        UserDefaults.standard.removeObject(forKey: resourceDefaultsKey)
    }

    static func normalizedResource(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.contains("://"), let host = URL(string: t)?.host {
            return host.split(separator: ".").first.map(String.init) ?? t
        }
        return t.split(separator: ".").first.map(String.init) ?? t
    }
}

enum AzureTranscriptionError: LocalizedError {
    case rejected
    case http(Int, String)
    case network(String)
    case noSpeech
    case unreadable
    case encoding(String)

    var errorDescription: String? {
        switch self {
        case .rejected: return "Azure rejected the key or resource name. Check your Azure credentials."
        case .http(let code, let detail): return "Transcription failed (HTTP \(code)). \(detail)"
        case .network(let why): return "Transcription request could not be sent: \(why)"
        case .noSpeech: return "No speech was recognized in this audio"
        case .unreadable: return "Azure returned a response that could not be read"
        case .encoding(let why): return "Couldn't prepare the audio for upload: \(why)"
        }
    }
}

/// Azure Fast Transcription (same API as Tuner): uploads the whole file, returns word-level timings.
enum AzureTranscriber {
    static let apiVersion = "2025-10-15"
    static let locales = ["ja-JP", "en-US"]
    private static let directTypes: [String: String] = [
        "wav": "audio/wav", "mp3": "audio/mpeg", "flac": "audio/flac", "ogg": "audio/ogg", "opus": "audio/ogg",
    ]

    static func transcribe(fileURL: URL, credentials: AzureCredentials) async throws -> Transcript {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("echodeck-upload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let ext = fileURL.pathExtension.lowercased()
        var audioURL = fileURL
        var mime = directTypes[ext]
        if mime == nil {
            let wav = tmp.appendingPathComponent("audio.wav")
            do { try convertToWav16k(fileURL, to: wav) } catch {
                throw AzureTranscriptionError.encoding(error.localizedDescription)
            }
            audioURL = wav
            mime = "audio/wav"
        }

        let boundary = "echodeck-\(UUID().uuidString)"
        let bodyURL = tmp.appendingPathComponent("body")
        let size = try writeMultipart(audio: audioURL, mime: mime ?? "application/octet-stream",
                                      boundary: boundary, to: bodyURL)

        // Timeout: 180 s + 1 s per 25 KB (same as Tuner)
        let resource = AzureCredentialStore.normalizedResource(credentials.resource)
        guard let url = URL(string: "https://\(resource).cognitiveservices.azure.com/speechtotext/transcriptions:transcribe?api-version=\(apiVersion)") else {
            throw AzureTranscriptionError.rejected
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(credentials.key, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let seconds = 180 + Double(size) / 25_000
        req.timeoutInterval = seconds
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = seconds
        let session = URLSession(configuration: config)

        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.upload(for: req, fromFile: bodyURL)
        } catch {
            throw AzureTranscriptionError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw AzureTranscriptionError.unreadable }
        if http.statusCode == 401 || http.statusCode == 403 || http.statusCode == 404 { throw AzureTranscriptionError.rejected }
        guard (200..<300).contains(http.statusCode) else {
            let detail = String(data: data.prefix(300), encoding: .utf8) ?? ""
            throw AzureTranscriptionError.http(http.statusCode, detail)
        }
        guard let transcript = TranscriptParser.parse(data) else { throw AzureTranscriptionError.unreadable }
        return transcript
    }

    // MARK: Request body

    static func writeMultipart(audio: URL, mime: String, boundary: String, to dest: URL) throws -> Int {
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let out = try FileHandle(forWritingTo: dest)
        defer { try? out.close() }
        func put(_ s: String) throws { try out.write(contentsOf: Data(s.utf8)) }

        let definition = try JSONSerialization.data(withJSONObject: ["locales": locales])
        try put("--\(boundary)\r\nContent-Disposition: form-data; name=\"definition\"\r\nContent-Type: application/json\r\n\r\n")
        try out.write(contentsOf: definition)
        try put("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"\(audio.lastPathComponent.replacingOccurrences(of: "\"", with: ""))\"\r\nContent-Type: \(mime)\r\n\r\n")
        let input = try FileHandle(forReadingFrom: audio)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            try out.write(contentsOf: chunk)
        }
        try put("\r\n--\(boundary)--\r\n")
        return Int(try out.offset())
    }

    // MARK: Transcoding

    static func convertToWav16k(_ src: URL, to dst: URL) throws {
        let inFile = try AVAudioFile(forReading: src)
        guard let outFmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let conv = AVAudioConverter(from: inFile.processingFormat, to: outFmt) else {
            throw NSError(domain: "EchoDeck", code: 1, userInfo: [NSLocalizedDescriptionKey: "unsupported audio format"])
        }
        let outFile = try AVAudioFile(forWriting: dst, settings: outFmt.settings,
                                      commonFormat: .pcmFormatInt16, interleaved: true)
        let chunk: AVAudioFrameCount = 32_768
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFile.processingFormat, frameCapacity: chunk),
              let outBuf = AVAudioPCMBuffer(
                pcmFormat: outFmt,
                frameCapacity: AVAudioFrameCount(Double(chunk) * 16_000 / inFile.processingFormat.sampleRate) + 4096)
        else { throw NSError(domain: "EchoDeck", code: 2, userInfo: [NSLocalizedDescriptionKey: "out of memory"]) }

        var finished = false
        while true {
            var error: NSError?
            let status = conv.convert(to: outBuf, error: &error) { _, inputStatus in
                if finished { inputStatus.pointee = .endOfStream; return nil }
                do { try inFile.read(into: inBuf) } catch { finished = true; inputStatus.pointee = .endOfStream; return nil }
                if inBuf.frameLength == 0 { finished = true; inputStatus.pointee = .endOfStream; return nil }
                inputStatus.pointee = .haveData
                return inBuf
            }
            if let error { throw error }
            if outBuf.frameLength > 0 { try outFile.write(from: outBuf) }
            if status == .endOfStream || status == .error { break }
        }
    }
}
