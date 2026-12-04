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
}

// MARK: - Silhouette state
struct SilhouetteState {
    var rect: CGRect          // in view-normalised coords 0–1
    var pose: PoseType
    var isLocked: Bool
}
