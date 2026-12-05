import SwiftUI
import UIKit

/// Renders the professional viewfinder guide (L-shaped corner marks + smooth human outline)
/// on top of the camera preview. `state` rect is in normalised 0–1 view coordinates (origin top-left).
///
/// 手势分工：双指捏合由预览层和这里的热区统一转给 `CameraView`（未锁定时缩放剪影，其余情况变焦），
/// 这里只负责拖拽热区和双击复位。
struct SilhouetteOverlayView: View {
    @Binding var state: SilhouetteState?
    var matchGreen: Bool = false
    /// 全屏缩放的活跃记录，拖拽热区据此在捏合期间让位。
    var pinchActivity = PinchActivity()
    /// 落在热区上的双指捏合，和落在预览层上的捏合走同一个处理函数。
    var onPinch: (CameraPreviewView.ZoomPinch) -> Void = { _ in }

    @State private var dragBase: CGRect?
    @State private var isDragging = false
    @State private var snappedX: CGFloat?
    @State private var snappedY: CGFloat?
    @State private var snapFeedback = UISelectionFeedbackGenerator()

    /// 剪影中心离参考线多近（pt）时磁吸。
    private let snapThreshold: CGFloat = 7
    /// 中轴线与两条三分线。
    private static let guides: [CGFloat] = [1.0 / 3.0, 0.5, 2.0 / 3.0]
    private static let spring = Animation.spring(response: 0.25, dampingFraction: 0.85)

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // 让容器铺满全屏，但不在取景器上拦截点击（对焦仍然可用）。
                Color.clear.allowsHitTesting(false)
                if let s = state {
                    let frame = normRect(s.rect, in: geo.size)
                    if let snappedX {
                        SnapGuide(horizontal: false, length: geo.size.height)
                            .position(x: snappedX * geo.size.width, y: geo.size.height / 2)
                    }
                    if let snappedY {
                        SnapGuide(horizontal: true, length: geo.size.width)
                            .position(x: geo.size.width / 2, y: snappedY * geo.size.height)
                    }
                    SilhouetteFigure(pose: s.pose,
                                     tone: SilhouetteTone(locked: s.isLocked, matched: matchGreen),
                                     isLifted: isDragging)
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                        .allowsHitTesting(false)
                    // 透明触控热区：至少 120×160pt，缩得很小时也点得到；锁定后完全让给取景器。
                    SilhouetteDragHandle(
                        viewSize: geo.size,
                        isEnabled: !s.isLocked,
                        pinchActivity: pinchActivity,
                        onBegan: beginDrag,
                        onChanged: { drag(by: $0, viewSize: geo.size) },
                        onEnded: endDrag,
                        onDoubleTap: resetSilhouette,
                        onPinch: onPinch)
                        .frame(width: max(frame.width, 120), height: max(frame.height, 160))
                        .position(x: frame.midX, y: frame.midY)
                }
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: - Helpers
    private func normRect(_ r: CGRect, in size: CGSize) -> CGRect {
        CGRect(x: r.origin.x * size.width,
               y: r.origin.y * size.height,
               width: r.width  * size.width,
               height: r.height * size.height)
    }

    // MARK: - Drag
    private func beginDrag() {
        guard let current = state, !current.isLocked else { return }
        dragBase = current.rect
        snapFeedback.prepare()
        withAnimation(Self.spring) { isDragging = true }
    }

    /// `translation` 是相对拖拽起点的归一化位移。
    private func drag(by translation: CGSize, viewSize: CGSize) {
        guard var current = state, !current.isLocked, let base = dragBase else { return }
        let (x, guideX) = snapped(base.midX + translation.width, in: viewSize.width)
        let (y, guideY) = snapped(base.midY + translation.height, in: viewSize.height)
        // 吸到新的参考线上时轻震一下。
        if guideX != snappedX {
            snappedX = guideX
            if guideX != nil { snapFeedback.selectionChanged() }
        }
        if guideY != snappedY {
            snappedY = guideY
            if guideY != nil { snapFeedback.selectionChanged() }
        }
        current.rect.origin = CGPoint(x: x - base.width / 2, y: y - base.height / 2)
        current.keepOnScreen()
        state = current
    }

    private func endDrag() {
        dragBase = nil
        withAnimation(Self.spring) {
            isDragging = false
            snappedX = nil
            snappedY = nil
        }
    }

    /// 中心靠近中轴线或三分线时吸上去，返回吸附后的坐标和吸到的参考线。
    private func snapped(_ center: CGFloat, in length: CGFloat) -> (CGFloat, CGFloat?) {
        let guide = Self.guides.first { abs($0 - center) * length < snapThreshold }
        return (guide ?? center, guide)
    }

