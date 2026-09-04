import CoreGraphics

/// A handle's location within its node, expressed as proportions of the node's size.
///
/// `(0, 0)` is the top-leading corner and `(1, 1)` is the bottom-trailing
/// corner. Values outside `0...1` deliberately place the handle outside the
/// node. ``HandleDeclaration/position`` still determines the direction used
/// to route an edge away from the handle.
public struct NormalizedHandleLocation: Sendable, Hashable, Codable {

    public let x: CGFloat
    public let y: CGFloat

    public init(x: CGFloat, y: CGFloat) {
        self.x = x
        self.y = y
    }
}
