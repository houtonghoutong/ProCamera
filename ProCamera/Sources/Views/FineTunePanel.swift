import SwiftUI
import UIKit

/// 微调面板的配色：正值暖色（金），负值冷色（蓝）。
enum FineTunePalette {
    static let positive = Color(red: 1.00, green: 0.78, blue: 0.30)
    static let negative = Color(red: 0.38, green: 0.64, blue: 1.00)

    static func color(for value: Double) -> Color {
        value < 0 ? negative : positive
    }
}

/// 精修页「微调」工作台：最上面是快捷意图模板，然后是选中参数的大白话解释和精密刻度尺，
/// 最下面是带圆弧进度的参数图标滚轮。
struct FineTunePanel: View {
    let parameters: [RetouchParameter]
    let adjustments: RetouchAdjustments
    let touched: Set<RetouchParameter>
    let isEnabled: Bool
    /// 当前场景（人像 / 风景）对应的快捷模板。
    let templates: [RetouchTemplate]
    @Binding var selection: RetouchParameter?
    let onApplyTemplate: (RetouchTemplate) -> Void
    let onChange: (RetouchParameter, Double) -> Void
    /// 辅助功能逐格调整：每一步单独记入撤销栈。
    let onNudge: (RetouchParameter, Double) -> Void
    /// 刻度尺开始 / 结束拖动，用来把一次拖动记成撤销栈里的一步。
    let onEditingChanged: (Bool) -> Void
    let onReset: (RetouchParameter) -> Void
    let onResetAll: () -> Void

    @State private var templateFeedback = UIImpactFeedbackGenerator(style: .light)

    var body: some View {
        VStack(spacing: 8) {
            templateRow
            if let selection, parameters.contains(selection) {
                Text(selection.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                PrecisionRuler(parameter: selection, value: adjustments[selection], isEnabled: isEnabled,
                               showResetAll: !adjustments.isNeutral, onResetAll: onResetAll,
                               onEditingChanged: onEditingChanged) {
                    onChange(selection, $0)
                }
                // 切换参数时重建刻度尺，避免把上一个参数的手势状态带过来。
                .id(selection)
                .transition(.opacity)
            } else {
                Text("点选下方参数，用刻度尺微调 · 双击图标归零")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(height: 86)
            }
            ParameterWheel(parameters: parameters, adjustments: adjustments, touched: touched,
                           selection: $selection, isEnabled: isEnabled,
                           onChange: onChange, onNudge: onNudge, onReset: onReset)
        }
        .onChange(of: parameters) { _, available in
            if let selection, !available.contains(selection) { self.selection = nil }
        }
    }

    private var templateRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(templates) { template in
                    Button {
                        templateFeedback.impactOccurred()
                        onApplyTemplate(template)
                    } label: {
                        Text(template.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                            .background(.white.opacity(0.13), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!isEnabled)
                    .accessibilityHint("把模板的数值叠加到下方参数上，可以继续微调")
                }
            }
            .padding(.horizontal, 16)
        }
    }
}

// MARK: - 精密刻度尺

private struct PrecisionRuler: View {
    let parameter: RetouchParameter
    let value: Double
    let isEnabled: Bool
    let showResetAll: Bool
    let onResetAll: () -> Void
    let onEditingChanged: (Bool) -> Void
    let onChange: (Double) -> Void

    @State private var dragStart: Double?
    @State private var lastTick: Int?
    @State private var tickFeedback = UISelectionFeedbackGenerator()
    @State private var zeroFeedback = UIImpactFeedbackGenerator(style: .rigid)