    /// 双击剪影：回到 AI 建议的位置和大小。
    private func resetSilhouette() {
        guard var current = state, !current.isLocked else { return }
        current.rect = current.defaultRect
        snapFeedback.selectionChanged()
        withAnimation(Self.spring) { state = current }
    }
}

/// 记录全屏双指缩放最近一次活跃的时间。拖拽热区据此判断"正在捏合"，捏合期间不再跟随单指移动。
final class PinchActivity {
    /// 缩放手势结束后仍视为捏合的时间，给拖拽留出恢复的余地。
    private let hold: TimeInterval = 0.25
    private var lastUpdate: TimeInterval = -.infinity

    func mark() { lastUpdate = ProcessInfo.processInfo.systemUptime }
    var isActive: Bool { ProcessInfo.processInfo.systemUptime - lastUpdate < hold }
}

/// 剪影的透明拖拽热区。用 UIKit 手势而不是 SwiftUI 的 DragGesture，是因为它可以只认单指：
/// 拖拽手势在双指捏合期间主动让位，捏合时剪影不会跟着其中一根手指乱跑。
private struct SilhouetteDragHandle: UIViewRepresentable {
    /// 取景器全屏尺寸，用来把位移换算成 0–1。
    let viewSize: CGSize
    let isEnabled: Bool
    let pinchActivity: PinchActivity
    let onBegan: () -> Void
    let onChanged: (CGSize) -> Void
    let onEnded: () -> Void
    let onDoubleTap: () -> Void
    let onPinch: (CameraPreviewView.ZoomPinch) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        let doubleTap = UITapGestureRecognizer(target: context.coordinator,
                                               action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        // 捏合手势直接挂在热区上：手指落在剪影里也能缩放剪影，不会被热区挡住。
        let pinch = UIPinchGestureRecognizer(target: context.coordinator,
                                             action: #selector(Coordinator.handlePinch(_:)))
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(pinch)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
        view.isUserInteractionEnabled = isEnabled
    }

    final class Coordinator: NSObject {
        var parent: SilhouetteDragHandle
        /// 捏合让位期间累积的位移，恢复拖拽时从这里重新起算，避免跳变。
        private var translationBase: CGPoint = .zero
        private var wasYielding = false

        init(parent: SilhouetteDragHandle) { self.parent = parent }

        @objc func handlePan(_ pan: UIPanGestureRecognizer) {
            switch pan.state {
            case .began:
                translationBase = .zero
                wasYielding = false
                parent.onBegan()
                parent.onChanged(.zero)
            case .changed:
                let translation = pan.translation(in: pan.view)
                // 双指捏合进行中（或热区里不止一根手指）：拖拽让位，只记住位移。
                if parent.pinchActivity.isActive || pan.numberOfTouches > 1 {
                    wasYielding = true
                    return
                }
                if wasYielding {
                    wasYielding = false
                    translationBase = translation
                    parent.onBegan()
                }
                parent.onChanged(CGSize(width: (translation.x - translationBase.x) / parent.viewSize.width,
                                        height: (translation.y - translationBase.y) / parent.viewSize.height))
            case .ended, .cancelled, .failed:
                wasYielding = false
                parent.onEnded()
            default:
                break
            }
        }

        @objc func handleDoubleTap(_ tap: UITapGestureRecognizer) {
            guard tap.state == .ended else { return }
            parent.onDoubleTap()
        }

        @objc func handlePinch(_ pinch: UIPinchGestureRecognizer) {
            switch pinch.state {
            case .began: parent.onPinch(.began)
            case .changed: parent.onPinch(.changed(pinch.scale))
            case .ended, .cancelled, .failed: parent.onPinch(.ended)
            default: break
            }
        }
    }
}

/// 磁吸时闪现的极细参考线。
private struct SnapGuide: View {
    let horizontal: Bool
    let length: CGFloat

    var body: some View {
        Rectangle()
            .fill(.white.opacity(0.6))
            .frame(width: horizontal ? length : 0.75, height: horizontal ? 0.75 : length)
            .shadow(color: .black.opacity(0.45), radius: 1)
            .allowsHitTesting(false)
    }
}

// MARK: - Tone

/// 未锁定为象牙白，锁定等待对齐为琥珀黄，对齐达标为翡翠绿。
enum SilhouetteTone: Equatable {
    case editing, tracking, matched

    init(locked: Bool, matched: Bool) {
        if matched { self = .matched } else { self = locked ? .tracking : .editing }
    }

    var color: Color {
        switch self {
        case .editing:  return Color(red: 1.00, green: 0.97, blue: 0.89)   // 象牙白
        case .tracking: return Color(red: 1.00, green: 0.77, blue: 0.30)   // 琥珀黄
        case .matched:  return Color(red: 0.20, green: 0.84, blue: 0.56)   // 翡翠绿
        }
    }
}

// MARK: - Figure

private struct SilhouetteFigure: View {
    let pose: PoseType
    let tone: SilhouetteTone
    var isLifted = false

