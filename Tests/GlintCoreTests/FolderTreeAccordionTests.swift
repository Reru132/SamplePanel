import Testing
import Foundation
@testable import GlintCore

@Suite("FolderTreeAccordion Single-Click Expand & Auto-Collapse Tests")
struct FolderTreeAccordionTests {
    @Test("Clicking a root folder expands it and collapses unrelated expanded branches deepest-first")
    func switchesBetweenRootBranches() {
        let expanded: [ExpandedTreeNodeInfo] = [
            ExpandedTreeNodeInfo(id: "lib:A", depth: 0),
            ExpandedTreeNodeInfo(id: "lib:A/Drums", depth: 1),
            ExpandedTreeNodeInfo(id: "lib:A/Drums/Kicks", depth: 2)
        ]

        let plan = FolderTreeAccordion.plan(
            selectedNodeID: "lib:B",
            ancestorIDsIncludingSelf: ["lib:B"],
            currentlyExpanded: expanded,
            selectedNodeHasChildren: true
        )

        #expect(plan.nodeIDToExpand == "lib:B")
        #expect(plan.nodeIDsToCollapse == ["lib:A/Drums/Kicks", "lib:A/Drums", "lib:A"])
    }

    @Test("Drilling deeper preserves all ancestors and only collapses unrelated siblings")
    func preservesAncestorsWhenDrillingDown() {
        let expanded: [ExpandedTreeNodeInfo] = [
            ExpandedTreeNodeInfo(id: "lib:A", depth: 0),
            ExpandedTreeNodeInfo(id: "lib:A/Drums", depth: 1),
            ExpandedTreeNodeInfo(id: "lib:A/Synths", depth: 1),
            ExpandedTreeNodeInfo(id: "loc:/Users/me", depth: 0)
        ]

        let plan = FolderTreeAccordion.plan(
            selectedNodeID: "lib:A/Drums/Kicks",
            ancestorIDsIncludingSelf: ["lib:A", "lib:A/Drums", "lib:A/Drums/Kicks"],
            currentlyExpanded: expanded,
            selectedNodeHasChildren: true
        )

        #expect(plan.nodeIDToExpand == "lib:A/Drums/Kicks")
        #expect(Set(plan.nodeIDsToCollapse) == Set(["lib:A/Synths", "loc:/Users/me"]))
        #expect(!plan.nodeIDsToCollapse.contains("lib:A"))
        #expect(!plan.nodeIDsToCollapse.contains("lib:A/Drums"))
    }

    @Test("Switching to a sibling collapses previous sibling subtree while keeping shared parent expanded")
    func switchingSiblingKeepsSharedParent() {
        let expanded: [ExpandedTreeNodeInfo] = [
            ExpandedTreeNodeInfo(id: "lib:A", depth: 0),
            ExpandedTreeNodeInfo(id: "lib:A/Drums", depth: 1),
            ExpandedTreeNodeInfo(id: "lib:A/Drums/Kicks", depth: 2)
        ]

        let plan = FolderTreeAccordion.plan(
            selectedNodeID: "lib:A/Synths",
            ancestorIDsIncludingSelf: ["lib:A", "lib:A/Synths"],
            currentlyExpanded: expanded,
            selectedNodeHasChildren: true
        )

        #expect(plan.nodeIDToExpand == "lib:A/Synths")
        #expect(plan.nodeIDsToCollapse == ["lib:A/Drums/Kicks", "lib:A/Drums"])
    }

    @Test("Selecting a leaf folder collapses unrelated branches and does not expand leaf")
    func leafFolderDoesNotExpand() {
        let expanded: [ExpandedTreeNodeInfo] = [
            ExpandedTreeNodeInfo(id: "lib:A", depth: 0),
            ExpandedTreeNodeInfo(id: "lib:A/Drums", depth: 1),
            ExpandedTreeNodeInfo(id: "lib:B", depth: 0)
        ]

        let plan = FolderTreeAccordion.plan(
            selectedNodeID: "lib:A/Drums/OneShots",
            ancestorIDsIncludingSelf: ["lib:A", "lib:A/Drums", "lib:A/Drums/OneShots"],
            currentlyExpanded: expanded,
            selectedNodeHasChildren: false
        )

        #expect(plan.nodeIDToExpand == nil)
        #expect(plan.nodeIDsToCollapse == ["lib:B"])
    }

