import SwiftUI

public struct EdgeStyle: Sendable {

    public var strokeColor: Color
    public var selectedStrokeColor: Color
    public var lineWidth: CGFloat
    public var selectedLineWidth: CGFloat
    public var dashPattern: [CGFloat]
    public var animatedDashPattern: [CGFloat]

    public init(
        strokeColor: Color = .gray,
        selectedStrokeColor: Color = .blue,
        lineWidth: CGFloat = 1.5,
        selectedLineWidth: CGFloat = 2.5,
        dashPattern: [CGFloat] = [],
        animatedDashPattern: [CGFloat] = [5, 5]
    ) {
        self.strokeColor = strokeColor
        self.selectedStrokeColor = selectedStrokeColor
        self.lineWidth = lineWidth
        self.selectedLineWidth = selectedLineWidth
        self.dashPattern = dashPattern
        self.animatedDashPattern = animatedDashPattern
    }
}

/// A wire's color and width in screen points. Selection and animation
/// remain independent of the handle that supplies this stroke.
public struct EdgeStroke: Hashable, Sendable {
    public let color: Color
    public let lineWidth: CGFloat

    public init(color: Color, lineWidth: CGFloat) {
        self.color = color
        self.lineWidth = lineWidth
    }
}