    var body: some View {
        let shape = PoseShape(pose: pose)
        ZStack {
            // 极淡的微光填充 + 1.2pt 细线勾勒，配柔和深色外投影，亮背景上也看得清。
            shape.fill(tone.color.opacity(isLifted ? 0.12 : 0.07))
            shape.stroke(tone.color.opacity(isLifted ? 1 : 0.9),
                         style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
            if tone == .matched {
                BreathingGlow(shape: shape, color: tone.color)
                    .transition(.opacity)
            }
            ViewfinderCorners()
                .stroke(tone.color, style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
        }
        // 拖动时轻微"抬起"：放大 3%，松手回弹。
        .scaleEffect(isLifted ? 1.03 : 1)
        .animation(.spring(response: 0.25, dampingFraction: 0.85), value: isLifted)
        .animation(.easeInOut(duration: 0.35), value: tone)
    }
}

/// 对齐后的轻微呼吸微光。
private struct BreathingGlow<S: Shape>: View {
    let shape: S
    let color: Color

    var body: some View {
        shape.stroke(color, lineWidth: 2.5)
            .phaseAnimator([false, true]) { content, bright in
                content
                    .opacity(bright ? 0.75 : 0.2)
                    .blur(radius: bright ? 7 : 3)
            } animation: { _ in
                .easeInOut(duration: 1.1)
            }
            .allowsHitTesting(false)
    }
}

// MARK: - Viewfinder corner marks

/// 圆角四角 L 形取景角标，代替完整四边实线框。
struct ViewfinderCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let length = min(max(min(rect.width, rect.height) * 0.16, 14), 34)
        let radius = min(6, length / 3)
        var path = Path()
        let corners: [(CGPoint, CGFloat, CGFloat)] = [
            (CGPoint(x: rect.minX, y: rect.minY), 1, 1),
            (CGPoint(x: rect.maxX, y: rect.minY), -1, 1),
            (CGPoint(x: rect.maxX, y: rect.maxY), -1, -1),
            (CGPoint(x: rect.minX, y: rect.maxY), 1, -1)
        ]
        for (corner, sx, sy) in corners {
            path.move(to: CGPoint(x: corner.x, y: corner.y + sy * length))
            path.addLine(to: CGPoint(x: corner.x, y: corner.y + sy * radius))
            path.addQuadCurve(to: CGPoint(x: corner.x + sx * radius, y: corner.y), control: corner)
            path.addLine(to: CGPoint(x: corner.x + sx * length, y: corner.y))
        }
        return path
    }
}

// MARK: - Smooth Bézier human outlines

/// 一段右半身的三次贝塞尔曲线（坐标：x 为相对中线的宽度比例，y 为 0~1 高度比例）。
private struct BodyCurve {
    let to: CGPoint
    let c1: CGPoint
    let c2: CGPoint

    init(_ to: (CGFloat, CGFloat), _ c1: (CGFloat, CGFloat), _ c2: (CGFloat, CGFloat)) {
        self.to = CGPoint(x: to.0, y: to.1)
        self.c1 = CGPoint(x: c1.0, y: c1.1)
        self.c2 = CGPoint(x: c2.0, y: c2.1)
    }
}

/// 由右半身轮廓镜像出完整、左右对称的单一闭合剪影。起点和终点都应位于中线（x = 0）。
private func symmetricOutline(_ curves: [BodyCurve], in bounds: CGRect) -> Path {
    // 留出一点边距，让剪影位于取景角标内侧。
    let rect = bounds.insetBy(dx: bounds.width * 0.04, dy: bounds.height * 0.02)
    func map(_ point: CGPoint, mirrored: Bool = false) -> CGPoint {
        CGPoint(x: rect.midX + (mirrored ? -point.x : point.x) * rect.width,
                y: rect.minY + point.y * rect.height)
    }
    let start = CGPoint(x: 0, y: 0)
    let starts = [start] + curves.map(\.to)
    var path = Path()
    path.move(to: map(start))
    for curve in curves {
        path.addCurve(to: map(curve.to), control1: map(curve.c1), control2: map(curve.c2))
    }
    for index in curves.indices.reversed() {
        let curve = curves[index]
        path.addCurve(to: map(starts[index], mirrored: true),
                      control1: map(curve.c2, mirrored: true),
                      control2: map(curve.c1, mirrored: true))
    }
    path.closeSubpath()
    return path
}

struct PoseShape: Shape {
    let pose: PoseType

