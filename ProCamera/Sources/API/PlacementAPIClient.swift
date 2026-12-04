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

    func requestRetouchTuning(jpeg: Data) async throws -> RetouchTuning {
        if APIConfig.useMock {
            let fixture = #"{"style":"natural","exposure":0.06,"subject_ev":0.25,"background_ev":-0.08,"warmth":2,"contrast":1,"reason":"本地模拟调参"}"#
            return try decodeResponse(RetouchTuning.self, from: fixture)
        }
        guard !APIConfig.apiKey.isEmpty else { throw PlacementAPIError.networkError("请先在设置中填写 API Key。") }
        let prompt = """
        你是摄影调色顾问。分析照片光线和气氛，只返回用于本地处理的 JSON 参数。
        保护肤色和高光，只建议曝光与调色，不改变五官、人物形态或画面内容。
        JSON 字段：style（natural、film 或 cinematic），exposure（-0.5 至 0.5 EV），
        subject_ev（0 至 0.6 EV），background_ev（-0.5 至 0.2 EV），warmth（-15 至 15 的调色值），
        contrast（-10 至 15 的对比度值），reason（15 字以内简体中文）。所有数值必须为 JSON 数字。
        曝光参数为全局及局部偏移；建议轻微调节，日光不要无故变暖。无人物时 subject_ev 返回 0。
        """
        let content = try await imageResponse(jpeg: jpeg, prompt: prompt, maxTokens: 220)
        return try decodeResponse(RetouchTuning.self, from: content)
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
