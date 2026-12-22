import Foundation
import Testing
@testable import SwiftFlow

@MainActor
struct CanvasNavigationTests {
    @Test func backgroundDragModes() {
        let standard = FlowStore<String>()
        standard.beginBackgroundDrag(at: .zero, selecting: false)
        #expect(standard.activeInteraction == .selectingRect)

        var configuration = FlowConfiguration()
        configuration.panOnBackgroundDrag = true
        let store = FlowStore<String>(configuration: configuration)
        store.zoom(by: 2, anchor: .zero)
        store.beginBackgroundDrag(at: .zero, selecting: false)
        store.updatePan(translation: CGSize(width: 4, height: 1))
        store.updatePan(translation: CGSize(width: 72, height: -31))
        #expect(store.viewport.offset == CGPoint(x: 72, y: -31))
        store.endPan()
        #expect(store.activeInteraction == nil)
        store.beginBackgroundDrag(at: .zero, selecting: true)
        #expect(store.activeInteraction == .selectingRect)
    }

    #if os(macOS)
    @Test func wheelZoomKeepsPointerFixed() {
        let store = FlowStore<String>()
        let point = CGPoint(x: 34, y: 67)
        store.zoom(by: wheelZoomFactor(delta: 3, precise: false), anchor: point)
        #expect(store.viewport.zoom == 1.2)
        #expect(store.viewport.screenToCanvas(point) == point)
        for _ in 0..<2 {
            store.zoom(by: wheelZoomFactor(delta: -16, precise: true), anchor: point)
        }
        #expect(abs(store.viewport.zoom - 1) < 0.0001)
    }
    #endif
}
