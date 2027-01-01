import AppKit
import CoreText
import Foundation
import Security
import Vision

enum OCREngine: String, CaseIterable, Identifiable, Sendable {
    case vision = "vision"
    case openAI = "openai"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .vision: "Apple Intelligence"
        case .openAI: "VLM"
        }
    }
}

enum VLMProviderPreset: String, CaseIterable, Identifiable, Sendable {
    case ollama, lmStudio, omlx, openAI, gemini, dashScope, openRouter, custom
    var id: String { rawValue }
    static let localPresets: [Self] = [.ollama, .lmStudio, .omlx]
    static let cloudPresets: [Self] = [.openAI, .gemini, .dashScope, .openRouter, .custom]
    var isLocal: Bool { Self.localPresets.contains(self) }
    var title: String {
        switch self {
        case .ollama: "Ollama"
        case .lmStudio: "LM Studio"
        case .omlx: "oMLX"
        case .openAI: "OpenAI"
        case .gemini: "Google Gemini"
        case .dashScope: "阿里百炼"
        case .openRouter: "OpenRouter"
        case .custom: "自定义兼容接口"
        }
    }
    var defaultBaseURL: String {
        switch self {
        case .ollama: "http://127.0.0.1:11434/v1"
        case .lmStudio: "http://127.0.0.1:1234/v1"
        case .omlx: "http://127.0.0.1:8000/v1"
        case .openAI: "https://api.openai.com/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta/openai"
        case .dashScope: "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .openRouter: "https://openrouter.ai/api/v1"
        case .custom: ""
        }
    }
    var suggestedModels: [String] {
        switch self {
        case .ollama: ["qwen2.5vl", "qwen2.5vl:7b", "gemma3:12b"]
        case .lmStudio: ["qwen2.5-vl-7b-instruct"]
        case .omlx: ["Qwen4-35B-A3B-NVFP4", "Qwen4-35B-A3B-oQ4e", "Qwen3.8-Flash-Next-NVFP4", "MiniCPM-o-4_5-nvfp4"]
        case .openAI: ["gpt-4o-mini", "gpt-4o", "gpt-4.1-mini"]
        case .gemini: ["gemini-2.5-flash", "gemini-2.5-pro"]
        case .dashScope: ["qwen-vl-max", "qwen2.5-vl-7b-instruct"]
        case .openRouter: ["google/gemini-2.5-flash", "openai/gpt-4o-mini"]
        case .custom: []
        }
    }
    static func infer(from baseURL: String) -> Self {
        let normalized = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        for preset in Self.allCases where preset != .custom {
            if normalized == preset.defaultBaseURL.lowercased() { return preset }
        }
        return .custom
    }
}

enum OCROverlayBehavior: String, CaseIterable, Identifiable, Sendable {
    case exitOverlay = "exit"
    case keepOverlay = "keep"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .exitOverlay: "直接退出截图"
        case .keepOverlay: "留在截图界面"
        }
    }
}

enum VLMThinkingEffort: String, CaseIterable, Identifiable, Sendable {
    case none = "none"
    case low = "low"
    case medium = "medium"
    case high = "high"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: "关闭"
        case .low: "低"
        case .medium: "中"
        case .high: "高"
        }
    }
}

struct OCRProviderConfig: Equatable, Sendable {
    var engine: OCREngine
    var baseURL: String
    var model: String
    var apiKey: String
    var thinkingEffort: VLMThinkingEffort
    var prompt: String

    static let defaultBaseURL = "http://127.0.0.1:11434/v1"
    static let defaultPrompt = "提取图片中的所有文字。忠实原文，保持原有语言、标点、代码与段落结构，不要添加任何解释、前缀、Markdown 代码块包裹或多余内容。如果图片中没有文字，返回空字符串。"
    static let systemDefault = OCRProviderConfig(
        engine: .vision,
        baseURL: defaultBaseURL,
        model: "",
        apiKey: "",
        thinkingEffort: .none,
        prompt: defaultPrompt
    )
}

enum OCRKeychain {
    private static let service = "com.indenscale.SnipCue.ocr"
    private static let account = "api-key"
    private static var enabled: Bool { Bundle.main.bundleIdentifier == "com.indenscale.SnipCue" }

