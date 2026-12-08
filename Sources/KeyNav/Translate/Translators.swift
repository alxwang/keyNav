import Foundation
import Security

/// Which translator handles a piece of text.
enum TranslationRoute: Equatable {
    case dictionary   // a single word
    case phrase       // a few words: free web translation
    case ai           // a sentence or paragraph: OpenAI
}

enum TextClassifier {
    static func isChinese(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
    }

    private static let sentencePunctuation = CharacterSet(charactersIn: ".!?;:。！？；：…\n")
    private static let chinesePunctuation = CharacterSet(charactersIn: "，、,。！？；：…\n")

    static func route(_ text: String) -> TranslationRoute {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isChinese(t) {
            let han = t.unicodeScalars.filter { (0x3400...0x9FFF).contains($0.value) }.count
            let hasPunct = t.unicodeScalars.contains { chinesePunctuation.contains($0) }
            if han <= 4, !hasPunct, !t.contains(" ") { return .dictionary }
            if t.count <= 12, !hasPunct { return .phrase }
            return .ai
        }
        let words = t.split(whereSeparator: { $0.isWhitespace })
        if words.count <= 1 { return .dictionary }
        // Ignore one trailing mark ("good morning!") but not punctuation inside the text.
        let body = t.unicodeScalars.dropLast()
        let hasSentencePunct = body.contains { sentencePunctuation.contains($0) }
        if words.count <= 6, !hasSentencePunct { return .phrase }
        return .ai
    }

    /// Chinese goes to English; everything else to Simplified Chinese.
    static func target(for text: String) -> (code: String, name: String) {
        isChinese(text) ? ("en", "English") : ("zh-CN", "Simplified Chinese")
    }
}

enum TranslateError: LocalizedError {
    case service(String)
    case noKey

    var errorDescription: String? {
        switch self {
        case .service(let m): m
        case .noKey: "No OpenAI API key. Add one in Settings → Translate."
        }
    }
}

/// Free web translation without a key: Google's public web endpoint, with MyMemory as a backup.
enum FreeTranslator {
    static func translate(_ text: String, target: String) async throws -> (text: String, service: String) {
        do {
            return (try await google(text, target: target), "Google Translate")
        } catch {
            log.error("google translate failed: \(error.localizedDescription, privacy: .public)")
            return (try await myMemory(text, target: target), "MyMemory")
        }
    }

    private static func google(_ text: String, target: String) async throws -> String {
        var c = URLComponents(string: "https://translate.googleapis.com/translate_a/single")!
        c.queryItems = [
            .init(name: "client", value: "gtx"), .init(name: "sl", value: "auto"),
            .init(name: "tl", value: target), .init(name: "dt", value: "t"), .init(name: "q", value: text),
        ]
        var req = URLRequest(url: c.url!, timeoutInterval: 8)
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [Any],
              let segments = json.first as? [Any] else { throw TranslateError.service("Google Translate: unexpected reply") }
        let out = segments.compactMap { ($0 as? [Any])?.first as? String }.joined()
        guard !out.isEmpty else { throw TranslateError.service("Google Translate: empty reply") }
        return out
    }

    private static func myMemory(_ text: String, target: String) async throws -> String {
        let source = TextClassifier.isChinese(text) ? "zh-CN" : "en"
        var c = URLComponents(string: "https://api.mymemory.translated.net/get")!
        c.queryItems = [.init(name: "q", value: text), .init(name: "langpair", value: "\(source)|\(target)")]
        let (data, _) = try await URLSession.shared.data(for: URLRequest(url: c.url!, timeoutInterval: 8))
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rd = json["responseData"] as? [String: Any],
              let out = rd["translatedText"] as? String, !out.isEmpty
        else { throw TranslateError.service("MyMemory: unexpected reply") }
        return out
    }
}

/// OpenAI Chat Completions, streamed.
enum OpenAITranslator {
    /// Reasoning models think before answering; translation needs none of that, so ask for the
    /// least effort the model accepts. Values differ by model, so try them in order and remember.
    static let effortLadder = ["none", "minimal", "low"]
    @MainActor private static var acceptedEffort: [String: String?] = [:]

    static func isReasoningModel(_ model: String) -> Bool {
        let m = model.lowercased()
        if m.contains("chat") { return false }   // gpt-5-chat-latest etc. don't reason
        return m.hasPrefix("gpt-5") || m.range(of: #"^o\d"#, options: .regularExpression) != nil
    }

    /// Opens the TLS connection ahead of time so the real request starts faster.
    static func warmUp() {
        var req = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!, timeoutInterval: 5)
        req.httpMethod = "HEAD"
        URLSession.shared.dataTask(with: req).resume()
    }

