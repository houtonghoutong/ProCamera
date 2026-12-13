import SwiftUI

enum CompositionGrid: String, Sendable {
    case thirds, center, diagonal, none
}

/// `AI 风景取景` / `AI 美食取景` 的返回值。所有字段都做了可选容错：缺字段或类型不对时退化为空，不影响其他字段。
struct LandscapeResponse: Decodable, Sendable {
    /// 模型给出的焦段，已规范成 "2x" 这种写法；是否在本机候选列表内由调用方（LensCandidates.validate）判断。
    let recommendedLens: String?
    let compositionGrid: CompositionGrid
    let moveTip: String?
    let reason: String?

    enum CodingKeys: String, CodingKey {
        case recommendedLens = "recommended_lens"
        case compositionGrid = "composition_grid"
        case moveTip = "move_tip"
        case reason
    }

    init(recommendedLens: String?, compositionGrid: CompositionGrid, moveTip: String?, reason: String?) {
        self.recommendedLens = recommendedLens
        self.compositionGrid = compositionGrid
        self.moveTip = moveTip
        self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // 模型偶尔返回 "4×"、"4X" 或 "4"，统一成 "4x" 写法。
        recommendedLens = LensCandidates.normalize(try? values.decode(String.self, forKey: .recommendedLens))
        let grid = (try? values.decode(String.self, forKey: .compositionGrid))?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        compositionGrid = grid.flatMap(CompositionGrid.init(rawValue:)) ?? .none
        moveTip = Self.short(try? values.decode(String.self, forKey: .moveTip))
        reason = Self.short(try? values.decode(String.self, forKey: .reason))
    }

    private static func short(_ text: String?) -> String? {
        guard let text else { return nil }
        let compact = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return compact.isEmpty ? nil : String(compact.prefix(20))
    }
}

/// 极细半透明构图辅助线，带轻微深色投影，在亮天空和暗部都能看清。
struct CompositionGridOverlay: View {
    let grid: CompositionGrid

    var body: some View {
        GridLines(grid: grid)
            .stroke(.white.opacity(0.55), style: StrokeStyle(lineWidth: 0.75, lineCap: .round))
            .shadow(color: .black.opacity(0.45), radius: 1, y: 0.5)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct GridLines: Shape {
    let grid: CompositionGrid

    func path(in rect: CGRect) -> Path {
        var path = Path()
        func line(_ from: CGPoint, _ to: CGPoint) {
            path.move(to: from)
            path.addLine(to: to)
        }
        switch grid {
        case .thirds:
            for fraction in [1.0 / 3.0, 2.0 / 3.0] {
                let x = rect.minX + rect.width * fraction
                let y = rect.minY + rect.height * fraction
                line(CGPoint(x: x, y: rect.minY), CGPoint(x: x, y: rect.maxY))
                line(CGPoint(x: rect.minX, y: y), CGPoint(x: rect.maxX, y: y))
            }
        case .center:
            line(CGPoint(x: rect.midX, y: rect.minY), CGPoint(x: rect.midX, y: rect.maxY))
            line(CGPoint(x: rect.minX, y: rect.midY), CGPoint(x: rect.maxX, y: rect.midY))
            let size: CGFloat = 18
            path.addEllipse(in: CGRect(x: rect.midX - size / 2, y: rect.midY - size / 2, width: size, height: size))
        case .diagonal:
            line(CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY))
            line(CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.minX, y: rect.maxY))
        case .none:
            break
        }
        return path
    }
}
