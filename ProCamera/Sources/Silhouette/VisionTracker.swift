import Vision
import CoreImage
import UIKit
import os

/// 一帧画面里的检测结果，坐标都是相对取景屏幕的归一化坐标（原点在左上角），可以直接和剪影比较。
struct VisionDetection {
    var persons: [CGRect] = []
    /// 人形检测没有给出有效结果时才做的人脸兜底，用于近景只拍到头肩的情况。
    var faces: [CGRect] = []
}

/// 取景画面（视频帧）和屏幕之间的换算。预览层是铺满裁切（aspect fill）的：
/// 3:4 的视频帧铺在更细长的屏幕上时，左右两边会被裁掉一截。
enum ViewfinderGeometry {
    /// 视频帧里在屏幕上可见的区域（相对视频帧的归一化坐标）。
    static func visibleRegion(frameAspect: CGFloat, viewAspect: CGFloat) -> CGRect {
        guard frameAspect > 0, viewAspect > 0, frameAspect.isFinite, viewAspect.isFinite else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        if frameAspect > viewAspect {
            let width = viewAspect / frameAspect
            return CGRect(x: (1 - width) / 2, y: 0, width: width, height: 1)
        }
        let height = frameAspect / viewAspect
        return CGRect(x: 0, y: (1 - height) / 2, width: 1, height: height)
    }

    /// 把视频帧上的归一化矩形换算成屏幕上的归一化矩形。
    static func viewRect(fromFrame rect: CGRect, frameAspect: CGFloat, viewAspect: CGFloat) -> CGRect {
        let visible = visibleRegion(frameAspect: frameAspect, viewAspect: viewAspect)
        return CGRect(x: (rect.minX - visible.minX) / visible.width,
                      y: (rect.minY - visible.minY) / visible.height,
                      width: rect.width / visible.width,
                      height: rect.height / visible.height)
    }
}

/// 在取景视频帧上做人形检测，结果换算到屏幕坐标后回调到主线程。
/// 人形检测给不出框时（近距离只有头肩），自动再跑一次人脸检测作为兜底。
/// 只有剪影锁定、真正需要判断对齐时才工作，并限制在每秒约 12 次，省电也不和拍照抢算力。
final class VisionTracker: @unchecked Sendable {

    /// 在主线程回调。
    var onDetection: ((VisionDetection) -> Void)?

    private struct Config {
        var isEnabled = false
        var pose: PoseType = .fullBody
        /// 取景屏幕的宽高比（宽 / 高）。
        var viewAspect: CGFloat = 9.0 / 19.5
        var isBusy = false
        var lastRun: TimeInterval = 0
    }

    private let config = OSAllocatedUnfairLock(initialState: Config())
    private let requestHandler = VNSequenceRequestHandler()
    private let queue = DispatchQueue(label: "com.procamera.vision", qos: .userInitiated)

    /// 两次检测之间的最短间隔。
    private static let minimumInterval: TimeInterval = 1.0 / 12
    /// 面积占比小于这个值的人形框当作噪声丢弃。
    private static let minimumPersonArea: CGFloat = 0.002
    private static let minimumFaceConfidence: Float = 0.4
    private static let minimumFaceWidth: CGFloat = 0.03
    /// 人脸兜底每 3 次跑一次，中间两次沿用上一次的结果：既省电，也不会让对齐状态来回跳。
    private static let faceInterval = 3

    // 只在 `queue` 上读写。
    private var faceFrame = 0
    private var cachedFaces: [CGRect] = []

    /// 打开 / 关闭检测，并告诉检测器剪影的姿态（全身姿态找全身，半身姿态找上半身）。
    func configure(isEnabled: Bool, pose: PoseType, viewAspect: CGFloat) {
        config.withLock {
            $0.isEnabled = isEnabled
            $0.pose = pose
            if viewAspect > 0, viewAspect.isFinite { $0.viewAspect = viewAspect }
        }
    }

    /// 在视频队列上逐帧调用。
    func processBuffer(_ sampleBuffer: CMSampleBuffer) {
        let now = ProcessInfo.processInfo.systemUptime
        let job = config.withLock { state -> Config? in
            guard state.isEnabled, !state.isBusy, now - state.lastRun >= Self.minimumInterval else { return nil }
            state.isBusy = true
            state.lastRun = now
            return state
        }
        guard let job, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            if job != nil { config.withLock { $0.isBusy = false } }
            return
        }
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.config.withLock { $0.isBusy = false } }
            let width = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
            let height = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
            guard width > 0, height > 0 else { return }
            let frameAspect = width / height
            func toView(_ box: CGRect) -> CGRect {
                ViewfinderGeometry.viewRect(fromFrame: Self.normalized(box), frameAspect: frameAspect,
                                            viewAspect: job.viewAspect)
            }

            let request = VNDetectHumanRectanglesRequest()
            // 半身剪影找上半身；全身和坐姿要找完整人形，框才和剪影的大小对得上。
            request.upperBodyOnly = job.pose == .halfBody
            // 视频帧已经由采集连接转成竖向，和屏幕同向。
            guard (try? self.requestHandler.perform([request], on: pixelBuffer, orientation: .up)) != nil else { return }
            var detection = VisionDetection()
            detection.persons = (request.results ?? [])
                .map { toView($0.boundingBox) }
                .filter { $0.width * $0.height >= Self.minimumPersonArea }
            if detection.persons.isEmpty {
                if self.faceFrame % Self.faceInterval == 0 {
                    self.cachedFaces = Self.detectFaces(in: pixelBuffer).map(toView)
                }
                self.faceFrame += 1
                detection.faces = self.cachedFaces
            } else {
                self.cachedFaces = []
                self.faceFrame = 0
            }
            DispatchQueue.main.async {
                // 检测期间剪影被解锁或清除：这一帧作废。
                guard self.config.withLock({ $0.isEnabled }) else { return }
                self.onDetection?(detection)
            }
        }
    }

    private static func detectFaces(in pixelBuffer: CVPixelBuffer) -> [CGRect] {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        guard (try? handler.perform([request])) != nil else { return [] }
        return (request.results ?? []).compactMap { observation in
            guard observation.confidence >= minimumFaceConfidence,
                  observation.boundingBox.width >= minimumFaceWidth else { return nil }
            return observation.boundingBox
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
