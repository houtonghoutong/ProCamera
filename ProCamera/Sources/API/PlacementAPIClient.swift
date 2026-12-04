import UIKit
import Foundation

// MARK: - Settings model
struct APIConfig {
    static let defaults = UserDefaults.standard

    static var baseURL: String {
        get { defaults.string(forKey: "api_base_url") ?? "https://api.openai.com/v1" }
        set { defaults.set(newValue, forKey: "api_base_url") }
    }
    static var modelName: String {
        get { defaults.string(forKey: "api_model") ?? "gpt-4o" }
        set { defaults.set(newValue, forKey: "api_model") }
    }
    static var useMock: Bool {
        get { defaults.bool(forKey: "api_use_mock") }
        set { defaults.set(newValue, forKey: "api_use_mock") }
    }
    static var apiKey: String {
        get { KeychainHelper.load(key: "api_key") ?? "" }
        set { KeychainHelper.save(key: "api_key", value: newValue) }
    }
}

// MARK: - Keychain helper
enum KeychainHelper {
    static func save(key: String, value: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecValueData as String:   data
        ]
        SecItemDelete(query as CFDictionary)
        SecItemAdd(query as CFDictionary, nil)
    }

    static func load(key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecReturnData as String:  true,
            kSecMatchLimit as String:  kSecMatchLimitOne
        ]
        var result: AnyObject?
        SecItemCopyMatching(query as CFDictionary, &result)
        guard let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - Placement API errors (carry human-readable context)
enum PlacementAPIError: LocalizedError {
    case imageEncodingFailed
    case httpError(Int, String)       // status code + server body snippet
    case networkError(String)
    case jsonParseError(String)       // includes raw snippet for debugging

    var errorDescription: String? {
        switch self {
        case .imageEncodingFailed:         return "图像编码失败"
        case .httpError(let code, let msg):
            let label = URLBuilder.httpErrorSuffix(code)
            return "HTTP \(code)\(label)：\(msg)"
        case .networkError(let msg):       return msg
        case .jsonParseError(let raw):     return "JSON解析失败: \(raw)"
        }
    }
}

// MARK: - API Client
final class PlacementAPIClient {

    static let shared = PlacementAPIClient()
    private init() {}

    private func mockResponse() -> PlacementResponse {
        PlacementResponse(box: [0.25, 0.10, 0.50, 0.80], pose: .fullBody,
                           reason: "黄金比例三分法构图")
    }

    // MARK: - Main entry — throws PlacementAPIError for specific failure reporting
    // `currentLens` is the id of the lens currently active ("0.5x"/"1x"/"2x"/"5x"),
    // passed into the prompt so the model only ever recommends from that same whitelist.
    func requestPlacement(image: UIImage, currentLens: String) async throws -> PlacementResponse {
        // Mock / no-key fast path
        if APIConfig.useMock || APIConfig.apiKey.isEmpty {
            try await Task.sleep(nanoseconds: 300_000_000)
            return mockResponse()
        }

        guard let imageData = image.jpegData(compressionQuality: 0.6) else {
            throw PlacementAPIError.imageEncodingFailed
        }
        let prompt = """
        你是一位专业摄影构图助手。当前使用的镜头是 \(currentLens)。请分析这张风景/场景照片，给出一个最佳的人像站位建议。
        严格以 JSON 格式返回，不要包含任何其他文字：
        {
          "box": [x, y, width, height],
          "pose": "full_body" | "half_body" | "seated",
          "recommended_lens": "0.5x" | "1x" | "2x" | "5x",
          "light_tip": "不超过15字的中文光线或背景建议",
          "reason": "不超过15字的中文构图理由"
        }
        坐标为 0~1 归一化比例（原点在左上角，x 向右，y 向下）。
        根据画面内容选择合适的站位，避免遮挡主要景物，遵循三分法或黄金比例。
        recommended_lens 只能从 ["0.5x", "1x", "2x", "5x"] 中选择，严禁发明其他倍率；如果当前镜头已经合适，就原样返回当前镜头。
        """
        let content = try await imageResponse(jpeg: imageData, prompt: prompt, maxTokens: 300)
        return try decodeResponse(PlacementResponse.self, from: content)
    }

