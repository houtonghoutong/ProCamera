import Vision
import CoreImage
import UIKit

/// 一帧画面里的检测结果，坐标都是归一化的（原点在左上角）。
struct VisionDetection {
    var persons: [CGRect] = []
    /// 人形检测没有给出有效结果时才做的人脸兜底，用于近景只拍到头肩的情况。
    var faces: [CGRect] = []
}

/// Runs VNDetectHumanRectanglesRequest on each video frame and reports
/// the bounding boxes in normalised 0-1 coords (origin top-left).
/// 人形检测给不出框时（近距离只有头肩），自动再跑一次人脸检测作为兜底。
final class VisionTracker {

    var onDetection: ((VisionDetection) -> Void)?

    private let requestHandler = VNSequenceRequestHandler()
    private var isRunning = false
    private let queue = DispatchQueue(label: "com.procamera.vision", qos: .userInteractive)

    /// 面积占比小于这个值的人形框当作噪声丢弃。
    private static let minimumPersonArea: CGFloat = 0.002
    private static let minimumFaceConfidence: Float = 0.4
    private static let minimumFaceWidth: CGFloat = 0.03
    /// 人脸兜底每 3 帧跑一次，中间两帧沿用上一次的结果：既省电，也不会让对齐状态来回跳。
    private static let faceInterval = 3

    private var faceFrame = 0
    private var cachedFaces: [CGRect] = []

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
                var detection = VisionDetection()
                detection.persons = (request.results ?? [])
                    .map { Self.normalized($0.boundingBox) }
                    .filter { $0.width * $0.height >= Self.minimumPersonArea }
                if detection.persons.isEmpty {
                    if self.faceFrame % Self.faceInterval == 0 {
                        self.cachedFaces = Self.detectFaces(in: pixelBuffer)
                    }
                    self.faceFrame += 1
                    detection.faces = self.cachedFaces
                } else {
                    self.cachedFaces = []
                    self.faceFrame = 0
                }
                DispatchQueue.main.async { self.onDetection?(detection) }
            } catch {
                // Silently ignore frame errors
            }
        }
    }

    private static func detectFaces(in pixelBuffer: CVPixelBuffer) -> [CGRect] {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        guard (try? handler.perform([request])) != nil else { return [] }
        return (request.results ?? []).compactMap { observation in
            guard observation.confidence >= minimumFaceConfidence else { return nil }
            let box = normalized(observation.boundingBox)
            return box.width >= minimumFaceWidth ? box : nil
        }
    }

    /// Vision uses bottom-left origin; convert to top-left
    private static func normalized(_ b: CGRect) -> CGRect {
        CGRect(x: b.origin.x,
               y: 1 - b.origin.y - b.height,
               width: b.width,
               height: b.height)
    }
}

// MARK: - Alignment rules
enum SilhouetteAlignment {
    static let entryThreshold = 0.45
    static let exitThreshold = 0.40
    static let hapticCooldown: TimeInterval = 1.5

    /// 人脸兜底的容差：脸可以偏离剪影头部区域多远（相对剪影的宽 / 高）。已经对齐时再放宽一圈，避免状态来回跳。
    private static let faceToleranceX: CGFloat = 0.18
    private static let faceToleranceY: CGFloat = 0.12
    private static let exitSlack: CGFloat = 1.3

    static func matches(overlap: CGFloat, wasMatching: Bool) -> Bool {
        overlap >= (wasMatching ? exitThreshold : entryThreshold)
    }

    /// 剪影的头部 / 上半身区域。不同姿态的头肩占比不同，区域取到腰部或胸口，并向外放宽一圈。
    static func headRegion(of target: CGRect, pose: PoseType, slack: CGFloat = 1) -> CGRect {
        let upper: CGFloat
        switch pose {
        case .fullBody: upper = 0.50   // 头顶到腰
        case .halfBody: upper = 0.80   // 半身剪影几乎整段都是头肩
        case .seated:   upper = 0.55   // 头顶到腰
        }
        let dx = target.width * faceToleranceX * slack
        let dy = target.height * faceToleranceY * slack
        return CGRect(x: target.minX - dx, y: target.minY - dy,
                      width: target.width + dx * 2, height: target.height * upper + dy * 2)
    }

    /// 人脸兜底的对齐判定：脸中心落进头部 / 上半身区域就算对齐。
    static func faceMatches(face: CGRect, target: CGRect, pose: PoseType, wasMatching: Bool) -> Bool {
        headRegion(of: target, pose: pose, slack: wasMatching ? exitSlack : 1)
            .contains(CGPoint(x: face.midX, y: face.midY))
    }

    /// 只有人脸、没有身形时的移动提示：把脸往头部区域里带。
    static func faceHint(face: CGRect, target: CGRect, pose: PoseType) -> DirectionHint? {
        let region = headRegion(of: target, pose: pose)
        let dx = region.midX - face.midX
        let dy = region.midY - face.midY
        let threshold: CGFloat = 0.06
        if abs(dx) > abs(dy) {
            return dx > threshold ? DirectionHint(text: "→ 往右移") : DirectionHint(text: "← 往左移")
        }
        return dy > threshold ? DirectionHint(text: "↓ 往前走") : DirectionHint(text: "↑ 退后一点")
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
