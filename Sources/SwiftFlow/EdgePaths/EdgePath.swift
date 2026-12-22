import SwiftUI

public struct EdgePath: Sendable {

    public let path: Path
    public let labelPosition: CGPoint
    public let labelAngle: Angle
    /// How far from the path a click still selects the edge, in canvas units.
    public let hitRadius: CGFloat

    public init(path: Path, labelPosition: CGPoint, labelAngle: Angle = .zero, hitRadius: CGFloat = 5) {
        self.path = path
        self.labelPosition = labelPosition
        self.labelAngle = labelAngle
        self.hitRadius = hitRadius
    }
}
