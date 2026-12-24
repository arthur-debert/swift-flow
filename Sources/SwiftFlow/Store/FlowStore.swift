import SwiftUI

@MainActor
@Observable
public final class FlowStore<Data: Sendable & Hashable> {

    // MARK: - Public State

    public private(set) var nodes: [FlowNode<Data>] = []
    public private(set) var edges: [FlowEdge] = []
    public var viewport: Viewport
    public var selectedNodeIDs: Set<String>
    public var selectedEdgeIDs: Set<String>
    public private(set) var animatedEdgeIDs: Set<String>
    public private(set) var hoveredNodeID: String?
    public private(set) var focusedTarget: FlowFocusTarget?
    public private(set) var activeInteraction: FlowActiveInteraction?
    public private(set) var dropTargetNodeID: String?
    public private(set) var dropTargetEdgeID: String?
    public var configuration: FlowConfiguration

    /// Rasterized snapshots keyed by node id, used by the Canvas rasterize
    /// path when a node is currently inactive. Written by `LiveNode` (for
    /// SwiftUI content) or by the app (for `.manual` captures of native
    /// views). Not part of undo: this is a rendering cache, not document
    /// state.
    public private(set) var nodeSnapshots: [String: FlowNodeSnapshot] = [:]
    private var snapshotGeneration: Int = 0

    // MARK: - Lookup Tables

    public private(set) var nodeLookup: [String: FlowNode<Data>] = [:]
    public private(set) var connectionLookup: [String: [FlowEdge]] = [:]

    /// Indices into `nodes` sorted by zIndex descending (front-to-back).
    /// Stable: among equal zIndex, later array index (added later) appears first.
    private(set) var nodeIndicesFrontToBack: [Int] = []
    /// Hit-test order derived from front-to-back order, with descendants before ancestors.
    private var nodeIndicesHitTestOrder: [Int] = []

    // MARK: - Internal State

    public var connectionDraft: ConnectionDraft?
    var selectionRect: SelectionRect?

    /// Active node-drag session, if any. Captured at begin so end can
    /// register a single multi-node undo entry. Driven by either
    /// `FlowCanvas`'s primary drag gesture or an external drag site
    /// using ``View/flowDragHandle(for:in:)``. Both routes go through
    /// ``beginNodeDrag(_:)`` / ``updateNodeDrag(translation:)`` /
    /// ``endNodeDrag()`` so the dispatch logic is single-sourced.
    private var nodeDragSession: NodeDragSession?

    // MARK: - Animation State

    private var viewportAnimations: (x: PropertyAnimation?, y: PropertyAnimation?, zoom: PropertyAnimation?) = (nil, nil, nil)
    private var zoomAnchorState: (anchor: CGPoint, initialOffset: CGPoint, initialZoom: CGFloat)?
    private var nodePositionAnimations: [String: (x: PropertyAnimation, y: PropertyAnimation)] = [:]
    public private(set) var edgeDashPhase: CGFloat = 0
    private var animationTask: Task<Void, Never>?

    // MARK: - Undo

    public var undoManager: UndoManager?
    private var isUndoRegistrationDisabled = false

    // MARK: - Interactive Updates

    private var isInteractiveUpdateActive = false
    private var pendingNodeChanges: [NodeChange<Data>] = []

    // MARK: - Callbacks

    public var onNodesChange: (([NodeChange<Data>]) -> Void)?
    public var onEdgesChange: (([EdgeChange]) -> Void)?
    /// Optional feedback for pointer drags on the canvas. The host can capture
    /// the original graph at `began` and decide how to save a move at `ended`.
    public var onNodeDrag: ((NodeDragEvent) -> Void)?
    /// The final positions of a completed move. Cancelled drags never call this.
    public var onNodeDragEnded: (([String: CGPoint]) -> Void)?
    public var onConnect: ((ConnectionProposal) -> Void)?
    public var onNodeDoubleTap: ((String) -> Void)?
    public var onEdgeDoubleTap: ((String) -> Void)?
    public var onCanvasDoubleTap: ((CGPoint) -> Void)?
    public var onConnectionDrag: ((ConnectionDragEvent) -> Void)?
    public var onConnectionRejected: ((ConnectionProposal) -> Void)?

    /// Supplies an edge's path in canvas coordinates, between the edge's two
    /// handle locations. Drawing, clicks and selection rectangles all use it.
    /// Return nil for the edge's `pathType`.
    public var edgeRoute: ((_ edge: FlowEdge, _ source: CGPoint, _ target: CGPoint) -> EdgePath?)?

    // MARK: - Init

    public init(
        nodes: [FlowNode<Data>] = [],
        edges: [FlowEdge] = [],
        viewport: Viewport = Viewport(),
        configuration: FlowConfiguration = FlowConfiguration()
    ) {
        self.nodes = nodes
        self.edges = edges
        self.viewport = viewport
        self.selectedNodeIDs = []
        self.selectedEdgeIDs = []
        self.animatedEdgeIDs = []
        self.configuration = configuration
        rebuildNodeLookup()
        rebuildConnectionLookup()
    }

    /// Refresh an open graph from its owner. Matching IDs keep selection, focus,
    /// and active pointer tracking. This never emits edit commands or registers undo.
    /// Both arrays describe the complete accepted graph in display order.
    @discardableResult
    public func synchronize(nodes acceptedNodes: [FlowNode<Data>], edges acceptedEdges: [FlowEdge]) -> [GraphSynchronizationIssue] {
        var issues: [GraphSynchronizationIssue] = []
        let nodeIDs = Set(acceptedNodes.map(\.id))
        var moving = Set<String>()
        var resizing = Set<String>()
        switch activeInteraction {
        case .draggingNodes(let ids):
            if ids.isSubset(of: nodeIDs) { moving = ids } else { cancelNodeDrag() }
        case .resizingNodes(let ids):
            if ids.isSubset(of: nodeIDs) { resizing = ids } else { endResizeNodes() }
        case .editingText(let id) where !nodeIDs.contains(id):
            endTextEditing(nodeID: id)
        default: break
        }

        var seen = Set<String>()
        let nextNodes = acceptedNodes.compactMap { accepted -> FlowNode<Data>? in
            guard seen.insert(accepted.id).inserted else {
                issues.append(.duplicateNode(accepted.id))
                return nil
            }
            var node = accepted
            node.isSelected = selectedNodeIDs.contains(node.id)
            node.isHovered = hoveredNodeID == node.id
            node.isDropTarget = dropTargetNodeID == node.id
            if let current = nodeLookup[node.id] {
                if moving.contains(node.id) || resizing.contains(node.id) { node.position = current.position }
                if resizing.contains(node.id) { node.size = current.size }
                if node.position != current.position { nodePositionAnimations[node.id] = nil }
            }
            return node
        }
        if nodes != nextNodes {
            for node in nextNodes where nodeSnapshots[node.id] != nil {
                if let old = nodeLookup[node.id],
                   old.size != node.size || old.data != node.data || old.handles != node.handles {
                    clearNodeSnapshot(for: node.id)
                }
            }
            nodes = nextNodes
            rebuildNodeLookup()
            // Writing an unchanged selection would still notify its observers.
            if !selectedNodeIDs.isSubset(of: nodeIDs) { selectedNodeIDs.formIntersection(nodeIDs) }
            for id in nodeSnapshots.keys where !nodeIDs.contains(id) { clearNodeSnapshot(for: id) }
            for id in nodePositionAnimations.keys where !nodeIDs.contains(id) { nodePositionAnimations[id] = nil }
            if let hoveredNodeID, !nodeIDs.contains(hoveredNodeID) { self.hoveredNodeID = nil }
            if let dropTargetNodeID, !nodeIDs.contains(dropTargetNodeID) { self.dropTargetNodeID = nil }
            if case .node(let id) = focusedTarget, !nodeIDs.contains(id) { clearFocus() }
        }

        var edgeIDs = Set<String>()
        let nextEdges = acceptedEdges.compactMap { accepted -> FlowEdge? in
            guard handleInfo(nodeID: accepted.sourceNodeID, handleID: accepted.sourceHandleID) != nil,
                  handleInfo(nodeID: accepted.targetNodeID, handleID: accepted.targetHandleID) != nil else {
                issues.append(.missingEndpoint(edgeID: accepted.id))
                return nil
            }
            guard edgeIDs.insert(accepted.id).inserted else {
                issues.append(.duplicateEdge(accepted.id))
                return nil
            }
            var edge = accepted
            edge.isSelected = selectedEdgeIDs.contains(edge.id)
            edge.isDropTarget = dropTargetEdgeID == edge.id
            return edge
        }
        if edges != nextEdges {
            edges = nextEdges
            rebuildConnectionLookup()
            if !selectedEdgeIDs.isSubset(of: edgeIDs) { selectedEdgeIDs.formIntersection(edgeIDs) }
            if !animatedEdgeIDs.isSubset(of: edgeIDs) { animatedEdgeIDs.formIntersection(edgeIDs) }
            if let dropTargetEdgeID, !edgeIDs.contains(dropTargetEdgeID) { self.dropTargetEdgeID = nil }
            if case .edge(let id) = focusedTarget, !edgeIDs.contains(id) { clearFocus() }
        }

        reconcileConnectionDrag()
        return issues
    }

    // MARK: - Hierarchy

    public func childNodes(of parentID: String?) -> [FlowNode<Data>] {
        nodes.filter { $0.parentID == parentID }
    }

    public func childEdges(of parentID: String?) -> [FlowEdge] {
        edges.filter { $0.parentID == parentID }
    }

    public func descendantNodeIDs(of nodeID: String) -> Set<String> {
        var result = Set<String>()
        collectDescendantNodeIDs(of: nodeID, into: &result)
        return result
    }

    public func setParent(of nodeID: String, to parentID: String?) {
        guard nodeLookup[nodeID] != nil else { return }
        guard isValidNodeParent(parentID, for: nodeID) else { return }
        updateNode(nodeID) { node in
            node.parentID = parentID
        }
    }

    public func setParent(ofEdge edgeID: String, to parentID: String?) {
        guard isValidEdgeParent(parentID) else { return }
        updateEdge(edgeID) { edge in
            edge.parentID = parentID
        }
    }

    @discardableResult
    public func groupSelection(
        id: String = UUID().uuidString,
        data: Data,
        padding: CGFloat = 24,
        zIndex: Int? = nil
    ) -> FlowNode<Data>? {
        guard configuration.graphOwner == .store else { return nil }
        guard nodeLookup[id] == nil else { return nil }
        let rootSelectedNodeIDs = topLevelNodeIDs(from: selectedNodeIDs)
        guard !rootSelectedNodeIDs.isEmpty else { return nil }
        let selectedNodes = nodes.filter { rootSelectedNodeIDs.contains($0.id) }
        guard let bounds = union(selectedNodes.map(\.frame)) else { return nil }

        let selectedNodeIDSet = Set(selectedNodes.map(\.id))
        let containedEdgeIDs = Set(edges.filter { edge in
            selectedEdgeIDs.contains(edge.id)
                || (selectedNodeIDSet.contains(edge.sourceNodeID) && selectedNodeIDSet.contains(edge.targetNodeID))
        }.map(\.id))

        let groupFrame = bounds.insetBy(dx: -padding, dy: -padding)
        let groupZIndex = zIndex ?? ((selectedNodes.map(\.zIndex).min() ?? 0) - 1)
        let groupNode = FlowNode(
            id: id,
            position: groupFrame.origin,
            size: groupFrame.size,
            data: data,
            acceptsChildren: true,
            zIndex: groupZIndex,
            handles: []
        )

        var oldParentIDs: [String: String?] = [:]
        for nodeID in rootSelectedNodeIDs {
            oldParentIDs.updateValue(nodeLookup[nodeID]?.parentID, forKey: nodeID)
        }
        var oldEdgeParentIDs: [String: String?] = [:]
        for edgeID in containedEdgeIDs {
            oldEdgeParentIDs.updateValue(edges.first(where: { $0.id == edgeID })?.parentID, forKey: edgeID)
        }

        withoutUndoRegistration {
            addNode(groupNode)
        }
        applyParentIDs(Dictionary(uniqueKeysWithValues: rootSelectedNodeIDs.map { ($0, Optional(id)) }))
        applyEdgeParentIDs(Dictionary(uniqueKeysWithValues: containedEdgeIDs.map { ($0, Optional(id)) }))
        selectNode(id)

        registerGroupSelectionUndo(
            groupNode: groupNode,
            oldParentIDs: oldParentIDs,
            oldEdgeParentIDs: oldEdgeParentIDs
        )
        return groupNode
    }

