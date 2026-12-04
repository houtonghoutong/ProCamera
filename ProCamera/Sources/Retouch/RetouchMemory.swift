import Foundation

/// 设置页里的"分场景审美档案"：大白话描述，经 @AppStorage 持久化。
enum AestheticProfile {
    static let portraitKey = "aesthetic_profile_portrait"
    static let landscapeKey = "aesthetic_profile_landscape"

    static let defaultPortrait = "皮肤白皙通透、绝不发黄发暗，逆光优先提亮人脸，整体自然清透"
    static let defaultLandscape = "画面干净锐利、对比度适中偏高、天空色彩深邃不发灰"

    static func key(for mode: ShootingMode) -> String {
        mode == .portrait ? portraitKey : landscapeKey
    }

    static func defaultText(for mode: ShootingMode) -> String {
        mode == .portrait ? defaultPortrait : defaultLandscape
    }

    /// 当前生效的偏好文本；用户清空输入框时返回 nil。
    static func text(for mode: ShootingMode) -> String? {
        let stored = UserDefaults.standard.string(forKey: key(for: mode)) ?? defaultText(for: mode)
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(300))
    }
}

/// 一条"保存即学习"的成片参数记录：场景、是否 ProRAW、基础风格，以及用户最终保留的全部非零微调参数。
struct RetouchMemoryRecord: Codable, Equatable, Sendable {
    let mode: ShootingMode
    let isRAW: Bool
    let style: String
    /// 参数名 → 数值，只含非零项（`RetouchParameter.rawValue`）。
    let adjustments: [String: Double]
    let intensity: Double
    let timestamp: TimeInterval

    enum CodingKeys: String, CodingKey {
        case mode, style, intensity, timestamp
        case isRAW = "is_raw"
        case adjustments
        // V0.5 及更早的记录只有下面五个字段，读取时换算到新刻度。
        case exposure, warmth, contrast
        case subjectEV = "subject_ev"
        case backgroundEV = "background_ev"
    }

    init(mode: ShootingMode, isRAW: Bool, style: String,
         adjustments: [RetouchParameter: Double], intensity: Double, timestamp: TimeInterval) {
        self.mode = mode
        self.isRAW = isRAW
        self.style = style
        self.adjustments = Dictionary(uniqueKeysWithValues: adjustments.map { ($0.key.rawValue, $0.value) })
        self.intensity = intensity
        self.timestamp = timestamp
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        mode = try fields.decode(ShootingMode.self, forKey: .mode)
        style = try fields.decode(String.self, forKey: .style)
        isRAW = (try? fields.decode(Bool.self, forKey: .isRAW)) ?? false
        intensity = (try? fields.decode(Double.self, forKey: .intensity)) ?? 0.75
        timestamp = try fields.decode(TimeInterval.self, forKey: .timestamp)
        if let stored = try? fields.decode([String: Double].self, forKey: .adjustments) {
            adjustments = stored.filter { RetouchParameter(rawValue: $0.key) != nil }
        } else {
            // 旧记录：色温原为 -15~15 且方向与现在的滑块相反，对比度原为 -10~15，统一换算到 -1~1。
            var legacy: [String: Double] = [:]
            func keep(_ key: CodingKeys, _ parameter: RetouchParameter, scale: Double = 1) {
                guard let value = try? fields.decode(Double.self, forKey: key) else { return }
                let converted = parameter.clamped(value * scale)
                if converted != 0 { legacy[parameter.rawValue] = converted }
            }
            keep(.exposure, .exposure)
            keep(.subjectEV, .subjectEV)
            keep(.backgroundEV, .backgroundEV)
            keep(.warmth, .warmth, scale: -1.0 / 15)
            keep(.contrast, .contrast, scale: 1.0 / 40)
            adjustments = legacy
        }
    }

    /// 只写新格式的字段，旧字段不再写出。
    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(mode, forKey: .mode)
        try fields.encode(isRAW, forKey: .isRAW)
        try fields.encode(style, forKey: .style)
        try fields.encode(adjustments, forKey: .adjustments)
        try fields.encode(intensity, forKey: .intensity)
        try fields.encode(timestamp, forKey: .timestamp)
    }

    /// 发给模型的紧凑 JSON（不含时间戳，保留两位小数）。
    var promptJSON: String {
        func number(_ value: Double) -> String { String(format: "%.2f", value) }
        let items = RetouchParameter.allCases.compactMap { parameter -> String? in
            guard let value = adjustments[parameter.rawValue] else { return nil }
            let text = number(value)
            return text == "0.00" ? nil : "\"\(parameter.rawValue)\":\(text)"
        }
        return "{\"style\":\"\(style)\",\"is_raw\":\(isRAW),\"intensity\":\(number(intensity)),"
            + "\"adjustments\":{\(items.joined(separator: ","))}}"
    }
}

/// 本地修图记忆库：最多保留最近 30 条，先进先出，只存在本机。
@MainActor
final class RetouchMemoryStore: ObservableObject {
    static let shared = RetouchMemoryStore()
    static let capacity = 30
    private static let key = "retouch_memory_v1"

    @Published private(set) var records: [RetouchMemoryRecord]

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let stored = try? JSONDecoder().decode([RetouchMemoryRecord].self, from: data) {
            records = Array(stored.suffix(Self.capacity))
        } else {
            records = []
        }
    }

    func append(_ record: RetouchMemoryRecord) {
        records.append(record)
        if records.count > Self.capacity { records.removeFirst(records.count - Self.capacity) }
        persist()
    }

    /// 同模式下最近保存的若干条，最新的在前。
    func recent(for mode: ShootingMode, limit: Int = 3) -> [RetouchMemoryRecord] {
        Array(records.reversed().filter { $0.mode == mode }.prefix(limit))
    }

    func count(for mode: ShootingMode) -> Int {
        records.filter { $0.mode == mode }.count
    }

    func clear() {
        records.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.key)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}

/// 一次 AI 智能调参请求附带的个性化上下文。
struct RetouchAIContext: Sendable {
    let mode: ShootingMode
    /// 照片源是否为 ProRAW，决定是否让模型输出 RAW 专属参数。
    let isRAW: Bool
    let preference: String?
    let history: [RetouchMemoryRecord]

    var summary: String {
        var parts = ["\(mode.title)模式"]
        if preference != nil { parts.append("审美偏好") }
        if !history.isEmpty { parts.append("\(history.count) 条记忆") }
        return "已参考：" + parts.joined(separator: " · ")
    }
}
