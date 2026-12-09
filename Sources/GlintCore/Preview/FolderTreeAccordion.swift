import Foundation

public struct ExpandedTreeNodeInfo: Equatable, Sendable {
    public let id: String
    public let depth: Int

    public init(id: String, depth: Int) {
        self.id = id
        self.depth = depth
    }
}

public struct FolderTreeAccordionPlan: Equatable, Sendable {
    /// Expanded nodes outside the kept ancestor path, ordered deepest-first; includes the selected
    /// node when the interaction explicitly closes it.
    public let nodeIDsToCollapse: [String]
    /// The selected folder ID to expand if it contains child folders.
    public let nodeIDToExpand: String?

    public init(nodeIDsToCollapse: [String], nodeIDToExpand: String?) {
        self.nodeIDsToCollapse = nodeIDsToCollapse
        self.nodeIDToExpand = nodeIDToExpand
    }
}

/// Pure accordion state planner for single-click folder selection + expansion
/// while automatically collapsing unrelated branches and preserving the ancestor path.
public enum FolderTreeAccordion {
    public static func plan(
        selectedNodeID: String,
        ancestorIDsIncludingSelf: Set<String>,
        currentlyExpanded: [ExpandedTreeNodeInfo],
        selectedNodeHasChildren: Bool,
        expandSelectedNode: Bool = true
    ) -> FolderTreeAccordionPlan {
        var keep = ancestorIDsIncludingSelf
        if expandSelectedNode { keep.insert(selectedNodeID) } else { keep.remove(selectedNodeID) }

        let toCollapse = currentlyExpanded
            .filter { !keep.contains($0.id) }
            .sorted { lhs, rhs in
                if lhs.depth != rhs.depth { return lhs.depth > rhs.depth }
                return lhs.id > rhs.id
            }
            .map(\.id)

        return FolderTreeAccordionPlan(
            nodeIDsToCollapse: toCollapse,
            nodeIDToExpand: expandSelectedNode && selectedNodeHasChildren ? selectedNodeID : nil
        )
    }
}

/// A row's document-space displacement must be matched by the clip origin to preserve its
/// viewport position. AppKit, not this helper, constrains that proposal to the normal scroll range.
public struct FolderScrollAnchor: Equatable, Sendable {
    public let rowOriginY: CGFloat
    public let scrollOriginY: CGFloat

    public init(rowOriginY: CGFloat, scrollOriginY: CGFloat) {
        self.rowOriginY = rowOriginY
        self.scrollOriginY = scrollOriginY
    }

    public func proposedScrollOrigin(afterRowOriginY: CGFloat) -> CGFloat {
        scrollOriginY + afterRowOriginY - rowOriginY
    }
}
