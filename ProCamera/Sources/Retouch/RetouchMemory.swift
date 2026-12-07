import Foundation

/// 设置页里的"分场景审美档案"：大白话描述，经 @AppStorage 持久化。
enum AestheticProfile {
    static let portraitKey = "aesthetic_profile_portrait"
    static let landscapeKey = "aesthetic_profile_landscape"
    static let foodKey = "aesthetic_profile_food"

    static let defaultPortrait = "保留真实红润的肤色质感，绝不过曝惨白，仅在明显逆光时轻微提亮面部"
    static let defaultLandscape = "画面干净锐利、对比度适中偏高、天空色彩深邃不发灰"
    static let defaultFood = "色彩温暖诱人、绝不发青发灰、高光柔和、食物纹理清晰锐利"

    /// V0.7.1 及更早的默认人像文案，「皮肤白皙」会诱导 AI 把脸提得过曝。
    private static let legacyPortrait = "皮肤白皙通透、绝不发黄发暗，逆光优先提亮人脸，整体自然清透"

    /// 升级时把还停在旧默认文案上的设置换成新默认；用户自己改过的不动。
    static func migrateLegacyDefaults() {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: portraitKey) == legacyPortrait else { return }
        defaults.set(defaultPortrait, forKey: portraitKey)
    }

    static func key(for mode: ShootingMode) -> String {
        switch mode {
        case .portrait: return portraitKey
        case .landscape: return landscapeKey
        case .food: return foodKey
        }
    }

    static func defaultText(for mode: ShootingMode) -> String {
        switch mode {
        case .portrait: return defaultPortrait
        case .landscape: return defaultLandscape
        case .food: return defaultFood
        }
    }

    /// 当前生效的偏好文本；用户清空输入框时返回 nil。
    static func text(for mode: ShootingMode) -> String? {
        let stored = UserDefaults.standard.string(forKey: key(for: mode)) ?? defaultText(for: mode)
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(300))
    }
}

/// 一条"保存即学习"的成片参数记录：场景、是否 ProRAW、基础风格，以及用户最终保留的全部非零微调参数。
struct RetouchMemoryRecord: Codable, Equatable, Identifiable, Sendable {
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

    /// 保存时间戳即记录编号（微秒级，同一时刻保存两条的概率可以忽略）。
    var id: TimeInterval { timestamp }

    init(mode: ShootingMode, isRAW: Bool, style: String,
         adjustments: [RetouchParameter: Double], intensity: Double, timestamp: TimeInterval) {
        self.init(mode: mode, isRAW: isRAW, style: style,
                  adjustments: Dictionary(uniqueKeysWithValues: adjustments.map { ($0.key.rawValue, $0.value) }),
                  intensity: intensity, timestamp: timestamp)
    }

    init(mode: ShootingMode, isRAW: Bool, style: String,
         adjustments: [String: Double], intensity: Double, timestamp: TimeInterval) {
        self.mode = mode
        self.isRAW = isRAW
        self.style = style
        self.adjustments = adjustments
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

    /// 基础风格名称，读取不到时按原图处理。
    var styleTitle: String { RetouchStyle(rawValue: style)?.title ?? RetouchStyle.original.title }

    /// 保存时间，例如「12月5日 14:32」。
    var savedAtText: String {
        Date(timeIntervalSince1970: timestamp).formatted(.dateTime.month().day().hour().minute())
    }

    /// 改动最明显的几个参数，按绝对值从大到小。
    func topAdjustments(limit: Int = 3) -> [(parameter: RetouchParameter, value: Double)] {
        let ranked = RetouchParameter.allCases.enumerated().compactMap { index, parameter -> (Int, RetouchParameter, Double)? in
            adjustments[parameter.rawValue].map { (index, parameter, $0) }
        }
        return ranked.sorted { abs($0.2) > abs($1.2) || (abs($0.2) == abs($1.2) && $0.0 < $1.0) }
            .prefix(limit)
            .map { (parameter: $0.1, value: $0.2) }
    }

    /// 配方卡片上的参数摘要，例如「曝光+0.2 · 人像提亮+0.4 · 色温-6」。
    var adjustmentSummary: String {
        let items = topAdjustments().map { "\($0.parameter.title)\($0.parameter.compactFormatted($0.value))" }
        return items.isEmpty ? "只用了基础风格" : items.joined(separator: " · ")
    }

    /// V0.6 的黑点方向与现在相反（正值提亮黑场），迁移旧记录时取反。
    func flippingBlackPoint() -> RetouchMemoryRecord {
        let key = RetouchParameter.blackPoint.rawValue
        guard let value = adjustments[key] else { return self }
        var migrated = adjustments
        migrated[key] = -value
        return RetouchMemoryRecord(mode: mode, isRAW: isRAW, style: style, adjustments: migrated,
                                   intensity: intensity, timestamp: timestamp)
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
    private static let key = "retouch_memory_v2"
    private static let legacyKey = "retouch_memory_v1"

    @Published private(set) var records: [RetouchMemoryRecord]

    private init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.key),
           let stored = try? JSONDecoder().decode([RetouchMemoryRecord].self, from: data) {
            records = Array(stored.suffix(Self.capacity))
        } else if let data = defaults.data(forKey: Self.legacyKey),
                  let stored = try? JSONDecoder().decode([RetouchMemoryRecord].self, from: data) {
            // V0.6 及更早的记录：黑点方向取反后改存到新键，旧键不再使用。
            records = Array(stored.suffix(Self.capacity)).map { $0.flippingBlackPoint() }
            persist()
        } else {
            records = []
        }
    }

    func append(_ record: RetouchMemoryRecord) {
        records.append(record)
        if records.count > Self.capacity { records.removeFirst(records.count - Self.capacity) }
        persist()
    }

    /// 删除单条记录，之后的 AI 调参不再参考它。
    func remove(_ record: RetouchMemoryRecord) {
        guard let index = records.lastIndex(where: { $0.timestamp == record.timestamp }) else { return }
        records.remove(at: index)
        persist()
    }

    /// 同模式下最近保存的若干条，最新的在前。
    func recent(for mode: ShootingMode, limit: Int = 3) -> [RetouchMemoryRecord] {
        Array(records.reversed().filter { $0.mode == mode }.prefix(limit))
    }

    /// 「套用上一张」用的记录：优先同场景最近保存的一条，没有则退回全部记录里最近的一条。
    /// 美食与人像 / 风景互相隔离：美食模式只用美食记录，人像 / 风景也不会拿到美食记录。
    func latest(for mode: ShootingMode) -> RetouchMemoryRecord? {
        if let same = records.last(where: { $0.mode == mode }) { return same }
        guard mode != .food else { return nil }
        return records.last { $0.mode != .food }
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
