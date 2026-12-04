import SwiftUI

/// Renders the professional viewfinder guide (L-shaped corner marks + smooth human outline)
/// on top of the camera preview. `state` rect is in normalised 0–1 view coordinates (origin top-left).
struct SilhouetteOverlayView: View {
    @Binding var state: SilhouetteState?
    var matchGreen: Bool = false

    var body: some View {
        GeometryReader { geo in
            if let s = state {
                let frame = normRect(s.rect, in: geo.size)
                SilhouetteFigure(pose: s.pose, tone: SilhouetteTone(locked: s.isLocked, matched: matchGreen))
                    .frame(width: frame.width, height: frame.height)
                    .contentShape(PoseShape(pose: s.pose))
                    // Only attach gestures when unlocked; locked silhouette is fully pass-through
                    .modifier(SilhouetteGestureModifier(
                        state: $state,
                        frozen: s.isLocked,
                        viewSize: geo.size
                    ))
                    .position(x: frame.midX, y: frame.midY)
                    // Hit-testing only on the shape itself when unlocked
                    .allowsHitTesting(!s.isLocked)
                    .transition(.opacity)
            }
        }
        // GeometryReader itself must not steal taps outside the shape frame
        .allowsHitTesting(state?.isLocked == false && state != nil)
        .accessibilityHidden(true)
    }

    // MARK: - Helpers
    private func normRect(_ r: CGRect, in size: CGSize) -> CGRect {
        CGRect(x: r.origin.x * size.width,
               y: r.origin.y * size.height,
               width: r.width  * size.width,
               height: r.height * size.height)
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

    var body: some View {
        let shape = PoseShape(pose: pose)
        ZStack {
            // 极淡的微光填充 + 柔和细线勾勒
            shape.fill(tone.color.opacity(0.08))
            shape.stroke(tone.color.opacity(0.85),
                         style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                .shadow(color: .black.opacity(0.35), radius: 1, y: 0.5)
            if tone == .matched {
                BreathingGlow(shape: shape, color: tone.color)
                    .transition(.opacity)
            }
            ViewfinderCorners()
                .stroke(tone.color, style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
        }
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

// MARK: - Gesture modifier

private struct SilhouetteGestureModifier: ViewModifier {
    @Binding var state: SilhouetteState?
    let frozen: Bool
    let viewSize: CGSize

    // Stable base rect captured at drag start
    @State private var dragBase: CGRect?
    // Live scale applied during the pinch (shown in real-time)
    @GestureState private var liveScale: CGFloat = 1.0

    func body(content: Content) -> some View {
        if frozen {
            content
        } else {
            content
                .scaleEffect(liveScale)
                .simultaneousGesture(dragGesture)
                .simultaneousGesture(pinchGesture)
        }
    }

    // MARK: Drag — minimumDistance:4 prevents single-tap from triggering a move
    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { value in
                guard var cur = state else { return }
                // Latch the starting rect on first change event
                if dragBase == nil { dragBase = cur.rect }
                guard let base = dragBase else { return }

                // Convert pixel delta → normalised 0-1 delta
                let dx = value.translation.width  / viewSize.width
                let dy = value.translation.height / viewSize.height

                // Clamp so the silhouette cannot be dragged fully off-screen
                let newX = (base.origin.x + dx).clamped(to: -base.width  * 0.5 ... 1.0 - base.width  * 0.5)
                let newY = (base.origin.y + dy).clamped(to: -base.height * 0.5 ... 1.0 - base.height * 0.5)

                cur.rect = CGRect(x: newX, y: newY, width: base.width, height: base.height)
                state = cur
            }
            .onEnded { _ in dragBase = nil }
    }

    // MARK: Pinch — real-time scale via @GestureState, committed on end
    private var pinchGesture: some Gesture {
        MagnificationGesture(minimumScaleDelta: 0.02)
            .updating($liveScale) { value, gestureState, _ in
                gestureState = value
            }
            .onEnded { scale in
                guard var cur = state else { return }
                // Apply scale around the current centre
                let newW = (cur.rect.width  * scale).clamped(to: 0.08 ... 1.0)
                let newH = (cur.rect.height * scale).clamped(to: 0.08 ... 1.0)
                let cx = cur.rect.midX
                let cy = cur.rect.midY
                cur.rect = CGRect(x: cx - newW / 2, y: cy - newH / 2,
                                  width: newW, height: newH)
                state = cur
            }
    }
}

// MARK: - Comparable clamping helper
private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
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