    private struct UnsupportedEffort: Error {}

    @MainActor
    static func translate(_ text: String, targetName: String, model: String, key: String,
                          onText: @escaping @MainActor (String) -> Void) async throws {
        let efforts: [String?]
        if !isReasoningModel(model) {
            efforts = [nil]
        } else if let known = acceptedEffort[model] {
            efforts = [known]
        } else {
            efforts = effortLadder.map { Optional($0) } + [nil]
        }
        for (i, effort) in efforts.enumerated() {
            do {
                try await request(text, targetName: targetName, model: model, key: key, effort: effort, onText: onText)
                acceptedEffort[model] = .some(effort)
                return
            } catch is UnsupportedEffort where i < efforts.count - 1 {
                log.notice("openai: \(model, privacy: .public) rejects reasoning_effort=\(effort ?? "-", privacy: .public)")
            }
        }
    }

    @MainActor
    private static func request(_ text: String, targetName: String, model: String, key: String, effort: String?,
                                onText: @escaping @MainActor (String) -> Void) async throws {
        var req = URLRequest(url: URL(string: "https://api.openai.com/v1/chat/completions")!, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let system = """
        You are a translator. Translate the user's text into \(targetName). \
        If it is already in \(targetName), translate it into English instead. \
        Keep the meaning, tone and line breaks. Reply with the translation only, no notes.
        """
        var body: [String: Any] = [
            "model": model,
            "stream": true,
            "messages": [["role": "system", "content": system], ["role": "user", "content": text]],
        ]
        if let effort { body["reasoning_effort"] = effort }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let started = Date()
        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            var raw = Data()
            for try await b in bytes { raw.append(b); if raw.count > 8192 { break } }
            let err = ((try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]).flatMap { $0["error"] as? [String: Any] }
            let message = err?["message"] as? String
            if status == 400, effort != nil,
               (err?["param"] as? String) == "reasoning_effort" || (message ?? "").contains("reasoning_effort") {
                throw UnsupportedEffort()
            }
            throw TranslateError.service("OpenAI (\(status)): \(message ?? String(decoding: raw, as: UTF8.self))")
        }
        var result = ""
        var firstToken: TimeInterval?
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                  let choice = (json["choices"] as? [[String: Any]])?.first,
                  let delta = choice["delta"] as? [String: Any],
                  let piece = delta["content"] as? String, !piece.isEmpty else { continue }
            if firstToken == nil { firstToken = Date().timeIntervalSince(started) }
            result += piece
            onText(result)
        }
        let total = Date().timeIntervalSince(started)
        log.notice("openai \(model, privacy: .public) effort=\(effort ?? "-", privacy: .public) first=\(String(format: "%.2f", firstToken ?? -1), privacy: .public)s total=\(String(format: "%.2f", total), privacy: .public)s")
    }
}

extension OpenAITranslator {
    /// Model ids the key can use for chat, newest-looking first. Drops embedding, audio, image,
    /// moderation and other non-chat models.
    static func listModels(key: String) async throws -> [String] {
        var req = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!, timeoutInterval: 15)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200, let list = json?["data"] as? [[String: Any]] else {
            let message = (json?["error"] as? [String: Any])?["message"] as? String
            throw TranslateError.service("OpenAI (\(status)): \(message ?? "couldn't list models")")
        }
        return list.compactMap { m -> (String, Double)? in
            guard let id = m["id"] as? String, isChatModel(id) else { return nil }
            return (id, (m["created"] as? Double) ?? 0)
        }
        .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
        .map(\.0)
    }

    static func isChatModel(_ id: String) -> Bool {
        let lower = id.lowercased()
        guard lower.hasPrefix("gpt-") || lower.hasPrefix("chatgpt-") || lower.range(of: #"^o\d"#, options: .regularExpression) != nil
        else { return false }
        let excluded = ["embedding", "tts", "whisper", "dall-e", "image", "audio", "realtime", "transcribe",
                        "search", "moderation", "instruct", "codex", "computer-use", "deep-research"]
        return !excluded.contains { lower.contains($0) }
    }
}

/// Generic-password items in the login keychain.
enum Keychain {
    private static let service = "com.keynav.app"

    static func get(_ account: String) -> String? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    @discardableResult
    static func set(_ account: String, _ value: String?) -> Bool {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(q as CFDictionary)
        guard let value, !value.isEmpty else { return true }
        var add = q
        add[kSecValueData as String] = Data(value.utf8)
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static let openAIAccount = "openai-api-key"
}
