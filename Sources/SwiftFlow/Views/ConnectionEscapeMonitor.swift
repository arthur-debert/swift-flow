#if os(macOS)
import AppKit

/// Lets Escape cancel a wire or node while it is being dragged. A drag can start
/// while another view, such as a text field, has the keyboard. Moving the
/// focus could commit that view's text, so this watches for the key instead.
@MainActor
final class ConnectionEscapeMonitor {
    private var monitor: Any?
    private weak var view: NSView?
    private var cancel: (() -> Void)?

    var isActive: Bool { cancel != nil }

    /// Watches until `stop()`, for keys pressed in the window that holds `view`.
    func start(in view: NSView?, cancel: @escaping () -> Void) {
        stop()
        self.view = view
        self.cancel = cancel
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handle(event) ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        cancel = nil
    }

    /// Whether the event was Escape and cancelled the drag. The key then goes
    /// no further, so it cannot also revert a field or close a sheet.
    func handle(_ event: NSEvent) -> Bool {
        guard let cancel, event.keyCode == 53, event.window === view?.window else { return false }
        stop()
        cancel()
        return true
    }
}
#endif