    // MARK: - Node Operations

    public func addNode(_ node: FlowNode<Data>) {
        guard configuration.graphOwner == .store else { return }
        guard nodeLookup[node.id] == nil else { return }
        guard isValidNodeParent(node.parentID, for: node.id) else { return }
        nodes.append(node)
        nodeLookup[node.id] = node
        rebuildSortedNodes()
        emitNodeChange(.add(node))
        let captured = node
        registerUndo(actionName: "Add") { store in
            store.removeNode(captured.id)
        }
    }

    public func removeNode(_ nodeID: String) {
        guard configuration.graphOwner == .store else { return }
        let nodeIDsToRemove = nodeIDsIncludingDescendants(of: nodeID)
        guard !nodeIDsToRemove.isEmpty else { return }

        let capturedNodes = nodes.filter { nodeIDsToRemove.contains($0.id) }
        let cascadedEdges = edges.filter { edge in
            nodeIDsToRemove.contains(edge.sourceNodeID)
                || nodeIDsToRemove.contains(edge.targetNodeID)
                || edge.parentID.map { nodeIDsToRemove.contains($0) } == true
        }

        for removedNodeID in nodeIDsToRemove {
            nodePositionAnimations.removeValue(forKey: removedNodeID)
            nodeSnapshots.removeValue(forKey: removedNodeID)
        }

        nodes.removeAll { nodeIDsToRemove.contains($0.id) }
        for removedNodeID in nodeIDsToRemove {
            nodeLookup.removeValue(forKey: removedNodeID)
        }
        rebuildSortedNodes()

        selectedNodeIDs.subtract(nodeIDsToRemove)
        if case let .node(focusedNodeID) = focusedTarget,
           nodeIDsToRemove.contains(focusedNodeID) {
            focusedTarget = nil
        }
        if nodeDragSession?.startPositions.keys.contains(where: { nodeIDsToRemove.contains($0) }) == true {
            cancelNodeDrag()
        }
        if hoveredNodeID.map({ nodeIDsToRemove.contains($0) }) == true {
            hoveredNodeID = nil
        }
        if dropTargetNodeID.map({ nodeIDsToRemove.contains($0) }) == true {
            dropTargetNodeID = nil
        }
        if nodeIDsToRemove.contains(where: activeInteractionContainsNode) {
            activeInteraction = nil
        }

        let cascadedEdgeIDs = Set(cascadedEdges.map(\.id))
        edges.removeAll { cascadedEdgeIDs.contains($0.id) }
        rebuildConnectionLookup()

        for edge in cascadedEdges {
            selectedEdgeIDs.remove(edge.id)
            animatedEdgeIDs.remove(edge.id)
            if focusedTarget == .edge(edge.id) {
                focusedTarget = nil
            }
        }

        for removedNodeID in nodeIDsToRemove {
            emitNodeChange(.remove(nodeID: removedNodeID))
        }
        if !cascadedEdges.isEmpty {
            onEdgesChange?(cascadedEdges.map { .remove(edgeID: $0.id) })
        }

        if !capturedNodes.isEmpty {
            registerUndo(actionName: "Remove") { store in
                store.withoutUndoRegistration {
                    for node in capturedNodes {
                        store.addNode(node)
                    }
                    for edge in cascadedEdges {
                        store.addEdge(edge)
                    }
                }
                store.registerUndo(actionName: "Remove") { store in
                    store.removeNode(nodeID)
                }
            }
        }
    }

    @discardableResult
    public func ungroupNode(_ nodeID: String) -> Bool {
        guard configuration.graphOwner == .store else { return false }
        guard let groupNode = nodeLookup[nodeID] else { return false }

        let replacementParentID = groupNode.parentID
        let childNodeIDs = Set(nodes.filter { $0.parentID == nodeID }.map(\.id))
        let childEdgeIDs = Set(edges.filter { $0.parentID == nodeID }.map(\.id))
        let removedEdges = edges.filter {
            $0.sourceNodeID == nodeID || $0.targetNodeID == nodeID
        }
        let removedEdgeIDs = Set(removedEdges.map(\.id))
        let oldChildParentIDs = Dictionary(uniqueKeysWithValues: childNodeIDs.map { ($0, Optional(nodeID)) })
        let oldEdgeParentIDs = Dictionary(uniqueKeysWithValues: childEdgeIDs.map { ($0, Optional(nodeID)) })

        nodePositionAnimations.removeValue(forKey: nodeID)
        nodeSnapshots.removeValue(forKey: nodeID)

        nodes.removeAll { $0.id == nodeID }
        nodeLookup.removeValue(forKey: nodeID)

        var nodeChanges: [NodeChange<Data>] = [.remove(nodeID: nodeID)]
        for index in nodes.indices where nodes[index].parentID == nodeID {
            nodes[index].parentID = replacementParentID
            nodeLookup[nodes[index].id] = nodes[index]
            nodeChanges.append(.replace(nodes[index]))
        }
        rebuildSortedNodes()

        var edgeChanges: [EdgeChange] = []
        edges.removeAll { edge in
            if removedEdgeIDs.contains(edge.id) {
                edgeChanges.append(.remove(edgeID: edge.id))
                return true
            }
            return false
        }
        for index in edges.indices where edges[index].parentID == nodeID {
            edges[index].parentID = replacementParentID
            edgeChanges.append(.replace(edges[index]))
        }
        rebuildConnectionLookup()

        selectedNodeIDs.remove(nodeID)
        selectedEdgeIDs.subtract(removedEdgeIDs)
        animatedEdgeIDs.subtract(removedEdgeIDs)
        if focusedTarget == .node(nodeID) {
            focusedTarget = nil
        }
        if hoveredNodeID == nodeID {
            hoveredNodeID = nil
        }
        if dropTargetNodeID == nodeID {
            dropTargetNodeID = nil
        }
        if nodeDragSession?.startPositions[nodeID] != nil {
            cancelNodeDrag()
        }
        if activeInteractionContainsNode(nodeID) {
            activeInteraction = nil
        }
        for edgeID in removedEdgeIDs where focusedTarget == .edge(edgeID) {
            focusedTarget = nil
        }

        emitNodeChanges(nodeChanges)
        if !edgeChanges.isEmpty {
            onEdgesChange?(edgeChanges)
        }

        registerUndo(actionName: "Ungroup") { store in
            store.withoutUndoRegistration {
                store.addNode(groupNode)
                store.applyParentIDs(oldChildParentIDs)
                store.applyEdgeParentIDs(oldEdgeParentIDs)
                for edge in removedEdges {
                    store.addEdge(edge)
                }
            }
            store.registerUndo(actionName: "Ungroup") { store in
                store.ungroupNode(nodeID)
            }
        }

        return true
    }

    public func moveNode(_ nodeID: String, to position: CGPoint) {
        guard configuration.graphOwner == .store else { return }
        applyPosition(nodeID, to: position)
    }

    private func applyPosition(_ nodeID: String, to position: CGPoint) {
        nodePositionAnimations.removeValue(forKey: nodeID)
        let snapped = configuration.snapped(position)
        guard let index = nodes.firstIndex(where: { $0.id == nodeID }) else { return }
        nodes[index].position = snapped
        nodeLookup[nodeID] = nodes[index]
        emitNodeChange(.position(nodeID: nodeID, position: snapped))
    }

    public func updateNode(_ nodeID: String, _ transform: (inout FlowNode<Data>) -> Void) {
        guard configuration.graphOwner == .store else { return }
        guard let index = nodes.firstIndex(where: { $0.id == nodeID }) else { return }
        let oldZIndex = nodes[index].zIndex
        let oldParentID = nodes[index].parentID
        let oldSize = nodes[index].size
        let oldHandles = nodes[index].handles
        transform(&nodes[index])
        let updated = nodes[index]
        nodeLookup[nodeID] = updated
        if nodes[index].zIndex != oldZIndex || nodes[index].parentID != oldParentID {
            rebuildSortedNodes()
        }
        if nodes[index].size != oldSize {
            nodeSnapshots.removeValue(forKey: nodeID)
        }
        if updated.handles != oldHandles { reconcileConnectionDrag() }
        emitNodeChange(.replace(updated))
    }

    public func updateNodeSize(_ nodeID: String, size: CGSize) {
        guard configuration.graphOwner == .store else { return }
        guard let index = nodes.firstIndex(where: { $0.id == nodeID }) else { return }
        let oldSize = nodes[index].size
        nodes[index].size = size
        nodeLookup[nodeID] = nodes[index]
        if size != oldSize {
            nodeSnapshots.removeValue(forKey: nodeID)
        }
        emitNodeChange(.dimensions(nodeID: nodeID, size: size))
    }

    // MARK: - Node Snapshots

    /// Store a rasterized snapshot for a node. Overwrites any prior entry.
    /// Not registered with undo — snapshots are a rendering cache.
    public func setNodeSnapshot(_ snapshot: FlowNodeSnapshot, for nodeID: String) {
        guard nodeLookup[nodeID] != nil else { return }
        nodeSnapshots[nodeID] = snapshot
    }

    /// Current document-generation token for async snapshot writes.
    public func currentSnapshotGeneration() -> Int {
        snapshotGeneration
    }

    /// Store a rasterized snapshot only if it belongs to the current document generation.
    public func setNodeSnapshot(
        _ snapshot: FlowNodeSnapshot,
        for nodeID: String,
        generation: Int
    ) {
        guard generation == snapshotGeneration else { return }
        setNodeSnapshot(snapshot, for: nodeID)
    }

    /// Drop the cached snapshot for a single node.
    public func clearNodeSnapshot(for nodeID: String) {
        nodeSnapshots.removeValue(forKey: nodeID)
    }

    /// Drop every cached snapshot. Useful when bulk-reloading a document.
    public func clearAllNodeSnapshots() {
        snapshotGeneration += 1
        nodeSnapshots.removeAll(keepingCapacity: false)
    }

    // MARK: - Move Completion (Undo)

    public func completeMoveNodes(from startPositions: [String: CGPoint]) {
        var endPositions: [String: CGPoint] = [:]
        for (nodeID, _) in startPositions {
            if let node = nodeLookup[nodeID] {
                endPositions[nodeID] = node.position
            }
        }
        let changed = startPositions.contains { id, pos in endPositions[id] != pos }
        guard changed else { return }
        registerMoveUndo(from: startPositions, to: endPositions)
    }

    private func completeNodeDrag(_ session: NodeDragSession) -> [String: CGPoint]? {
        if configuration.graphOwner == .store {
            reconcileDraggedNodeParents(for: session)
            // The parent change callback can cancel this drag or start another.
            guard nodeDragSession?.id == session.id else { return nil }
        }

        var endPositions: [String: CGPoint] = [:]
        for (nodeID, _) in session.startPositions {
            if let node = nodeLookup[nodeID] {
                endPositions[nodeID] = node.position
            }
        }

        let positionChanged = session.startPositions.contains { id, pos in endPositions[id] != pos }
        // A host may have synchronized a parent change independently of the move.
        if configuration.graphOwner == .host { return positionChanged ? endPositions : nil }

        var endParentIDs: [String: String?] = [:]
        for nodeID in session.startParentIDs.keys {
            if let node = nodeLookup[nodeID] {
                endParentIDs.updateValue(node.parentID, forKey: nodeID)
            }
        }

        let parentChanged = session.startParentIDs.contains { id, parentID in
            let endParentID = endParentIDs[id] ?? nil
            return endParentID != parentID
        }
        guard positionChanged || parentChanged else { return nil }
        registerMoveUndo(
            from: session.startPositions,
            to: endPositions,
            parentIDsFrom: session.startParentIDs,
            parentIDsTo: endParentIDs
        )
        return endPositions
    }

