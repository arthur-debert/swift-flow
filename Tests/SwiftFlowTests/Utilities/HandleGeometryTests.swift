import CoreGraphics
import Testing
@testable import SwiftFlow

@Suite("Handle Geometry Tests")
struct HandleGeometryTests {

    @Test("Visual inset preserves a normalized handle's position along an edge")
    func visualInsetPreservesPositionAlongEdge() {
        let handle = HandleDeclaration(
            id: "port",
            type: .source,
            position: .bottom,
            normalizedLocation: NormalizedHandleLocation(x: 0.25, y: 1)
        )

        let point = HandleGeometry.point(
            for: handle,
            in: CGRect(x: 0, y: 0, width: 100, height: 60),
            inset: 6
        )

        #expect(point == CGPoint(x: 25, y: 54))
    }

    @Test("Visual inset keeps outlying handles visible")
    func visualInsetClampsOutlyingHandle() {
        let handle = HandleDeclaration(
            id: "port",
            type: .target,
            position: .left,
            normalizedLocation: NormalizedHandleLocation(x: -0.2, y: 0.4)
        )

        let point = HandleGeometry.point(
            for: handle,
            in: CGRect(x: 0, y: 0, width: 100, height: 60),
            inset: 6
        )

        #expect(point == CGPoint(x: 6, y: 24))
    }
}
