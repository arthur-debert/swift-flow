import SwiftUI
import Testing
@testable import SwiftFlow

@Suite("Edge strokes")
@MainActor
struct EdgeStrokeTests {
    @Test func strokesFollowTheStartingHandleAndCurrentNode() {
        let store = FlowStore<String>()
        store.addNode(FlowNode(id: "a", position: .zero, data: "image"))
        let plain = FlowCanvas(store: store)
        let image = EdgeStroke(color: .teal, lineWidth: 3)
        let mask = EdgeStroke(color: .orange, lineWidth: 2)
        let styled = plain.edgeStroke { node, handle in
            guard node.data == "image" else { return nil }
            return handle == "in" ? mask : image
        }
        #expect(plain.stroke(nodeID: "a", handleID: "out") == nil)
        #expect(styled.stroke(nodeID: "a", handleID: "out") == image)
        #expect(styled.stroke(nodeID: "a", handleID: "in") == mask)
        store.removeNode("a")
        #expect(styled.stroke(nodeID: "a", handleID: "out") == nil)
    }

    @Test func batchesSeparateWidthColorAndStateInStableOrder() {
        let a = EdgeStroke(color: .blue, lineWidth: 3)
        let b = EdgeStroke(color: .blue, lineWidth: 1)
        let c = EdgeStroke(color: .red, lineWidth: 3)
        var batches = EdgeBatches()
        let first = Path(CGRect(x: 0, y: 0, width: 20, height: 20))
        for stroke in [a, b, c] { batches.add(first, stroke: stroke, layer: .normal) }
        batches.add(first, stroke: a, layer: .selected)
        batches.add(first.offsetBy(dx: 50, dy: 0), stroke: a, layer: .normal)
        #expect(batches.order.map(\.stroke) == [a, b, c, a])
        #expect(batches.paths[.init(layer: .normal, stroke: a)]?.boundingRect.width == 70)
    }
}
