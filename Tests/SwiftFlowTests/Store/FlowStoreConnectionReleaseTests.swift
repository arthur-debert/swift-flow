import Foundation
import Testing
@testable import SwiftFlow

/// How a wire drag ends depends on where the pointer was released, in the
/// canvas view's coordinates.
@MainActor
struct FlowStoreConnectionReleaseTests {
    private let canvas = CGSize(width: 1600, height: 1200)
    private let store: FlowStore<String>
    private let events = Events()

    @MainActor private final class Events {
        var all: [ConnectionDragEvent] = []
        var connected = 0
    }

    /// Two cards large enough that a card's middle is far from its handles,
    /// with a target handle on the left and a source handle on the right.
    init() {
        func card(_ id: String, x: CGFloat) -> FlowNode<String> {
            FlowNode(
                id: id, position: CGPoint(x: x, y: 0), size: CGSize(width: 200, height: 200), data: id,
                handles: [
                    HandleDeclaration(id: "in", type: .target, position: .left),
                    HandleDeclaration(id: "out", type: .source, position: .right),
                ])
        }
        store = FlowStore(nodes: [card("a", x: 0), card("b", x: 400)])
        // Screen and canvas coordinates differ.
        store.zoom(by: 2, anchor: .zero)
        store.pan(by: CGSize(width: 30, height: 40))
        store.onConnectionDrag = { [events] in events.all.append($0) }
        store.onConnect = { [events] _ in events.connected += 1 }
    }

    private func screen(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        store.viewport.canvasToScreen(CGPoint(x: x, y: y))
    }

    private func begin(_ type: HandleType) {
        store.beginConnection(
            nodeID: "a", handleID: type == .source ? "out" : "in", handleType: type,
            handlePosition: type == .source ? .right : .left)
    }

    @Test(arguments: [HandleType.source, .target])
    func releaseOnEmptyCanvasReportsWhereItHappened(_ type: HandleType) {
        begin(type)
        // Taken after the drag begins, which can select its card.
        let viewport = store.viewport
        let nodes = store.nodes
        // The last movement was over a card.
        store.updateConnection(to: screen(500, 100), targetNodeID: "b", targetHandleID: "in")
        let release = screen(300, 400)
        store.releaseConnection(at: release, canvasSize: canvas)

        #expect(events.all.count == 3)
        guard case .droppedOnCanvas(let draft) = events.all.last else {
            Issue.record("Expected a drop on empty canvas, got \(String(describing: events.all.last))")
            return
        }
        #expect(draft.currentPoint == release)
        #expect(draft.sourceNodeID == "a" && draft.sourceHandleType == type)
        #expect(draft.targetNodeID == nil && draft.targetHandleID == nil)
        #expect(store.connectionDraft == nil && store.activeInteraction == nil)
        #expect(events.connected == 0)
        #expect(store.viewport == viewport && store.nodes == nodes)
    }

    enum Release: CaseIterable { case card, incompatibleHandle, ownHandle, outside }

    @Test(arguments: Release.allCases)
    func releaseAnywhereElseWithoutATargetIsCancelled(_ place: Release) {
        begin(.source)
        store.updateConnection(to: screen(300, 400))
        let point =
            switch place {
            case .card: screen(500, 150)
            // Just past the right edge of "b", beside its source handle.
            case .incompatibleHandle: screen(605, 100)
            case .ownHandle: screen(210, 100)
            case .outside: CGPoint(x: 700, y: canvas.height + 1)
            }
        store.releaseConnection(at: point, canvasSize: canvas)
        #expect(events.all.count == 3)
        guard case .cancelled(let draft) = events.all.last else {
            Issue.record("Expected a cancelled drag, got \(String(describing: events.all.last))")
            return
        }
        #expect(draft.currentPoint == point)
        #expect(store.connectionDraft == nil && events.connected == 0)
    }

    @Test func releaseNearACompatibleHandleConnects() {
        begin(.source)
        // The last movement was over empty canvas.
        store.updateConnection(to: screen(300, 400))
        store.releaseConnection(at: screen(390, 100), canvasSize: canvas)
        let proposal = ConnectionProposal(
            sourceNodeID: "a", sourceHandleID: "out", targetNodeID: "b", targetHandleID: "in")
        #expect(events.all.last == .ended(proposal, accepted: true))
        #expect(events.connected == 1)
    }

    @Test func releaseAfterACancelledDragReportsNothingMore() {
        begin(.source)
        store.cancelConnection()
        store.releaseConnection(at: screen(300, 400), canvasSize: canvas)
        #expect(events.all.count == 2)
        guard case .cancelled = events.all.last else {
            Issue.record("Expected the cancellation to be the last event")
            return
        }
    }
}
