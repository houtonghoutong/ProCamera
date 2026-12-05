import SwiftUI

/// 精修页「配方」页签：把本地记忆库里的历史保存记录做成卡片。
/// 点卡片把参数套用到当前照片，点右上角 × 删掉不满意的记录，之后的 AI 调参不再参考它。
struct RecipeLibraryView: View {
    /// 最新的在前。
    let records: [RetouchMemoryRecord]
    let isEnabled: Bool
    let onApply: (RetouchMemoryRecord) -> Void
    let onDelete: (RetouchMemoryRecord) -> Void

    var body: some View {
        if records.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "list.bullet.rectangle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Text("还没有配方")
                    .font(.subheadline.weight(.semibold))
                Text("点右上角「保存」后，这次的修图参数会记在这里，下次可以一键套用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 8) {
                    ForEach(records) { record in
                        RecipeCard(record: record, isEnabled: isEnabled,
                                   onApply: { onApply(record) }, onDelete: { onDelete(record) })
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 2)
            }
        }
    }
}

private struct RecipeCard: View {
    let record: RetouchMemoryRecord
    let isEnabled: Bool
    let onApply: () -> Void
    let onDelete: () -> Void

    private var styleText: String {
        guard record.style != RetouchStyle.original.rawValue else { return record.styleTitle }
        return "\(record.styleTitle) · 强度 \(Int((record.intensity * 100).rounded()))%"
    }

    var body: some View {
        Button(action: onApply) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(record.mode.title)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(record.mode == .portrait ? Color.yellow : Color.mint, in: Capsule())
                    Text(record.savedAtText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(styleText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                }
                Text(record.adjustmentSummary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
            }
            // 右侧给 × 按钮留出位置。
            .padding(.leading, 12)
            .padding(.trailing, 44)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel("\(record.mode.title)配方，\(record.savedAtText)，\(styleText)，\(record.adjustmentSummary)")
        .accessibilityHint("点一下套用到当前照片")
        .overlay(alignment: .topTrailing) {
            Button(action: onDelete) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("删除这条配方")
        }
    }
}
