import Foundation

/// 精修页「微调」工作台里的一个参数。
/// 原始值同时用作 AI 返回的 JSON 字段名和本地记忆库的键，改动前请确认两边都同步。
enum RetouchParameter: String, CaseIterable, Codable, CodingKey, Identifiable, Sendable {
    // 光影基础
    case exposure, highlights, shadows, contrast
    case blackPoint = "black_point"
    // 色彩调校
    case warmth, tint, vibrance, saturation
    // 质感与氛围
    case sharpness, clarity, vignette, grain
    // 人像局部
    case subjectEV = "subject_ev"
    case backgroundEV = "background_ev"
    // ProRAW 专属
    case luminanceNR = "luminance_nr"
    case colorNR = "color_nr"
    case rawBoost = "raw_boost"

    enum Group: String, CaseIterable, Sendable {
        case light, color, texture, portrait, raw

        var title: String {
            switch self {
            case .light: return "光影"
            case .color: return "色彩"
            case .texture: return "质感"
            case .portrait: return "人像"
            case .raw: return "RAW"
            }
        }
    }

    var id: String { rawValue }
    var group: Group {
        switch self {
        case .exposure, .highlights, .shadows, .contrast, .blackPoint: return .light
        case .warmth, .tint, .vibrance, .saturation: return .color
        case .sharpness, .clarity, .vignette, .grain: return .texture
        case .subjectEV, .backgroundEV: return .portrait
        case .luminanceNR, .colorNR, .rawBoost: return .raw
        }
    }

    var title: String {
        switch self {
        case .exposure: return "曝光"
        case .highlights: return "高光"
        case .shadows: return "阴影"
        case .contrast: return "对比度"
        case .blackPoint: return "黑点"
        case .warmth: return "色温"
        case .tint: return "色调"
        case .vibrance: return "自然饱和度"
        case .saturation: return "饱和度"
        case .sharpness: return "锐度"
        case .clarity: return "清晰度"
        case .vignette: return "暗角"
        case .grain: return "颗粒"
        case .subjectEV: return "人像提亮"
        case .backgroundEV: return "背景压暗"
        case .luminanceNR: return "亮度降噪"
        case .colorNR: return "色彩降噪"
        case .rawBoost: return "局部动态范围"
        }
    }

    /// 滚轮上的极简图标（均为系统 SF Symbol）。
    var icon: String {
        switch self {
        case .exposure: return "sun.max"
        case .highlights: return "circle.tophalf.filled"
        case .shadows: return "circle.bottomhalf.filled"
        case .contrast: return "circle.lefthalf.filled"
        case .blackPoint: return "smallcircle.filled.circle"
        case .warmth: return "thermometer.sun"
        case .tint: return "eyedropper.halffull"
        case .vibrance: return "paintpalette"
        case .saturation: return "drop.fill"
        case .sharpness: return "triangle"
        case .clarity: return "camera.filters"
        case .vignette: return "circle.dashed"
        case .grain: return "circle.dotted"
        case .subjectEV: return "person.fill"
        case .backgroundEV: return "person.crop.rectangle"
        case .luminanceNR: return "waveform.path"
        case .colorNR: return "scribble.variable"
        case .rawBoost: return "arrow.up.left.and.arrow.down.right"
        }
    }

    /// 选中参数时显示的一句大白话说明。方向以滑块为准：往右为正。
    var explanation: String {
        switch self {
        case .exposure: return "控制画面整体明暗"
        case .highlights: return "拉低可救回过曝的白天空"
        case .shadows: return "拉高可提亮背光暗部细节"
        case .contrast: return "拉高更立体，拉低更柔和"
        case .blackPoint: return "压实最暗处，消除画面发灰"
        case .warmth: return "往右偏暖黄，往左偏冷白"
        case .tint: return "往左偏绿，往右偏粉嫩"
        case .vibrance: return "温和提色，不易让肤色发黄"
        case .saturation: return "强力调整全图色彩浓淡"
        case .sharpness: return "让五官和物体边缘更清晰"
        case .clarity: return "增强局部质感（人像慎拉过高）"
        case .vignette: return "压暗四角，把视线聚到画面中心"
        case .grain: return "加一点胶片颗粒感"
        case .subjectEV: return "仅提亮人物面部，背景不变"
        case .backgroundEV: return "压暗杂乱背景，更突出人物"
        case .luminanceNR, .colorNR, .rawBoost: return "仅 ProRAW 可用，提升暗部纯净度与宽容度"
        }
    }

    /// 0 为不调整。除降噪、局部动态范围和颗粒只增不减外，其余参数都是双向的。
    var range: ClosedRange<Double> {
        switch self {
        case .grain, .luminanceNR, .colorNR, .rawBoost: return 0...1
        default: return -1...1
        }
    }

    var step: Double { 0.01 }

    /// 每隔多少个 step 画一条带数字的主刻度（0.25）。
    var majorStepCount: Int { 25 }

    /// 以 EV 为单位的参数在界面上保留两位小数并带单位，其余显示为百分比整数。
    var isEV: Bool {
        switch self {
        case .exposure, .subjectEV, .backgroundEV: return true
        default: return false
        }
    }

    var requiresPortrait: Bool { group == .portrait }
    var requiresRAW: Bool { group == .raw }

    func clamped(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(range.upperBound, max(range.lowerBound, value))
    }

    /// 刻度尺和读数使用的文字，例如「+0.25 EV」「-35」「0」。
    func formatted(_ value: Double) -> String {
        let value = value == 0 ? 0 : value   // 避免显示成 -0
        if isEV { return String(format: "%+.2f EV", value) }
        let percent = Int((value * 100).rounded())
        return percent == 0 ? "0" : (percent > 0 ? "+\(percent)" : "\(percent)")
    }

