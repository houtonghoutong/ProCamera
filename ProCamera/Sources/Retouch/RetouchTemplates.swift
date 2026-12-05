import Foundation

/// 微调页顶部的快捷意图模板。点一下就把一组数值叠加到专业滑块上，用户能直接看到每个参数变了多少。
struct RetouchTemplate: Identifiable, Sendable {
    let id: String
    let title: String
    let mode: ShootingMode
    /// 模板在当前数值上的增量，叠加后按参数范围截断。
    let adjustments: [RetouchParameter: Double]

    static func templates(for mode: ShootingMode) -> [RetouchTemplate] {
        switch mode {
        case .portrait: return portrait
        case .landscape: return landscape
        case .food: return food
        }
    }

    private init(_ id: String, _ title: String, _ mode: ShootingMode, _ adjustments: [RetouchParameter: Double]) {
        self.id = id
        self.title = title
        self.mode = mode
        self.adjustments = adjustments
    }

    // 人像局部调光（人像提亮 / 背景压暗）不能超过 RetouchSafety 的边界，模板数值直接写在边界之内。
    private static let portrait: [RetouchTemplate] = [
        RetouchTemplate("backlight", "✨ 逆光救人脸", .portrait,
                        [.subjectEV: 0.25, .highlights: -0.30, .shadows: 0.25, .exposure: 0.10]),
        RetouchTemplate("fairSkin", "🌸 肤色白皙通透", .portrait,
                        [.exposure: 0.15, .shadows: 0.15, .warmth: -0.12, .tint: 0.10,
                         .vibrance: 0.12, .saturation: -0.08]),
        RetouchTemplate("darkBackground", "🎬 压暗背景", .portrait,
                        [.backgroundEV: -0.25, .vignette: 0.20, .contrast: 0.08]),
        RetouchTemplate("clear", "💎 清晰去灰", .portrait,
                        [.contrast: 0.20, .blackPoint: 0.20, .clarity: 0.18, .sharpness: 0.15,
                         .highlights: -0.08])
    ]

    private static let landscape: [RetouchTemplate] = [
        RetouchTemplate("blueSky", "☁️ 压暗蓝天", .landscape,
                        [.highlights: -0.45, .contrast: 0.15, .vibrance: 0.20, .saturation: 0.05,
                         .exposure: -0.05]),
        RetouchTemplate("punchy", "⛰️ 通透高反差", .landscape,
                        [.contrast: 0.30, .blackPoint: 0.22, .vibrance: 0.22, .clarity: 0.12]),
        RetouchTemplate("warm", "🎞️ 暖调氛围", .landscape,
                        [.warmth: 0.28, .tint: 0.04, .saturation: 0.08, .shadows: 0.08, .vignette: 0.15]),
        RetouchTemplate("sharp", "💎 锐利质感", .landscape,
                        [.sharpness: 0.40, .clarity: 0.30, .contrast: 0.08])
    ]

    private static let food: [RetouchTemplate] = [
        RetouchTemplate("warmTasty", "🍜 暖调诱人", .food,
                        [.warmth: 0.20, .vibrance: 0.16, .saturation: 0.05, .highlights: -0.14]),
        RetouchTemplate("crisp", "✨ 质感锐利", .food,
                        [.sharpness: 0.32, .clarity: 0.24, .contrast: 0.08]),
        RetouchTemplate("retroBrown", "☕️ 复古暖棕", .food,
                        [.warmth: 0.18, .tint: 0.05, .saturation: -0.16, .contrast: 0.10,
                         .shadows: 0.12, .vignette: 0.20]),
        RetouchTemplate("liftShadows", "☀️ 提亮暗部", .food,
                        [.shadows: 0.34, .exposure: 0.12, .vibrance: 0.06])
    ]
}
