import Observation
import SwiftUI
import Testing
@testable import SwiftFlow

@Suite("Host edge routes")
@MainActor
struct EdgeRouteTests {
    private func pair() -> FlowStore<String> {
        FlowStore<String>(
            nodes: [
                FlowNode(id: "a", position: .zero, size: CGSize(width: 40, height: 40), data: "a",
                         handles: [HandleDeclaration(id: "out", type: .source, position: .right)]),
                FlowNode(id: "b", position: CGPoint(x: 200, y: 0), size: CGSize(width: 40, height: 40), data: "b",
                         handles: [HandleDeclaration(id: "in", type: .target, position: .left)]),
            ],
            edges: [FlowEdge(id: "e", sourceNodeID: "a", sourceHandleID: "out", targetNodeID: "b", targetHandleID: "in")]
        )
    }

    /// Down 300 points, across, and back up.
    private func detour(_ source: CGPoint, _ target: CGPoint) -> EdgePath {
        var path = Path()
        path.move(to: source)
        path.addLine(to: CGPoint(x: source.x, y: 300))
        path.addLine(to: CGPoint(x: target.x, y: 300))
        path.addLine(to: target)
        return EdgePath(path: path, labelPosition: CGPoint(x: 120, y: 300), hitRadius: 12)
    }

    @Test func clicksAndSelectionRectanglesFollowTheRoute() {
        let store = pair()
        let straight = CGPoint(x: 120, y: 22)
        let below = CGPoint(x: 120, y: 310)
        #expect(store.hitTestEdge(at: straight) == "e")
        #expect(store.hitTestEdge(at: below) == nil)
        var ends: [CGPoint] = []
        store.edgeRoute = { _, source, target in
            ends = [source, target]
            return detour(source, target)
        }
        #expect(store.hitTestEdge(at: straight) == nil)
        #expect(store.hitTestEdge(at: below) == "e")
        #expect(ends == [CGPoint(x: 40, y: 20), CGPoint(x: 200, y: 20)])
        store.selectInRect(SelectionRect(origin: CGPoint(x: 100, y: 280), size: CGSize(width: 40, height: 40)))
        #expect(store.selectedEdgeIDs == ["e"])
        store.edgeRoute = { _, _, _ in nil }
        #expect(store.hitTestEdge(at: straight) == "e")
    }

    @Test func movingANodeLeavesObserversOfTheSelectionAlone() {
        let store = pair()
        store.selectNode("a")
        var notified = false
        withObservationTracking { _ = store.selectedNodeIDs } onChange: { MainActor.assumeIsolated { notified = true } }
        var nodes = store.nodes
        nodes[1].position.y += 30
        store.synchronize(nodes: nodes, edges: store.edges)
        #expect(!notified)
        store.synchronize(nodes: [nodes[1]], edges: [])
        #expect(notified && store.selectedNodeIDs.isEmpty)
    }

    #if os(macOS)
    @Test func theHostDrawsARouteWhoseEndsAreOutsideTheCanvas() throws {
        let store = pair()
        store.edgeRoute = { _, source, target in detour(source, target) }
        // Only the bottom of the detour is on screen.
        store.viewport = Viewport(offset: CGPoint(x: -80, y: -280), zoom: 1)
        var drawn: [String] = []
        var backdropViewport: Viewport?
        let canvas = FlowCanvas(store: store)
            .edgeDrawing { _, edges, _ in drawn = edges.map(\.edge.id) }
            .backdrop { _, viewport, _ in backdropViewport = viewport }
            .frame(width: 80, height: 40)
        let host = NSHostingView(rootView: canvas)
        host.frame = CGRect(x: 0, y: 0, width: 80, height: 40)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        #expect(drawn == ["e"])
        #expect(backdropViewport == store.viewport)
    }
    #endif
}
