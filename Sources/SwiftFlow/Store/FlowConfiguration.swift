import Foundation

public enum GraphOwner: Sendable {
    case store
    case host
}

public enum GraphSynchronizationIssue: Equatable, Sendable {
    case duplicateNode(String)
    case duplicateEdge(String)
    case missingEndpoint(edgeID: String)
}

public struct FlowConfiguration: Sendable {

    public var defaultEdgePathType: EdgePathType
    public var edgeStyle: EdgeStyle
    public var backgroundStyle: BackgroundStyle
    public var snapToGrid: Bool
    public var gridSize: CGFloat
    public var minZoom: CGFloat
    public var maxZoom: CGFloat
    public var connectionValidator: (any ConnectionValidating)?
    public var graphOwner: GraphOwner = .store
    /// Occupied input handles can represent an existing connection during a drag.
    public var tracksIncomingEdgesDuringDrag = true
    /// Allow dropping an occupied handle onto another of the same type to
    /// propose moving that end of a unique or explicitly selected edge.
    public var allowsEdgeEndpointMoves = false
    public var cancelsDragOnHoveredPortRemoval = false
    /// Pan on a background drag. Shift-drag still selects a rectangle on macOS.
    public var panOnBackgroundDrag = false
    /// Zoom at the pointer on vertical wheel events. Horizontal scrolling still pans.
    public var zoomOnScroll = false
    public var panEnabled: Bool
    public var zoomEnabled: Bool
    /// Whether starting a card move or connection drag selects its source card.
    public var selectsNodeOnDrag = true
    public var selectionEnabled: Bool
    public var multiSelectionEnabled: Bool

    public init(
        defaultEdgePathType: EdgePathType = .bezier,
        edgeStyle: EdgeStyle = EdgeStyle(),
        backgroundStyle: BackgroundStyle = BackgroundStyle(),
        snapToGrid: Bool = false,
        gridSize: CGFloat = 20,
        minZoom: CGFloat = 0.1,
        maxZoom: CGFloat = 4.0,
        connectionValidator: (any ConnectionValidating)? = nil,
        panEnabled: Bool = true,
        zoomEnabled: Bool = true,
        selectionEnabled: Bool = true,
        multiSelectionEnabled: Bool = true
    ) {
        self.defaultEdgePathType = defaultEdgePathType
        self.edgeStyle = edgeStyle
        self.backgroundStyle = backgroundStyle
        self.snapToGrid = snapToGrid
        self.gridSize = gridSize

        // Clamp to safe values: minZoom must be > 0 to avoid division by zero
        let safeMin = max(minZoom, 0.01)
        let safeMax = max(maxZoom, safeMin)
        self.minZoom = safeMin
        self.maxZoom = safeMax

        self.connectionValidator = connectionValidator
        self.panEnabled = panEnabled
        self.zoomEnabled = zoomEnabled
        self.selectionEnabled = selectionEnabled
        self.multiSelectionEnabled = multiSelectionEnabled
    }

    func snapped(_ point: CGPoint) -> CGPoint {
        guard snapToGrid, gridSize > 0 else { return point }
        return CGPoint(
            x: (point.x / gridSize).rounded() * gridSize,
            y: (point.y / gridSize).rounded() * gridSize
        )
    }
}
