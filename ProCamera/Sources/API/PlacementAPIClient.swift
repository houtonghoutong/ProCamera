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

    /// 「AI 智能调参」的系统指令：先给 AI 克制权，再让它看图。
    /// 放在 system 消息里，用户自己填的审美偏好和历史记录（user 消息）都不能把它带偏。
    private static let retouchSystemPrompt = """
    当前照片由 iPhone 16 Pro Max 拍摄，原片已具备良好的曝光和 HDR。严禁为了修图而强行大幅调整参数。\
    如果原片曝光和肤色已经正常，请将大部分参数保持为 0，只针对真正存在的缺陷（如明显逆光、发灰、偏色）\
    做极轻微的微调（幅度控制在 ±0.15 以内）。绝对禁止把人脸提亮到惨白或丢失皮肤质感。
    """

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
        return try decodeScene(content, whitelist: candidates)
    }

    // MARK: - AI 美食取景
    // 复用同一视觉模型（enable_thinking: false，预览图 ≤768px）。焦段只在 1x / 2x 之间选，
    // 重点给出拍摄角度建议。
    func requestFood(image: UIImage, currentLens: String, availableLenses: [String]) async throws -> LandscapeResponse {
        let candidates = FoodLens.whitelist.filter { availableLenses.isEmpty || availableLenses.contains($0) }
        if APIConfig.useMock || APIConfig.apiKey.isEmpty {
            try await Task.sleep(nanoseconds: 300_000_000)
            return mockFood(currentLens: currentLens, candidates: candidates)
        }

        guard let imageData = image.jpegData(compressionQuality: 0.6) else {
            throw PlacementAPIError.imageEncodingFailed
        }
        let lensList = candidates.map { "\"\($0)\"" }.joined(separator: ", ")
        let prompt = """
        你是一位专业美食摄影师。当前使用的焦段是 \(currentLens)。请分析这张取景画面，判断最适合的焦段与拍摄角度。
        严格以 JSON 格式返回，不要包含任何其他文字：
        {
          "recommended_lens": "1x" | "2x",
          "composition_grid": "thirds" | "center" | "diagonal" | "none",
          "move_tip": "不超过18字的拍摄角度建议",
          "reason": "不超过15字的焦段与构图理由"
        }
        recommended_lens 只能从 [\(lensList)] 中选择，严禁发明其他倍率。优先用 2x 虚化杂乱桌面、突出食物主体；
        只有整桌菜品需要完整收纳时才用 1x；绝不使用 0.5x 广角，以免食物边缘畸变。如果当前焦段已经合适，就原样返回当前镜头。
        move_tip 重点给出拍摄角度建议，例如"建议 45° 侧俯拍突出层次"或"90° 垂直俯拍居中对齐"，不要写无关内容。
        composition_grid：单个菜品居中用 center，多个菜品或桌面摆盘用 thirds，有斜线引导用 diagonal，否则 none。
        """
        let content = try await imageResponse(jpeg: imageData, prompt: prompt, maxTokens: 200)
        return try decodeScene(content, whitelist: candidates)
    }

    /// 解析取景建议；模型给出的焦段不在当前模式的白名单里时直接丢弃，其余字段照常返回。
    private func decodeScene(_ text: String, whitelist: [String]) throws -> LandscapeResponse {
        let response = try decodeResponse(LandscapeResponse.self, from: text)
        guard let lens = response.recommendedLens, !whitelist.contains(lens) else { return response }
        return LandscapeResponse(recommendedLens: nil, compositionGrid: response.compositionGrid,
                                 moveTip: response.moveTip, reason: response.reason)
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

    /// 本地 Mock：美食模式优先 2×（虚化杂乱桌面、避免广角畸变），并给出一条角度建议。
    private func mockFood(currentLens: String, candidates: [String]) -> LandscapeResponse {
        let lens = candidates.contains("2x") ? "2x" : (candidates.first ?? "1x")
        let alreadyThere = lens == currentLens
        return LandscapeResponse(
            recommendedLens: lens,
            compositionGrid: alreadyThere ? .center : .thirds,
            moveTip: alreadyThere ? "90° 垂直俯拍居中对齐" : "建议 45° 侧俯拍突出层次",
            reason: alreadyThere ? "2× 已是最佳焦段（Mock）" : "2× 虚化杂乱桌面（Mock）")
    }

    // MARK: - AI 智能调参（带个性化审美上下文）
    // 返回值会直接填进精修页的微调滑块，字段名与 RetouchParameter.rawValue 一致。
    func requestRetouchTuning(jpeg: Data, context: RetouchAIContext) async throws -> RetouchTuning {
        if APIConfig.useMock {
            return try decodeResponse(RetouchTuning.self, from: mockTuning(context: context))
        }
        guard !APIConfig.apiKey.isEmpty else { throw PlacementAPIError.networkError("请先在设置中填写 API Key。") }
        var prompt = """
        你是摄影调色顾问。分析照片光线和气氛，只返回用于本地处理的 JSON 参数。
        保护肤色和高光，只建议曝光与调色，不改变五官、人物形态或画面内容。
        JSON 字段：style（natural、film 或 cinematic），reason（15 字以内简体中文的修图思路），
        以及下列数值参数。所有数值必须为 JSON 数字，未建议调整的参数不要输出该字段：
        exposure（-0.25 至 +0.20，单位 EV）、subject_ev（0 至 +0.18，单位 EV）、background_ev（-1 至 1，单位 EV，不低于 -0.25）；
        highlights、shadows、contrast、black_point、tint、vibrance、saturation、sharpness、clarity、vignette（-1 至 1）；
        warmth（-0.08 至 +0.08）；grain（0 至 1）。
        所有参数都是相对原图的偏移，0 表示不调整。原片没有问题时只返回 style 和 reason，不要为了凑数而调整。
        不要同时大幅提高饱和度与对比度，优先用 vibrance 提色；日光不要无故变暖。
        """
        if context.isRAW {
            prompt += """

            本次照片为 Apple ProRAW，可额外输出 luminance_nr、color_nr、raw_boost（0 至 1），
            分别对应 RAW 亮度降噪、RAW 色彩降噪和局部动态范围；非 RAW 照片不要输出这三个字段。
            """
        }
        prompt += "\n\n【场景模式】\(context.mode.promptName)。"
        switch context.mode {
        case .portrait:
            prompt += "以人物为主体，优先保证肤色真实、面部亮度合适，subject_ev 与 background_ev 用于区分人物与背景。"
        case .landscape:
            prompt += "以风景/静物为主体，重点调整全局曝光、对比度与色温；画面中没有明确人物主体时 subject_ev 与 background_ev 返回 0。"
        case .food:
            prompt += "以食物为主体，优先保证色泽温暖诱人、高光柔和不过曝、食物纹理清晰；画面中没有明确人物主体时 subject_ev 与 background_ev 返回 0。"
        }
        if let preference = context.preference {
            prompt += "\n\n【用户的\(context.mode.promptName)审美偏好】\(preference)\n请在不违背当前画面真实光线和系统指令的前提下尽量贴合这份偏好。"
        }
        if !context.history.isEmpty {
            let lines = context.history.enumerated().map { "\($0.offset + 1). \($0.element.promptJSON)" }
            prompt += """


            【用户近期保存的同类成片完整微调参数（最新在前）】
            \(lines.joined(separator: "\n"))
            adjustments 是用户亲手微调后最终保留的非零参数（键名与上面的字段一致），intensity 是基础风格的强度。
            这些数值可能超出上面的范围，只用来判断用户的偏好方向。
            这些只代表用户的调色习惯，拍摄时的光线与当前照片不同。必须结合当前画面实际的明暗、反差与色温动态换算，不可照搬数值。
            """
        }
        let content = try await imageResponse(jpeg: jpeg, prompt: prompt, maxTokens: 360,
                                              system: Self.retouchSystemPrompt)
        return try decodeResponse(RetouchTuning.self, from: content)
    }

    /// 本地 Mock：按场景给出不同参数，并向记忆库里的历史倾向靠拢一半，方便离线验证"越用越懂你"。
    private func mockTuning(context: RetouchAIContext) -> String {
        var values: [String: Double]
        var style: String
        switch context.mode {
        case .portrait:
            style = "natural"
            values = ["exposure": 0.04, "subject_ev": 0.10, "background_ev": -0.06, "warmth": 0.05,
                      "contrast": 0.03, "highlights": -0.08, "shadows": 0.05, "vibrance": 0.05]
        case .landscape:
            style = "natural"
            values = ["exposure": 0.0, "subject_ev": 0, "background_ev": 0, "warmth": -0.05,
                      "contrast": 0.10, "highlights": -0.12, "shadows": 0.08, "vibrance": 0.10,
                      "clarity": 0.08, "vignette": 0.06]
        case .food:
            style = "natural"
            values = ["exposure": 0.03, "warmth": 0.07, "vibrance": 0.10, "highlights": -0.10,
                      "shadows": 0.08, "sharpness": 0.10, "clarity": 0.06]
        }
        if context.isRAW {
            values["luminance_nr"] = 0.3
            values["color_nr"] = 0.3
            values["raw_boost"] = 0.25
        }
        if !context.history.isEmpty {
            let count = Double(context.history.count)
            var totals: [String: Double] = [:]
            for record in context.history {
                for (key, value) in record.adjustments { totals[key, default: 0] += value }
            }
            for (key, total) in totals {
                let average = total / count
                values[key] = ((values[key] ?? 0) + average) / 2
            }
            if let latest = context.history.first?.style, ["natural", "film", "cinematic"].contains(latest) {
                style = latest
            }
        }
        let reason = context.history.isEmpty ? "本地模拟调参" : "模拟·参考\(context.history.count)条记忆"
        func number(_ key: String) -> String { String(format: "%.3f", values[key] ?? 0) }
        let fields = values.keys.sorted().map { "\"\($0)\":\(number($0))" }.joined(separator: ",")
        return "{\"style\":\"\(style)\",\(fields),\"reason\":\"\(reason)\"}"
    }

    private func imageResponse(jpeg: Data, prompt: String, maxTokens: Int,
                               system: String? = nil) async throws -> String {
        let base64 = jpeg.base64EncodedString()
        var messages: [[String: Any]] = []
        if let system {
            messages.append(["role": "system", "content": system])
        }
        messages.append([
            "role": "user",
            "content": [
                ["type": "text", "text": prompt],
                ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(base64)"]]
            ]
        ])
        let body: [String: Any] = [
            "model": APIConfig.modelName,
            "max_tokens": maxTokens,
            "enable_thinking": false,
            "messages": messages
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