    private let pointsPerStep: CGFloat = 5

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: 6) {
                Text(parameter.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                if parameter.requiresRAW { RawBadge() }
                Spacer()
                if showResetAll {
                    Button("全部归零", action: onResetAll)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.7))
                        .buttonStyle(.plain)
                        .disabled(!isEnabled)
                        .accessibilityHint("把所有微调参数恢复为 0，保留当前风格")
                }
                Text(parameter.formatted(value))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(value == 0 ? .secondary : FineTunePalette.color(for: value))
            }
            .padding(.horizontal, 16)

            GeometryReader { geo in
                ZStack {
                    Canvas { context, size in drawTicks(in: context, size: size) }
                    // 固定在中央的读数指针，刻度在它下面滑动。
                    Rectangle()
                        .fill(.white)
                        .frame(width: 1.5, height: 22)
                        .shadow(color: .black.opacity(0.6), radius: 2)
                        .offset(y: 9)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(drag)
            }
            .frame(height: 44)
            .mask(LinearGradient(stops: [
                .init(color: .clear, location: 0), .init(color: .black, location: 0.14),
                .init(color: .black, location: 0.86), .init(color: .clear, location: 1)
            ], startPoint: .leading, endPoint: .trailing))
        }
        // 拖动时刻度紧跟手指；松手后的归零、还原才用弹簧过渡。
        .animation(dragStart == nil ? .spring(response: 0.25, dampingFraction: 0.85) : nil, value: value)
    }

    private func drawTicks(in context: GraphicsContext, size: CGSize) {
        let step = parameter.step
        let center = size.width / 2
        let half = Int((center / pointsPerStep).rounded(.up)) + 1
        let current = Int((value / step).rounded())
        for index in (current - half)...(current + half) {
            let tickValue = Double(index) * step
            guard tickValue >= parameter.range.lowerBound - step / 2,
                  tickValue <= parameter.range.upperBound + step / 2 else { continue }
            let x = center + CGFloat(Double(index) - value / step) * pointsPerStep
            let isMajor = index % parameter.majorStepCount == 0
            let isMedium = index % 5 == 0
            let height: CGFloat = isMajor ? 18 : (isMedium ? 11 : 6)
            var path = Path()
            path.move(to: CGPoint(x: x, y: size.height - height))
            path.addLine(to: CGPoint(x: x, y: size.height))
            context.stroke(path, with: .color(.white.opacity(isMajor ? 0.95 : (isMedium ? 0.6 : 0.32))),
                           lineWidth: isMajor ? 1.2 : 1)
            guard isMajor else { continue }
            let label = Text(parameter.formatted(tickValue))
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundColor(.white.opacity(0.7))
            context.draw(label, at: CGPoint(x: x, y: 7), anchor: .center)
        }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { gesture in
                guard isEnabled else { return }
                if dragStart == nil {
                    dragStart = value
                    lastTick = Int((value / parameter.step).rounded())
                    tickFeedback.prepare()
                    zeroFeedback.prepare()
                    onEditingChanged(true)
                }
                guard let start = dragStart else { return }
                let raw = start - Double(gesture.translation.width / pointsPerStep) * parameter.step
                let snapped = snap(raw)
                guard snapped != value else { return }
                let tick = Int((snapped / parameter.step).rounded())
                if tick != lastTick {
                    lastTick = tick
                    // 每过一格轻震一次；落到 0 点时用更清晰的触感。
                    if snapped == 0 { zeroFeedback.impactOccurred(intensity: 0.8) }
                    else { tickFeedback.selectionChanged() }
                }
                onChange(snapped)
            }
            .onEnded { _ in
                dragStart = nil
                onEditingChanged(false)
            }
    }

    /// 量化到刻度。0 点带磁吸：从 0 出发要拖过 2.5 格才能离开，回到 0 附近 1.5 格内直接吸住。
    private func snap(_ raw: Double) -> Double {
        let step = parameter.step
        let quantized = ((raw / step).rounded() * step * 100).rounded() / 100
        if value == 0, abs(quantized) <= step * 2.5 { return 0 }
        if abs(quantized) <= step * 1.5 { return 0 }
        return parameter.clamped(quantized)
    }
}

// MARK: - 参数图标滚轮

