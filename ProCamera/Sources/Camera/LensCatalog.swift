import Foundation

// 与硬件无关的焦段逻辑：只依赖 Foundation，可以脱离 App 单独编译做离线测试
// （见 scripts/lens_catalog_tests.swift）。

/// 预设焦段在硬件上的落点。
enum LensRole: Equatable, Sendable {
    case ultraWide   // 超广角
    case wide        // 主摄
    case wideCrop    // 主摄传感器中央裁切（光学品质 2×）
    case telephoto   // 长焦
}

struct LensSpec: Equatable, Sendable {
    let id: String
    let label: String
    /// 虚拟多摄设备上的 videoZoomFactor。
    let zoom: Double
    let role: LensRole
}

enum LensCatalog {
    /// 由虚拟多摄设备的真实参数生成预设焦段。长焦倍率完全来自设备的切换点，
    /// 16 Pro Max 得到 "5x"，17 Pro Max 得到 "4x"，其他机型可能是 "2.5x" 这类小数。
    static func plan(hasUltraWide: Bool, hasTelephoto: Bool, switchOvers: [Double]) -> [LensSpec] {
        // 虚拟设备上 zoomFactor 1.0 是超广角，第一个切换点就是广角主摄；没有超广角时 1.0 就是主摄。
        let wideZoom = hasUltraWide ? (switchOvers.first ?? 2) : 1
        var lenses: [LensSpec] = []
        if hasUltraWide {
            lenses.append(LensSpec(id: "0.5x", label: "0.5×", zoom: 1, role: .ultraWide))
        }
        lenses.append(LensSpec(id: "1x", label: "1×", zoom: wideZoom, role: .wide))
        let teleZoom = hasTelephoto ? switchOvers.last : nil
        // 长焦正好落在 2× 时，主摄裁切和长焦是同一个焦段，只保留长焦。
        if teleZoom.map({ abs($0 - wideZoom * 2) > 0.01 }) ?? true {
            lenses.append(LensSpec(id: "2x", label: "2×", zoom: wideZoom * 2, role: .wideCrop))
        }
        if let teleZoom {
            let name = presetName(ratio: teleZoom / wideZoom)
            lenses.append(LensSpec(id: name.id, label: name.label, zoom: teleZoom, role: .telephoto))
        }
        return lenses.sorted { $0.zoom < $1.zoom }
    }

    /// 倍率接近整数时写成 "5x"，否则保留一位小数 "2.5x"。
    static func presetName(ratio: Double) -> (id: String, label: String) {
        let rounded = ratio.rounded()
        if abs(ratio - rounded) < 0.05 {
            return ("\(Int(rounded))x", "\(Int(rounded))×")
        }
        let text = String(format: "%.1f", ratio)
        return ("\(text)x", "\(text)×")
    }
}

/// AI 取景的焦段候选：提示词和返回值校验都只用这一份列表，它直接来自
/// `CameraManager.availableLenses`（当前设备实际提供的预设 ID），代码里不写死任何长焦倍率。
enum LensCandidates {
    /// 美食模式只在主摄 1× 和光学品质 2× 之间选，不用超广角和长焦。
    static let foodPreset = ["1x", "2x"]

    static func forPortrait(available: [String]) -> [String] { unique(available) }
    static func forLandscape(available: [String]) -> [String] { unique(available) }
    static func forFood(available: [String]) -> [String] {
        unique(available).filter(foodPreset.contains)
    }

    /// 把模型返回的 "5×"、"5X"、" 5 "、"5.0x" 等写法规整为 "5x" 形式的字符串。
    static func normalize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "×", with: "x")
            .replacingOccurrences(of: " ", with: "")
        guard !text.isEmpty, text != "null", text != "nil", text != "none" else { return nil }
        if !text.hasSuffix("x") { text += "x" }
        return text
    }

    /// 返回值必须精确对应列表中的某个预设 ID 才有效（"5.0x" 与 "5x" 数值完全相等，视为同一个）。
    /// 不在列表里的倍率（如 "2.1x"）一律返回 nil，绝不就近凑一个。
    static func validate(_ raw: String?, candidates: [String]) -> String? {
        guard let text = normalize(raw) else { return nil }
        if candidates.contains(text) { return text }
        guard let value = number(text) else { return nil }
        return candidates.first { number($0) == value }
    }

    enum Decision: Equatable {
        /// 不动镜头（无有效建议，或建议就是当前焦段）；只显示构图 / 光线建议。
        case keep
        /// 只提示，不切镜（请求期间用户手动选过焦段，或当前停在两档之间）。
        case suggest(String)
        /// 自动切到该预设焦段（可撤销）。
        case autoSwitch(String)
    }

    /// 风景 / 美食模式的切镜决策。非法倍率、空列表一律 `.keep`；手动选择始终优先。
    static func decide(recommended: String?, candidates: [String], currentLens: String?,
                       manualSelectionChanged: Bool) -> Decision {
        guard let id = validate(recommended, candidates: candidates), id != currentLens else { return .keep }
        if manualSelectionChanged || currentLens == nil { return .suggest(id) }
        return .autoSwitch(id)
    }

    private static func number(_ id: String) -> Double? {
        guard id.hasSuffix("x") else { return nil }
        return Double(id.dropLast())
    }

    private static func unique(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }
}

/// 拼进提示词里的焦段约束；所有倍率文字都取自候选列表本身。
enum LensPrompt {
    /// JSON 模板里 recommended_lens 的取值写法。
    static func jsonValue(_ candidates: [String]) -> String {
        candidates.isEmpty ? "null" : candidates.map { "\"\($0)\"" }.joined(separator: " | ")
    }

    static func list(_ candidates: [String]) -> String {
        candidates.map { "\"\($0)\"" }.joined(separator: ", ")
    }

    /// 人像：只允许从本机列表中选择。
    static func portraitRule(candidates: [String], currentLens: String) -> String {
        guard !candidates.isEmpty else { return noLensRule }
        return "recommended_lens 只能从 [\(list(candidates))] 中选择（这是本机实际提供的全部焦段），严禁发明其他倍率；"
            + "如果当前镜头已经合适，就原样返回 \(currentLens)。"
    }

    /// 风景：最短 / 最长焦段由列表决定，不假设长焦是几倍。
    static func landscapeRule(candidates: [String], currentLens: String) -> String {
        guard !candidates.isEmpty else { return noLensRule }
        var rule = "recommended_lens 只能从 [\(list(candidates))] 中选择（这是本机实际提供的全部焦段），严禁发明其他倍率；"
        if let shortest = candidates.first, let longest = candidates.last, shortest != longest {
            rule += "广阔场景、强前景用较短焦段（最短 \(shortest)），压缩远景层次、提取局部用较长焦段（最长 \(longest)）。"
        }
        return rule + "如果当前焦段已经合适，就原样返回 \(currentLens)。"
    }

    /// 美食：优先 2×，只有整桌菜品才用 1×。
    static func foodRule(candidates: [String], currentLens: String) -> String {
        guard !candidates.isEmpty else { return noLensRule }
        var rule = "recommended_lens 只能从 [\(list(candidates))] 中选择，严禁发明其他倍率。"
        if candidates.contains("2x") { rule += "优先用 2x 虚化杂乱桌面、突出食物主体；" }
        if candidates.contains("1x") { rule += "只有整桌菜品需要完整收纳时才用 1x；" }
        return rule + "绝不使用超广角，以免食物边缘畸变。如果当前焦段已经合适，就原样返回 \(currentLens)。"
    }

    static let noLensRule = "本机没有可供切换的焦段，recommended_lens 固定返回 null，只给构图和光线建议。"
}
