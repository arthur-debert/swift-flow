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
        store.configuration.cancelsDragOnHoveredPortRemoval = true
        var phases: [ConnectionDragEvent] = []
        store.onConnectionDrag = { phases.append($0) }
        var connected = false
        store.onConnect = { _ in connected = true }
        store.beginConnection(nodeID: "b", handleID: "target", handleType: .target, handlePosition: .top)
        store.updateConnection(to: .zero, targetNodeID: "a", targetHandleID: "source")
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

    @Test func synchronizationPreservesAllViewFlagsAndReportsOmissions() {
        let store = FlowStore(nodes: [a, b], edges: [edge])
        store.selectNode(a.id)
        store.selectEdge(edge.id, exclusive: false)
        store.setHoveredNode(a.id)
        store.setDropTargetNode(a.id)
        store.setDropTargetEdge(edge.id)
        var changed = a
        changed.data = "renamed"
        var broken = edge
        broken.targetHandleID = "missing"
        let issues = store.synchronize(nodes: [changed, b, b], edges: [edge, edge, broken])
        #expect(issues == [.duplicateNode(b.id), .duplicateEdge(edge.id), .missingEndpoint(edgeID: edge.id)])
        changed.isSelected = true
        changed.isHovered = true
        changed.isDropTarget = true
        #expect(store.nodeLookup[a.id] == changed)
        #expect(store.edges.first?.isSelected == true)
        #expect(store.edges.first?.isDropTarget == true)
    }

    @Test func externalPositionSupersedesAnAnimation() {
        let store = FlowStore(nodes: [a])
        store.setNodePositions([a.id: CGPoint(x: 400, y: 20)], animation: .default)
        var updated = a
        updated.position.x = 70
        store.synchronize(nodes: [updated], edges: [])
        #expect(!store.isAnimating)
        #expect(store.nodeLookup[a.id]?.position == updated.position)
    }

    @Test func hostOwnsEditsAndUndoWhileCardMovesStillPreview() {
        var configuration = FlowConfiguration()
        configuration.graphOwner = .host
        let store = FlowStore(nodes: [a, b], edges: [edge], configuration: configuration)
        store.undoManager = UndoManager()
        store.selectNode(a.id)
        store.deleteSelection()
        store.removeEdge(edge.id)
        store.moveNode(a.id, to: CGPoint(x: 900, y: 0))
        #expect(store.nodes.count == 2 && store.edges.count == 1)
        #expect(store.nodeLookup[a.id]?.position == .zero)
        store.beginNodeDrag(a.id)
        store.updateNodeDrag(translation: CGSize(width: 30, height: 0))
        store.endNodeDrag()
        #expect(store.nodeLookup[a.id]?.position.x == 30)
        #expect(store.undoManager?.canUndo == false)
    }

    @Test func observedRemovalBeforeThresholdPermanentlyInvalidatesThatPress() {
        let store = FlowStore(nodes: [a, b], edges: [edge])
        store.prepareConnectionPress(.init(nodeID: "b", handleID: "target", handleType: .target, handlePosition: .top))
        store.synchronize(nodes: [a, b], edges: [])
        store.synchronize(nodes: [a, b], edges: [edge])
        store.beginPressedConnection()
        #expect(store.connectionDraft == nil)
    }

    @Test func aWireCanContinueAfterLosingItsHoverTarget() {
        let store = FlowStore(nodes: [a, b], edges: [edge])
        store.beginConnection(nodeID: "a", handleID: "source", handleType: .source, handlePosition: .bottom)
        store.updateConnection(to: .zero, targetNodeID: "b", targetHandleID: "target")
        store.synchronize(nodes: [a], edges: [])
        #expect(store.connectionDraft != nil)
        #expect(store.connectionDraft?.targetNodeID == nil)
        var validated: Bool?
        store.onConnectionDrag = { event in
            if case let .ended(_, accepted) = event { validated = accepted }
        }
        store.endConnection(targetNodeID: "a", targetHandleID: "target")
        #expect(validated == false)
    }
}
