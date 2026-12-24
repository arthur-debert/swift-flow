import Foundation
import Testing
@testable import SwiftFlow

@MainActor
final class FlowStoreEndpointMoveTests {
    private let size = CGSize(width: 1200, height: 600)
    private let store: FlowStore<String>
    private var events: [ConnectionDragEvent] = []
    private var connections: [ConnectionProposal] = []
    private var rejections: [ConnectionProposal] = []

    private static func card(_ id: String, x: CGFloat) -> FlowNode<String> {
        FlowNode(
            id: id, position: CGPoint(x: x, y: 100), size: CGSize(width: 100, height: 100), data: id,
            handles: [
                HandleDeclaration(id: "out", type: .source, position: .right),
                HandleDeclaration(id: "in", type: .target, position: .left),
                HandleDeclaration(id: "other", type: .target, position: .left,
                                  normalizedLocation: .init(x: 0, y: 0.7)),
            ])
    }

    init() {
        var config = FlowConfiguration()
        config.graphOwner = .host
        config.allowsEdgeEndpointMoves = true
        store = FlowStore(
            nodes: [Self.card("a", x: 50), Self.card("b", x: 250), Self.card("c", x: 450)],
            edges: [FlowEdge(id: "wire", sourceNodeID: "a", sourceHandleID: "out",
                             targetNodeID: "b", targetHandleID: "in")],
            configuration: config)
        store.onConnectionDrag = { [weak self] in self?.events.append($0) }
        store.onConnect = { [weak self] in self?.connections.append($0) }
        store.onConnectionRejected = { [weak self] in self?.rejections.append($0) }
    }

    private func press(_ type: HandleType) throws {
        let hit = try #require(store.hitTestHandle(at: CGPoint(x: type == .source ? 150 : 250, y: 150)))
        store.prepareConnectionPress(hit)
    }

    private func hover(_ point: CGPoint) {
        let target = store.connectionTarget(at: point)
        store.updateConnection(to: store.viewport.canvasToScreen(point),
                               targetNodeID: target?.nodeID, targetHandleID: target?.handleID)
    }

    private func release(_ point: CGPoint) {
        store.releaseConnection(at: store.viewport.canvasToScreen(point), canvasSize: size)
    }

    @Test(arguments: [HandleType.source, .target])
    func proposalKeepsTheOtherEndAndWaitsForTheHost(_ type: HandleType) throws {
        store.zoom(by: 1.5, anchor: .zero)
        store.pan(by: CGSize(width: 20, height: 30))
        let original = store.edges
        try press(type)
        store.beginPressedConnection()
        guard case let .began(draft) = events.first else {
            Issue.record("Missing begin event")
            return
        }
        #expect(draft.movableEdgeID == "wire")
        #expect(draft.moveProposal == nil)
        let point = CGPoint(x: type == .source ? 552 : 448, y: 150)
        hover(point)
        let expected = ConnectionProposal(
            sourceNodeID: type == .source ? "c" : "a", sourceHandleID: "out",
            targetNodeID: type == .target ? "c" : "b", targetHandleID: "in", originalEdgeID: "wire")
        #expect(store.connectionDraft?.moveProposal == expected)
        release(point)
        #expect(events.last == .ended(expected, accepted: true))
        #expect(connections == [expected])
        #expect(store.edges == original)
        #expect(store.connectionDraft == nil && store.activeInteraction == nil)
    }