    // MARK: - AI 风景取景
    // 复用同一视觉模型（enable_thinking: false，预览图 ≤768px），推荐焦段严格限定在白名单内。
    func requestLandscape(image: UIImage, currentLens: String, availableLenses: [String]) async throws -> LandscapeResponse {
        let candidates = LandscapeLens.whitelist.filter { availableLenses.isEmpty || availableLenses.contains($0) }
        if APIConfig.useMock || APIConfig.apiKey.isEmpty {
            try await Task.sleep(nanoseconds: 300_000_000)
            return mockLandscape(currentLens: currentLens, candidates: candidates)
        }

        guard let imageData = image.jpegData(compressionQuality: 0.6) else {
            throw PlacementAPIError.imageEncodingFailed
        }
        let lensList = candidates.map { "\"\($0)\"" }.joined(separator: ", ")
        let prompt = """
        你是一位专业风光摄影师。当前使用的焦段是 \(currentLens)。请分析这张取景画面，判断最适合的焦段与构图方式。
        严格以 JSON 格式返回，不要包含任何其他文字：
        {
          "recommended_lens": "0.5x" | "1x" | "2x" | "5x",
          "composition_grid": "thirds" | "center" | "diagonal" | "none",
          "move_tip": "不超过15字的机位或角度调整建议",
          "reason": "不超过15字的焦段与构图理由"
        }
        recommended_lens 只能从 [\(lensList)] 中选择，严禁发明其他倍率；广阔场景、强前景用 0.5x，
        压缩远景层次、提取局部用 2x 或 5x。如果当前焦段已经合适，就原样返回 \(currentLens)。
        composition_grid：地平线或主体适合三分法用 thirds，对称或居中主体用 center，有明显斜线引导用 diagonal，否则 none。
        """
        let content = try await imageResponse(jpeg: imageData, prompt: prompt, maxTokens: 200)
        return try decodeResponse(LandscapeResponse.self, from: content)
    }

    /// 本地 Mock：模拟一次切镜，便于离线体验自动切镜与撤销。
    private func mockLandscape(currentLens: String, candidates: [String]) -> LandscapeResponse {
        let lens: String?
        let reason: String
        if currentLens != "5x", candidates.contains("5x") {
            lens = "5x"; reason = "压缩远山层次（Mock）"
        } else if currentLens != "0.5x", candidates.contains("0.5x") {
            lens = "0.5x"; reason = "收纳更多前景（Mock）"
        } else {
            lens = candidates.first { $0 != currentLens } ?? currentLens
            reason = "换个视角试试（Mock）"
        }
        return LandscapeResponse(recommendedLens: lens, compositionGrid: .thirds,
                                 moveTip: "压低机位，地平线放下三分线", reason: reason)
    }

    // MARK: - AI 智能调参（带个性化审美上下文）
    func requestRetouchTuning(jpeg: Data, context: RetouchAIContext) async throws -> RetouchTuning {
        if APIConfig.useMock {
            return try decodeResponse(RetouchTuning.self, from: mockTuning(context: context))
        }
        guard !APIConfig.apiKey.isEmpty else { throw PlacementAPIError.networkError("请先在设置中填写 API Key。") }
        var prompt = """
        你是摄影调色顾问。分析照片光线和气氛，只返回用于本地处理的 JSON 参数。
        保护肤色和高光，只建议曝光与调色，不改变五官、人物形态或画面内容。
        JSON 字段：style（natural、film 或 cinematic），exposure（-0.5 至 0.5 EV），
        subject_ev（0 至 0.6 EV），background_ev（-0.5 至 0.2 EV），warmth（-15 至 15 的调色值），
        contrast（-10 至 15 的对比度值），reason（15 字以内简体中文的修图思路）。所有数值必须为 JSON 数字。
        曝光参数为全局及局部偏移；建议轻微调节，日光不要无故变暖。无人物时 subject_ev 返回 0。
        """
        prompt += "\n\n【场景模式】\(context.mode.promptName)。"
        switch context.mode {
        case .portrait:
            prompt += "以人物为主体，优先保证肤色干净、面部亮度合适，subject_ev 与 background_ev 用于区分人物与背景。"
        case .landscape:
            prompt += "以风景/静物为主体，重点调整全局曝光、对比度与色温；画面中没有明确人物主体时 subject_ev 返回 0。"
        }
        if let preference = context.preference {
            prompt += "\n\n【用户的\(context.mode.promptName)审美偏好】\(preference)\n请在不违背当前画面真实光线的前提下尽量贴合这份偏好。"
        }
        if !context.history.isEmpty {
            let lines = context.history.enumerated().map { "\($0.offset + 1). \($0.element.promptJSON)" }
            prompt += """


            【用户近期保存的同类成片参数（最新在前）】
            \(lines.joined(separator: "\n"))
            这些只代表用户的审美倾向，拍摄时的光线与当前照片不同。必须结合当前画面实际的明暗、反差与色温动态换算，不可照搬数值。
            """
        }
        let content = try await imageResponse(jpeg: jpeg, prompt: prompt, maxTokens: 220)
        return try decodeResponse(RetouchTuning.self, from: content)
    }

