#if os(macOS)
import AppKit
import Testing
@testable import SwiftFlow

@MainActor
struct ConnectionEscapeMonitorTests {
    private func key(_ code: UInt16) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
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