    private func registerMoveUndo(
        from: [String: CGPoint],
        to: [String: CGPoint],
        parentIDsFrom: [String: String?] = [:],
        parentIDsTo: [String: String?] = [:]
    ) {
        registerUndo(actionName: "Move") { store in
            for (nodeID, pos) in from {
                store.moveNode(nodeID, to: pos)
            }
            store.applyParentIDs(parentIDsFrom)
            store.registerMoveUndo(from: to, to: from, parentIDsFrom: parentIDsTo, parentIDsTo: parentIDsFrom)
        }
    }

    private func registerGroupSelectionUndo(
        groupNode: FlowNode<Data>,
        oldParentIDs: [String: String?],
        oldEdgeParentIDs: [String: String?]
    ) {
        registerUndo(actionName: "Group") { store in
            store.withoutUndoRegistration {
                store.applyParentIDs(oldParentIDs)
                store.applyEdgeParentIDs(oldEdgeParentIDs)
                store.removeNode(groupNode.id)
            }
            store.registerUndo(actionName: "Group") { store in
                store.withoutUndoRegistration {
                    store.addNode(groupNode)
                }
                store.applyParentIDs(Dictionary(uniqueKeysWithValues: oldParentIDs.keys.map { ($0, Optional(groupNode.id)) }))
                store.applyEdgeParentIDs(Dictionary(uniqueKeysWithValues: oldEdgeParentIDs.keys.map { ($0, Optional(groupNode.id)) }))
                store.selectNode(groupNode.id)
                store.registerGroupSelectionUndo(
                    groupNode: groupNode,
                    oldParentIDs: oldParentIDs,
                    oldEdgeParentIDs: oldEdgeParentIDs
                )
            }
        }
    }

    // MARK: - Node Drag Session

    /// True while any drag site is moving nodes through the shared
    /// session API. Read by `FlowCanvas` to gate live-row unmounting and
    /// frame redraw, and by the live overlay so external drag sites
    /// (e.g. ``View/flowDragHandle(for:in:)``) get the same smoothness
    /// as a Canvas-level drag.
    public var isNodeDragging: Bool { nodeDragSession != nil }

    /// Begin a node-move session targeting `nodeID`. Honors the current
    /// multi-selection: if `nodeID` is part of the selection and there
    /// are other selected nodes, all draggable selected nodes are moved
    /// together. Idempotent — overwrites any leaked prior session so a
    /// view that disappeared mid-drag can't poison the next drag.
    public func beginNodeDrag(_ nodeID: String) {
        cancelNodeDrag()
        guard let node = nodeLookup[nodeID], node.isDraggable else { return }
        var selectedDragNodeIDs: Set<String> = []
        if node.isSelected, selectedNodeIDs.count > 1 {
            for id in selectedNodeIDs {
                if let n = nodeLookup[id], n.isDraggable {
                    selectedDragNodeIDs.insert(id)
                }
            }
        } else {
            selectedDragNodeIDs.insert(nodeID)
        }
        let rootNodeIDs = topLevelNodeIDs(from: selectedDragNodeIDs)

        var dragNodeIDs = Set<String>()
        for rootNodeID in rootNodeIDs {
            dragNodeIDs.formUnion(nodeIDsIncludingDescendants(of: rootNodeID))
        }

        var startPositions: [String: CGPoint] = [:]
        for id in dragNodeIDs {
            if let n = nodeLookup[id] {
                startPositions[id] = n.position
            }
        }

        var startParentIDs: [String: String?] = [:]
        for id in rootNodeIDs {
            if let n = nodeLookup[id] {
                startParentIDs.updateValue(n.parentID, forKey: id)
            }
        }

        nodeDragSession = NodeDragSession(
            startPositions: startPositions,
            rootNodeIDs: rootNodeIDs,
            startParentIDs: startParentIDs
        )
        activeInteraction = .draggingNodes(Set(startPositions.keys))
    }

    /// Update the active session with a screen-space translation. The
    /// caller passes the gesture's `value.translation` directly; viewport
    /// zoom is applied internally so the same translation produces the
    /// same canvas-space delta regardless of zoom level.
    public func updateNodeDrag(translation: CGSize) {
        guard let session = nodeDragSession else { return }
        let zoom = viewport.zoom
        let dx = translation.width / zoom
        let dy = translation.height / zoom
        for (nodeID, start) in session.startPositions {
            applyPosition(nodeID, to: CGPoint(
                x: start.x + dx,
                y: start.y + dy
            ))
            // Each position change can synchronously replace the graph or the drag.
            guard nodeDragSession?.id == session.id else { return }
        }
    }

    /// Move the nodes and report the pointer. Both inputs use the canvas
    /// view's local coordinates, before applying the viewport transform.
    public func updateNodeDragFromPointer(translation: CGSize, at point: CGPoint, canvasSize: CGSize) {
        guard let session = nodeDragSession else { return }
        updateNodeDrag(translation: translation)
        if session.tracksPointer, nodeDragSession?.id == session.id {
            onNodeDrag?(.moved(nodePointer(at: point, canvasSize: canvasSize)))
        }
    }

    private func nodePointer(at point: CGPoint, canvasSize: CGSize) -> CGPoint? {
        guard CGRect(origin: .zero, size: canvasSize).contains(point) else { return nil }
        return viewport.screenToCanvas(point)
    }

    /// Finish at the actual release point in the canvas view's coordinates,
    /// which can differ from the last move. Positions come from the last update.
    public func endNodeDragFromPointer(at point: CGPoint, canvasSize: CGSize) {
        finishNodeDrag(at: nodePointer(at: point, canvasSize: canvasSize))
    }

    /// Finalize the active session: registers a single multi-node undo
    /// entry via ``completeMoveNodes(from:)`` and clears the session.
    public func endNodeDrag() {
        finishNodeDrag(at: nil)
    }

    private func finishNodeDrag(at release: CGPoint?) {
        guard let session = nodeDragSession else { return }
        let positions = completeNodeDrag(session)
        guard nodeDragSession?.id == session.id else { return }
        nodeDragSession = nil
        clearActiveInteractionIfDragging()
        if session.tracksPointer {
            onNodeDrag?(positions == nil ? .cancelled : .ended(release))
        }
        if let positions { onNodeDragEnded?(positions) }
    }

    /// Drop the active session without registering undo. Intended for
    /// out-of-band cancellation (e.g. drag interrupted by a modal) — the
    /// gesture's normal end path should call ``endNodeDrag()`` instead.
    public func cancelNodeDrag() {
        guard let session = nodeDragSession else { return }
        nodeDragSession = nil
        clearActiveInteractionIfDragging()
        if session.tracksPointer { onNodeDrag?(.cancelled) }
    }

    var tracksNodePointer: Bool { nodeDragSession?.tracksPointer == true }

    func cancelNodePointerDrag() {
        if tracksNodePointer { cancelNodeDrag() }
    }

    /// Mark a node-resize operation as the current interaction owner.
    public func beginResizeNodes(_ nodeIDs: Set<String>) {
        let existingNodeIDs = Set(nodeIDs.filter { nodeLookup[$0] != nil })
        guard !existingNodeIDs.isEmpty else {
            clearActiveInteractionIfResizing()
            return
        }
        cancelNodePointerDrag()
        activeInteraction = .resizingNodes(existingNodeIDs)
    }

    /// Clear the current resize operation if resize owns interaction.
    public func endResizeNodes() {
        clearActiveInteractionIfResizing()
    }

    /// Mark a node's text editing surface as the current interaction owner.
    public func beginTextEditing(nodeID: String) {
        guard nodeLookup[nodeID] != nil else { return }
        cancelNodePointerDrag()
        focusedTarget = .node(nodeID)
        activeInteraction = .editingText(nodeID: nodeID)
    }

    /// Clear text editing ownership. Passing an id only clears matching edits.
    public func endTextEditing(nodeID: String? = nil) {
        guard case .editingText(let editingNodeID) = activeInteraction else { return }
        if let nodeID, editingNodeID != nodeID { return }
        activeInteraction = nil
    }

    // MARK: - Resize Completion (Undo)

    /// Register a single undo entry for a completed resize operation.
    ///
    /// Call this at the end of an interactive resize drag. The snapshot dict maps
    /// nodeID to the node's frame (origin + size) at the start of the drag.
    /// Any combination of position and size differences is captured in a single
    /// undo entry, so corner-drag resizes that move the origin are covered.
    public func completeResizeNodes(from startFrames: [String: CGRect]) {
        var endFrames: [String: CGRect] = [:]
        for (nodeID, _) in startFrames {
            if let node = nodeLookup[nodeID] {
                endFrames[nodeID] = node.frame
            }
        }
        let changed = startFrames.contains { id, rect in endFrames[id] != rect }
        guard changed else { return }
        registerResizeUndo(from: startFrames, to: endFrames)
    }

    private func registerResizeUndo(from: [String: CGRect], to: [String: CGRect]) {
        registerUndo(actionName: "Resize") { store in
            store.withoutUndoRegistration {
                for (nodeID, rect) in from {
                    store.updateNode(nodeID) { node in
                        node.position = rect.origin
                        node.size = rect.size
                    }
                }
            }
            store.registerResizeUndo(from: to, to: from)
        }
    }

    // MARK: - Delete Selection

    public func deleteSelection() {
        guard configuration.graphOwner == .store else { return }
        let rootSelectedNodeIDs = Set(nodes.filter { selectedNodeIDs.contains($0.id) }.map(\.id))
        var nodeIDsToRemove = rootSelectedNodeIDs
        for nodeID in rootSelectedNodeIDs {
            nodeIDsToRemove.formUnion(descendantNodeIDs(of: nodeID))
        }
        let selectedNodes = nodes.filter { nodeIDsToRemove.contains($0.id) }

        var allEdgeIDsToRemove = selectedEdgeIDs
        for nodeID in nodeIDsToRemove {
            for edge in edgesForNode(nodeID) {
                allEdgeIDsToRemove.insert(edge.id)
            }
        }
        for edge in edges where edge.parentID.map({ nodeIDsToRemove.contains($0) }) == true {
            allEdgeIDsToRemove.insert(edge.id)
        }
        let allEdgesToRemove = edges.filter { allEdgeIDsToRemove.contains($0.id) }

        guard !selectedNodes.isEmpty || !allEdgesToRemove.isEmpty else { return }

        let savedSelectedNodeIDs = selectedNodeIDs
        let savedSelectedEdgeIDs = selectedEdgeIDs

        withoutUndoRegistration {
            let standaloneEdgeIDs = selectedEdgeIDs.filter { edgeID in
                guard let edge = allEdgesToRemove.first(where: { $0.id == edgeID }) else { return false }
                return !nodeIDsToRemove.contains(edge.sourceNodeID)
                    && !nodeIDsToRemove.contains(edge.targetNodeID)
                    && edge.parentID.map { !nodeIDsToRemove.contains($0) } != false
            }
            for edgeID in standaloneEdgeIDs {
                removeEdge(edgeID)
            }
            for node in selectedNodes {
                removeNode(node.id)
            }
        }

        registerUndo(actionName: "Delete") { store in
            store.withoutUndoRegistration {
                for node in selectedNodes {
                    store.addNode(node)
                }
                for edge in allEdgesToRemove {
                    store.addEdge(edge)
                }
            }
            for nodeID in savedSelectedNodeIDs {
                store.selectNode(nodeID, exclusive: false)
            }
            for edgeID in savedSelectedEdgeIDs {
                store.selectEdge(edgeID, exclusive: false)
            }
            store.registerUndo(actionName: "Delete") { store in
                for nodeID in savedSelectedNodeIDs {
                    store.selectNode(nodeID, exclusive: false)
                }
                for edgeID in savedSelectedEdgeIDs {
                    store.selectEdge(edgeID, exclusive: false)
                }
                store.deleteSelection()
            }
        }
    }