    func path(in rect: CGRect) -> Path {
        switch pose {
        case .fullBody: return FullBodyShape().path(in: rect)
        case .halfBody: return HalfBodyShape().path(in: rect)
        case .seated:   return SeatedShape().path(in: rect)
        }
    }
}

struct FullBodyShape: Shape {
    private static let curves: [BodyCurve] = [
        BodyCurve((0.135, 0.060), (0.075, 0.000), (0.135, 0.027)),   // 头顶 → 头侧
        BodyCurve((0.055, 0.125), (0.135, 0.095), (0.090, 0.118)),  // 下颌
        BodyCurve((0.060, 0.150), (0.050, 0.135), (0.052, 0.145)),  // 颈
        BodyCurve((0.290, 0.185), (0.100, 0.170), (0.230, 0.165)),  // 肩线
        BodyCurve((0.360, 0.250), (0.340, 0.190), (0.360, 0.215)),  // 肩头
        BodyCurve((0.350, 0.500), (0.370, 0.340), (0.370, 0.440)),  // 手臂外侧
        BodyCurve((0.290, 0.510), (0.340, 0.530), (0.300, 0.530)),  // 手
        BodyCurve((0.240, 0.280), (0.280, 0.420), (0.260, 0.340)),  // 手臂内侧
        BodyCurve((0.210, 0.500), (0.225, 0.360), (0.200, 0.430)),  // 腰侧
        BodyCurve((0.140, 0.950), (0.230, 0.640), (0.170, 0.840)),  // 腿外侧
        BodyCurve((0.160, 1.000), (0.155, 0.970), (0.170, 0.990)),  // 脚跟
        BodyCurve((0.035, 0.995), (0.120, 1.005), (0.060, 1.000)),  // 脚
        BodyCurve((0.030, 0.560), (0.040, 0.840), (0.025, 0.660)),  // 腿内侧
        BodyCurve((0.000, 0.530), (0.030, 0.540), (0.015, 0.530))   // 裆
    ]

    func path(in rect: CGRect) -> Path { symmetricOutline(Self.curves, in: rect) }
}

struct HalfBodyShape: Shape {
    private static let curves: [BodyCurve] = [
        BodyCurve((0.200, 0.170), (0.110, 0.000), (0.200, 0.070)),  // 头
        BodyCurve((0.100, 0.360), (0.200, 0.270), (0.150, 0.330)),  // 下颌
        BodyCurve((0.110, 0.440), (0.095, 0.390), (0.100, 0.420)),  // 颈
        BodyCurve((0.400, 0.550), (0.180, 0.480), (0.360, 0.480)),  // 肩线
        BodyCurve((0.460, 1.000), (0.450, 0.620), (0.460, 0.800)),  // 手臂外侧
        BodyCurve((0.000, 1.000), (0.300, 1.000), (0.150, 1.000))   // 底边
    ]

    func path(in rect: CGRect) -> Path { symmetricOutline(Self.curves, in: rect) }
}

struct SeatedShape: Shape {
    private static let curves: [BodyCurve] = [
        BodyCurve((0.130, 0.080), (0.075, 0.000), (0.130, 0.036)),  // 头
        BodyCurve((0.060, 0.165), (0.130, 0.125), (0.092, 0.157)),  // 下颌
        BodyCurve((0.065, 0.192), (0.055, 0.175), (0.057, 0.187)),  // 颈
        BodyCurve((0.280, 0.228), (0.105, 0.212), (0.225, 0.208)),  // 肩线
        BodyCurve((0.340, 0.290), (0.325, 0.232), (0.340, 0.258)),  // 肩头
        BodyCurve((0.345, 0.520), (0.350, 0.380), (0.355, 0.470)),  // 手臂外侧
        BodyCurve((0.285, 0.545), (0.338, 0.552), (0.298, 0.556)),  // 手（搭在腿上）
        BodyCurve((0.235, 0.330), (0.270, 0.450), (0.250, 0.380)),  // 手臂内侧
        BodyCurve((0.215, 0.560), (0.225, 0.420), (0.205, 0.500)),  // 腰侧
        BodyCurve((0.370, 0.650), (0.260, 0.585), (0.350, 0.600)),  // 大腿
        BodyCurve((0.355, 0.720), (0.395, 0.680), (0.375, 0.705)),  // 膝盖
        BodyCurve((0.290, 0.960), (0.345, 0.800), (0.300, 0.880)),  // 小腿
        BodyCurve((0.110, 1.000), (0.310, 1.005), (0.180, 1.000)),  // 脚
        BodyCurve((0.070, 0.720), (0.110, 0.880), (0.070, 0.790)),  // 小腿内侧
        BodyCurve((0.000, 0.690), (0.050, 0.700), (0.020, 0.690))   // 两膝之间
    ]

    func path(in rect: CGRect) -> Path { symmetricOutline(Self.curves, in: rect) }
}
