import CoreGraphics

enum DragGrip: String, CaseIterable {
    case head, chest, feet, left, right

    var title: String {
        switch self {
        case .head: "从头部拎起"
        case .chest: "从胸部拎起"
        case .feet: "从腿脚拎起"
        case .left: "从左侧拎起"
        case .right: "从右侧拎起"
        }
    }

    static func hit(_ point: CGPoint, within rect: CGRect, upsideDown: Bool) -> DragGrip {
        let x = (point.x - rect.minX) / rect.width
        let height = (point.y - rect.minY) / rect.height
        let y = upsideDown ? 1 - height : height
        if y >= 0.65 { return .head }
        if y <= 0.26 { return .feet }
        if x < 0.29 { return .left }
        if x > 0.71 { return .right }
        return .chest
    }

    var anchorInView: CGPoint {
        switch self {
        case .head: CGPoint(x: 92, y: 146)
        case .chest: CGPoint(x: 92, y: 104)
        case .feet: CGPoint(x: 92, y: 150)
        case .left: CGPoint(x: 60, y: 132)
        case .right: CGPoint(x: 124, y: 132)
        }
    }

    var anchorInSprite: CGPoint {
        switch self {
        case .head: CGPoint(x: 0.50, y: 0.90)
        case .chest: CGPoint(x: 0.50, y: 0.48)
        case .feet: CGPoint(x: 0.50, y: 0.91)
        case .left: CGPoint(x: 0.25, y: 0.81)
        case .right: CGPoint(x: 0.75, y: 0.81)
        }
    }

    var bodyAngle: Double {
        switch self {
        case .feet: .pi
        case .left: 0.45
        case .right: -0.45
        case .head, .chest: 0
        }
    }
}