private struct ParameterWheel: View {
    let parameters: [RetouchParameter]
    let adjustments: RetouchAdjustments
    let touched: Set<RetouchParameter>
    @Binding var selection: RetouchParameter?
    let isEnabled: Bool
    let onChange: (RetouchParameter, Double) -> Void
    let onNudge: (RetouchParameter, Double) -> Void
    let onReset: (RetouchParameter) -> Void

    @State private var resetFeedback = UIImpactFeedbackGenerator(style: .light)

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(parameters) { parameter in
                        if needsDivider(before: parameter) {
                            Rectangle()
                                .fill(.white.opacity(0.16))
                                .frame(width: 1, height: 26)
                        }
                        dial(for: parameter)
                            .id(parameter.id)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
            }
            .onChange(of: selection) { _, newValue in
                guard let newValue else { return }
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    proxy.scrollTo(newValue.id, anchor: .center)
                }
            }
        }
        .opacity(isEnabled ? 1 : 0.5)
    }

    private func needsDivider(before parameter: RetouchParameter) -> Bool {
        guard let index = parameters.firstIndex(of: parameter), index > 0 else { return false }
        return parameters[index - 1].group != parameter.group
    }

    private func dial(for parameter: RetouchParameter) -> some View {
        let value = adjustments[parameter]
        let selected = selection == parameter
        let tint = FineTunePalette.color(for: value)
        return VStack(spacing: 4) {
            ZStack {
                Circle().fill(.white.opacity(selected ? 0.16 : 0.06))
                Circle().stroke(.white.opacity(selected ? 0.30 : 0.14), lineWidth: 1.2)
                ParameterArc(value: value, range: parameter.range)
                    .stroke(tint, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                Image(systemName: parameter.icon)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(value == 0 ? .white.opacity(selected ? 1 : 0.8) : tint)
            }
            .frame(width: 46, height: 46)
            .overlay(alignment: .topTrailing) {
                if parameter.requiresRAW {
                    RawBadge().offset(x: 6, y: -4)
                }
            }
            .scaleEffect(selected ? 1.08 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.85), value: selected)
            // 被 AI 或用户改动过的参数在图标下方亮起小圆点。
            Circle()
                .fill(.white.opacity(0.9))
                .frame(width: 4, height: 4)
                .opacity(touched.contains(parameter) ? 1 : 0)
        }
        .contentShape(Rectangle())
        .onTapGesture { selection = parameter }
        .highPriorityGesture(TapGesture(count: 2).onEnded {
            guard isEnabled else { return }
            resetFeedback.impactOccurred()
            onReset(parameter)
        })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(parameter.requiresRAW ? "\(parameter.title)，RAW 专属" : parameter.title)
        .accessibilityValue(parameter.formatted(value))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAdjustableAction { direction in
            guard isEnabled else { return }
            let delta = parameter.step * 5
            switch direction {
            case .increment: onNudge(parameter, delta)
            case .decrement: onNudge(parameter, -delta)
            @unknown default: break
            }
        }
    }
}

/// 从 12 点方向出发的圆弧进度：正值顺时针，负值逆时针。
private struct ParameterArc: Shape {
    let value: Double
    let range: ClosedRange<Double>

    func path(in rect: CGRect) -> Path {
        let magnitude = abs(value) / max(abs(range.lowerBound), abs(range.upperBound))
        guard magnitude > 0 else { return Path() }
        let radius = min(rect.width, rect.height) / 2
        var path = Path()
        path.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: radius,
                    startAngle: .degrees(-90),
                    endAngle: .degrees(-90 + 360 * magnitude * (value >= 0 ? 1 : -1)),
                    clockwise: value < 0)
        return path
    }
}

private struct RawBadge: View {
    var body: some View {
        Text("RAW")
            .font(.system(size: 7, weight: .bold))
            .foregroundStyle(.black)
            .padding(.horizontal, 3)
            .padding(.vertical, 1)
            .background(FineTunePalette.positive, in: Capsule())
    }
}