    // MARK: - Edge Operations

    public func addEdge(_ edge: FlowEdge) {
        guard configuration.graphOwner == .store else { return }
        guard !edges.contains(where: { $0.id == edge.id }) else { return }
        guard nodeLookup[edge.sourceNodeID] != nil,
              nodeLookup[edge.targetNodeID] != nil else { return }
        guard isValidEdgeParent(edge.parentID) else { return }
        edges.append(edge)
        connectionLookup[edge.sourceNodeID, default: []].append(edge)
        if edge.targetNodeID != edge.sourceNodeID {
            connectionLookup[edge.targetNodeID, default: []].append(edge)
        }
        onEdgesChange?([.add(edge)])
        let captured = edge
        registerUndo(actionName: "Add Edge") { store in
            store.removeEdge(captured.id)
        }
    }

    public func removeEdge(_ edgeID: String) {
        guard configuration.graphOwner == .store else { return }
        let capturedEdge = edges.first { $0.id == edgeID }
        if connectionDraft?.originalEdgeIDs.contains(edgeID) == true { cancelConnection() }

        edges.removeAll { $0.id == edgeID }
        rebuildConnectionLookup()

        selectedEdgeIDs.remove(edgeID)
        animatedEdgeIDs.remove(edgeID)
        if focusedTarget == .edge(edgeID) {
            focusedTarget = nil
        }

        onEdgesChange?([.remove(edgeID: edgeID)])

        if let capturedEdge {
            registerUndo(actionName: "Remove Edge") { store in
                store.withoutUndoRegistration {
                    store.addEdge(capturedEdge)
                }
                store.registerUndo(actionName: "Remove Edge") { store in
                    store.removeEdge(edgeID)
                }
            }
        }
    }

    // MARK: - Edge Update

    /// Update a single edge's structural properties in-place.
    /// Undo is registered automatically. Topology-related lookups are rebuilt only when necessary.
    public func updateEdge(_ edgeID: String, _ transform: (inout FlowEdge) -> Void) {
        guard configuration.graphOwner == .store else { return }
        guard let index = edges.firstIndex(where: { $0.id == edgeID }) else { return }
        let old = edges[index]
        transform(&edges[index])
        let new = edges[index]
        guard old != new else { return }

        if old.sourceNodeID != new.sourceNodeID || old.targetNodeID != new.targetNodeID
            || old.sourceHandleID != new.sourceHandleID || old.targetHandleID != new.targetHandleID {
            rebuildConnectionLookup()
        }

        onEdgesChange?([.replace(new)])

        let capturedOld = old
        registerUndo(actionName: "Update Edge") { store in
            store.updateEdge(edgeID) { $0 = capturedOld }
        }
    }

    /// Update multiple edges in a single batch. Only triggers one lookup rebuild and one callback.
    public func updateEdges(_ transform: (inout FlowEdge) -> Void) {
        guard configuration.graphOwner == .store else { return }
        var anyTopologyChanged = false
        var changes: [EdgeChange] = []
        var oldSnapshots: [(String, FlowEdge)] = []
        var newSnapshots: [(String, FlowEdge)] = []

        for index in edges.indices {
            let old = edges[index]
            transform(&edges[index])
            let new = edges[index]
            guard old != new else { continue }

            if old.sourceNodeID != new.sourceNodeID || old.targetNodeID != new.targetNodeID
                || old.sourceHandleID != new.sourceHandleID || old.targetHandleID != new.targetHandleID {
                anyTopologyChanged = true
            }
            changes.append(.replace(new))
            oldSnapshots.append((new.id, old))
            newSnapshots.append((new.id, new))
        }

        guard !changes.isEmpty else { return }
        if anyTopologyChanged { rebuildConnectionLookup() }
        onEdgesChange?(changes)

        registerBatchEdgeUndo(restoreTo: oldSnapshots, redoTo: newSnapshots)
    }

    private func registerBatchEdgeUndo(
        restoreTo: [(String, FlowEdge)],
        redoTo: [(String, FlowEdge)]
    ) {
        registerUndo(actionName: "Update Edges") { store in
            store.withoutUndoRegistration {
                for (edgeID, old) in restoreTo {
                    store.updateEdge(edgeID) { $0 = old }
                }
            }
            store.registerBatchEdgeUndo(restoreTo: redoTo, redoTo: restoreTo)
        }
    }

    // MARK: - Edge Animation (side-table, no undo)

    /// Set the animated state for a single edge.
    /// Animation state is managed separately from edge structure and never participates in undo.
    /// No-ops when the edge id does not exist — phantom ids would otherwise
    /// stay in `animatedEdgeIDs` and keep the animation loop alive forever.
    public func setEdgeAnimated(_ edgeID: String, _ animated: Bool) {
        if animated {
            guard edges.contains(where: { $0.id == edgeID }) else { return }
            guard animatedEdgeIDs.insert(edgeID).inserted else { return }
        } else {
            guard animatedEdgeIDs.remove(edgeID) != nil else { return }
        }
        startAnimationLoopIfNeeded()
    }

    /// Replace the entire set of animated edges at once.
    /// This is the most efficient way to synchronize animation state from an external source.
    /// Filters the input down to ids that exist in `edges`, so callers cannot
    /// poison the set with stale or fabricated ids.
    public func setAnimatedEdges(_ edgeIDs: Set<String>) {
        let existingEdgeIDs = Set(edges.map(\.id))
        let filtered = edgeIDs.intersection(existingEdgeIDs)
        guard animatedEdgeIDs != filtered else { return }
        animatedEdgeIDs = filtered
        startAnimationLoopIfNeeded()
    }

    // MARK: - Selection

    public func selectNode(_ nodeID: String, exclusive: Bool = true) {
        guard nodeLookup[nodeID] != nil else { return }
        let shouldExclusive = exclusive || !configuration.multiSelectionEnabled
        if shouldExclusive {
            clearSelection()
        }
        guard let index = nodes.firstIndex(where: { $0.id == nodeID }) else { return }
        selectedNodeIDs.insert(nodeID)
        focusedTarget = .node(nodeID)
        nodes[index].isSelected = true
        nodeLookup[nodeID] = nodes[index]
        emitNodeChange(.select(nodeID: nodeID, isSelected: true))
    }

    public func deselectNode(_ nodeID: String) {
        selectedNodeIDs.remove(nodeID)
        if focusedTarget == .node(nodeID) {
            focusedTarget = nil
        }
        if let index = nodes.firstIndex(where: { $0.id == nodeID }) {
            nodes[index].isSelected = false
            nodeLookup[nodeID] = nodes[index]
            emitNodeChange(.select(nodeID: nodeID, isSelected: false))
        }
    }

    public func selectEdge(_ edgeID: String, exclusive: Bool = true) {
        guard let index = edges.firstIndex(where: { $0.id == edgeID }) else { return }
        let shouldExclusive = exclusive || !configuration.multiSelectionEnabled
        if shouldExclusive {
            clearSelection()
        }
        selectedEdgeIDs.insert(edgeID)
        focusedTarget = .edge(edgeID)
        edges[index].isSelected = true
        onEdgesChange?([.select(edgeID: edgeID, isSelected: true)])
    }

    public func deselectEdge(_ edgeID: String) {
        selectedEdgeIDs.remove(edgeID)
        if focusedTarget == .edge(edgeID) {
            focusedTarget = nil
        }
        if let index = edges.firstIndex(where: { $0.id == edgeID }) {
            edges[index].isSelected = false
            onEdgesChange?([.select(edgeID: edgeID, isSelected: false)])
        }
    }

    public func clearSelection() {
        var nodeChanges: [NodeChange<Data>] = []
        var edgeChanges: [EdgeChange] = []

        for nodeID in selectedNodeIDs {
            if let index = nodes.firstIndex(where: { $0.id == nodeID }) {
                nodes[index].isSelected = false
                nodeLookup[nodeID] = nodes[index]
                nodeChanges.append(.select(nodeID: nodeID, isSelected: false))
            }
        }
        for edgeID in selectedEdgeIDs {
            if let index = edges.firstIndex(where: { $0.id == edgeID }) {
                edges[index].isSelected = false
                edgeChanges.append(.select(edgeID: edgeID, isSelected: false))
            }
        }
        selectedNodeIDs.removeAll()
        selectedEdgeIDs.removeAll()

        if !nodeChanges.isEmpty { emitNodeChanges(nodeChanges) }
        if !edgeChanges.isEmpty { onEdgesChange?(edgeChanges) }
    }

    public func selectNodeFromPointer(_ nodeID: String, mode: FlowSelectionMode) {
        switch mode {
        case .replace:
            selectNode(nodeID)
        case .toggle:
            if selectedNodeIDs.contains(nodeID) {
                deselectNode(nodeID)
            } else {
                selectNode(nodeID, exclusive: false)
            }
        }
    }

    public func selectEdgeFromPointer(_ edgeID: String, mode: FlowSelectionMode) {
        switch mode {
        case .replace:
            selectEdge(edgeID)
        case .toggle:
            if selectedEdgeIDs.contains(edgeID) {
                deselectEdge(edgeID)
            } else {
                selectEdge(edgeID, exclusive: false)
            }
        }
    }

    public func selectCanvasFromPointer(mode: FlowSelectionMode) {
        switch mode {
        case .replace:
            clearSelection()
            clearFocus()
        case .toggle:
            break
        }
    }

    /// Begin a canvas drag and report the complete set of moving nodes
    /// before the first position update.
    public func beginNodeDragFromPointer(_ nodeID: String, mode: FlowSelectionMode) -> Bool {
        guard beginNodeDragWithSelection(nodeID, mode: mode) else { return false }
        if let onNodeDrag, case let .draggingNodes(ids) = activeInteraction {
            nodeDragSession?.tracksPointer = true
            onNodeDrag(.began(nodeIDs: ids))
        }
        return isNodeDragging
    }

    func beginNodeDragWithSelection(_ nodeID: String, mode: FlowSelectionMode) -> Bool {
        guard mode == .replace else { return false }
        if configuration.selectsNodeOnDrag {
            if selectedNodeIDs.contains(nodeID) {
                focusNode(nodeID)
            } else {
                selectNode(nodeID)
            }
        }
        beginNodeDrag(nodeID)
        return isNodeDragging
    }

    public func selectNodesInRect(_ rect: SelectionRect) {
        selectInRect(rect)
    }