    /// 配方卡片上的紧凑读数：EV 参数去掉末尾多余的 0（+0.20 → +0.2），其余仍是百分比整数。
    func compactFormatted(_ value: Double) -> String {
        guard isEV else { return formatted(value) }
        let text = String(format: "%+.2f", value == 0 ? 0 : value)
        return text.hasSuffix("0") ? String(text.dropLast()) : text
    }
}

/// 自动来源允许触及的参数边界。用户自己拖动微调滑块时不受限制。
enum RetouchSafety {
    /// 预设（快捷模板、历史配方）：人物和背景的明暗差再大就容易出现廉价的假 HDR 感。
    static let subjectEV: ClosedRange<Double> = -1...0.25
    static let backgroundEV: ClosedRange<Double> = -0.25...1

    /// 「AI 智能调参」返回值的硬边界。原片曝光和肤色正常时 AI 应该几乎不动参数，
    /// 超过这些范围的返回值一律钳回来，避免人脸被提得惨白、肤色被带偏。
    /// 色温在界面上按百分比显示，±8 即 ±0.08。
    static let aiExposure: ClosedRange<Double> = -0.25...0.20
    static let aiSubjectEV: ClosedRange<Double> = 0...0.18
    static let aiWarmth: ClosedRange<Double> = -0.08...0.08

    static func clamp(_ parameter: RetouchParameter, _ value: Double) -> Double {
        switch parameter {
        case .subjectEV: return min(subjectEV.upperBound, max(subjectEV.lowerBound, value))
        case .backgroundEV: return min(backgroundEV.upperBound, max(backgroundEV.lowerBound, value))
        default: return parameter.clamped(value)
        }
    }

    /// 把一组参数收进安全边界。
    static func clamp(_ adjustments: RetouchAdjustments) -> RetouchAdjustments {
        var result = RetouchAdjustments()
        for (parameter, value) in adjustments.nonZero {
            result[parameter] = clamp(parameter, value)
        }
        return result
    }

    static func clampAI(_ parameter: RetouchParameter, _ value: Double) -> Double {
        let range: ClosedRange<Double>
        switch parameter {
        case .exposure: range = aiExposure
        case .subjectEV: range = aiSubjectEV
        case .warmth: range = aiWarmth
        case .backgroundEV: range = backgroundEV
        default: return parameter.clamped(value)
        }
        return min(range.upperBound, max(range.lowerBound, value))
    }

    /// 把 AI 返回的一组参数收进硬边界。
    static func clampAI(_ adjustments: RetouchAdjustments) -> RetouchAdjustments {
        var result = RetouchAdjustments()
        for (parameter, value) in adjustments.nonZero {
            result[parameter] = clampAI(parameter, value)
        }
        return result
    }
}

/// 一组微调参数。只保存非零值，0 视为"未调整"，因此空字典就是原图状态。
struct RetouchAdjustments: Equatable, Sendable {
    private var values: [RetouchParameter: Double] = [:]

    init() {}

    subscript(_ parameter: RetouchParameter) -> Double {
        get { values[parameter] ?? 0 }
        set {
            let clamped = parameter.clamped(newValue)
            values[parameter] = clamped == 0 ? nil : clamped
        }
    }

    /// 全部非零参数，顺序固定为 `RetouchParameter.allCases` 的顺序。
    var nonZero: [RetouchParameter: Double] {
        var result: [RetouchParameter: Double] = [:]
        for parameter in RetouchParameter.allCases where values[parameter] != nil {
            result[parameter] = values[parameter]
        }
        return result
    }

    var isNeutral: Bool { values.isEmpty }

    /// 只能在 RAW 解码阶段生效的参数（降噪、局部动态范围）。
    var rawValues: [RetouchParameter: Double] {
        values.filter { $0.key.requiresRAW }
    }

    mutating func reset() { values.removeAll() }
}

extension RetouchAdjustments: Codable {
    private struct Storage: Codable {
        var values: [String: Double] = [:]
    }

    init(from decoder: Decoder) throws {
        let storage = try decoder.singleValueContainer().decode(Storage.self)
        for (key, value) in storage.values {
            guard let parameter = RetouchParameter(rawValue: key) else { continue }
            self[parameter] = value
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(Storage(values: Dictionary(uniqueKeysWithValues: nonZero.map { ($0.key.rawValue, $0.value) })))
    }
}

/// `✨ AI 智能调参` 的返回值：基础风格 + 直接填进微调滑块的参数。
struct RetouchTuning: Decodable, Equatable, Sendable {
    let style: RetouchStyle
    let adjustments: RetouchAdjustments
    let reason: String

    private enum CodingKeys: String, CodingKey {
        case style, reason
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let value = try fields.decode(String.self, forKey: .style)
        guard let style = RetouchStyle(rawValue: value), style != .original else {
            throw DecodingError.dataCorruptedError(forKey: .style, in: fields, debugDescription: "Unknown retouch style")
        }
        self.style = style
        reason = String(try fields.decode(String.self, forKey: .reason)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(15))

        var adjustments = RetouchAdjustments()
        let allValues = try decoder.container(keyedBy: RetouchParameter.self)
        for parameter in RetouchParameter.allCases {
            // 模型偶尔会把数字写成字符串，两种写法都接受。
            let number = (try? allValues.decode(Double.self, forKey: parameter))
                ?? (try? allValues.decode(String.self, forKey: parameter)).flatMap(Double.init)
            guard let number else { continue }
            adjustments[parameter] = number
        }
        self.adjustments = adjustments
    }
}
