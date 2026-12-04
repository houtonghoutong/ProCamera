import SwiftUI

/// 拍摄 / 精修共用的场景模式。原始值会写入本地记忆库与照片模式标签，请勿改动。
enum ShootingMode: String, Codable, CaseIterable, Sendable {
    case portrait
    case landscape

    var title: String {
        switch self {
        case .portrait: return "人像"
        case .landscape: return "风景"
        }
    }

    /// 发给模型和设置页使用的完整描述。
    var promptName: String {
        switch self {
        case .portrait: return "人像"
        case .landscape: return "风景/静物"
        }
    }
}

/// 记录每张照片按下快门时的拍摄模式（照片 localIdentifier → 模式）。
/// 只保存在本机 UserDefaults，最多保留最近 500 条。
enum PhotoModeStore {
    private static let key = "photo_shooting_modes_v1"
    private static let limit = 500

    private struct Entry: Codable {
        let id: String
        let mode: ShootingMode
    }

    static func mode(for assetID: String) -> ShootingMode? {
        load().last { $0.id == assetID }?.mode
    }

    static func set(_ mode: ShootingMode, for assetID: String) {
        var entries = load().filter { $0.id != assetID }
        entries.append(Entry(id: assetID, mode: mode))
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private static func load() -> [Entry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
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
