import CoreGraphics

enum HandleGeometry {

    static func point(
        for handle: HandleDeclaration,
        in bounds: CGRect,
        inset: CGFloat = 0
    ) -> CGPoint {
        let point: CGPoint
        if let location = handle.normalizedLocation {
            point = CGPoint(
                x: bounds.minX + bounds.width * location.x,
                y: bounds.minY + bounds.height * location.y
            )
        } else {
            point = switch handle.position {
            case .center:
                CGPoint(x: bounds.midX, y: bounds.midY)
            case .top:
                CGPoint(x: bounds.midX, y: bounds.minY)
            case .bottom:
                CGPoint(x: bounds.midX, y: bounds.maxY)
            case .left:
                CGPoint(x: bounds.minX, y: bounds.midY)
            case .right:
                CGPoint(x: bounds.maxX, y: bounds.midY)
            }
        }

        guard inset > 0 else { return point }
        return CGPoint(
            x: min(max(point.x, bounds.minX + inset), bounds.maxX - inset),
            y: min(max(point.y, bounds.minY + inset), bounds.maxY - inset)
        )
    }
}
