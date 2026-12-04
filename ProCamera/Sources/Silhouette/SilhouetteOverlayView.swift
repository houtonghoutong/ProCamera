import SwiftUI

/// Renders the semi-transparent silhouette on top of the camera preview.
/// `state` rect is in normalised 0–1 view coordinates (origin top-left).
struct SilhouetteOverlayView: View {
    @Binding var state: SilhouetteState?
    var matchGreen: Bool = false

    var body: some View {
        GeometryReader { geo in
            if let s = state {
                let frame = normRect(s.rect, in: geo.size)
                silhouetteShape(pose: s.pose)
                    .fill(fillColor(match: matchGreen).opacity(0.35))
                    .overlay(
                        silhouetteShape(pose: s.pose)
                            .stroke(strokeColor(match: matchGreen), lineWidth: 3)
                    )
                    .frame(width: frame.width, height: frame.height)
                    .contentShape(silhouetteShape(pose: s.pose))
                    // Only attach gestures when unlocked; locked silhouette is fully pass-through
                    .modifier(SilhouetteGestureModifier(
                        state: $state,
                        frozen: s.isLocked,
                        viewSize: geo.size
                    ))
                    .position(x: frame.midX, y: frame.midY)
                    // Hit-testing only on the shape itself when unlocked
                    .allowsHitTesting(!s.isLocked)
            }
        }
        // GeometryReader itself must not steal taps outside the shape frame
        .allowsHitTesting(state?.isLocked == false && state != nil)
    }

    // MARK: - Helpers
    private func normRect(_ r: CGRect, in size: CGSize) -> CGRect {
        CGRect(x: r.origin.x * size.width,
               y: r.origin.y * size.height,
               width: r.width  * size.width,
               height: r.height * size.height)
    }

    private func silhouetteShape(pose: PoseType) -> AnyShape {
        switch pose {
        case .fullBody: return AnyShape(FullBodyShape())
        case .halfBody: return AnyShape(HalfBodyShape())
        case .seated:   return AnyShape(SeatedShape())
        }
    }

    private func fillColor(match: Bool) -> Color { match ? .green : .white }
    private func strokeColor(match: Bool) -> Color { match ? .green : .yellow }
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

// MARK: - Shape definitions (unchanged)

struct FullBodyShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let w = rect.width, h = rect.height
        let headR = w * 0.18
        p.addEllipse(in: CGRect(x: rect.midX - headR, y: rect.minY + h * 0.01,
                                width: headR * 2, height: headR * 2.1))
        let shoulderY = rect.minY + h * 0.22
        let hipY      = rect.minY + h * 0.60
        p.move(to: CGPoint(x: rect.midX - w * 0.30, y: shoulderY))
        p.addLine(to: CGPoint(x: rect.midX - w * 0.25, y: hipY))
        p.addLine(to: CGPoint(x: rect.midX + w * 0.25, y: hipY))
        p.addLine(to: CGPoint(x: rect.midX + w * 0.30, y: shoulderY))
        p.closeSubpath()
        p.move(to: CGPoint(x: rect.midX - w * 0.25, y: hipY))
        p.addLine(to: CGPoint(x: rect.midX - w * 0.28, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.midX - w * 0.10, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.midX - w * 0.05, y: hipY))
        p.closeSubpath()
        p.move(to: CGPoint(x: rect.midX + w * 0.05, y: hipY))
        p.addLine(to: CGPoint(x: rect.midX + w * 0.10, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.midX + w * 0.28, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.midX + w * 0.25, y: hipY))
        p.closeSubpath()
        return p
    }
}

struct HalfBodyShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let w = rect.width, h = rect.height
        let headR = w * 0.20
        p.addEllipse(in: CGRect(x: rect.midX - headR, y: rect.minY + h * 0.01,
                                width: headR * 2, height: headR * 2.2))
        let shoulderY = rect.minY + h * 0.26
        let waistY    = rect.minY + h * 0.72
        p.move(to: CGPoint(x: rect.midX - w * 0.35, y: shoulderY))
        p.addLine(to: CGPoint(x: rect.midX - w * 0.30, y: waistY))
        p.addLine(to: CGPoint(x: rect.midX + w * 0.30, y: waistY))
        p.addLine(to: CGPoint(x: rect.midX + w * 0.35, y: shoulderY))
        p.closeSubpath()
        return p
    }
}

struct SeatedShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let w = rect.width, h = rect.height
        let headR = w * 0.18
        p.addEllipse(in: CGRect(x: rect.midX - headR, y: rect.minY + h * 0.01,
                                width: headR * 2, height: headR * 2.1))
        let shoulderY = rect.minY + h * 0.23
        let seatY     = rect.minY + h * 0.60
        p.move(to: CGPoint(x: rect.midX - w * 0.30, y: shoulderY))
        p.addLine(to: CGPoint(x: rect.midX - w * 0.28, y: seatY))
        p.addLine(to: CGPoint(x: rect.midX + w * 0.28, y: seatY))
        p.addLine(to: CGPoint(x: rect.midX + w * 0.30, y: shoulderY))
        p.closeSubpath()
        p.move(to: CGPoint(x: rect.midX - w * 0.28, y: seatY))
        p.addLine(to: CGPoint(x: rect.midX - w * 0.38, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.midX - w * 0.10, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.midX - w * 0.05, y: seatY))
        p.closeSubpath()
        p.move(to: CGPoint(x: rect.midX + w * 0.05, y: seatY))
        p.addLine(to: CGPoint(x: rect.midX + w * 0.10, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.midX + w * 0.38, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.midX + w * 0.28, y: seatY))
        p.closeSubpath()
        return p
    }
}

// MARK: - AnyShape type-eraser
struct AnyShape: Shape {
    private let pathBuilder: (CGRect) -> Path
    init<S: Shape>(_ shape: S) { pathBuilder = shape.path(in:) }
    func path(in rect: CGRect) -> Path { pathBuilder(rect) }
}