    /// 本地 Mock：按场景给出不同参数，并向记忆库里的历史倾向靠拢一半，方便离线验证"越用越懂你"。
    private func mockTuning(context: RetouchAIContext) -> String {
        var values: [String: Double]
        var style: String
        switch context.mode {
        case .portrait:
            style = "natural"
            values = ["exposure": 0.06, "subject_ev": 0.25, "background_ev": -0.08, "warmth": 2, "contrast": 1]
        case .landscape:
            style = "natural"
            values = ["exposure": 0.0, "subject_ev": 0, "background_ev": -0.05, "warmth": -2, "contrast": 6]
        }
        if !context.history.isEmpty {
            let count = Double(context.history.count)
            func average(_ value: (RetouchMemoryRecord) -> Double) -> Double {
                context.history.map(value).reduce(0, +) / count
            }
            let history: [String: Double] = [
                "exposure": average(\.exposure), "subject_ev": average(\.subjectEV),
                "background_ev": average(\.backgroundEV), "warmth": average(\.warmth), "contrast": average(\.contrast)
            ]
            for (key, value) in history { values[key] = ((values[key] ?? 0) + value) / 2 }
            if let latest = context.history.first?.style, ["natural", "film", "cinematic"].contains(latest) {
                style = latest
            }
        }
        let reason = context.history.isEmpty ? "本地模拟调参" : "模拟·参考\(context.history.count)条记忆"
        func number(_ key: String) -> String { String(format: "%.3f", values[key] ?? 0) }
        return "{\"style\":\"\(style)\",\"exposure\":\(number("exposure")),\"subject_ev\":\(number("subject_ev")),"
            + "\"background_ev\":\(number("background_ev")),\"warmth\":\(number("warmth")),"
            + "\"contrast\":\(number("contrast")),\"reason\":\"\(reason)\"}"
    }

    private func imageResponse(jpeg: Data, prompt: String, maxTokens: Int) async throws -> String {
        let base64 = jpeg.base64EncodedString()
        let body: [String: Any] = [
            "model": APIConfig.modelName,
            "max_tokens": maxTokens,
            "enable_thinking": false,
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "text", "text": prompt],
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(base64)"]]
                ]
            ]]
        ]

        // Build URL robustly via URLBuilder (handles trailing slash / full path)
        let url = URLBuilder.chatCompletionsURL(base: APIConfig.baseURL)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(APIConfig.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 20
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        // Network call
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let urlErr as URLError {
            throw PlacementAPIError.networkError(URLBuilder.networkErrorMessage(from: urlErr))
        }

        // HTTP status check
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let snippet = String(data: data, encoding: .utf8).map { String($0.prefix(200)) } ?? ""
            throw PlacementAPIError.httpError(http.statusCode, snippet)
        }

        // Parse OpenAI / Gemini-compatible response envelope
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let content = message["content"] as? String else {
            let raw = String(data: data, encoding: .utf8).map { String($0.prefix(100)) } ?? "(empty)"
            throw PlacementAPIError.jsonParseError(raw)
        }

        return content
    }

    private func decodeResponse<T: Decodable>(_ type: T.Type, from text: String) throws -> T {
        // Inclusive indices work for plain JSON and for replies wrapped in Markdown fences.
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start <= end,
              let result = try? JSONDecoder().decode(type, from: Data(text[start...end].utf8)) else {
            throw PlacementAPIError.jsonParseError(String(text.prefix(100)))
        }
        return result
    }
}
