import Foundation

// MARK: - API Response
struct PlacementResponse: Codable {
    let box: [Double]        // [x, y, width, height] normalised 0–1
    let pose: PoseType
    let reason: String

    let recommendedLens: String?
    let lightTip: String?

    enum CodingKeys: String, CodingKey {
        case box, pose, reason
        case recommendedLens = "recommended_lens"
        case lightTip = "light_tip"
    }

    init(box: [Double], pose: PoseType, reason: String) {
        self.box = box
        self.pose = pose
        self.reason = reason
        recommendedLens = nil
        lightTip = nil
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        box = try values.decode([Double].self, forKey: .box)
        pose = try values.decode(PoseType.self, forKey: .pose)
        reason = try values.decode(String.self, forKey: .reason)
        // Ignore malformed advice independently so a valid placement can still be used.
        recommendedLens = try? values.decode(String.self, forKey: .recommendedLens)
        lightTip = try? values.decode(String.self, forKey: .lightTip)
    }

    private init(box: [Double], pose: PoseType, reason: String, recommendedLens: String?, lightTip: String?) {
        self.box = box
        self.pose = pose
        self.reason = reason
        self.recommendedLens = recommendedLens
        self.lightTip = lightTip
    }

    /// 替换焦段建议（校验不通过时传 nil），站位和光线建议保持不变。
    func withLens(_ lens: String?) -> PlacementResponse {
        PlacementResponse(box: box, pose: pose, reason: reason, recommendedLens: lens, lightTip: lightTip)
    }
}

enum PoseType: String, Codable, CaseIterable {
    case fullBody  = "full_body"
    case halfBody  = "half_body"
    case seated    = "seated"

    var label: String {
        switch self {
        case .fullBody: return "站姿全身"
        case .halfBody: return "半身"
        case .seated:   return "坐姿"
        }
    }

    /// 底部浮条用的短标签。
    var shortLabel: String {
        switch self {
        case .fullBody: return "全身"
        case .halfBody: return "半身"
        case .seated:   return "坐姿"
        }
    }
}

// MARK: - Silhouette state

struct SilhouetteState: Equatable {
    var rect: CGRect          // in view-normalised coords 0–1
    var pose: PoseType
    var isLocked: Bool
    /// AI 建议的原始位置与大小，「复位」回到这里。
    var defaultRect: CGRect

    init(rect: CGRect, pose: PoseType, isLocked: Bool, defaultRect: CGRect? = nil) {
        self.rect = rect
        self.pose = pose
        self.isLocked = isLocked
        self.defaultRect = defaultRect ?? rect
    }

    /// 允许的缩放区间（相对默认大小）。
    static let scaleRange: ClosedRange<CGFloat> = 0.25...1.8

    /// 以默认大小为 1x 的当前倍率。
    var scale: CGFloat { defaultRect.width > 0 ? rect.width / defaultRect.width : 1 }

    /// 围绕中心缩放，倍率限制在 0.25x ~ 1.8x。
    mutating func scale(by factor: CGFloat) {
        let current = scale
        guard current > 0, factor > 0 else { return }
        let ratio = min(Self.scaleRange.upperBound, max(Self.scaleRange.lowerBound, current * factor)) / current
        let size = CGSize(width: rect.width * ratio, height: rect.height * ratio)
        rect = CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                      width: size.width, height: size.height)
        keepOnScreen()
    }

    /// 至少留一半在画面内，避免被拖出屏幕后点不到。
    mutating func keepOnScreen() {
        rect.origin.x = min(1 - rect.width * 0.5, max(-rect.width * 0.5, rect.origin.x))
        rect.origin.y = min(1 - rect.height * 0.5, max(-rect.height * 0.5, rect.origin.y))
    }
}
