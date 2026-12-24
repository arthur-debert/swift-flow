import Foundation

public struct ConnectionProposal: Sendable, Hashable {

    public var sourceNodeID: String
    public var sourceHandleID: String?
    public var targetNodeID: String
    public var targetHandleID: String?
    /// The existing edge to update for an endpoint move. Ordinary connections
    /// leave this nil, including drags from an occupied handle to its opposite.
    public var originalEdgeID: String?

    public init(
        sourceNodeID: String,
        sourceHandleID: String? = nil,
        targetNodeID: String,
        targetHandleID: String? = nil,
        originalEdgeID: String? = nil
    ) {
        self.sourceNodeID = sourceNodeID
        self.sourceHandleID = sourceHandleID
        self.targetNodeID = targetNodeID
        self.targetHandleID = targetHandleID
        self.originalEdgeID = originalEdgeID
    }
}

extension ConnectionProposal {
    init(moving edge: FlowEdge) {
        self.init(
            sourceNodeID: edge.sourceNodeID, sourceHandleID: edge.sourceHandleID,
            targetNodeID: edge.targetNodeID, targetHandleID: edge.targetHandleID,
            originalEdgeID: edge.id
        )
    }
}