    static func load() -> String {
        guard enabled else { return "" }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let key = String(data: data, encoding: .utf8) else { return "" }
        return key
    }

    static func save(_ key: String) {
        guard enabled else { return }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { delete(); return }
        let data = Data(trimmed.utf8)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        let attributes: [CFString: Any] = [kSecValueData: data]
        let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updated == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData] = data
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    static func delete() {
        guard enabled else { return }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Vision owns the on-device model. Keep request creation and inference on one
/// serial worker, away from AppKit; startup warmup uses no user screen content.
final class OCRService: @unchecked Sendable {
    static let shared = OCRService()
    private let queue = DispatchQueue(label: "com.indenscale.SnipCue.ocr", qos: .userInitiated)
    private var warmed = false
    private var lastWarmedAt: Date?
    private lazy var request = OCRService.makeRequest()
    private let performRequest: (CGImage, VNRecognizeTextRequest) throws -> String

    init(performRequest: @escaping (CGImage, VNRecognizeTextRequest) throws -> String = OCRService.visionRecognize) {
        self.performRequest = performRequest
    }
    private static func makeRequest() -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US", "zh-Hant"]
        request.automaticallyDetectsLanguage = false
        request.usesLanguageCorrection = true
        return request
    }

    func warmUp() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                defer { continuation.resume() }
                self.warmUpIfNeeded()
            }
        }
    }

    /// Re-warm Vision silently when entering a capture session if it has been
    /// idle long enough that macOS may have evicted the neural weights.
    func warmUpForSession(staleAfter: TimeInterval = 300) {
        queue.async {
            if self.warmed, let last = self.lastWarmedAt, Date().timeIntervalSince(last) < staleAfter {
                return
            }
            guard let image = Self.warmupImage() else { return }
            do {
                let text = try self.performWithRecovery(image)
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.warmed = true
                    self.lastWarmedAt = Date()
                }
            } catch { Self.log(error, phase: "session-warmup") }
        }
    }

    func recognize(_ image: CGImage) async throws -> String {
        try Task.checkCancellation()
        let text: String = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.warmUpIfNeeded()
                continuation.resume(with: Result {
                    let text = try self.performWithRecovery(image)
                    self.warmed = true
                    self.lastWarmedAt = Date()
                    return text
                })
            }
        }
        try Task.checkCancellation()
        return text
    }

    private func warmUpIfNeeded() {
        guard !warmed, let image = Self.warmupImage() else { return }
        do {
            let text = try performWithRecovery(image)
            warmed = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if warmed { lastWarmedAt = Date() }
        } catch { Self.log(error, phase: "warmup") }
    }

    private func performWithRecovery(_ image: CGImage) throws -> String {
        do { return try performRequest(image, request) }
        catch {
            if error is CancellationError { request = Self.makeRequest(); throw error }
            // A failed request may retain an unusable inference context. Never
            // reuse it for the recovery attempt or a later user selection.
            Self.log(error, phase: "request; retrying with fresh context")
            request = Self.makeRequest()
            do { return try performRequest(image, request) }
            catch {
                Self.log(error, phase: "recovery failed")
                request = Self.makeRequest(); warmed = false; lastWarmedAt = nil
                throw error
            }
        }
    }

    private static func log(_ error: Error, phase: String) {
        let failure = error as NSError
        // Deliberately omit pixels and recognized text from diagnostics.
        NSLog("OCR %@: domain=%@ code=%ld", phase, failure.domain, failure.code)
    }

    private static func visionRecognize(_ image: CGImage, request: VNRecognizeTextRequest) throws -> String {
        // Keep glyphs at their original scale on long captures. An overlap
        // gives Vision context; each line belongs to just one tile by centre.
        var lines: [String] = []
        for part in RecognitionTile.plan(width: image.width, height: image.height) {
            try autoreleasepool {
                guard let tile = image.cropping(to: part.rect) else { throw CocoaError(.fileReadCorruptFile) }
                try VNImageRequestHandler(cgImage: tile).perform([request])
                for item in request.results ?? [] {
                    let box = item.boundingBox
                    if part.owns(normalizedCenter: CGPoint(x: box.midX, y: 1 - box.midY)),
                       let text = item.topCandidates(1).first?.string { lines.append(text) }
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    static func warmupImage() -> CGImage? {
        guard let context = CGContext(data: nil, width: 640, height: 100, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 100))
        let font = CTFontCreateWithName("PingFangSC-Regular" as CFString, 32, nil)
        let text = NSAttributedString(string: "SnipCue 文字识别 123", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ])
        context.textPosition = CGPoint(x: 20, y: 35)
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        return context.makeImage()
    }
}

enum OpenAIVisionError: LocalizedError {
    case missingConfiguration(String)
    case invalidBaseURL
    case imageEncodingFailed
    case httpStatus(Int, String?)
    case emptyResponse

    var errorDescription: String? {
        switch self {
        case .missingConfiguration(let detail): detail
        case .invalidBaseURL: "接口地址格式不正确，请检查设置。"
        case .imageEncodingFailed: "无法编码截图内容。"
        case .httpStatus(let code, let detail):
            if let detail, !detail.isEmpty { "模型接口返回 \(code)：\(detail)" }
            else { "模型接口返回错误（HTTP \(code)）。" }
        case .emptyResponse: "模型未返回任何内容。"
        }
    }
}

enum OpenAIVisionOCR {
    static let defaultPrompt = OCRProviderConfig.defaultPrompt

    static func normalizedBaseURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty, let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
              url.host != nil else { return nil }
        return url
    }

    static func endpointURL(baseURL: String, path: String) -> URL? {
        guard let base = normalizedBaseURL(baseURL) else { return nil }
        return base.appendingPathComponent(path)
    }

    static func fetchModels(baseURL: String, apiKey: String) async throws -> [String] {
        guard let url = endpointURL(baseURL: baseURL, path: "models") else {
            throw OpenAIVisionError.invalidBaseURL
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw OpenAIVisionError.emptyResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw OpenAIVisionError.httpStatus(http.statusCode, parseErrorMessage(from: data))
        }
        struct ModelsResponse: Decodable {
            struct Item: Decodable {
                let id: String
                let model_type: String?
            }
            let data: [Item]?
        }
        let items = try JSONDecoder().decode(ModelsResponse.self, from: data).data ?? []
        let vlmItems = items.filter { $0.model_type?.lowercased() == "vlm" }
        let selected = vlmItems.isEmpty ? items : vlmItems
        return selected.map(\.id).sorted()
    }

    static func preferredDefaultModel(from models: [String]) -> String? {
        let keywords = ["qwen4-35b-a3b-nvfp4", "qwen4-35b-a3b-oq4", "qwen4-35b-a3b",
                        "qwen3.8-flash", "minicpm-o", "qwen3.5", "qwen2.5-vl", "qwen2.5vl", "gemini", "gpt-4o-mini"]
        for key in keywords {
            if let hit = models.first(where: { $0.lowercased().contains(key) }) { return hit }
        }
        return models.first
    }

    private static func isLoopbackHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    static func recognizeStreaming(_ image: CGImage, config: OCRProviderConfig,
                                   maxTokens: Int = 2048,
                                   onPartial: @escaping RecognitionUpdate) async throws -> String {
        try Task.checkCancellation()
        let model = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OpenAIVisionError.missingConfiguration("请先在设置中填写模型接口地址。")
        }
        guard !model.isEmpty else {
            throw OpenAIVisionError.missingConfiguration("请先在设置中填写或选择视觉模型名称。")
        }
        guard let url = endpointURL(baseURL: config.baseURL, path: "chat/completions") else {
            throw OpenAIVisionError.invalidBaseURL
        }
        guard let dataURL = encodeImageDataURL(image) else {
            throw OpenAIVisionError.imageEncodingFailed
        }

        let effectivePrompt = config.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? defaultPrompt : config.prompt

        var payload: [String: Any] = [
            "model": model,
            "temperature": 0,
            "max_tokens": maxTokens,
            "stream": true,
            "messages": [
                [
                    "role": "user",
                    "content": [
                        ["type": "text", "text": effectivePrompt],
                        ["type": "image_url", "image_url": ["url": dataURL]]
                    ]
                ]
            ]
        ]
        if isLoopbackHost(url) {
            let enableThinking = config.thinkingEffort != .none
            payload["chat_template_kwargs"] = ["enable_thinking": enableThinking]
            payload["enable_thinking"] = enableThinking
            if enableThinking {
                payload["reasoning_effort"] = config.thinkingEffort.rawValue
            }
        } else if config.thinkingEffort != .none {
            payload["reasoning_effort"] = config.thinkingEffort.rawValue
        }

        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream, application/json", forHTTPHeaderField: "Accept")
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw OpenAIVisionError.emptyResponse }
        if !(200..<300).contains(http.statusCode) {
            var errorBody = Data()
            for try await byte in bytes {
                errorBody.append(byte)
                if errorBody.count >= 4096 { break }
            }
            throw OpenAIVisionError.httpStatus(http.statusCode, parseErrorMessage(from: errorBody))
        }

        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if contentType.contains("application/json") && !contentType.contains("text/event-stream") {
            var body = Data()
            for try await byte in bytes { body.append(byte) }
            try Task.checkCancellation()
            let text = parseCompleteContent(from: body)
            await MainActor.run { onPartial(text) }
            return text
        }

        var accumulated = ""
        var rawFallback = ""
        for try await line in bytes.lines {
            try Task.checkCancellation()
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("data:") {
                let jsonText = trimmed.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
                if jsonText == "[DONE]" { break }
                if let piece = parseStreamDelta(from: Data(jsonText.utf8)), !piece.isEmpty {
                    accumulated += piece
                    let snapshot = accumulated
                    await MainActor.run { onPartial(snapshot) }
                }
            } else if accumulated.isEmpty {
                rawFallback += trimmed
            }
        }
        if accumulated.isEmpty, !rawFallback.isEmpty, let data = rawFallback.data(using: .utf8) {
            accumulated = parseCompleteContent(from: data)
            if !accumulated.isEmpty {
                let snapshot = accumulated
                await MainActor.run { onPartial(snapshot) }
            }
        }
        return accumulated
    }

    private static func encodeImageDataURL(_ image: CGImage) -> String? {
        let rep = NSBitmapImageRep(cgImage: image)
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return "data:image/png;base64,\(png.base64EncodedString())"
    }

    private static func parseStreamDelta(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first else { return nil }
        if let delta = first["delta"] as? [String: Any] {
            if let text = delta["content"] as? String { return text }
        }
        if let message = first["message"] as? [String: Any], let text = message["content"] as? String {
            return text
        }
        return nil
    }

    private static func parseCompleteContent(from data: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any] else { return "" }
        if let text = message["content"] as? String { return text }
        if let parts = message["content"] as? [[String: Any]] {
            return parts.compactMap { $0["text"] as? String }.joined()
        }
        return ""
    }

    private static func parseErrorMessage(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let error = obj["error"] as? [String: Any], let message = error["message"] as? String {
            return String(message.prefix(140))
        }
        if let message = obj["message"] as? String { return String(message.prefix(140)) }
        return nil
    }
}

typealias RecognitionUpdate = @MainActor @Sendable (String) -> Void
typealias RecognitionOperation = @MainActor (CGImage, @escaping RecognitionUpdate) async throws -> String

enum TextRecognitionService {
    @MainActor static func activeConfig() -> OCRProviderConfig {
        Preferences.shared.ocrConfig
    }

    static func recognize(_ image: CGImage) async throws -> String {
        let config = await MainActor.run { activeConfig() }
        switch config.engine {
        case .vision:
            return try await OCRService.shared.recognize(image)
        case .openAI:
            return try await OpenAIVisionOCR.recognizeStreaming(image, config: config) { _ in }
        }
    }

    @MainActor static func recognizeStreaming(_ image: CGImage, onPartial: @escaping RecognitionUpdate) async throws -> String {
        let config = activeConfig()
        switch config.engine {
        case .vision:
            return try await OCRService.shared.recognize(image)
        case .openAI:
            return try await OpenAIVisionOCR.recognizeStreaming(image, config: config, onPartial: onPartial)
        }
    }
}
