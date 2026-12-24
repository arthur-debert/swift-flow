import Foundation
import Testing
import SwiftFlow

@MainActor
struct FlowStoreNodeDragTests {
    let a = FlowNode(id: "a", position: .zero, data: "A")
    let b = FlowNode(id: "b", position: CGPoint(x: 200, y: 0), data: "B")
    let size = CGSize(width: 400, height: 300)
    let translation = CGSize(width: 40, height: 10)

    @Test func reportsCanvasPointerSeparatelyFromPositionsAndUsesActualRelease() {
        let store = FlowStore(nodes: [a, b], viewport: Viewport(offset: CGPoint(x: 30, y: -10), zoom: 2))
        store.configuration.graphOwner = .host
        store.selectNode(a.id)
        store.selectNode(b.id, exclusive: false)
        var events: [NodeDragEvent] = []
        var completed: [[String: CGPoint]] = []
        store.onNodeDrag = { [unowned store] event in
            if case .began = event {
                #expect(store.nodeLookup["a"]?.position == .zero)
                #expect(store.nodeLookup["b"]?.position == CGPoint(x: 200, y: 0))
            }
            if case .ended = event {
                #expect(store.activeInteraction == nil)
                #expect(!store.isNodeDragging)
            }
            events.append(event)
        }
        store.onNodeDragEnded = { positions in
            #expect(events.last == .ended(CGPoint(x: 48, y: 28)))
            completed.append(positions)
        }

        #expect(store.beginNodeDragFromPointer(a.id, mode: .replace))
        store.updateNodeDragFromPointer(translation: translation, at: CGPoint(x: 120, y: 40), canvasSize: size)
        store.endNodeDragFromPointer(at: CGPoint(x: 126, y: 46), canvasSize: size)
        #expect(events == [.began(nodeIDs: ["a", "b"]), .moved(CGPoint(x: 45, y: 25)),
                           .ended(CGPoint(x: 48, y: 28))])
        #expect(completed == [["a": CGPoint(x: 20, y: 5), "b": CGPoint(x: 220, y: 5)]])
    }

    @Test func movingAndReleasingOutsideClearsFeedbackAndSavesTheMove() {
        let store = FlowStore(nodes: [a], viewport: Viewport(offset: CGPoint(x: -60, y: 0)))
        var events: [NodeDragEvent] = []
        var positions: [String: CGPoint]?
        store.onNodeDrag = { events.append($0) }
        store.onNodeDragEnded = { positions = $0 }
        #expect(store.beginNodeDragFromPointer(a.id, mode: .replace))
        store.updateNodeDragFromPointer(translation: translation, at: CGPoint(x: -3, y: 5), canvasSize: size)
        store.endNodeDragFromPointer(at: CGPoint(x: 400, y: 2), canvasSize: size)
        #expect(events == [.began(nodeIDs: ["a"]), .moved(nil), .ended(nil)])
        #expect(positions == ["a": CGPoint(x: 40, y: 10)])
    }

    @Test(arguments: ["cancel", "remove", "synchronize", "load", "replace", "resize", "unchanged"])
    func interruptedOrUnchangedDragClearsFeedbackOnce(_ reason: String) {
        let store = FlowStore(nodes: [a, b])
        var events: [NodeDragEvent] = []
        store.onNodeDrag = { [unowned store] event in
            if event == .cancelled {
                #expect(!store.isNodeDragging)
                #expect(store.activeInteraction == nil)
            }
            events.append(event)
        }
        store.onNodeDragEnded = { _ in Issue.record("No move should be saved") }
        #expect(store.beginNodeDragFromPointer(a.id, mode: .replace))
        store.updateNodeDragFromPointer(translation: translation, at: .zero, canvasSize: size)
        switch reason {
        case "cancel": store.cancelNodeDrag()
        case "remove": store.removeNode(a.id)
        case "synchronize": store.synchronize(nodes: [b], edges: [])
        case "load": store.load(FlowDocument(nodes: [a], edges: []))
        case "replace": store.beginNodeDrag(b.id)
        case "resize": store.beginResizeNodes([b.id])
        case "unchanged": store.updateNodeDrag(translation: .zero)
        default: Issue.record("Unknown cancellation")
        }
        store.endNodeDragFromPointer(at: .zero, canvasSize: size)
        store.cancelNodeDrag()
        #expect(events == [.began(nodeIDs: ["a"]), .moved(.zero), .cancelled])
    }

    @Test func hostCanRestoreAcceptedPositionsFromCancellation() {
        let store = FlowStore(nodes: [a, b])
        store.configuration.graphOwner = .host
        store.onNodeDrag = { [unowned store] event in
            if event == .cancelled { store.synchronize(nodes: [a, b], edges: []) }
        }
        #expect(store.beginNodeDragFromPointer(a.id, mode: .replace))
        store.updateNodeDrag(translation: translation)
        store.cancelNodeDrag()
        #expect(store.nodeLookup[a.id]?.position == .zero)

        #expect(store.beginNodeDragFromPointer(a.id, mode: .replace))
        store.updateNodeDrag(translation: translation)
        store.synchronize(nodes: [b], edges: [])
        #expect(store.nodeLookup[a.id] == nil)
    }

    @Test func programmaticMoveOnlySendsPositionsAndMissingPointerEndsWithoutLocation() {
        let store = FlowStore(nodes: [a])
        var events: [NodeDragEvent] = []
        var completed: [[String: CGPoint]] = []
        store.onNodeDrag = { events.append($0) }
        store.onNodeDragEnded = { completed.append($0) }
        // Keep unqualified references to the original methods source compatible.
        let update = store.updateNodeDrag
        let finish = store.endNodeDrag
        store.beginNodeDrag(a.id)
        update(translation)
        finish()
        #expect(events.isEmpty)
        #expect(store.beginNodeDragFromPointer(a.id, mode: .replace))
        store.updateNodeDrag(translation: translation)
        store.endNodeDrag()
        #expect(events == [.began(nodeIDs: ["a"]), .ended(nil)])
        #expect(completed == [["a": CGPoint(x: 40, y: 10)], ["a": CGPoint(x: 80, y: 20)]])
    }
}