    @Test(arguments: [HandleType.source, .target])
    func releaseOnOppositeSideStillConnectsAfterHoveringAMove(_ type: HandleType) throws {
        try press(type)
        store.beginPressedConnection()
        hover(CGPoint(x: type == .source ? 550 : 450, y: 150))
        #expect(store.connectionDraft?.moveProposal != nil)
        release(CGPoint(x: type == .source ? 450 : 550, y: 150))
        #expect(connections == [ConnectionProposal(
            sourceNodeID: type == .source ? "a" : "c", sourceHandleID: "out",
            targetNodeID: type == .target ? "b" : "c", targetHandleID: "in")])
    }

    @Test(arguments: [true, false])
    func canMoveToNeighboringInputOnSameCardButOriginCancels(_ disabled: Bool) throws {
        if disabled {
            var nodes = store.nodes
            nodes[1].handles[1] = HandleDeclaration(
                id: "in", type: .target, position: .left, connectionTargetArea: .disabled)
            store.synchronize(nodes: nodes, edges: store.edges)
        }
        try press(.target)
        store.beginPressedConnection()
        hover(CGPoint(x: 250, y: 153))
        #expect(store.connectionDraft?.targetNodeID == nil)
        hover(CGPoint(x: 250, y: 168))
        #expect(store.connectionDraft?.moveProposal?.targetHandleID == "other")
        release(CGPoint(x: 250, y: 150))
        guard case .cancelled = events.last else {
            Issue.record("Expected cancellation")
            return
        }
        #expect(connections.isEmpty)
        try press(.target)
        store.beginPressedConnection()
        release(CGPoint(x: 250, y: 170))
        #expect(connections.first?.targetHandleID == "other")
    }

    @Test func validatorRejectsNormalizedSelfLoopWithoutAlteringOriginal() throws {
        let original = store.edges
        try press(.target)
        store.beginPressedConnection()
        release(CGPoint(x: 50, y: 150))
        let proposal = ConnectionProposal(sourceNodeID: "a", sourceHandleID: "out",
                                          targetNodeID: "a", targetHandleID: "in", originalEdgeID: "wire")
        #expect(events.last == .ended(proposal, accepted: false))
        #expect(rejections == [proposal])
        #expect(connections.isEmpty && store.edges == original)
    }

    @Test(arguments: [0, 1, 2])
    func fanOutRequiresOneSelectedEdgeAtPress(_ selectedCount: Int) throws {
        let second = FlowEdge(id: "branch", sourceNodeID: "a", sourceHandleID: "out",
                              targetNodeID: "c", targetHandleID: "in")
        // A nearby input on d must not steal an ambiguous drop on b's output.
        store.synchronize(nodes: store.nodes + [Self.card("d", x: 383)], edges: store.edges + [second])
        if selectedCount > 0 { store.selectEdge("branch") }
        if selectedCount > 1 { store.selectEdge("wire", exclusive: false) }
        try press(.source)
        store.clearSelection()
        store.beginPressedConnection()
        release(CGPoint(x: 350, y: 150))
        if selectedCount == 1 {
            #expect(connections == [ConnectionProposal(sourceNodeID: "b", sourceHandleID: "out",
                                                        targetNodeID: "c", targetHandleID: "in", originalEdgeID: "branch")])
        } else {
            guard case .cancelled = events.last else {
                Issue.record("Ambiguous move should cancel")
                return
            }
            #expect(connections.isEmpty && rejections.isEmpty)
        }
    }

    @Test func overlappingPortsPreferAnOrdinaryConnection() throws {
        store.synchronize(nodes: [Self.card("d", x: 350)] + store.nodes, edges: store.edges)
        try press(.source)
        store.beginPressedConnection()
        release(CGPoint(x: 350, y: 150))
        #expect(connections.first?.targetNodeID == "d")
        #expect(connections.first?.originalEdgeID == nil)
    }

    @Test(arguments: [true, false])
    func sameIDRewireInvalidatesPressAndDrag(_ beforeThreshold: Bool) throws {
        let original = store.edges
        try press(.source)
        if !beforeThreshold { store.beginPressedConnection() }
        var changed = original
        changed[0].targetNodeID = "c"
        store.synchronize(nodes: store.nodes, edges: changed)
        store.synchronize(nodes: store.nodes, edges: original)
        if beforeThreshold { store.beginPressedConnection() }
        release(CGPoint(x: 550, y: 150))
        #expect(store.connectionDraft == nil)
        #expect(events.count == (beforeThreshold ? 0 : 2))
        #expect(connections.isEmpty && rejections.isEmpty)
    }

    @Test func localRewireInvalidatesTheMoveEvenIfUndoneBeforeRelease() throws {
        store.configuration.graphOwner = .store
        try press(.target)
        store.beginPressedConnection()
        store.updateEdge("wire") { $0.sourceNodeID = "c" }
        store.updateEdge("wire") { $0.sourceNodeID = "a" }
        release(CGPoint(x: 450, y: 150))
        #expect(store.connectionDraft == nil)
        #expect(events.count == 2 && connections.isEmpty)
    }

    @Test func cancellationAndCanvasDropsNeverApplyHoveredMove() throws {
        try press(.target)
        store.beginPressedConnection()
        hover(CGPoint(x: 450, y: 150))
        store.cancelConnection()
        release(CGPoint(x: 450, y: 150))
        guard case .cancelled = events.last else {
            Issue.record("Expected cancellation")
            return
        }
        try press(.target)
        store.beginPressedConnection()
        hover(CGPoint(x: 450, y: 150))
        release(CGPoint(x: 600, y: 300))
        guard case let .droppedOnCanvas(draft) = events.last else {
            Issue.record("Expected canvas drop")
            return
        }
        #expect(draft.sourceNodeID == "b" && draft.moveProposal == nil)
        #expect(connections.isEmpty && rejections.isEmpty)
    }

    @Test func defaultConfigurationDoesNotMoveEdges() throws {
        store.configuration = FlowConfiguration()
        try press(.target)
        store.beginPressedConnection()
        #expect(store.connectionDraft?.movableEdgeID == nil)
        release(CGPoint(x: 450, y: 150))
        guard case .cancelled = events.last else {
            Issue.record("Moves should be opt-in")
            return
        }
    }

    @Test(arguments: [HandleType.source, .target], [true, false])
    func selfLoopCountsAsOneEdgeAtEitherPort(_ type: HandleType, _ competing: Bool) throws {
        let loop = FlowEdge(id: "loop", sourceNodeID: "a", sourceHandleID: "out",
                            targetNodeID: "a", targetHandleID: "in")
        if competing {
            store.configuration.graphOwner = .store
            store.addEdge(loop)
            store.addEdge(FlowEdge(id: "second", sourceNodeID: "b", sourceHandleID: "out",
                                   targetNodeID: "a", targetHandleID: "in"))
            store.selectEdge("loop")
        } else {
            store.synchronize(nodes: store.nodes, edges: [loop])
        }
        let hit = try #require(store.hitTestHandle(at: CGPoint(x: type == .source ? 150 : 50, y: 150)))
        store.prepareConnectionPress(hit)
        store.beginPressedConnection()
        release(CGPoint(x: type == .source ? 550 : 450, y: 150))
        #expect(connections == [ConnectionProposal(
            sourceNodeID: type == .source ? "c" : "a", sourceHandleID: "out",
            targetNodeID: type == .target ? "c" : "a", targetHandleID: "in", originalEdgeID: "loop")])
    }

    @Test func rejectedHitOutsideStartAreaIsNotEmptyCanvas() throws {
        let second = FlowEdge(id: "branch", sourceNodeID: "a", sourceHandleID: "out",
                              targetNodeID: "c", targetHandleID: "in")
        store.synchronize(nodes: store.nodes, edges: store.edges + [second])
        try press(.source)
        store.beginPressedConnection()
        release(CGPoint(x: 580, y: 150))
        guard case .cancelled = events.last else {
            Issue.record("A handle inside its target radius must block an empty-canvas drop")
            return
        }
        #expect(connections.isEmpty)
    }

    @Test(arguments: [true, false], [true, false])
    func editingTheRetainedHandleInvalidatesThePressOrDrag(_ beforeThreshold: Bool, _ remove: Bool) throws {
        store.configuration.graphOwner = .store
        let original = try #require(store.nodeLookup["a"]?.handles)
        try press(.target)
        if !beforeThreshold { store.beginPressedConnection() }
        store.updateNode("a") { node in
            node.handles = remove ? [] : [HandleDeclaration(id: "out", type: .target, position: .right)]
        }
        store.updateNode("a") { $0.handles = original }
        if beforeThreshold { store.beginPressedConnection() }
        release(CGPoint(x: 450, y: 150))
        #expect(events.count == (beforeThreshold ? 0 : 2))
        #expect(connections.isEmpty)
    }

    @Test(arguments: [true, false])
    func localEditsRespectHoverRemovalPolicy(_ cancel: Bool) throws {
        store.configuration.graphOwner = .store
        store.configuration.cancelsDragOnHoveredPortRemoval = cancel
        try press(.target)
        store.beginPressedConnection()
        hover(CGPoint(x: 450, y: 150))
        store.updateNode("c") { $0.handles.removeLast() }
        #expect(store.connectionDraft?.moveProposal != nil)
        store.updateNode("c") { $0.handles.removeLast() }
        #expect((store.connectionDraft == nil) == cancel)
        #expect(store.connectionDraft?.targetNodeID == nil && store.connectionDraft?.moveProposal == nil)
    }

    @Test(arguments: [true, false])
    func selectionCallbackCannotReviveAnInvalidatedPress(_ edgeCallback: Bool) throws {
        let original = store.edges
        let refresh: () -> Void = { [store] in
            store.synchronize(nodes: store.nodes, edges: [])
            store.synchronize(nodes: store.nodes, edges: original)
        }
        if edgeCallback {
            store.selectEdge("wire")
            store.onEdgesChange = { _ in refresh() }
        } else {
            store.onNodesChange = { _ in refresh() }
        }
        defer { store.onEdgesChange = nil; store.onNodesChange = nil }
        try press(.target)
        store.beginPressedConnection()
        release(CGPoint(x: 450, y: 150))
        #expect(events.isEmpty && connections.isEmpty)
    }

    @Test func outsideReleaseClearsTheSnappedMove() throws {
        try press(.target)
        store.beginPressedConnection()
        hover(CGPoint(x: 450, y: 150))
        let outside = CGPoint(x: -5, y: 150)
        release(outside)
        guard case let .cancelled(draft) = events.last else {
            Issue.record("Expected a cancellation")
            return
        }
        #expect(draft.currentPoint == outside)
        #expect(draft.targetNodeID == nil && draft.targetHandleID == nil && draft.moveProposal == nil)
    }

    @Test func loadCancelsAnActiveDragButSkipsPressAndPreview() throws {
        store.configuration.graphOwner = .store
        let document = FlowDocument(nodes: store.nodes, edges: store.edges)
        try press(.target)
        store.load(document)
        store.beginPressedConnection()
        #expect(events.isEmpty)
        try press(.target)
        store.beginPressedConnection()
        let active = try #require(store.connectionDraft)
        store.load(document)
        #expect(events == [.began(active), .cancelled(active)])
        store.connectionDraft = active
        store.load(document)
        #expect(store.connectionDraft == nil && events.count == 2)
    }
}
