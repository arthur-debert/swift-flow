import Foundation
import SwiftUI
import UniformTypeIdentifiers

public struct FlowCanvas<
    NodeData: Sendable & Hashable,
    NodeView: View
>: View {

    @Bindable var store: FlowStore<NodeData>
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.undoManager) private var undoManager

    private let nodeContentBuilder: (FlowNode<NodeData>, NodeRenderContext) -> NodeView
    private let edgeContentBuilder: ((FlowEdge, EdgeGeometry) -> AnyView)?
    private var strokeProvider: ((FlowNode<NodeData>, String?) -> EdgeStroke?)?
    private var edgeDrawer: ((inout GraphicsContext, [EdgeDrawing], Viewport) -> Void)?
    private var backdropDrawer: ((inout GraphicsContext, Viewport, CGSize) -> Void)?
    private var nodeAccessoryBuilder: ((FlowNode<NodeData>) -> AnyView)?
    private var edgeAccessoryBuilder: ((FlowEdge) -> AnyView)?
    private var nodeAccessoryPlacement: (FlowNode<NodeData>) -> AccessoryPlacement = { _ in .top }
    private var edgeAccessoryPlacement: AccessoryPlacement = .top
    private var accessoryAnimation: Animation? = .easeOut(duration: 0.16)
    private var selectionDecorationDrawers: [SelectionDecorationDrawer<NodeData>] = []
    private var selectionAccessoryBuilders: [SelectionAccessoryBuilder<NodeData>] = []
    private var liveNodeInteractionPredicate: (FlowNode<NodeData>, FlowStore<NodeData>) -> Bool = { node, store in
        store.hoveredNodeID == node.id
    }
    private var accessibilityNames: ((FlowNode<NodeData>) -> (label: String, identifier: String))?
    private var deleteActionHandler: ((FlowStore<NodeData>) -> Bool)?
    private var registeredDropTypes: [String] = []
    private var dropHandler: (@MainActor @Sendable (_ event: CanvasDropEvent) -> Bool)? = nil

    // MARK: - Init: Default

    public init(store: FlowStore<NodeData>) where NodeView == DefaultNodeContent<NodeData> {
        self.store = store
        self.nodeContentBuilder = { node, context in
            DefaultNodeContent(node: node, context: context)
        }
        self.edgeContentBuilder = nil
        self.nodeAccessoryBuilder = nil
        self.edgeAccessoryBuilder = nil
    }

    // MARK: - Init: Custom nodes

    public init(
        store: FlowStore<NodeData>,
        @ViewBuilder nodeContent: @escaping (FlowNode<NodeData>, NodeRenderContext) -> NodeView
    ) {
        self.store = store
        self.nodeContentBuilder = nodeContent
        self.edgeContentBuilder = nil
        self.nodeAccessoryBuilder = nil
        self.edgeAccessoryBuilder = nil
    }

    // MARK: - Init: Custom nodes + custom edges

    public init<EdgeView: View>(
        store: FlowStore<NodeData>,
        @ViewBuilder nodeContent: @escaping (FlowNode<NodeData>, NodeRenderContext) -> NodeView,
        @ViewBuilder edgeContent: @escaping (FlowEdge, EdgeGeometry) -> EdgeView
    ) {
        self.store = store
        self.nodeContentBuilder = nodeContent
        self.edgeContentBuilder = { edge, geometry in AnyView(edgeContent(edge, geometry)) }
        self.nodeAccessoryBuilder = nil
        self.edgeAccessoryBuilder = nil
    }

    // MARK: - Init: Default nodes + custom edges

    public init<EdgeView: View>(
        store: FlowStore<NodeData>,
        @ViewBuilder edgeContent: @escaping (FlowEdge, EdgeGeometry) -> EdgeView
    ) where NodeView == DefaultNodeContent<NodeData> {
        self.store = store
        self.nodeContentBuilder = { node, context in
            DefaultNodeContent(node: node, context: context)
        }
        self.edgeContentBuilder = { edge, geometry in AnyView(edgeContent(edge, geometry)) }
        self.nodeAccessoryBuilder = nil
        self.edgeAccessoryBuilder = nil
    }

    /// Style built-in edges by source handle. A draft uses the handle where
    /// the drag began, except that a proposed endpoint move uses the
    /// proposed source. Return nil to use the canvas defaults. Custom edge
    /// views still draw their own edges.
    public func edgeStroke(
        _ provider: @escaping (FlowNode<NodeData>, String?) -> EdgeStroke?
    ) -> FlowCanvas {
        var copy = self
        copy.strokeProvider = provider
        return copy
    }

    /// Draw every visible edge in one call, below the nodes. The host chooses
    /// their order and strokes. Paths are in canvas coordinates: apply the
    /// viewport to them. The connection draft still uses `edgeStroke`.
    public func edgeDrawing(
        _ drawer: @escaping (inout GraphicsContext, [EdgeDrawing], Viewport) -> Void
    ) -> FlowCanvas {
        var copy = self
        copy.edgeDrawer = drawer
        return copy
    }

    /// Draw below the edges and nodes, above the background pattern. The
    /// size is the canvas's, in screen points.
    public func backdrop(
        _ drawer: @escaping (inout GraphicsContext, Viewport, CGSize) -> Void
    ) -> FlowCanvas {
        var copy = self
        copy.backdropDrawer = drawer
        return copy
    }

    func stroke(nodeID: String, handleID: String?) -> EdgeStroke? {
        guard let strokeProvider, let node = store.nodeLookup[nodeID] else { return nil }
        return strokeProvider(node, handleID)
    }

    // MARK: - Accessory Modifiers

    /// Attaches a view that appears near a selected node.
    ///
    /// The view is shown only when exactly one node is selected and
    /// dismissed automatically when selection clears.
    /// - Parameters:
    ///   - placement: Direction relative to the node center. Flips if clipped.
    ///   - animation: Appear/disappear animation. Pass `nil` to disable.
    ///   - content: A view builder receiving the selected node.
    public func nodeAccessory<A: View>(
        placement: AccessoryPlacement = .top,
        animation: Animation? = .easeOut(duration: 0.16),
        @ViewBuilder content: @escaping (FlowNode<NodeData>) -> A
    ) -> FlowCanvas {
        var copy = self
        copy.nodeAccessoryBuilder = { node in AnyView(content(node)) }
        copy.nodeAccessoryPlacement = { _ in placement }
        copy.accessoryAnimation = animation
        return copy
    }

    /// Attaches a view that appears near a selected node, with per-node
    /// placement determined by the `placement` closure.
    public func nodeAccessory<A: View>(
        placement: @escaping (FlowNode<NodeData>) -> AccessoryPlacement,
        animation: Animation? = .easeOut(duration: 0.16),
        @ViewBuilder content: @escaping (FlowNode<NodeData>) -> A
    ) -> FlowCanvas {
        var copy = self
        copy.nodeAccessoryBuilder = { node in AnyView(content(node)) }
        copy.nodeAccessoryPlacement = placement
        copy.accessoryAnimation = animation
        return copy
    }

    /// Attaches a view that appears near a selected edge.
    ///
    /// The view is shown only when exactly one edge is selected and
    /// dismissed automatically when selection clears.
    /// - Parameters:
    ///   - placement: Direction relative to the edge midpoint. Flips if clipped.
    ///   - animation: Appear/disappear animation. Pass `nil` to disable.
    ///   - content: A view builder receiving the selected edge.
    public func edgeAccessory<A: View>(
        placement: AccessoryPlacement = .top,
        animation: Animation? = .easeOut(duration: 0.16),
        @ViewBuilder content: @escaping (FlowEdge) -> A
    ) -> FlowCanvas {
        var copy = self
        copy.edgeAccessoryBuilder = { edge in AnyView(content(edge)) }
        copy.edgeAccessoryPlacement = placement
        copy.accessoryAnimation = animation
        return copy
    }

    /// Adds a Canvas-synchronized decoration for the current selection.
    ///
    /// Use this for selection bounds, grouping backgrounds, halos, guides,
    /// or other visuals that must move in the same render pass as nodes and
    /// edges during pan and zoom.
    public func selectionDecoration(
        layer: SelectionDecorationLayer = .overlay,
        _ draw: @escaping (inout GraphicsContext, FlowSelectionContext<NodeData>) -> Void
    ) -> FlowCanvas {
        var copy = self
        copy.selectionDecorationDrawers.append(
            SelectionDecorationDrawer(layer: layer, draw: draw)
        )
        return copy
    }

    /// Adds a SwiftUI view layer that receives the current selection context.
    ///
    /// The builder owns its own positioning. Use `boundsInScreen`,
    /// `nodeFramesInScreen`, and `edgeFramesInScreen` from the context to
    /// place controls or richer overlays.
    public func selectionAccessory<A: View>(
        layer: SelectionAccessoryLayer = .overlay,
        @ViewBuilder content: @escaping (FlowSelectionContext<NodeData>) -> A
    ) -> FlowCanvas {
        var copy = self
        copy.selectionAccessoryBuilders.append(
            SelectionAccessoryBuilder(layer: layer) { context in
                AnyView(content(context))
            }
        )
        return copy
    }

    /// Expose each card as an accessible button with its current on-screen bounds.
    /// Activating a card directs subsequent keyboard commands to this canvas.
    public func nodeAccessibility(
        _ names: @escaping (FlowNode<NodeData>) -> (label: String, identifier: String)
    ) -> FlowCanvas {
        var copy = self
        copy.accessibilityNames = names
        return copy
    }

    /// Overrides how the canvas handles Delete / Forward Delete while it
    /// has keyboard focus. Return `true` when the key was handled.
    public func deleteAction(_ action: @escaping (FlowStore<NodeData>) -> Bool) -> FlowCanvas {
        var copy = self
        copy.deleteActionHandler = action
        return copy
    }

    // MARK: - Live Node Interaction

    /// Overrides the predicate that decides which nodes are interactive in
    /// the live overlay layer.
    ///
    /// The default predicate returns `true` only while the node is hovered.
    /// Selection and keyboard focus are exposed separately through
    /// `\.isFlowNodeSelected` and `\.isFlowNodeFocused`, and do not by
    /// themselves promote a node into the live overlay layer. This keeps
    /// large multi-selections cheap.
    ///
    /// Apps that want a different policy (for example, keep a media node
    /// live while it is playing, or suspend live rendering during a
    /// connection draft) should supply their own.
    public func liveNodeInteraction(
        _ isInteractive: @escaping (FlowNode<NodeData>, FlowStore<NodeData>) -> Bool
    ) -> FlowCanvas {
        var copy = self
        copy.liveNodeInteractionPredicate = isInteractive
        return copy
    }

    // MARK: - Drop Destination

    /// Configures the canvas as a drop destination.
    ///
    /// - Parameters:
    ///   - types: The UTType identifiers the canvas should accept. On macOS these are
    ///     passed to `registerForDraggedTypes`. Custom UTTypes (declared with `exportedAs`)
    ///     must be listed here explicitly.
    ///   - action: Called for each drag phase. Return `true` to accept the drop target
    ///     (the library highlights the node/edge with `isDropTarget = true`), `false` to reject.
    ///     For `.exited`, the return value is ignored.
    @discardableResult
    public func dropDestination(
        for types: [UTType],
        action: @escaping (_ phase: DropPhase) -> Bool
    ) -> FlowCanvas {
        var copy = self
        copy.registeredDropTypes = types.map(\.identifier)
        let storeRef = self.store
        copy.dropHandler = { event in
            switch event {
            case .updated(let providers, let screenLocation):
                let canvasPoint = storeRef.viewport.screenToCanvas(screenLocation)
                let nodeID = storeRef.hitTestNode(at: canvasPoint)
                let edgeID = nodeID == nil ? storeRef.hitTestEdge(at: canvasPoint) : nil

                let target: DropTarget
                if let nodeID {
                    target = .node(nodeID)
                } else if let edgeID {
                    target = .edge(edgeID)
                } else {
                    target = .canvas
                }

                storeRef.setHoveredNode(nodeID, source: "drop.updated")

                let accepted = action(.updated(providers, canvasPoint, target))
                storeRef.setDropTargetNode(accepted ? nodeID : nil)
                storeRef.setDropTargetEdge(accepted ? edgeID : nil)
                return accepted

            case .exited:
                storeRef.setHoveredNode(nil, source: "drop.exited")
                storeRef.setDropTargetNode(nil)
                storeRef.setDropTargetEdge(nil)
                _ = action(.exited)
                return false

            case .performed(let providers, let screenLocation):
                let canvasPoint = storeRef.viewport.screenToCanvas(screenLocation)
                let nodeID = storeRef.hitTestNode(at: canvasPoint)
                let edgeID = nodeID == nil ? storeRef.hitTestEdge(at: canvasPoint) : nil

                let target: DropTarget
                if let nodeID {
                    target = .node(nodeID)
                } else if let edgeID {
                    target = .edge(edgeID)
                } else {
                    target = .canvas
                }

                storeRef.setDropTargetNode(nil)
                storeRef.setDropTargetEdge(nil)
                return action(.performed(providers, canvasPoint, target))
            }
        }
        return copy
    }

    // MARK: - Drag State

    @GestureState private var primaryPressActive = false
    @State private var pressedTarget: CanvasPressTarget?
    #if os(macOS)
    @State private var keyboardFocus = CanvasKeyboardFocus()
    @State private var escapeMonitor = ConnectionEscapeMonitor()
    @State private var pushedDragCursor: DragCursorKind?
    #endif

    // MARK: - Magnify State

    @State private var lastMagnification: CGFloat = 1.0

    // MARK: - Double-Tap Detection

    @State private var doubleTapDetector = DoubleTapDetector()

    // MARK: - Live Node Interaction Coordinator

    /// Owns the two-phase deinteraction state shared by `LiveNode`
    /// (registers snapshot providers), `LiveNodeOverlay` (reads
    /// `renderedInteractive` for opacity/hit testing), and `drawNodes` (skips
    /// drawing nodes whose live overlay is covering them).
    @State private var liveNodeInteractionCoordinator = LiveNodeInteractionCoordinator()

    // MARK: - Viewport Interaction

    /// Latches `true` while the user is actively panning or zooming the
    /// canvas. While set, `LiveNodeOverlay` unmounts its live rows and
    /// the Canvas's `drawNodes` keeps drawing every node from its
    /// rasterized poster — native representables (`MKMapView`,
    /// `WKWebView`) are spared a tile / re-layout pass per gesture
    /// frame, which is otherwise the dominant cost during pan / zoom.
    @State private var isViewportInteracting = false

    /// Trailing-edge timer that flips `isViewportInteracting` back to
    /// `false` once the gesture stream goes quiet. macOS scroll wheel
    /// and trackpad magnify deliver discrete events with no end signal,
    /// so we drop interaction state after a short idle window.
    @State private var viewportInteractionResetTask: Task<Void, Never>?

    public var body: some View {
        GeometryReader { geometry in
            canvasBody(in: geometry.size)
                .overlay(alignment: .topLeading) { accessibleCards(live: false) }
        }
    }

    // Place accessible card buttons behind live controls so assistive input at
    // a field or slider reaches that control.
    @ViewBuilder private func accessibleCards(live: Bool) -> some View {
        if let accessibilityNames {
            ForEach(store.nodes.filter { liveNodeInteractionCoordinator.liveNodeIDs.contains($0.id) == live }) { node in
                let names = accessibilityNames(node)
                let center = store.viewport.canvasToScreen(CGPoint(x: node.frame.midX, y: node.frame.midY))
                Color.clear
                    .frame(width: node.size.width * store.viewport.zoom, height: node.size.height * store.viewport.zoom)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(names.label)
                    .accessibilityIdentifier(names.identifier)
                    .accessibilityAddTraits(node.isSelected ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction {
                        store.selectNode(node.id)
                        #if os(macOS)
                        keyboardFocus.focus()
                        #endif
                    }
                    .position(center)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private func canvasBody(in size: CGSize) -> some View {
        let canvasView = Canvas(opaque: false, colorMode: .nonLinear, rendersAsynchronously: false) { context, canvasSize in
            let selectionContext = SelectionContextResolver.resolve(
                store: store,
                canvasSize: canvasSize
            )
            drawBackground(context: &context, canvasSize: canvasSize)
            if let backdropDrawer {
                var layer = context
                backdropDrawer(&layer, store.viewport, canvasSize)
            }
            drawSelectionDecorations(layer: .background, context: &context, selection: selectionContext)
            if edgeContentBuilder != nil {
                drawEdgesViaSymbols(context: &context, canvasSize: canvasSize)
            } else {
                drawEdgesViaGraphicsContext(context: &context, canvasSize: canvasSize)
            }
            drawConnectionDraft(context: &context, canvasSize: canvasSize)
            drawNodes(context: &context, canvasSize: canvasSize)
            drawSelectionDecorations(layer: .overlay, context: &context, selection: selectionContext)
            drawSelectionRect(context: &context)
        } symbols: {
            ForEach(store.nodes) { node in
                let context = nodeRenderContext(for: node)
                nodeContentBuilder(node, context)
                    .environment(\.flowNodeRenderPhase, .rasterize)
                    .environment(\.flowNodeID, node.id)
                    .environment(\.isFlowNodeSelected, store.selectedNodeIDs.contains(node.id))
                    .environment(\.isFlowNodeHovered, store.hoveredNodeID == node.id)
                    .environment(\.isFlowNodeFocused, store.focusedTarget == .node(node.id))
                    .environment(
                        \.liveNodeEnvironment,
                        LiveNodeEnvironment(
                            id: node.id,
                            size: node.size,
                            snapshot: context.snapshot
                        )
                    )
                    .tag(node.id)
            }
            if let edgeContentBuilder {
                ForEach(store.edges) { edge in
                    edgeSymbolView(edge: edge, builder: edgeContentBuilder)
                }
            }
        }
        .simultaneousGesture(primaryDragGesture(in: size))
        .onChange(of: primaryPressActive) { _, active in
            if !active { cancelPrimaryPress() }
        }
        #if os(macOS)
        .onChange(of: store.activeInteraction) { _, interaction in
            syncDragCursor(for: interaction)
            if case .connecting = interaction {
                escapeMonitor.start(in: keyboardFocus.view) { [store] in store.cancelConnection() }
            } else if store.tracksNodePointer {
                escapeMonitor.start(in: keyboardFocus.view) { [store] in store.cancelNodePointerDrag() }
            } else {
                escapeMonitor.stop()
            }
        }
        #endif
        #if os(iOS)
        .gesture(magnifyGesture)
        #endif
        .onDisappear {
            viewportInteractionResetTask?.cancel()
            viewportInteractionResetTask = nil
            isViewportInteracting = false
            cancelPrimaryPress()
            store.cancelNodePointerDrag()

            #if os(macOS)
            escapeMonitor.stop()
            releaseDragCursorIfNeeded()
            #endif
        }
        .focusable()
        .onAppear {
            store.undoManager = store.configuration.graphOwner == .store ? undoManager : nil
        }
        .onChange(of: undoManager) { _, newValue in
            store.undoManager = store.configuration.graphOwner == .store ? newValue : nil
        }
        .onChange(of: displayScale) { oldScale, newScale in
            guard oldScale != newScale else { return }
            store.clearAllNodeSnapshots()
        }
        // Preference collection lives inside `LiveNodeOverlay`'s
        // hidden registrar pass — Canvas's `symbols:` block does not
        // reliably propagate PreferenceKey values to this outer
        // scope, and it lazy-skips evaluating symbols that
        // `drawNodes` doesn't resolve, so attaching the listener
        // here would deadlock the bootstrap gate.

        let hasAccessory = nodeAccessoryBuilder != nil || edgeAccessoryBuilder != nil
        let snapshotGeneration = store.currentSnapshotGeneration()
        let snapshotWriter: @MainActor (String, FlowNodeSnapshot) -> Void = { [store] id, snap in
            store.setNodeSnapshot(snap, for: id, generation: snapshotGeneration)
        }
        #if os(macOS)
        let hostView = CanvasHostView(
            keyboardFocus: keyboardFocus,
            zoomOnScroll: store.configuration.zoomOnScroll,
            onScroll: { delta, location in
                let wasViewportInteracting = isViewportInteracting
                guard store.configuration.panEnabled else {
                    logCanvasScrollIgnored(delta: delta, location: location, canvasSize: size, reason: "panDisabled")
                    return
                }
                if !wasViewportInteracting {
                    logCanvasScrollPanStart(delta: delta, location: location, canvasSize: size)
                }
                beginViewportInteraction()
                store.pan(by: delta)
                scheduleEndViewportInteraction()
            },
            onMagnify: { magnification, location in
                beginViewportInteraction()
                store.zoom(by: 1 + magnification, anchor: location)
                scheduleEndViewportInteraction()
            },
            cursorAt: { location in
                cursor(at: location)
            },
            onMouseExited: {
                store.setHoveredNode(nil, source: "canvas.mouseExited")
            },
            registeredDropTypes: registeredDropTypes,
            onDrop: dropHandler,
            onKeyDown: { keyCode in
                handleKeyDown(keyCode)
            }
        ) {
            canvasView
        }

        ZStack {
            SelectionAccessoryLayerView(
                store: store,
                canvasSize: size,
                layer: .background,
                builders: selectionAccessoryBuilders
            )
            hostView.overlay(alignment: .topLeading) { accessibleCards(live: true) }
            LiveNodeOverlay(
                store: store,
                canvasSize: size,
                nodeContent: nodeContentBuilder,
                renderContext: { node in nodeRenderContext(for: node) },
                interaction: liveNodeInteractionPredicate,
                coordinator: liveNodeInteractionCoordinator,
                isViewportInteracting: isViewportInteracting
            )
            if hasAccessory {
                AccessoryOverlay(
                    store: store,
                    canvasSize: size,
                    nodeAccessoryBuilder: nodeAccessoryBuilder,
                    edgeAccessoryBuilder: edgeAccessoryBuilder,
                    nodeAccessoryPlacement: nodeAccessoryPlacement,
                    edgeAccessoryPlacement: edgeAccessoryPlacement,
                    animation: accessoryAnimation
                )
            }
            SelectionAccessoryLayerView(
                store: store,
                canvasSize: size,
                layer: .overlay,
                builders: selectionAccessoryBuilders
            )
            CanvasHoverTrackingView(
                onHover: { location in
                    updateHover(at: location, source: "canvas.hoverTracking")
                },
                onExit: {
                    store.setHoveredNode(nil, source: "canvas.hoverTracking.ended")
                },
                cursorAt: { location in
                    cursor(at: location)
                },
                onMagnify: { magnification, location in
                    beginViewportInteraction()
                    store.zoom(by: 1 + magnification, anchor: location)
                    scheduleEndViewportInteraction()
                },
                shouldHandleViewportMagnify: { location in
                    let canvasPoint = store.viewport.screenToCanvas(location)
                    return store.hitTestNode(at: canvasPoint) == nil
                        && store.hitTestHandle(at: canvasPoint) == nil
                }
            )
            .frame(width: size.width, height: size.height)
        }
        .environment(\.flowLiveNodeSnapshotWriter, snapshotWriter)
        #else
        let hostView = CanvasHostView(
            onPan: { delta in
                guard store.configuration.panEnabled else { return }
                beginViewportInteraction()
                store.pan(by: delta)
                scheduleEndViewportInteraction()
            },
            registeredDropTypes: registeredDropTypes,
            onDrop: dropHandler
        ) {
            canvasView
        }
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                let canvasPoint = store.viewport.screenToCanvas(location)
                let nodeID = store.hitTestNode(at: canvasPoint)
                store.setHoveredNode(nodeID, source: "canvas.hover.active")
            case .ended:
                store.setHoveredNode(nil, source: "canvas.hover.ended")
            @unknown default:
                break
            }
        }

        ZStack {
            SelectionAccessoryLayerView(
                store: store,
                canvasSize: size,
                layer: .background,
                builders: selectionAccessoryBuilders
            )
            hostView.overlay(alignment: .topLeading) { accessibleCards(live: true) }
            LiveNodeOverlay(
                store: store,
                canvasSize: size,
                nodeContent: nodeContentBuilder,
                renderContext: { node in nodeRenderContext(for: node) },
                interaction: liveNodeInteractionPredicate,
                coordinator: liveNodeInteractionCoordinator,
                isViewportInteracting: isViewportInteracting
            )
            if hasAccessory {
                AccessoryOverlay(
                    store: store,
                    canvasSize: size,
                    nodeAccessoryBuilder: nodeAccessoryBuilder,
                    edgeAccessoryBuilder: edgeAccessoryBuilder,
                    nodeAccessoryPlacement: nodeAccessoryPlacement,
                    edgeAccessoryPlacement: edgeAccessoryPlacement,
                    animation: accessoryAnimation
                )
            }
            SelectionAccessoryLayerView(
                store: store,
                canvasSize: size,
                layer: .overlay,
                builders: selectionAccessoryBuilders
            )
        }
        .environment(\.flowLiveNodeSnapshotWriter, snapshotWriter)
        #endif
    }

    private func handleKeyDown(_ keyCode: UInt16) -> Bool {
        guard keyCode == 51 || keyCode == 117 else { return false }
        if let deleteActionHandler {
            return deleteActionHandler(store)
        }
        let hasSelection = !store.selectedNodeIDs.isEmpty || !store.selectedEdgeIDs.isEmpty
        guard hasSelection else { return false }
        store.deleteSelection()
        return true
    }

    private func drawSelectionDecorations(
        layer: SelectionDecorationLayer,
        context: inout GraphicsContext,
        selection: FlowSelectionContext<NodeData>?
    ) {
        guard let selection else { return }
        for drawer in selectionDecorationDrawers where drawer.layer == layer {
            drawer.draw(&context, selection)
        }
    }

    // MARK: - Drawing: Background

    private func drawBackground(context: inout GraphicsContext, canvasSize: CGSize) {
        let style = store.configuration.backgroundStyle
        guard style.pattern != .none else { return }

        let viewport = store.viewport

        // Multi-scale background: when zoomed out, step up to a coarser spacing
        // so the pattern stays visible at every zoom level.
        let minScreenSpacing: CGFloat = 10
        let scaleStep: CGFloat = 5

        // Find the coarsest level whose screen spacing >= minScreenSpacing
        var levelSpacing = style.spacing
        while levelSpacing * viewport.zoom < minScreenSpacing {
            levelSpacing *= scaleStep
        }

        // Draw two levels: coarse (major) then fine, with crossfade.
        // The coarse level is always fully opaque when visible.
        let coarseSpacing = levelSpacing * scaleStep
        let coarseScreenSpacing = coarseSpacing * viewport.zoom
        if coarseScreenSpacing >= minScreenSpacing {
            drawBackgroundPattern(
                context: &context, canvasSize: canvasSize,
                style: style, viewport: viewport,
                spacing: coarseSpacing, alpha: 1.0
            )
        }

        // Fine level fades in as its screen spacing grows away from the threshold
        let fineScreenSpacing = levelSpacing * viewport.zoom
        let fadeMin: CGFloat = minScreenSpacing
        let fadeMax: CGFloat = minScreenSpacing * 1.5
        let t = min(1.0, max(0.0, (fineScreenSpacing - fadeMin) / (fadeMax - fadeMin)))
        let fineAlpha = 0.4 + 0.6 * t
        if fineAlpha > 0.01 {
            drawBackgroundPattern(
                context: &context, canvasSize: canvasSize,
                style: style, viewport: viewport,
                spacing: levelSpacing, alpha: fineAlpha
            )
        }
    }

    private func drawBackgroundPattern(
        context: inout GraphicsContext,
        canvasSize: CGSize,
        style: BackgroundStyle,
        viewport: Viewport,
        spacing: CGFloat,
        alpha: CGFloat
    ) {
        let topLeft = viewport.screenToCanvas(.zero)
        let bottomRight = viewport.screenToCanvas(CGPoint(x: canvasSize.width, y: canvasSize.height))

        let startX = (topLeft.x / spacing).rounded(.down) * spacing
        let startY = (topLeft.y / spacing).rounded(.down) * spacing
        let endX = (bottomRight.x / spacing).rounded(.up) * spacing
        let endY = (bottomRight.y / spacing).rounded(.up) * spacing

        let color = style.color.opacity(alpha)

        switch style.pattern {
        case .none:
            break

        case .grid:
            var gridPath = Path()

            var x = startX
            while x <= endX {
                let screenX = x * viewport.zoom + viewport.offset.x
                gridPath.move(to: CGPoint(x: screenX, y: 0))
                gridPath.addLine(to: CGPoint(x: screenX, y: canvasSize.height))
                x += spacing
            }

            var y = startY
            while y <= endY {
                let screenY = y * viewport.zoom + viewport.offset.y
                gridPath.move(to: CGPoint(x: 0, y: screenY))
                gridPath.addLine(to: CGPoint(x: canvasSize.width, y: screenY))
                y += spacing
            }

            context.stroke(
                gridPath,
                with: .color(color),
                style: StrokeStyle(lineWidth: style.lineWidth)
            )

        case .dot:
            var dotPath = Path()
            let radius = style.dotRadius

            var x = startX
            while x <= endX {
                var y = startY
                while y <= endY {
                    let screenX = x * viewport.zoom + viewport.offset.x
                    let screenY = y * viewport.zoom + viewport.offset.y
                    dotPath.addEllipse(in: CGRect(
                        x: screenX - radius,
                        y: screenY - radius,
                        width: radius * 2,
                        height: radius * 2
                    ))
                    y += spacing
                }
                x += spacing
            }

            context.fill(dotPath, with: .color(color))
        }
    }

    // MARK: - Drawing: Edges (GraphicsContext batch)

    private func drawEdgesViaGraphicsContext(context: inout GraphicsContext, canvasSize: CGSize) {
        let style = store.configuration.edgeStyle
        let viewport = store.viewport

        var batches = EdgeBatches()
        var labelsToDraw: [(String, CGPoint)] = []
        var visibleEdges: [EdgeDrawing] = []
        let visible = CGRect(
            origin: viewport.screenToCanvas(.zero),
            size: CGSize(width: canvasSize.width / viewport.zoom, height: canvasSize.height / viewport.zoom)
        )

        for edge in store.edges {
            let sourceInfo = store.handleInfo(nodeID: edge.sourceNodeID, handleID: edge.sourceHandleID)
            let targetInfo = store.handleInfo(nodeID: edge.targetNodeID, handleID: edge.targetHandleID)
            guard let source = sourceInfo, let target = targetInfo else { continue }

            let edgePath = store.path(of: edge, from: source, to: target)

            // A long route can cross the canvas while both of its ends are outside.
            let bounds = edgePath.path.boundingRect.insetBy(dx: -100 / viewport.zoom, dy: -100 / viewport.zoom)
            guard bounds.intersects(visible) else { continue }

            if edgeDrawer != nil {
                visibleEdges.append(EdgeDrawing(edge: edge, path: edgePath))
                continue
            }

            let transformed = transformedPath(edgePath.path, viewport: viewport)

            let layer: EdgeBatches.Layer = edge.isDropTarget ? .dropTarget
                : edge.isSelected ? .selected
                : store.animatedEdgeIDs.contains(edge.id) ? .animated : .normal
            batches.add(transformed, stroke: stroke(nodeID: edge.sourceNodeID, handleID: edge.sourceHandleID), layer: layer)

            if let label = edge.label {
                let screenPos = viewport.canvasToScreen(edgePath.labelPosition)
                labelsToDraw.append((label, screenPos))
            }
        }

        if let edgeDrawer {
            var layer = context
            edgeDrawer(&layer, visibleEdges, viewport)
            return
        }
        batches.draw(in: &context, style: style, phase: store.edgeDashPhase)

        // Edge labels (with background for readability)
        for (label, position) in labelsToDraw {
            let resolved = context.resolve(Text(label).font(.caption2).foregroundStyle(.secondary))
            let textSize = resolved.measure(in: CGSize(width: 200, height: 50))
            let padding: CGFloat = 4
            let bgRect = CGRect(
                x: position.x - textSize.width / 2 - padding,
                y: position.y - textSize.height / 2 - padding,
                width: textSize.width + padding * 2,
                height: textSize.height + padding * 2
            )
            let bgPath = Path(roundedRect: bgRect, cornerRadius: 4)
            let bgColor: Color = colorScheme == .dark ? Color(white: 0.2, opacity: 0.95) : Color(white: 1.0, opacity: 0.95)
            context.fill(bgPath, with: .color(bgColor))
            context.draw(resolved, at: position)
        }
    }

    // MARK: - Drawing: Nodes

    private func drawNodes(context: inout GraphicsContext, canvasSize: CGSize) {
        let viewport = store.viewport
        let margin: CGFloat = 100

        // Handle protrusion: resolved symbols include extra space for handles
        // that sit on the node border (half in, half out).
        let handleInset = FlowHandle.diameter / 2

        // Iterate back-to-front (reverse of front-to-back cache) for correct draw order
        for index in store.nodeIndicesFrontToBack.reversed() {
            let node = store.nodes[index]

            let geometry = LiveNodeScreenGeometry(
                nodePosition: node.position,
                nodeSize: node.size,
                viewport: viewport,
                handleInset: handleInset
            )

            // Viewport culling
            let visibleRect = CGRect(origin: .zero, size: canvasSize).insetBy(dx: -margin, dy: -margin)
            guard visibleRect.intersects(geometry.drawRect) else { continue }

            // Canvas and overlay resolve the same presentation state. This
            // makes drawing ownership exclusive during warmup, interaction,
            // capture handoff, failure, and viewport gestures.
            let presentationState = LiveNodePresentationState(
                isLiveNode: liveNodeInteractionCoordinator.liveNodeIDs.contains(node.id),
                hasSnapshot: store.nodeSnapshots[node.id] != nil,
                mountPolicy: liveNodeInteractionCoordinator.mountPolicy(for: node.id),
                hasInteractionIntent: liveNodeInteractionPredicate(node, store),
                keepsOverlayVisibleForHandoff: liveNodeInteractionCoordinator
                    .isRenderedInteractive(node.id),
                isViewportInteracting: isViewportInteracting
            )
            if presentationState.suppressesCanvas {
                continue
            }

            if let resolved = context.resolveSymbol(id: node.id) {
                context.draw(resolved, in: geometry.drawRect)
            }
        }
    }

    // MARK: - Drawing: Selection Rect

    private func drawSelectionRect(context: inout GraphicsContext) {
        guard let selectionRect = store.selectionRect else { return }
        let viewport = store.viewport

        let screenOrigin = viewport.canvasToScreen(selectionRect.rect.origin)
        let screenEnd = viewport.canvasToScreen(
            CGPoint(x: selectionRect.rect.maxX, y: selectionRect.rect.maxY)
        )
        let rect = CGRect(
            x: screenOrigin.x, y: screenOrigin.y,
            width: screenEnd.x - screenOrigin.x,
            height: screenEnd.y - screenOrigin.y
        ).standardized

        let path = Path(rect)
        context.fill(path, with: .color(.blue.opacity(0.1)))
        context.stroke(path, with: .color(.blue.opacity(0.5)), lineWidth: 1)
    }

    // MARK: - Drawing: Connection Draft

    private func drawConnectionDraft(context: inout GraphicsContext, canvasSize: CGSize) {
        guard let draft = store.connectionDraft else { return }
        let viewport = store.viewport

        let sourceNodeID: String
        let sourceHandleID: String?
        let sourcePoint: CGPoint
        let sourcePosition: HandlePosition
        let target: (screenPoint: CGPoint, position: HandlePosition)?
        if let move = draft.moveProposal {
            guard let source = store.handleInfo(nodeID: move.sourceNodeID, handleID: move.sourceHandleID),
                  let end = store.handleInfo(nodeID: move.targetNodeID, handleID: move.targetHandleID) else { return }
            sourceNodeID = move.sourceNodeID
            sourceHandleID = move.sourceHandleID
            sourcePoint = source.point
            sourcePosition = source.position
            target = (viewport.canvasToScreen(end.point), end.position)
        } else {
            sourceNodeID = draft.sourceNodeID
            sourceHandleID = draft.sourceHandleID
            sourcePoint = store.handleInfo(nodeID: sourceNodeID, handleID: sourceHandleID)?.point
                ?? store.handleInfo(nodeID: sourceNodeID, handleID: nil)?.point ?? .zero
            sourcePosition = draft.sourceHandlePosition
            target = resolvedDraftTarget(for: draft)
        }

        let screenFrom = viewport.canvasToScreen(sourcePoint)
        let screenTo = target?.screenPoint ?? draft.currentPoint
        let targetPosition = target?.position ?? inferTargetPosition(from: screenFrom, to: screenTo)
        let calculator = FlowStore<NodeData>.pathCalculator(for: store.configuration.defaultEdgePathType)
        let edgePath = calculator.path(
            from: screenFrom, sourcePosition: sourcePosition,
            to: screenTo, targetPosition: targetPosition
        )

        let origin = stroke(nodeID: sourceNodeID, handleID: sourceHandleID)
        context.stroke(
            edgePath.path,
            with: .color(origin?.color ?? .blue.opacity(0.5)),
            style: StrokeStyle(lineWidth: origin?.lineWidth ?? 2, dash: [6, 3])
        )
    }

    // MARK: - Gestures

    private func cancelPrimaryPress() {
        if case .consumed = pressedTarget {
            switch store.activeInteraction {
            case .draggingNodes: store.cancelNodeDrag()
            case .connecting: store.cancelConnection()
            case .selectingRect: store.endSelectionRect()
            case .panning: store.endPan()
            default: break
            }
        }
        store.clearConnectionPress()
        pressedTarget = nil
    }

    private func primaryDragGesture(in canvasSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($primaryPressActive) { _, active, _ in active = true }
            .onChanged { value in
                if pressedTarget == nil {
                    let start = store.viewport.screenToCanvas(value.startLocation)
                    if let handle = store.hitTestHandle(at: start) {
                        store.prepareConnectionPress(handle)
                        pressedTarget = .handle
                    } else if let nodeID = store.hitTestNode(at: start) {
                        pressedTarget = .node(nodeID)
                    } else {
                        pressedTarget = .canvas(start)
                    }
                }
                guard hypot(value.translation.width, value.translation.height) >= 3 || pressConsumed else { return }
                switch pressedTarget {
                case .handle:
                    store.beginPressedConnection()
                case .node(let id):
                    guard store.nodeLookup[id] != nil else { pressedTarget = .consumed; return }
                    _ = store.beginNodeDragFromPointer(id, mode: .replace)
                case .canvas(let origin):
                    #if os(macOS)
                    let selecting = NSEvent.modifierFlags.contains(.shift)
                    #else
                    let selecting = false
                    #endif
                    store.beginBackgroundDrag(at: origin, selecting: selecting)
                case .consumed, nil: break
                }
                pressedTarget = .consumed
                switch store.activeInteraction {
                case .panning:
                    store.updatePan(translation: value.translation)
                case .selectingRect:
                    guard let origin = store.selectionRect?.origin else { return }
                    let point = store.viewport.screenToCanvas(value.location)
                    let rect = SelectionRect(origin: origin, size: CGSize(width: point.x - origin.x, height: point.y - origin.y))
                    store.updateSelectionRect(rect)
                    store.selectInRect(rect)
                case .draggingNodes:
                    store.updateNodeDragFromPointer(translation: value.translation, at: value.location, canvasSize: canvasSize)
                case .connecting:
                    let target = store.connectionTarget(at: store.viewport.screenToCanvas(value.location))
                    store.updateConnection(to: value.location, targetNodeID: target?.nodeID, targetHandleID: target?.handleID)
                default: break
                }
            }
            .onEnded { value in
                if pressConsumed {
                    switch store.activeInteraction {
                    case .selectingRect: store.endSelectionRect()
                    case .panning: store.endPan()
                    case .draggingNodes: store.endNodeDragFromPointer(at: value.location, canvasSize: canvasSize)
                    case .connecting:
                        store.releaseConnection(at: value.location, canvasSize: canvasSize)
                    default: break
                    }
                } else if hypot(value.translation.width, value.translation.height) < 3 {
                    handleTap(at: value.startLocation, isAdditive: FlowSelectionModifier.isAdditiveSelectionActive)
                }
                pressedTarget = nil
                store.clearConnectionPress()
            }
    }

    private var pressConsumed: Bool {
        if case .consumed = pressedTarget { return true }
        return false
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                guard store.configuration.zoomEnabled else { return }
                beginViewportInteraction()
                let factor = value.magnification / lastMagnification
                lastMagnification = value.magnification
                store.zoom(by: factor, anchor: value.startLocation)
            }
            .onEnded { _ in
                lastMagnification = 1.0
                endViewportInteractionImmediately()
            }
    }

    // MARK: - Tap

    private func handleTap(at location: CGPoint, isAdditive: Bool = false) {
        #if os(macOS)
        keyboardFocus.focus()
        #endif
        let canvasPoint = store.viewport.screenToCanvas(location)

        // Determine tap target via hit testing
        let currentTarget: DoubleTapTarget
        if let nodeID = store.hitTestNode(at: canvasPoint) {
            currentTarget = .node(nodeID)
        } else if let edgeID = store.hitTestEdge(at: canvasPoint) {
            currentTarget = .edge(edgeID)
        } else {
            currentTarget = .canvas
        }

        // Perform single-tap action immediately (no delay)
        let selectionMode: FlowSelectionMode = isAdditive ? .toggle : .replace
        switch currentTarget {
        case .node(let nodeID):
            store.selectNodeFromPointer(nodeID, mode: selectionMode)
        case .edge(let edgeID):
            store.selectEdgeFromPointer(edgeID, mode: selectionMode)
        case .canvas, .none:
            store.selectCanvasFromPointer(mode: selectionMode)
        }

        // Double-tap detection
        if !isAdditive {
            if doubleTapDetector.recordTap(target: currentTarget) {
                switch currentTarget {
                case .node(let nodeID):
                    store.onNodeDoubleTap?(nodeID)
                case .edge(let edgeID):
                    store.onEdgeDoubleTap?(edgeID)
                case .canvas:
                    store.onCanvasDoubleTap?(canvasPoint)
                case .none:
                    break
                }
            }
        } else {
            doubleTapDetector.reset()
        }
    }

    // MARK: - Cursor (macOS)

    #if os(macOS)
    private func dragCursorKind(for mode: FlowActiveInteraction?) -> DragCursorKind? {
        switch mode {
        case .draggingNodes, .panning: .closedHand
        case .connecting: .crosshair
        default: nil
        }
    }

    private func syncDragCursor(for mode: FlowActiveInteraction?) {
        let desired = dragCursorKind(for: mode)
        if desired != pushedDragCursor {
            if pushedDragCursor != nil {
                NSCursor.pop()
            }
            if let desired {
                desired.cursor.push()
            }
            pushedDragCursor = desired
        }
        if let desired {
            desired.cursor.set()
        }
    }

    private func releaseDragCursorIfNeeded() {
        if pushedDragCursor != nil {
            NSCursor.pop()
            pushedDragCursor = nil
        }
    }

    #endif

    // MARK: - Viewport Interaction

    private func beginViewportInteraction() {
        isViewportInteracting = true
        viewportInteractionResetTask?.cancel()
    }

    private func scheduleEndViewportInteraction(after delay: UInt64 = 120_000_000) {
        viewportInteractionResetTask?.cancel()
        viewportInteractionResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: delay)
            if !Task.isCancelled {
                isViewportInteracting = false
            }
        }
    }

    private func endViewportInteractionImmediately() {
        viewportInteractionResetTask?.cancel()
        viewportInteractionResetTask = nil
        isViewportInteracting = false
    }

    #if os(macOS)
    private func logCanvasScrollPanStart(delta: CGSize, location: CGPoint, canvasSize: CGSize) {
        let canvasPoint = store.viewport.screenToCanvas(location)
        print(
            "[SwiftFlow][CanvasScroll] source=flow event=panStart "
                + "location=\(formatCanvasScrollPoint(location)) "
                + "canvas=\(formatCanvasScrollPoint(canvasPoint)) "
                + "delta=\(formatCanvasScrollSize(delta)) "
                + "viewportOffset=\(formatCanvasScrollPoint(store.viewport.offset)) "
                + "zoom=\(formatCanvasScrollNumber(store.viewport.zoom)) "
                + "canvasSize=\(formatCanvasScrollSize(canvasSize))"
        )
    }

    private func logCanvasScrollIgnored(delta: CGSize, location: CGPoint, canvasSize: CGSize, reason: String) {
        let canvasPoint = store.viewport.screenToCanvas(location)
        print(
            "[SwiftFlow][CanvasScroll] source=flow event=ignored reason=\(reason) "
                + "location=\(formatCanvasScrollPoint(location)) "
                + "canvas=\(formatCanvasScrollPoint(canvasPoint)) "
                + "delta=\(formatCanvasScrollSize(delta)) "
                + "canvasSize=\(formatCanvasScrollSize(canvasSize))"
        )
    }

    private func formatCanvasScrollPoint(_ point: CGPoint) -> String {
        "(\(formatCanvasScrollNumber(point.x)), \(formatCanvasScrollNumber(point.y)))"
    }

    private func formatCanvasScrollSize(_ size: CGSize) -> String {
        "(\(formatCanvasScrollNumber(size.width)), \(formatCanvasScrollNumber(size.height)))"
    }

    private func formatCanvasScrollNumber(_ value: CGFloat) -> String {
        String(format: "%.1f", Double(value))
    }

    private func updateHover(at location: CGPoint, source: String) {
        let canvasPoint = store.viewport.screenToCanvas(location)
        let nodeID = store.hitTestNode(at: canvasPoint)
        store.setHoveredNode(nodeID, source: source)
    }

    private func cursor(at location: CGPoint) -> NSCursor {
        switch store.activeInteraction {
        case .draggingNodes:
            return .closedHand
        case .connecting:
            return .crosshair
        default:
            break
        }

        let canvasPoint = store.viewport.screenToCanvas(location)
        if store.hitTestHandle(at: canvasPoint) != nil {
            return .crosshair
        }
        if let nodeID = store.hitTestNode(at: canvasPoint),
           let node = store.nodeLookup[nodeID],
           node.isDraggable {
            return .openHand
        }
        return .arrow
    }
    #endif

    // MARK: - Drawing: Edges (symbol-based)

    private func drawEdgesViaSymbols(context: inout GraphicsContext, canvasSize: CGSize) {
        let viewport = store.viewport
        let margin: CGFloat = 50

        for edge in store.edges {
            guard let geometry = computeEdgeGeometry(for: edge) else { continue }

            let screenMin = viewport.canvasToScreen(geometry.bounds.origin)
            let screenMax = viewport.canvasToScreen(
                CGPoint(x: geometry.bounds.maxX, y: geometry.bounds.maxY)
            )
            let screenBounds = CGRect(
                x: screenMin.x, y: screenMin.y,
                width: screenMax.x - screenMin.x,
                height: screenMax.y - screenMin.y
            ).standardized

            let visibleRect = CGRect(origin: .zero, size: canvasSize).insetBy(dx: -margin, dy: -margin)
            guard visibleRect.intersects(screenBounds) else { continue }

            if let resolved = context.resolveSymbol(id: EdgeSymbolID(edgeID: edge.id)) {
                context.draw(resolved, in: screenBounds)
            }
        }
    }

    private func computeEdgeGeometry(for edge: FlowEdge) -> EdgeGeometry? {
        guard let source = store.handleInfo(nodeID: edge.sourceNodeID, handleID: edge.sourceHandleID),
              let target = store.handleInfo(nodeID: edge.targetNodeID, handleID: edge.targetHandleID)
        else { return nil }

        let edgePath = store.path(of: edge, from: source, to: target)

        let rawBounds = edgePath.path.boundingRect.insetBy(dx: -20, dy: -20)
        let offset = CGAffineTransform(translationX: -rawBounds.origin.x, y: -rawBounds.origin.y)
        let translatedPath = Path(edgePath.path.cgPath.copy(using: [offset]) ?? edgePath.path.cgPath)

        return EdgeGeometry(
            path: translatedPath,
            sourcePoint: CGPoint(x: source.point.x - rawBounds.origin.x, y: source.point.y - rawBounds.origin.y),
            targetPoint: CGPoint(x: target.point.x - rawBounds.origin.x, y: target.point.y - rawBounds.origin.y),
            sourcePosition: source.position,
            targetPosition: target.position,
            labelPosition: CGPoint(x: edgePath.labelPosition.x - rawBounds.origin.x, y: edgePath.labelPosition.y - rawBounds.origin.y),
            labelAngle: edgePath.labelAngle,
            bounds: rawBounds
        )
    }

    @ViewBuilder
    private func edgeSymbolView(edge: FlowEdge, builder: @escaping (FlowEdge, EdgeGeometry) -> AnyView) -> some View {
        if let geometry = computeEdgeGeometry(for: edge) {
            builder(edge, geometry)
                .frame(width: geometry.bounds.width, height: geometry.bounds.height)
                .tag(EdgeSymbolID(edgeID: edge.id))
        }
    }

    // MARK: - Helpers

    private func transformedPath(_ path: Path, viewport: Viewport) -> Path {
        let transform = CGAffineTransform(scaleX: viewport.zoom, y: viewport.zoom)
            .concatenating(CGAffineTransform(translationX: viewport.offset.x, y: viewport.offset.y))
        return Path(path.cgPath.copy(using: [transform]) ?? path.cgPath)
    }

    private func nodeRenderContext(for node: FlowNode<NodeData>) -> NodeRenderContext {
        let connectedHandleID: String? = {
            guard let draft = store.connectionDraft,
                  draft.targetNodeID == node.id else { return nil }
            return draft.targetHandleID
        }()
        return NodeRenderContext(
            connectedHandleID: connectedHandleID,
            snapshot: store.nodeSnapshots[node.id]
        )
    }

    private func resolvedDraftTarget(for draft: ConnectionDraft) -> (screenPoint: CGPoint, position: HandlePosition)? {
        guard let targetNodeID = draft.targetNodeID else { return nil }
        if let targetHandleID = draft.targetHandleID,
           let handleInfo = store.handleInfo(nodeID: targetNodeID, handleID: targetHandleID) {
            return (
                screenPoint: store.viewport.canvasToScreen(handleInfo.point),
                position: handleInfo.position
            )
        }
        guard let node = store.nodeLookup[targetNodeID] else { return nil }
        let center = CGPoint(x: node.position.x + node.size.width / 2, y: node.position.y + node.size.height / 2)
        let screenCenter = store.viewport.canvasToScreen(center)
        let sourceScreenPoint = store.viewport.canvasToScreen(
            store.handleInfo(nodeID: draft.sourceNodeID, handleID: draft.sourceHandleID)?.point ?? center
        )
        return (
            screenPoint: screenCenter,
            position: inferTargetPosition(from: sourceScreenPoint, to: screenCenter)
        )
    }


    private func inferTargetPosition(from source: CGPoint, to target: CGPoint) -> HandlePosition {
        let dx = target.x - source.x
        let dy = target.y - source.y
        if abs(dx) > abs(dy) {
            return dx > 0 ? .left : .right
        } else {
            return dy > 0 ? .top : .bottom
        }
    }
}

// MARK: - CanvasDragMode

/// Remember what was pressed while waiting for enough movement to start a drag.
private enum CanvasPressTarget {
    case handle
    case node(String)
    case canvas(CGPoint)
    case consumed
}

private struct EdgeSymbolID: Hashable {
    let edgeID: String
}

#if os(macOS)
private enum DragCursorKind: Equatable {
    case closedHand
    case crosshair

    var cursor: NSCursor {
        switch self {
        case .closedHand: .closedHand
        case .crosshair: .crosshair
        }
    }
}
#endif
