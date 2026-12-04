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

/// 一条"保存即学习"的成片参数记录。字段名与发给模型的 JSON 一致。
struct RetouchMemoryRecord: Codable, Equatable, Sendable {
    let mode: ShootingMode
    let style: String
    let exposure: Double
    let subjectEV: Double
    let backgroundEV: Double
    let warmth: Double
    let contrast: Double
    let intensity: Double
    let timestamp: TimeInterval

    enum CodingKeys: String, CodingKey {
        case mode, style, exposure, warmth, contrast, intensity, timestamp
        case subjectEV = "subject_ev"
        case backgroundEV = "background_ev"
    }

    /// 发给模型的紧凑 JSON（不含时间戳，保留两位小数）。
    var promptJSON: String {
        func number(_ value: Double) -> String { String(format: "%.2f", value) }
        return "{\"style\":\"\(style)\",\"exposure\":\(number(exposure)),\"subject_ev\":\(number(subjectEV)),"
            + "\"background_ev\":\(number(backgroundEV)),\"warmth\":\(number(warmth)),"
            + "\"contrast\":\(number(contrast)),\"intensity\":\(number(intensity))}"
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
    let preference: String?
    let history: [RetouchMemoryRecord]

    var summary: String {
        var parts = ["\(mode.title)模式"]
        if preference != nil { parts.append("审美偏好") }
        if !history.isEmpty { parts.append("\(history.count) 条记忆") }
        return "已参考：" + parts.joined(separator: " · ")
    }
}
