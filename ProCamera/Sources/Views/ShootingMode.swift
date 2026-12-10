import SwiftUI

/// 拍摄 / 精修共用的场景模式。原始值会写入本地记忆库与照片模式标签，请勿改动。
enum ShootingMode: String, Codable, CaseIterable, Sendable {
    case portrait
    case landscape
    case food

    var title: String {
        switch self {
        case .portrait: return "人像"
        case .landscape: return "风景"
        case .food: return "美食"
        }
    }

    /// 发给模型和设置页使用的完整描述。
    var promptName: String {
        switch self {
        case .portrait: return "人像"
        case .landscape: return "风景/静物"
        case .food: return "美食"
        }
    }

    /// 配方卡片上模式标签的底色。
    var tagColor: Color {
        switch self {
        case .portrait: return .yellow
        case .landscape: return .mint
        case .food: return .orange
        }
    }
}

/// 记录每张照片按下快门时的拍摄模式和焦段（照片 localIdentifier → 模式、焦段）。
/// 只保存在本机 UserDefaults，最多保留最近 500 条。
enum PhotoModeStore {
    private static let key = "photo_shooting_modes_v1"
    private static let limit = 500

    private struct Entry: Codable {
        let id: String
        let mode: ShootingMode
        /// 拍摄时的焦段标签（如「1×」）。V0.6 及更早的记录没有这一项。
        var lens: String?
    }

    @MainActor static func mode(for assetID: String) -> ShootingMode? {
        load().last { $0.id == assetID }?.mode
    }

    /// 拍摄时的焦段标签，没有记录时返回 nil（回看页只显示格式）。
    @MainActor static func lens(for assetID: String) -> String? {
        load().last { $0.id == assetID }?.lens
    }

    @MainActor static func set(_ mode: ShootingMode, for assetID: String, lens: String? = nil) {
        let stored = load()
        // 手动切换场景时不传焦段，沿用这条记录里已有的值。
        let previousLens = stored.last { $0.id == assetID }?.lens
        var entries = stored.filter { $0.id != assetID }
        entries.append(Entry(id: assetID, mode: mode, lens: lens ?? previousLens))
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
        cache = entries
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// 内存缓存：回看页每次刷新界面都会查询，不必每次都从 UserDefaults 解码 500 条记录。
    @MainActor private static var cache: [Entry]?

    @MainActor private static func load() -> [Entry] {
        if let cache { return cache }
        let entries = UserDefaults.standard.data(forKey: key)
            .flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        cache = entries
        return entries
    }
}

/// 极简胶囊切换开关：`人像 | 风景`。
struct ShootingModeSwitch: View {
    @Binding var mode: ShootingMode
    var isEnabled = true
    @Namespace private var selectionNamespace

    var body: some View {
        HStack(spacing: 2) {
            ForEach(ShootingMode.allCases, id: \.self) { item in
                let selected = item == mode
                Button {
                    guard item != mode else { return }
                    withAnimation(.snappy(duration: 0.25)) { mode = item }
                } label: {
                    Text(item.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(selected ? .black : .white.opacity(0.85))
                        // 三个胶囊并排时也不能把「人像」挤成两行。
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 30)
                        .background {
                            if selected {
                                Capsule().fill(Color.yellow)
                                    .matchedGeometryEffect(id: "selection", in: selectionNamespace)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(.black.opacity(0.45), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.55)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("拍摄模式")
    }
}