    @Test("Opening an ancestor collapses its deeper descendant branches while keeping itself expanded")
    func clickingAncestorCollapsesDescendants() {
        let expanded: [ExpandedTreeNodeInfo] = [
            ExpandedTreeNodeInfo(id: "lib:A", depth: 0),
            ExpandedTreeNodeInfo(id: "lib:A/Drums", depth: 1),
            ExpandedTreeNodeInfo(id: "lib:A/Drums/Kicks", depth: 2)
        ]

        let plan = FolderTreeAccordion.plan(
            selectedNodeID: "lib:A",
            ancestorIDsIncludingSelf: ["lib:A"],
            currentlyExpanded: expanded,
            selectedNodeHasChildren: true
        )

        #expect(plan.nodeIDToExpand == "lib:A")
        #expect(plan.nodeIDsToCollapse == ["lib:A/Drums/Kicks", "lib:A/Drums"])
    }
    @Test("Explicitly closing an expanded row collapses itself and descendants, not its ancestors")
    func closesSelectedBranch() {
        let plan = FolderTreeAccordion.plan(
            selectedNodeID: "A/Drums",
            ancestorIDsIncludingSelf: ["A", "A/Drums"],
            currentlyExpanded: [
                .init(id: "A", depth: 0), .init(id: "A/Drums", depth: 1),
                .init(id: "A/Drums/Kicks", depth: 2), .init(id: "B", depth: 0)
            ],
            selectedNodeHasChildren: true,
            expandSelectedNode: false
        )
        #expect(plan.nodeIDToExpand == nil)
        #expect(plan.nodeIDsToCollapse == ["A/Drums/Kicks", "A/Drums", "B"])
        #expect(!plan.nodeIDsToCollapse.contains("A"))
    }

    @Test("Repeated explicit open/close plans are idempotent and preserve the ancestor path")
    func repeatedToggle() {
        var expanded: [ExpandedTreeNodeInfo] = [.init(id: "A", depth: 0)]
        for open in [true, true, false, false, true, false] {
            let plan = FolderTreeAccordion.plan(
                selectedNodeID: "A/Drums", ancestorIDsIncludingSelf: ["A", "A/Drums"],
                currentlyExpanded: expanded, selectedNodeHasChildren: true, expandSelectedNode: open
            )
            expanded.removeAll { plan.nodeIDsToCollapse.contains($0.id) }
            if let id = plan.nodeIDToExpand, !expanded.contains(where: { $0.id == id }) {
                expanded.append(.init(id: id, depth: 1))
            }
            #expect(expanded.contains(where: { $0.id == "A" }))
            #expect(expanded.contains(where: { $0.id == "A/Drums" }) == open)
        }
    }

    @Test("Row anchoring compensates above-viewport, partial and visible collapses without extending bounds")
    func scrollAnchorProposal() {
        for (oldRow, oldScroll, removedHeight) in [(240.0, 120.0, 48.0), (360, 300, 240), (720, 600, 480)] {
            let anchor = FolderScrollAnchor(rowOriginY: oldRow, scrollOriginY: oldScroll)
            let newRow = oldRow - removedHeight
            let proposed = anchor.proposedScrollOrigin(afterRowOriginY: newRow)
            #expect(newRow - proposed == oldRow - oldScroll)
        }
        // Near the document start, the native clip view must clamp this negative proposal;
        // the helper deliberately does not manufacture scrollable space to preserve the row.
        let atTop = FolderScrollAnchor(rowOriginY: 144, scrollOriginY: 0)
        #expect(atTop.proposedScrollOrigin(afterRowOriginY: 48) == -96)
        let closingOwnChildren = FolderScrollAnchor(rowOriginY: 96, scrollOriginY: 48)
        #expect(closingOwnChildren.proposedScrollOrigin(afterRowOriginY: 96) == 48)
    }
}
