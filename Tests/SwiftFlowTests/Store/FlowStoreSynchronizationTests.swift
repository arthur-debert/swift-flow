import Foundation
import Testing
@testable import SwiftFlow

@MainActor
struct FlowStoreSynchronizationTests {
    let a = FlowNode(id: "a", position: .zero, data: "A")
    let b = FlowNode(id: "b", position: CGPoint(x: 200, y: 0), data: "B")
    let edge = FlowEdge(id: "wire", sourceNodeID: "a", sourceHandleID: "source",
                        targetNodeID: "b", targetHandleID: "target")

    @Test func acceptedChangesPreserveDragAndOnlyRealReleaseSaves() {
        let store = FlowStore(nodes: [a, b])
        store.selectNode(a.id)
        store.focusNode(a.id)
        store.zoom(by: 2, anchor: .zero)
        let viewport = store.viewport
        var completed = [[String: CGPoint]]()
        store.onNodeDragEnded = { completed.append($0) }
        store.beginNodeDrag(a.id)
        store.updateNodeDrag(translation: CGSize(width: 50, height: 10))
        let position = store.nodeLookup[a.id]?.position
        var other = b
        other.position.x += 30
        var echoes = 0
        store.onNodesChange = { _ in echoes += 1 }
        store.onEdgesChange = { _ in echoes += 1 }
        store.undoManager = UndoManager()
        store.synchronize(nodes: [a, other], edges: [edge])
        #expect(store.nodeLookup[a.id]?.position == position)
        #expect(store.nodeLookup[b.id] == other)
        #expect(store.selectedNodeIDs == [a.id])
        #expect(store.focusedTarget == .node(a.id))
        #expect(store.viewport == viewport)
        #expect(echoes == 0)
        #expect(store.undoManager?.canUndo == false)
        store.endNodeDrag()
        #expect(completed.count == 1)
        store.beginNodeDrag(a.id)
        store.synchronize(nodes: [other], edges: [])
        store.endNodeDrag()
        #expect(completed.count == 1)
        #expect(store.selectedNodeIDs.isEmpty)
        #expect(store.focusedTarget == nil)
    }

    @Test func movingAnotherCardKeepsTheInspectorSelection() {
        var config = FlowConfiguration()
        config.selectsNodeOnDrag = false
        let store = FlowStore(nodes: [a, b], configuration: config)
        store.selectNode(b.id)
        #expect(store.beginNodeDragFromPointer(a.id, mode: .replace))
        #expect(store.selectedNodeIDs == [b.id])
        store.endNodeDrag()
        store.beginConnection(nodeID: a.id, handleID: "source", handleType: .source, handlePosition: .bottom)
        #expect(store.selectedNodeIDs == [b.id])
    }

    @Test(arguments: ["source port", "target port", "original wire", "target node"])
    func deletedWireDependencyCancelsDrop(_ removed: String) {
        let store = FlowStore(nodes: [a, b], edges: [edge])
        store.edgeBeingReconnected = { _, _ in edge.id }
        var phases: [ConnectionDragEvent] = []
        store.onConnectionDrag = { phases.append($0) }
        var connected = false
        store.onConnect = { _ in connected = true }
        store.beginConnection(nodeID: "a", handleID: "source", handleType: .source, handlePosition: .bottom)
        store.updateConnection(to: .zero, targetNodeID: "b", targetHandleID: "target")
        store.synchronize(nodes: [a, b], edges: [edge])
        #expect(store.connectionDraft != nil)
        var first = a, second = b
        if removed == "source port" { first.handles = [] }
        if removed == "target port" { second.handles = [] }
        store.synchronize(nodes: removed == "target node" ? [first] : [first, second],
                          edges: removed == "original wire" ? [] : [edge])
        #expect(store.connectionDraft == nil)
        store.endConnection(targetNodeID: "b", targetHandleID: "target")
        #expect(!connected)
        #expect(phases.count == 3)
        if case .cancelled = phases.last {} else { Issue.record("Expected drag cancellation") }
    }
}
