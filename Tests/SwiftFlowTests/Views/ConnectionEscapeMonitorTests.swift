#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import SwiftFlow

@MainActor
struct ConnectionEscapeMonitorTests {
    private func key(_ code: UInt16, in window: NSWindow? = nil) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window?.windowNumber ?? 0,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                keyCode: code))
    }

    @Test func escapeCancelsTheWireOnceAndAReleaseThenOffersNothing() throws {
        let store = FlowStore(nodes: [FlowNode(id: "a", position: .zero, data: "a")])
        var events: [ConnectionDragEvent] = []
        store.onConnectionDrag = { events.append($0) }
        store.beginConnection(
            nodeID: "a", handleID: "source", handleType: .source, handlePosition: .bottom)
        let monitor = ConnectionEscapeMonitor()
        monitor.start(in: nil) { store.cancelConnection() }

        #expect(!monitor.handle(try key(0)))
        #expect(store.connectionDraft != nil)
        #expect(monitor.handle(try key(53)))
        #expect(store.connectionDraft == nil)
        #expect(!monitor.isActive)
        // Escape goes back to its usual use while the button is still down.
        #expect(!monitor.handle(try key(53)))

        store.releaseConnection(
            at: CGPoint(x: 500, y: 500), canvasSize: CGSize(width: 800, height: 600))
        #expect(events.count == 2)
        guard case .cancelled = events.last else {
            Issue.record("Expected the wire to be cancelled")
            return
        }
    }

    private func makeCanvasWindow(_ store: FlowStore<String>) -> NSWindow {
        let host = NSHostingView(rootView: FlowCanvas(store: store).frame(width: 400, height: 300))
        // The window is never shown. It gives the events a window to name.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return window
    }

    /// The canvas starts watching when a wire drag begins and stops when it ends.
    @Test func theCanvasCancelsItsWireWhenTheApplicationReceivesEscape() async throws {
        let store = FlowStore(nodes: [FlowNode(id: "a", position: .zero, data: "a")])
        let window = makeCanvasWindow(store)
        func begin() {
            store.beginConnection(
                nodeID: "a", handleID: "source", handleType: .source, handlePosition: .bottom)
        }
        func pressEscape(until done: () -> Bool) async throws {
            for _ in 0..<100 where !done() {
                NSApplication.shared.sendEvent(try key(53, in: window))
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        for _ in 0..<2 {
            begin()
            #expect(store.connectionDraft != nil)
            try await pressEscape { store.connectionDraft == nil }
            #expect(store.connectionDraft == nil)
        }
    }

    @Test func theCanvasCancelsAnObservedNodeDragOnEscape() async throws {
        let store = FlowStore(nodes: [FlowNode(id: "a", position: .zero, data: "a")])
        var events: [NodeDragEvent] = []
        store.onNodeDrag = { events.append($0) }
        store.onNodeDragEnded = { _ in Issue.record("Escape must not save the move") }
        let window = makeCanvasWindow(store)

        #expect(store.beginNodeDragFromPointer("a", mode: .replace))
        store.updateNodeDrag(translation: CGSize(width: 12, height: 2))
        for _ in 0..<100 where store.isNodeDragging {
            NSApplication.shared.sendEvent(try key(53, in: window))
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!store.isNodeDragging)
        store.endNodeDragFromPointer(at: .zero, canvasSize: window.frame.size)
        #expect(events == [.began(nodeIDs: ["a"]), .cancelled])
    }

    @Test func escapeInAnotherWindowIsLeftAlone() throws {
        let view = NSView()
        // The window is never shown.
        let window = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        var cancelled = false
        let monitor = ConnectionEscapeMonitor()
        monitor.start(in: view) { cancelled = true }
        defer { monitor.stop() }
        #expect(!monitor.handle(try key(53)))
        #expect(!cancelled && monitor.isActive)
    }
}
#endif
