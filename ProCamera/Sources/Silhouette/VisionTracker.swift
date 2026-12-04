import Vision
import CoreImage
import UIKit

/// Runs VNDetectHumanRectanglesRequest on each video frame and reports
/// the best bounding box in normalised 0-1 coords (origin top-left).
final class VisionTracker {

    var onDetection: (([CGRect]) -> Void)?

    private let requestHandler = VNSequenceRequestHandler()
    private var isRunning = false
    private let queue = DispatchQueue(label: "com.procamera.vision", qos: .userInteractive)

    func processBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard !isRunning else { return }
        isRunning = true
        queue.async { [weak self] in
            defer { self?.isRunning = false }
            guard let self,
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

            let request = VNDetectHumanRectanglesRequest()
            request.upperBodyOnly = false
            do {
                try self.requestHandler.perform([request], on: pixelBuffer,
                                                orientation: .up)
                let boxes: [CGRect] = (request.results ?? []).map { obs in
                    // Vision uses bottom-left origin; convert to top-left
                    let b = obs.boundingBox
                    return CGRect(x: b.origin.x,
                                  y: 1 - b.origin.y - b.height,
                                  width: b.width,
                                  height: b.height)
                }
                DispatchQueue.main.async { self.onDetection?(boxes) }
            } catch {
                // Silently ignore frame errors
            }
        }
    }
}

// MARK: - IoU helper
enum SilhouetteAlignment {
    static let entryThreshold = 0.45
    static let exitThreshold = 0.40
    static let hapticCooldown: TimeInterval = 1.5

    static func matches(overlap: CGFloat, wasMatching: Bool) -> Bool {
        overlap >= (wasMatching ? exitThreshold : entryThreshold)
    }
}

func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let intersection = a.intersection(b)
    guard !intersection.isNull else { return 0 }
    let inter = intersection.width * intersection.height
    let union = a.width * a.height + b.width * b.height - inter
    return union > 0 ? inter / union : 0
}

// MARK: - Direction hint
struct DirectionHint {
    let text: String
}

func directionHint(person: CGRect, target: CGRect) -> DirectionHint? {
    let iouVal = iou(person, target)
    if SilhouetteAlignment.matches(overlap: iouVal, wasMatching: false) { return nil }

    let dx = target.midX - person.midX
    let dy = target.midY - person.midY
    let threshold: CGFloat = 0.06

    if abs(dx) > abs(dy) {
        return dx > threshold ? DirectionHint(text: "→ 往右移") : DirectionHint(text: "← 往左移")
    } else {
        return dy > threshold ? DirectionHint(text: "↓ 往前走") : DirectionHint(text: "↑ 退后一点")
    }
}