    public func selectInRect(_ rect: SelectionRect) {
        guard configuration.multiSelectionEnabled else { return }

        let selectionFrame = rect.rect
        var newSelectedNodeIDs = Set<String>()
        var nodeChanges: [NodeChange<Data>] = []

        for index in nodes.indices {
            let nodeFrame = nodes[index].frame
            let isInSelection = selectionFrame.intersects(nodeFrame)
            let wasSelected = nodes[index].isSelected
            nodes[index].isSelected = isInSelection
            nodeLookup[nodes[index].id] = nodes[index]
            if isInSelection {
                newSelectedNodeIDs.insert(nodes[index].id)
            }
            if wasSelected != isInSelection {
                nodeChanges.append(.select(nodeID: nodes[index].id, isSelected: isInSelection))
            }
        }
        selectedNodeIDs = newSelectedNodeIDs

        var newSelectedEdgeIDs = Set<String>()
        var edgeChanges: [EdgeChange] = []

        for index in edges.indices {
            let edge = edges[index]
            let isInSelection = edgeIntersectsRect(edge, rect: selectionFrame)
            let wasSelected = edges[index].isSelected
            edges[index].isSelected = isInSelection
            if isInSelection {
                newSelectedEdgeIDs.insert(edge.id)
            }
            if wasSelected != isInSelection {
                edgeChanges.append(.select(edgeID: edge.id, isSelected: isInSelection))
            }
        }
        selectedEdgeIDs = newSelectedEdgeIDs

        if !nodeChanges.isEmpty { emitNodeChanges(nodeChanges) }
        if !edgeChanges.isEmpty { onEdgesChange?(edgeChanges) }
    }

    // MARK: - Focus

    public func focusNode(_ nodeID: String) {
        guard nodeLookup[nodeID] != nil else { return }
        focusedTarget = .node(nodeID)
    }

    public func focusEdge(_ edgeID: String) {
        guard edges.contains(where: { $0.id == edgeID }) else { return }
        focusedTarget = .edge(edgeID)
    }

    public func clearFocus() {
        focusedTarget = nil
    }

    // MARK: - Selection Rect Interaction

    func beginSelectionRect() {
        cancelNodePointerDrag()
        activeInteraction = .selectingRect
    }

    func updateSelectionRect(_ rect: SelectionRect) {
        selectionRect = rect
    }

    func endSelectionRect() {
        selectionRect = nil
        if case .selectingRect = activeInteraction {
            activeInteraction = nil
        }
    }

    private func edgeIntersectsRect(_ edge: FlowEdge, rect: CGRect) -> Bool {
        guard let source = handleInfo(nodeID: edge.sourceNodeID, handleID: edge.sourceHandleID),
              let target = handleInfo(nodeID: edge.targetNodeID, handleID: edge.targetHandleID)
        else { return false }

        let edgePath = path(of: edge, from: source, to: target)

        let pathBounds = edgePath.path.boundingRect
        guard rect.intersects(pathBounds) else { return false }

        let strokedPath = edgePath.path.strokedPath(StrokeStyle(lineWidth: 2))
        let rectPath = Path(rect)

        let intersection = strokedPath.intersection(rectPath)
        return !intersection.isEmpty
    }

    // MARK: - Hover

    public func setHoveredNode(_ nodeID: String?, source: String = "unknown") {
        guard hoveredNodeID != nodeID else { return }
        if let oldID = hoveredNodeID,
           let index = nodes.firstIndex(where: { $0.id == oldID }) {
            nodes[index].isHovered = false
            nodeLookup[oldID] = nodes[index]
        }
        if let newID = nodeID,
           let index = nodes.firstIndex(where: { $0.id == newID }) {
            nodes[index].isHovered = true
            nodeLookup[newID] = nodes[index]
        }
        hoveredNodeID = nodeID
    }

    public func setDropTargetNode(_ nodeID: String?) {
        guard dropTargetNodeID != nodeID else { return }
        if let oldID = dropTargetNodeID,
           let index = nodes.firstIndex(where: { $0.id == oldID }) {
            nodes[index].isDropTarget = false
            nodeLookup[oldID] = nodes[index]
        }
        if let newID = nodeID,
           let index = nodes.firstIndex(where: { $0.id == newID }) {
            nodes[index].isDropTarget = true
            nodeLookup[newID] = nodes[index]
        }
        dropTargetNodeID = nodeID
    }

    public func setDropTargetEdge(_ edgeID: String?) {
        guard dropTargetEdgeID != edgeID else { return }
        if let oldID = dropTargetEdgeID,
           let index = edges.firstIndex(where: { $0.id == oldID }) {
            edges[index].isDropTarget = false
        }
        if let newID = edgeID,
           let index = edges.firstIndex(where: { $0.id == newID }) {
            edges[index].isDropTarget = true
        }
        dropTargetEdgeID = edgeID
    }

    // MARK: - Viewport

    private var panTranslation = CGSize.zero

    func beginBackgroundDrag(at origin: CGPoint, selecting: Bool) {
        if configuration.panOnBackgroundDrag && configuration.panEnabled && !selecting {
            cancelNodePointerDrag()
            panTranslation = .zero
            activeInteraction = .panning
        } else if configuration.selectionEnabled && configuration.multiSelectionEnabled {
            beginSelectionRect()
            updateSelectionRect(SelectionRect(origin: origin, size: .zero))
        }
    }

    func updatePan(translation: CGSize) {
        guard activeInteraction == .panning else { return }
        pan(by: CGSize(width: translation.width - panTranslation.width,
                       height: translation.height - panTranslation.height))
        panTranslation = translation
    }

    func endPan() {
        if activeInteraction == .panning { activeInteraction = nil }
    }

    public func pan(by delta: CGSize) {
        guard configuration.panEnabled else { return }
        viewportAnimations.x = nil
        viewportAnimations.y = nil
        zoomAnchorState = nil
        viewport.offset.x += delta.width
        viewport.offset.y += delta.height
    }

    public func zoom(by factor: CGFloat, anchor: CGPoint) {
        guard configuration.zoomEnabled else { return }
        viewportAnimations = (nil, nil, nil)
        zoomAnchorState = nil
        let oldZoom = viewport.zoom
        guard oldZoom > 0 else { return }
        let newZoom = max(
            configuration.minZoom,
            min(configuration.maxZoom, oldZoom * factor)
        )
        viewport.zoom = newZoom
        let scale = newZoom / oldZoom
        viewport.offset.x = anchor.x - (anchor.x - viewport.offset.x) * scale
        viewport.offset.y = anchor.y - (anchor.y - viewport.offset.y) * scale
    }

    public func fitToContent(canvasSize: CGSize, padding: CGFloat = 50) {
        guard !nodes.isEmpty else { return }
        viewportAnimations = (nil, nil, nil)
        zoomAnchorState = nil
        let bounds = nodeBounds()
        let contentWidth = bounds.width + padding * 2
        let contentHeight = bounds.height + padding * 2
        guard contentWidth > 0, contentHeight > 0 else { return }

        let fitted = min(canvasSize.width / contentWidth, canvasSize.height / contentHeight)
        viewport.zoom = max(configuration.minZoom, min(configuration.maxZoom, min(1.0, fitted)))
        viewport.offset = CGPoint(
            x: -bounds.minX * viewport.zoom + (canvasSize.width - bounds.width * viewport.zoom) / 2,
            y: -bounds.minY * viewport.zoom + (canvasSize.height - bounds.height * viewport.zoom) / 2
        )
    }

    // MARK: - Animated API

    /// Sets the viewport with an animation.
    public func setViewport(_ newViewport: Viewport, animation: FlowAnimation) {
        zoomAnchorState = nil
        let timing = animation.timing

        if var anim = viewportAnimations.x {
            anim.retarget(to: newViewport.offset.x)
            viewportAnimations.x = anim
        } else {
            viewportAnimations.x = PropertyAnimation(from: viewport.offset.x, to: newViewport.offset.x, timing: timing)
        }

        if var anim = viewportAnimations.y {
            anim.retarget(to: newViewport.offset.y)
            viewportAnimations.y = anim
        } else {
            viewportAnimations.y = PropertyAnimation(from: viewport.offset.y, to: newViewport.offset.y, timing: timing)
        }

        if var anim = viewportAnimations.zoom {
            anim.retarget(to: newViewport.zoom)
            viewportAnimations.zoom = anim
        } else {
            viewportAnimations.zoom = PropertyAnimation(from: viewport.zoom, to: newViewport.zoom, timing: timing)
        }

        startAnimationLoopIfNeeded()
    }

    /// Zooms by a factor around an anchor point with an animation.
    /// Offset is derived from zoom each frame to keep the anchor point stable.
    public func zoom(by factor: CGFloat, anchor: CGPoint, animation: FlowAnimation) {
        guard configuration.zoomEnabled else { return }
        let oldZoom = viewport.zoom
        guard oldZoom > 0 else { return }
        let newZoom = max(configuration.minZoom, min(configuration.maxZoom, oldZoom * factor))

        // Store anchor context so offset can be derived from zoom each frame
        zoomAnchorState = (anchor: anchor, initialOffset: viewport.offset, initialZoom: oldZoom)

        // Clear independent offset animations — offset will be computed from zoom
        viewportAnimations.x = nil
        viewportAnimations.y = nil

        let timing = animation.timing
        if var anim = viewportAnimations.zoom {
            anim.retarget(to: newZoom)
            viewportAnimations.zoom = anim
        } else {
            viewportAnimations.zoom = PropertyAnimation(from: oldZoom, to: newZoom, timing: timing)
        }

        startAnimationLoopIfNeeded()
    }

    /// Fits the viewport to show all nodes with an animation.
    ///
    /// When zoom changes, offset is derived from zoom each frame (same as
    /// `zoom(by:anchor:animation:)`) to prevent wobble caused by independent
    /// offset/zoom animations settling at different times.
    public func fitToContent(canvasSize: CGSize, padding: CGFloat = 50, animation: FlowAnimation) {
        guard !nodes.isEmpty else { return }
        let bounds = nodeBounds()
        let contentWidth = bounds.width + padding * 2
        let contentHeight = bounds.height + padding * 2
        guard contentWidth > 0, contentHeight > 0 else { return }

        let fitted = min(canvasSize.width / contentWidth, canvasSize.height / contentHeight)
        let targetZoom = max(configuration.minZoom, min(configuration.maxZoom, min(1.0, fitted)))
        let targetOffset = CGPoint(
            x: -bounds.minX * targetZoom + (canvasSize.width - bounds.width * targetZoom) / 2,
            y: -bounds.minY * targetZoom + (canvasSize.height - bounds.height * targetZoom) / 2
        )

        let initialZoom = viewport.zoom
        let ratio = initialZoom > 0 ? targetZoom / initialZoom : 1.0

        if abs(ratio - 1.0) < 1e-9 {
            // Zoom unchanged — animate offset only (no coupling issue)
            let target = Viewport(offset: targetOffset, zoom: targetZoom)
            setViewport(target, animation: animation)
        } else {
            // Derive a virtual anchor so offset tracks zoom each frame.
            // Given: targetOffset = anchor - (anchor - initialOffset) * ratio
            // Solve: anchor = (targetOffset - initialOffset * ratio) / (1 - ratio)
            let initialOffset = viewport.offset
            let anchor = CGPoint(
                x: (targetOffset.x - initialOffset.x * ratio) / (1 - ratio),
                y: (targetOffset.y - initialOffset.y * ratio) / (1 - ratio)
            )

            zoomAnchorState = (anchor: anchor, initialOffset: initialOffset, initialZoom: initialZoom)

            // Clear independent offset animations — offset will be computed from zoom
            viewportAnimations.x = nil
            viewportAnimations.y = nil

            let timing = animation.timing
            if var anim = viewportAnimations.zoom {
                anim.retarget(to: targetZoom)
                viewportAnimations.zoom = anim
            } else {
                viewportAnimations.zoom = PropertyAnimation(from: initialZoom, to: targetZoom, timing: timing)
            }

            startAnimationLoopIfNeeded()
        }
    }

    /// Animates multiple node positions simultaneously.
    public func setNodePositions(_ positions: [String: CGPoint], animation: FlowAnimation) {
        guard configuration.graphOwner == .store else { return }
        let timing = animation.timing

        for (nodeID, targetPos) in positions {
            let snapped = configuration.snapped(targetPos)
            guard let node = nodeLookup[nodeID] else { continue }

            if var existing = nodePositionAnimations[nodeID] {
                existing.x.retarget(to: snapped.x)
                existing.y.retarget(to: snapped.y)
                nodePositionAnimations[nodeID] = existing
            } else {
                nodePositionAnimations[nodeID] = (
                    x: PropertyAnimation(from: node.position.x, to: snapped.x, timing: timing),
                    y: PropertyAnimation(from: node.position.y, to: snapped.y, timing: timing)
                )
            }
        }

        startAnimationLoopIfNeeded()
    }

