import SwiftUI
import AVFoundation

/// UIViewRepresentable that hosts an AVCaptureVideoPreviewLayer.
struct CameraPreviewView: UIViewRepresentable {
    enum ExposureDrag {
        case began
        case changed(CGFloat)
        case ended
    }

    /// 双指捏合：剪影未锁定时驱动相机连续变焦。`scale` 是相对手势起点的倍率。
    enum ZoomPinch {
        case began
        case changed(CGFloat)
        case ended
    }

    let session: AVCaptureSession
    var canAdjustExposure: Bool
    var onTapFocus: (CGPoint, CGPoint) -> Void
    var onExposureDrag: (ExposureDrag) -> Void
    var onPinch: (ZoomPinch) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(preview: self) }

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill

        let tap = UITapGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.handleTap(_:)))
        let pan = UIPanGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.handleExposureDrag(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        let pinch = UIPinchGestureRecognizer(target: context.coordinator,
                                             action: #selector(Coordinator.handlePinch(_:)))
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(pinch)
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        context.coordinator.preview = self
    }

    // MARK: - Coordinator
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var preview: CameraPreviewView

        init(preview: CameraPreviewView) { self.preview = preview }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? PreviewUIView,
                  view.bounds.width > 0, view.bounds.height > 0 else { return }
            let tapPoint = gesture.location(in: view)
            let devicePoint = view.previewLayer.captureDevicePointConverted(fromLayerPoint: tapPoint)
            let viewPoint = CGPoint(x: tapPoint.x / view.bounds.width, y: tapPoint.y / view.bounds.height)
            preview.onTapFocus(viewPoint, devicePoint)
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let velocity = pan.velocity(in: pan.view)
            return preview.canAdjustExposure && abs(velocity.y) > abs(velocity.x)
        }

        @objc func handleExposureDrag(_ pan: UIPanGestureRecognizer) {
            switch pan.state {
            case .began: preview.onExposureDrag(.began)
            case .changed: preview.onExposureDrag(.changed(pan.translation(in: pan.view).y))
            case .ended, .cancelled, .failed: preview.onExposureDrag(.ended)
            default: break
            }
        }

        @objc func handlePinch(_ pinch: UIPinchGestureRecognizer) {
            switch pinch.state {
            case .began: preview.onPinch(.began)
            case .changed: preview.onPinch(.changed(pinch.scale))
            case .ended, .cancelled, .failed: preview.onPinch(.ended)
            default: break
            }
        }
    }
}

final class PreviewUIView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}