    // MARK: - Animation Loop

    /// Whether any animation is currently in progress.
    var isAnimating: Bool {
        viewportAnimations.x != nil || viewportAnimations.y != nil || viewportAnimations.zoom != nil
        || !nodePositionAnimations.isEmpty
        || !animatedEdgeIDs.isEmpty
    }

    private func startAnimationLoopIfNeeded() {
        guard animationTask == nil else { return }
        animationTask = Task { [weak self] in
            var lastTime = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(8))
                guard let self else { return }
                let now = ContinuousClock.now
                let dt = (now - lastTime).timeInterval
                lastTime = now
                self.tickAnimations(dt: dt)
                if !self.isAnimating {
                    break
                }
            }
            guard let self else { return }
            self.animationTask = nil
        }
    }

    private func tickAnimations(dt: TimeInterval) {
        // Clamp dt to prevent numerical instability in spring integration
        // when the main thread stalls or the app returns from background.
        let clampedDT = min(dt, 1.0 / 30.0)
        tickViewportAnimations(dt: clampedDT)
        tickNodePositionAnimations(dt: clampedDT)
        tickEdgeDashPhase(dt: dt)
    }

    private func tickViewportAnimations(dt: TimeInterval) {
        if var anim = viewportAnimations.x {
            anim.tick(dt: dt)
            viewport.offset.x = anim.current
            if anim.settled { viewportAnimations.x = nil } else { viewportAnimations.x = anim }
        }
        if var anim = viewportAnimations.y {
            anim.tick(dt: dt)
            viewport.offset.y = anim.current
            if anim.settled { viewportAnimations.y = nil } else { viewportAnimations.y = anim }
        }
        if var anim = viewportAnimations.zoom {
            anim.tick(dt: dt)
            viewport.zoom = anim.current

            // Derive offset from zoom to keep anchor stable
            if let anchor = zoomAnchorState, anchor.initialZoom > 0 {
                let scale = anim.current / anchor.initialZoom
                viewport.offset.x = anchor.anchor.x - (anchor.anchor.x - anchor.initialOffset.x) * scale
                viewport.offset.y = anchor.anchor.y - (anchor.anchor.y - anchor.initialOffset.y) * scale
            }

            if anim.settled {
                viewportAnimations.zoom = nil
                zoomAnchorState = nil
            } else {
                viewportAnimations.zoom = anim
            }
        }
    }

    private func tickNodePositionAnimations(dt: TimeInterval) {
        var settled: [String] = []
        for (nodeID, var anims) in nodePositionAnimations {
            anims.x.tick(dt: dt)
            anims.y.tick(dt: dt)

            // Lightweight update: skip callbacks, undo, snap-to-grid
            if let index = nodes.firstIndex(where: { $0.id == nodeID }) {
                nodes[index].position = CGPoint(x: anims.x.current, y: anims.y.current)
                nodeLookup[nodeID] = nodes[index]
            }

            if anims.x.settled && anims.y.settled {
                settled.append(nodeID)
            } else {
                nodePositionAnimations[nodeID] = anims
            }
        }
        for nodeID in settled {
            nodePositionAnimations.removeValue(forKey: nodeID)
        }
    }

    private func tickEdgeDashPhase(dt: TimeInterval) {
        guard !animatedEdgeIDs.isEmpty else { return }
        edgeDashPhase += CGFloat(dt) * 30
        let patternLength = configuration.edgeStyle.animatedDashPattern.reduce(0, +)
        if patternLength > 0 {
            edgeDashPhase = edgeDashPhase.truncatingRemainder(dividingBy: patternLength)
        }
    }

    // MARK: - Connection Draft

    private var pendingConnectionPress: ConnectionDraft?

    private func reconcileConnectionDrag() {
        if let press = pendingConnectionPress, !hasCurrentOrigin(press) {
            clearConnectionPress()
        }

        if let draft = connectionDraft {
            let targetRemoved = draft.targetNodeID.map {
                let target = handleInfo(nodeID: $0, handleID: draft.targetHandleID)
                return target == nil || (draft.targetHandleType != nil && draft.targetHandleType != target?.type)
            } ?? false
            if !hasCurrentOrigin(draft) || (targetRemoved && configuration.cancelsDragOnHoveredPortRemoval) {
                cancelConnection()
            } else if targetRemoved {
                connectionDraft?.clearTarget()
            }
        }
    }

    private func edges(at draft: ConnectionDraft) -> [FlowEdge] {
        edgesForNode(draft.sourceNodeID).filter { edge in
            switch draft.sourceHandleType {
            case .source:
                edge.sourceNodeID == draft.sourceNodeID && edge.sourceHandleID == draft.sourceHandleID
            case .target:
                edge.targetNodeID == draft.sourceNodeID && edge.targetHandleID == draft.sourceHandleID
            }
        }
    }

    private func hasCurrentOrigin(_ draft: ConnectionDraft) -> Bool {
        guard let source = handleInfo(nodeID: draft.sourceNodeID, handleID: draft.sourceHandleID),
              draft.sourceHandleID == nil || source.type == draft.sourceHandleType else { return false }
        guard !draft.originalEdgeIDs.isEmpty else { return true }
        let attached = edges(at: draft)
        guard draft.originalEdgeIDs.isSubset(of: attached.map(\.id)) else { return false }
        guard let original = draft.movableEdge else { return true }
        // An owner can keep an edge ID while changing the other endpoint.
        guard attached.contains(where: { ConnectionProposal(moving: $0) == original }) else { return false }
        let sourcePort = handleInfo(nodeID: original.sourceNodeID, handleID: original.sourceHandleID)
        let targetPort = handleInfo(nodeID: original.targetNodeID, handleID: original.targetHandleID)
        return sourcePort?.type == .source && targetPort != nil
            && (original.targetHandleID == nil || targetPort?.type == .target)
    }

    private func draftForPress(_ hit: HandleHitResult) -> ConnectionDraft {
        var draft = ConnectionDraft(
            sourceNodeID: hit.nodeID, sourceHandleID: hit.handleID,
            sourceHandleType: hit.handleType, sourceHandlePosition: hit.handlePosition, currentPoint: .zero
        )
        let trackIncoming = hit.handleType == .target && configuration.tracksIncomingEdgesDuringDrag
        guard trackIncoming || configuration.allowsEdgeEndpointMoves else { return draft }
        let attached = edges(at: draft)
        if trackIncoming {
            draft.originalEdgeIDs = Set(attached.map(\.id))
        }
        if configuration.allowsEdgeEndpointMoves {
            // Capture selection before selecting the card can clear it.
            let candidates = attached.count == 1 ? attached : attached.filter { selectedEdgeIDs.contains($0.id) }
            if candidates.count == 1, let edge = candidates.first {
                draft.movableEdge = ConnectionProposal(moving: edge)
                draft.originalEdgeIDs.insert(edge.id)
            }
        }
        return draft
    }

    func prepareConnectionPress(_ hit: HandleHitResult) {
        pendingConnectionPress = draftForPress(hit)
    }

    func clearConnectionPress() {
        pendingConnectionPress = nil
    }

    func beginPressedConnection() {
        guard let draft = pendingConnectionPress else { return }
        guard hasCurrentOrigin(draft) else {
            clearConnectionPress()
            return
        }
        beginConnection(draft)
    }

    func beginConnection(nodeID: String, handleID: String?, handleType: HandleType, handlePosition: HandlePosition) {
        beginConnection(draftForPress(.init(nodeID: nodeID, handleID: handleID,
                                           handleType: handleType, handlePosition: handlePosition)))
    }

    private func beginConnection(_ draft: ConnectionDraft) {
        guard connectionDraft == nil else { return }
        cancelNodePointerDrag()
        // Selecting a card can synchronously deliver a graph refresh through
        // the host's change callbacks. Keep the original press observable.
        pendingConnectionPress = draft
        if configuration.selectsNodeOnDrag { selectNode(draft.sourceNodeID) }
        guard pendingConnectionPress == draft, connectionDraft == nil else { return }
        clearConnectionPress()
        connectionDraft = draft
        activeInteraction = .connecting(sourceNodeID: draft.sourceNodeID, sourceHandleID: draft.sourceHandleID)
        onConnectionDrag?(.began(draft))
    }

    func updateConnection(to point: CGPoint, targetNodeID: String? = nil, targetHandleID: String? = nil) {
        guard var draft = connectionDraft else { return }
        draft.currentPoint = point
        draft.targetNodeID = targetNodeID
        draft.targetHandleID = targetHandleID
        draft.targetHandleType = targetNodeID.flatMap { handleInfo(nodeID: $0, handleID: targetHandleID)?.type }
        connectionDraft = draft
        onConnectionDrag?(.moved(draft))
    }

    func endConnection(targetNodeID: String, targetHandleID: String?) {
        guard let draft = connectionDraft else { return }
        guard hasCurrentOrigin(draft),
              let target = handleInfo(nodeID: targetNodeID, handleID: targetHandleID),
              let proposal = draft.proposal(to: targetNodeID, handleID: targetHandleID, type: target.type) else {
            cancelConnection()
            return
        }
        let validator = configuration.connectionValidator ?? DefaultConnectionValidator()
        connectionDraft = nil
        clearActiveInteractionIfConnecting()
        let accepted = validator.validate(proposal)
        onConnectionDrag?(.ended(proposal, accepted: accepted))
        if accepted {
            onConnect?(proposal)
        } else {
            onConnectionRejected?(proposal)
        }
    }

    private enum ConnectionHit {
        case empty
        case blocked
        case target(nodeID: String, handleID: String)
    }

    private func connectionHit(at canvasPoint: CGPoint) -> ConnectionHit {
        guard let draft = connectionDraft, let hit = findNearestHandle(
            at: canvasPoint,
            excludingNodeID: draft.sourceNodeID,
            targetType: draft.sourceHandleType == .source ? .target : .source,
            moveDraft: configuration.allowsEdgeEndpointMoves ? draft : nil
        ) else { return .empty }

        // A rejected hit blocks both a more distant port and a canvas drop.
        if hit.isMove && (draft.movableEdgeID == nil ||
            (hit.nodeID == draft.sourceNodeID && hit.handleID == draft.sourceHandleID)) {
            return .blocked
        }
        return .target(nodeID: hit.nodeID, handleID: hit.handleID)
    }

    /// The handle a wire would connect to if it were released at `canvasPoint`.
    func connectionTarget(at canvasPoint: CGPoint) -> (nodeID: String, handleID: String)? {
        guard case let .target(nodeID, handleID) = connectionHit(at: canvasPoint) else { return nil }
        return (nodeID, handleID)
    }

    /// Ends a wire drag where the pointer was released. `point` is in the
    /// canvas view's coordinates and can differ from the last movement.
    func releaseConnection(at point: CGPoint, canvasSize: CGSize) {
        guard var draft = connectionDraft else { return }
        draft.currentPoint = point
        draft.clearTarget()
        connectionDraft = draft
        guard CGRect(origin: .zero, size: canvasSize).contains(point) else {
            cancelConnection()
            return
        }
        let canvasPoint = viewport.screenToCanvas(point)
        switch connectionHit(at: canvasPoint) {
        case let .target(nodeID, handleID):
            endConnection(targetNodeID: nodeID, targetHandleID: handleID)
        case .blocked:
            cancelConnection()
        case .empty:
            guard hitTestHandle(at: canvasPoint) == nil, hitTestNode(at: canvasPoint) == nil,
                  hasCurrentOrigin(draft) else {
                cancelConnection()
                return
            }
            connectionDraft = nil
            clearActiveInteractionIfConnecting()
            onConnectionDrag?(.droppedOnCanvas(draft))
        }
    }

    func cancelConnection() {
        guard let draft = connectionDraft else { return }
        connectionDraft = nil
        clearActiveInteractionIfConnecting()
        onConnectionDrag?(.cancelled(draft))
    }

    // MARK: - Handle Info (computed from HandleDeclaration)

    func handleInfo(nodeID: String, handleID: String?) -> HandleInfo? {
        guard let node = nodeLookup[nodeID] else { return nil }

        guard let handleID else {
            return HandleInfo(
                point: CGPoint(x: node.position.x + node.size.width / 2, y: node.position.y + node.size.height / 2),
                position: .center,
                type: .source
            )
        }

        guard let decl = node.handles.first(where: { $0.id == handleID }) else { return nil }
        let point = HandleGeometry.point(for: decl, in: node.frame)
        return HandleInfo(point: point, position: decl.position, type: decl.type)
    }

    func findNearestHandle(
        at canvasPoint: CGPoint, excludingNodeID: String, targetType: HandleType,
        threshold: CGFloat = 40, moveDraft: ConnectionDraft? = nil
    ) -> (nodeID: String, handleID: String, isMove: Bool)? {
        var bestDistance: CGFloat = threshold
        var bestResult: (nodeID: String, handleID: String, isMove: Bool)?

        for index in nodeIndicesHitTestOrder {
            let node = nodes[index]
            for handle in node.handles {
                let isMove = handle.type != targetType
                guard isMove ? moveDraft != nil : node.id != excludingNodeID else { continue }
                let area = handle.connectionTargetArea ?? .point(radius: threshold)
                var distance = hitDistance(from: canvasPoint, to: handle, in: node, area: area)
                // The pressed port can cancel a drop even if it accepts no connections.
                let origin = node.id == moveDraft?.sourceNodeID && handle.id == moveDraft?.sourceHandleID
                if origin, let startDistance = hitDistance(
                    from: canvasPoint, to: handle, in: node, area: handle.connectionStartArea ?? .point(radius: 25)
                ) {
                    distance = min(distance ?? .infinity, startDistance)
                }
                guard let distance else { continue }
                // An ordinary connection wins a tie. Between moves, prefer
                // cancellation to switching to an equally distant neighbor.
                if distance < bestDistance || (distance == bestDistance && bestResult?.isMove == true && (!isMove || origin)) {
                    bestDistance = distance
                    bestResult = (node.id, handle.id, isMove)
                }
            }
        }
        return bestResult
    }

    // MARK: - Hit Testing

    func hitTestHandle(at canvasPoint: CGPoint, threshold: CGFloat = 25) -> HandleHitResult? {
        var bestDistance: CGFloat = threshold
        var bestResult: HandleHitResult?

        for index in nodeIndicesHitTestOrder {
            let node = nodes[index]
            for handle in node.handles {
                let area = handle.connectionStartArea ?? .point(radius: threshold)
                guard let distance = hitDistance(from: canvasPoint, to: handle, in: node, area: area) else {
                    continue
                }
                if distance < bestDistance {
                    bestDistance = distance
                    bestResult = HandleHitResult(
                        nodeID: node.id,
                        handleID: handle.id,
                        handleType: handle.type,
                        handlePosition: handle.position
                    )
                }
            }
        }

        return bestResult
    }

    func hitTestNode(at canvasPoint: CGPoint) -> String? {
        for index in nodeIndicesHitTestOrder {
            if nodes[index].frame.contains(canvasPoint) {
                return nodes[index].id
            }
        }
        return nil
    }

    func hitTestEdge(at canvasPoint: CGPoint) -> String? {
        for edge in edges.reversed() {
            let sourceInfo = handleInfo(nodeID: edge.sourceNodeID, handleID: edge.sourceHandleID)
            let targetInfo = handleInfo(nodeID: edge.targetNodeID, handleID: edge.targetHandleID)
            guard let source = sourceInfo, let target = targetInfo else { continue }

            let edgePath = path(of: edge, from: source, to: target)
            if GeometryHelpers.pointOnPath(edgePath.path, point: canvasPoint, tolerance: edgePath.hitRadius) {
                return edge.id
            }
        }
        return nil
    }

    func path(of edge: FlowEdge, from source: HandleInfo, to target: HandleInfo) -> EdgePath {
        edgeRoute?(edge, source.point, target.point)
            ?? Self.pathCalculator(for: edge.pathType).path(
                from: source.point, sourcePosition: source.position,
                to: target.point, targetPosition: target.position
            )
    }

    public static func pathCalculator(for type: EdgePathType) -> any EdgePathCalculating {
        switch type {
        case .bezier: BezierEdgePath()
        case .straight: StraightEdgePath()
        case .smoothStep: SmoothStepEdgePath()
        case .simpleBezier: SimpleBezierEdgePath()
        }
    }

    // MARK: - Query

    public func edgesForNode(_ nodeID: String) -> [FlowEdge] {
        connectionLookup[nodeID] ?? []
    }

    public func nodeBounds() -> CGRect {
        guard let first = nodes.first else { return .zero }
        var minX = first.position.x
        var minY = first.position.y
        var maxX = first.position.x + first.size.width
        var maxY = first.position.y + first.size.height
        for node in nodes.dropFirst() {
            minX = min(minX, node.position.x)
            minY = min(minY, node.position.y)
            maxX = max(maxX, node.position.x + node.size.width)
            maxY = max(maxY, node.position.y + node.size.height)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private func union(_ rects: [CGRect]) -> CGRect? {
        guard var result = rects.first else { return nil }
        for rect in rects.dropFirst() {
            result = result.union(rect)
        }
        return result
    }

    // MARK: - Undo Helpers

    private func registerUndo(actionName: String, handler: @escaping @MainActor @Sendable (FlowStore) -> Void) {
        guard configuration.graphOwner == .store, !isUndoRegistrationDisabled, let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { handler(target) }
        }
        undoManager.setActionName(actionName)
    }

    private func withoutUndoRegistration(_ body: () -> Void) {
        let previous = isUndoRegistrationDisabled
        isUndoRegistrationDisabled = true
        body()
        isUndoRegistrationDisabled = previous
    }

    // MARK: - Interactive Updates (Public)

    /// Begin an interactive update session. While active, node change callbacks
    /// (`onNodesChange`) are accumulated instead of fired per-operation. Call
    /// `endInteractiveUpdates()` to flush the accumulated changes as a single
    /// batch. Useful during drag operations that mutate nodes every frame.
    ///
    /// Nested begin/end pairs are not supported; a second `begin` call while
    /// already active simply keeps the session open.
    public func beginInteractiveUpdates() {
        isInteractiveUpdateActive = true
    }

    /// End an interactive update session started with `beginInteractiveUpdates()`.
    /// Fires `onNodesChange` once with all accumulated changes in original order,
    /// then clears the buffer.
    public func endInteractiveUpdates() {
        isInteractiveUpdateActive = false
        guard !pendingNodeChanges.isEmpty else { return }
        let batched = pendingNodeChanges
        pendingNodeChanges.removeAll()
        onNodesChange?(batched)
    }

    private func emitNodeChange(_ change: NodeChange<Data>) {
        if isInteractiveUpdateActive {
            pendingNodeChanges.append(change)
        } else {
            onNodesChange?([change])
        }
    }

    private func emitNodeChanges(_ changes: [NodeChange<Data>]) {
        guard !changes.isEmpty else { return }
        if isInteractiveUpdateActive {
            pendingNodeChanges.append(contentsOf: changes)
        } else {
            onNodesChange?(changes)
        }
    }

    // MARK: - Private

    private func hitDistance(
        from point: CGPoint,
        to handle: HandleDeclaration,
        in node: FlowNode<Data>,
        area: HandleHitArea
    ) -> CGFloat? {
        switch area {
        case .disabled:
            return nil
        case .point(let radius):
            let handlePoint = HandleGeometry.point(for: handle, in: node.frame)
            let distance = hypot(point.x - handlePoint.x, point.y - handlePoint.y)
            return distance <= radius ? distance : nil
        case .node:
            guard node.frame.contains(point) else { return nil }
            return 0
        case .nodeBorder(let width):
            let outer = node.frame.insetBy(dx: -width, dy: -width)
            let inner = node.frame.insetBy(dx: width, dy: width)
            guard outer.contains(point), !inner.contains(point) else { return nil }
            return 0
        }
    }

    private func nodeIDsIncludingDescendants(of nodeID: String) -> Set<String> {
        guard nodeLookup[nodeID] != nil else { return [] }
        var result: Set<String> = [nodeID]
        collectDescendantNodeIDs(of: nodeID, into: &result)
        return result
    }

    private func topLevelNodeIDs(from nodeIDs: Set<String>) -> Set<String> {
        nodeIDs.filter { nodeID in
            var currentParentID = nodeLookup[nodeID]?.parentID
            while let parentID = currentParentID {
                if nodeIDs.contains(parentID) { return false }
                currentParentID = nodeLookup[parentID]?.parentID
            }
            return true
        }
    }

    private func isAncestor(_ ancestorID: String, of nodeID: String) -> Bool {
        var currentParentID = nodeLookup[nodeID]?.parentID
        var seen = Set<String>()
        while let parentID = currentParentID, seen.insert(parentID).inserted {
            if parentID == ancestorID {
                return true
            }
            currentParentID = nodeLookup[parentID]?.parentID
        }
        return false
    }

    private func collectDescendantNodeIDs(of nodeID: String, into result: inout Set<String>) {
        for child in nodes where child.parentID == nodeID {
            guard result.insert(child.id).inserted else { continue }
            collectDescendantNodeIDs(of: child.id, into: &result)
        }
    }

    private func reconcileDraggedNodeParents(for session: NodeDragSession) {
        var parentIDs: [String: String?] = [:]
        let excludedNodeIDs = Set(session.startPositions.keys)
        for nodeID in session.rootNodeIDs {
            guard let node = nodeLookup[nodeID] else { continue }
            let parentID = containingParentID(for: node, excluding: excludedNodeIDs)
            parentIDs.updateValue(parentID, forKey: nodeID)
        }
        applyParentIDs(parentIDs, dragID: session.id)
    }

    private func containingParentID(for node: FlowNode<Data>, excluding excludedNodeIDs: Set<String>) -> String? {
        let center = CGPoint(x: node.frame.midX, y: node.frame.midY)
        for index in nodeIndicesFrontToBack {
            let candidate = nodes[index]
            guard candidate.acceptsChildren else { continue }
            guard !excludedNodeIDs.contains(candidate.id) else { continue }
            guard candidate.frame.contains(center) else { continue }
            guard isValidNodeParent(candidate.id, for: node.id) else { continue }
            return candidate.id
        }
        return nil
    }

    private func applyParentIDs(_ parentIDs: [String: String?], dragID: UUID? = nil) {
        var didChangeHierarchy = false
        for (nodeID, parentID) in parentIDs {
            if let dragID, nodeDragSession?.id != dragID { break }
            guard isValidNodeParent(parentID, for: nodeID) else { continue }
            guard let index = nodes.firstIndex(where: { $0.id == nodeID }) else { continue }
            guard nodes[index].parentID != parentID else { continue }
            nodes[index].parentID = parentID
            nodeLookup[nodeID] = nodes[index]
            didChangeHierarchy = true
            emitNodeChange(.replace(nodes[index]))
        }
        if didChangeHierarchy {
            rebuildSortedNodes()
        }
    }

    private func applyEdgeParentIDs(_ parentIDs: [String: String?]) {
        var changes: [EdgeChange] = []
        for (edgeID, parentID) in parentIDs {
            guard isValidEdgeParent(parentID) else { continue }
            guard let index = edges.firstIndex(where: { $0.id == edgeID }) else { continue }
            guard edges[index].parentID != parentID else { continue }
            edges[index].parentID = parentID
            changes.append(.replace(edges[index]))
        }
        if !changes.isEmpty {
            onEdgesChange?(changes)
        }
    }

    private func isValidNodeParent(_ parentID: String?, for nodeID: String) -> Bool {
        guard let parentID else { return true }
        guard parentID != nodeID else { return false }
        guard let parent = nodeLookup[parentID], parent.acceptsChildren else { return false }

        var visited: Set<String> = [nodeID]
        var currentParentID: String? = parentID
        while let currentID = currentParentID {
            guard visited.insert(currentID).inserted else { return false }
            currentParentID = nodeLookup[currentID]?.parentID
        }
        return true
    }

    private func isValidEdgeParent(_ parentID: String?) -> Bool {
        guard let parentID else { return true }
        return nodeLookup[parentID]?.acceptsChildren == true
    }

    private func normalizeHierarchyReferences() {
        var changedNodes = false
        for index in nodes.indices {
            if !isValidNodeParent(nodes[index].parentID, for: nodes[index].id) {
                nodes[index].parentID = nil
                changedNodes = true
            }
        }
        if changedNodes {
            nodeLookup = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        }

        for index in edges.indices {
            if !isValidEdgeParent(edges[index].parentID) {
                edges[index].parentID = nil
            }
        }
    }

    private func rebuildNodeLookup() {
        var seen = Set<String>()
        var deduped: [FlowNode<Data>] = []
        for node in nodes {
            if seen.insert(node.id).inserted {
                deduped.append(node)
            }
        }
        if deduped.count != nodes.count {
            nodes = deduped
        }
        nodeLookup = Dictionary(uniqueKeysWithValues: deduped.map { ($0.id, $0) })
        rebuildSortedNodes()
    }

    private func rebuildSortedNodes() {
        // Stable sort: among equal zIndex, preserve reversed array order (later = front)
        nodeIndicesFrontToBack = nodes.indices.sorted { lhs, rhs in
            if nodes[lhs].zIndex != nodes[rhs].zIndex {
                return nodes[lhs].zIndex > nodes[rhs].zIndex
            }
            return lhs > rhs
        }
        nodeIndicesHitTestOrder = nodeIndicesFrontToBack.enumerated()
            .sorted { lhs, rhs in
                let lhsID = nodes[lhs.element].id
                let rhsID = nodes[rhs.element].id

                if isAncestor(lhsID, of: rhsID) {
                    return false
                }
                if isAncestor(rhsID, of: lhsID) {
                    return true
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private func rebuildConnectionLookup() {
        var lookup: [String: [FlowEdge]] = [:]
        for edge in edges {
            lookup[edge.sourceNodeID, default: []].append(edge)
            if edge.targetNodeID != edge.sourceNodeID {
                lookup[edge.targetNodeID, default: []].append(edge)
            }
        }
        connectionLookup = lookup
        if configuration.graphOwner == .store { reconcileConnectionDrag() }
    }
}

// MARK: - ConnectionDraft

/// The course of one wire drag. Every drag that begins finishes with exactly
/// one of `ended`, `droppedOnCanvas` or `cancelled`.
public enum ConnectionDragEvent: Sendable, Equatable {
    case began(ConnectionDraft)
    case moved(ConnectionDraft)
    /// The wire was released on a handle it can point to.
    case ended(ConnectionProposal, accepted: Bool)
    /// The wire was released on empty canvas: inside the view, on no node and
    /// away from every handle. `currentPoint` is where it was released.
    case droppedOnCanvas(ConnectionDraft)
    /// The drag finished any other way. Escape was pressed, an endpoint or an
    /// original edge disappeared, or the wire was released on a node, on a
    /// handle it cannot point to, or outside the view.
    case cancelled(ConnectionDraft)
}

public struct ConnectionDraft: Equatable, Sendable {
    public internal(set) var originalEdgeIDs: Set<String> = []
    fileprivate var movableEdge: ConnectionProposal?
    fileprivate var targetHandleType: HandleType?

    fileprivate mutating func clearTarget() {
        targetNodeID = nil
        targetHandleID = nil
        targetHandleType = nil
    }

    /// The edge identified at pointer-down, available from the began event.
    public var movableEdgeID: String? { movableEdge?.originalEdgeID }

    /// The proposed endpoints while hovering over another handle of the
    /// same type. The source and target of the draft itself still describe
    /// where the pointer started and where it is now.
    public var moveProposal: ConnectionProposal? {
        guard let targetNodeID, targetHandleType == sourceHandleType else { return nil }
        return proposal(to: targetNodeID, handleID: targetHandleID, type: sourceHandleType)
    }

    fileprivate func proposal(to nodeID: String, handleID: String?, type: HandleType) -> ConnectionProposal? {
        if sourceHandleType == type {
            guard var move = movableEdge,
                  nodeID != sourceNodeID || handleID != sourceHandleID else { return nil }
            if type == .source {
                move.sourceNodeID = nodeID
                move.sourceHandleID = handleID
            } else {
                move.targetNodeID = nodeID
                move.targetHandleID = handleID
            }
            return move
        }
        if sourceHandleType == .source {
            return ConnectionProposal(sourceNodeID: sourceNodeID, sourceHandleID: sourceHandleID,
                                      targetNodeID: nodeID, targetHandleID: handleID)
        }
        return ConnectionProposal(sourceNodeID: nodeID, sourceHandleID: handleID,
                                  targetNodeID: sourceNodeID, targetHandleID: sourceHandleID)
    }

    public var sourceNodeID: String
    public var sourceHandleID: String?
    public var sourceHandleType: HandleType
    public var sourceHandlePosition: HandlePosition
    public var targetNodeID: String?
    public var targetHandleID: String?
    public var currentPoint: CGPoint

    public init(
        sourceNodeID: String,
        sourceHandleID: String?,
        sourceHandleType: HandleType,
        sourceHandlePosition: HandlePosition,
        targetNodeID: String? = nil,
        targetHandleID: String? = nil,
        currentPoint: CGPoint
    ) {
        self.sourceNodeID = sourceNodeID
        self.sourceHandleID = sourceHandleID
        self.sourceHandleType = sourceHandleType
        self.sourceHandlePosition = sourceHandlePosition
        self.targetNodeID = targetNodeID
        self.targetHandleID = targetHandleID
        self.currentPoint = currentPoint
    }
}

// MARK: - HandleHitResult

struct HandleHitResult {
    let nodeID: String
    let handleID: String?
    let handleType: HandleType
    let handlePosition: HandlePosition
}

// MARK: - Document I/O

extension FlowStore where Data: Codable {

    public func export() -> FlowDocument<Data> {
        var exportedNodes = nodes.filter { $0.persistence == .persistent }
        for index in exportedNodes.indices {
            exportedNodes[index].isSelected = false
            exportedNodes[index].isHovered = false
            exportedNodes[index].isDraggable = true
        }
        let exportedNodeIDs = Set(exportedNodes.map(\.id))
        for index in exportedNodes.indices {
            if let parentID = exportedNodes[index].parentID,
               !exportedNodeIDs.contains(parentID) {
                exportedNodes[index].parentID = nil
            }
        }
        var exportedEdges = edges.filter {
            exportedNodeIDs.contains($0.sourceNodeID) && exportedNodeIDs.contains($0.targetNodeID)
        }
        for index in exportedEdges.indices {
            exportedEdges[index].isSelected = false
            if let parentID = exportedEdges[index].parentID,
               !exportedNodeIDs.contains(parentID) {
                exportedEdges[index].parentID = nil
            }
        }
        return FlowDocument(
            nodes: exportedNodes,
            edges: exportedEdges,
            viewport: viewport
        )
    }

    public func load(_ document: FlowDocument<Data>) {
        guard configuration.graphOwner == .store else { return }
        clearConnectionPress()
        if case .connecting = activeInteraction { cancelConnection() }
        animationTask?.cancel()
        animationTask = nil
        viewportAnimations = (nil, nil, nil)
        zoomAnchorState = nil
        nodePositionAnimations.removeAll()
        edgeDashPhase = 0

        // Drop ephemeral state that does not survive a document swap:
        // rendering snapshots are keyed by node id (collisions across
        // documents would briefly show the previous bitmap), the drag
        // session refers to nodes that are about to disappear, and any
        // pending interactive-update batch belongs to the old document.
        snapshotGeneration += 1
        nodeSnapshots.removeAll()
        cancelNodeDrag()
        pendingNodeChanges.removeAll()
        isInteractiveUpdateActive = false

        var loadedNodes = document.nodes
        for index in loadedNodes.indices {
            loadedNodes[index].isSelected = false
            loadedNodes[index].isHovered = false
            loadedNodes[index].isDropTarget = false
        }

        var loadedEdges = document.edges
        for index in loadedEdges.indices {
            loadedEdges[index].isSelected = false
            loadedEdges[index].isDropTarget = false
        }

        self.nodes = loadedNodes
        self.edges = loadedEdges
        self.viewport = document.viewport
        self.selectedNodeIDs = []
        self.selectedEdgeIDs = []
        self.animatedEdgeIDs = []
        self.hoveredNodeID = nil
        self.focusedTarget = nil
        self.activeInteraction = nil
        self.dropTargetNodeID = nil
        self.dropTargetEdgeID = nil
        self.connectionDraft = nil
        self.selectionRect = nil
        rebuildNodeLookup()
        normalizeHierarchyReferences()

        // Filter out edges with duplicate IDs or dangling node references
        var seenEdgeIDs = Set<String>()
        edges.removeAll { edge in
            if !seenEdgeIDs.insert(edge.id).inserted { return true }
            if nodeLookup[edge.sourceNodeID] == nil { return true }
            if nodeLookup[edge.targetNodeID] == nil { return true }
            if let parentID = edge.parentID, nodeLookup[parentID] == nil { return true }
            return false
        }

        rebuildConnectionLookup()
        undoManager?.removeAllActions()
    }
}

// MARK: - NodeDragSession

/// Feedback for a pointer drag on the canvas. Locations are in canvas
/// coordinates, or nil when the pointer is outside the canvas view.
public enum NodeDragEvent: Equatable, Sendable {
    case began(nodeIDs: Set<String>)
    case moved(CGPoint?)
    /// Immediately followed by `onNodeDragEnded`. The release location is
    /// also nil if the caller ended the drag without supplying a location.
    case ended(CGPoint?)
    /// Interrupted or unchanged. No positions will be submitted.
    case cancelled
}

/// Snapshot of node positions captured at the moment a node-move drag
/// began. Held by `FlowStore` for the lifetime of the drag and consumed
/// by `endNodeDrag()` to register a single multi-node undo entry.
struct NodeDragSession: Sendable {
    let id = UUID()
    var tracksPointer = false
    let startPositions: [String: CGPoint]
    let rootNodeIDs: Set<String>
    let startParentIDs: [String: String?]
}

private extension FlowStore {
    func clearActiveInteractionIfDragging() {
        if case .draggingNodes = activeInteraction {
            activeInteraction = nil
        }
    }

    func clearActiveInteractionIfConnecting() {
        if case .connecting = activeInteraction {
            activeInteraction = nil
        }
    }

    func clearActiveInteractionIfResizing() {
        if case .resizingNodes = activeInteraction {
            activeInteraction = nil
        }
    }

    func activeInteractionContainsNode(_ nodeID: String) -> Bool {
        switch activeInteraction {
        case .draggingNodes(let ids), .resizingNodes(let ids):
            return ids.contains(nodeID)
        case .connecting(let sourceNodeID, _):
            return sourceNodeID == nodeID
        case .editingText(let editingNodeID):
            return editingNodeID == nodeID
        case .selectingRect, .panning, .none:
            return false
        }
    }
}
