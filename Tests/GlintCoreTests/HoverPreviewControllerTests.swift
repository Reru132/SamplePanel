import Testing
import Foundation
import CoreGraphics
@testable import GlintCore

@Suite("HoverPreviewController Specification Tests")
struct HoverPreviewControllerTests {
    private let fileA = FileEntry(path: "/Samples/Kick A.wav")
    private let fileB = FileEntry(path: "/Samples/Kick B.wav")
    private let fileC = FileEntry(path: "/Samples/Kick C.wav")
    private let folderX = FileEntry(path: "/Samples/Sub", isDirectory: true)

    @Test("Opening over a file is silent until the first real move, even within that file")
    func firstMovementAuditionsInitialFileOnce() {
        let hover = HoverPreviewController(previewMode: .hover)
        let origin = CGPoint(x: 300, y: 300)
        hover.handlePanelDidShow(initialPointerScreenPoint: origin, fileUnderCursor: fileA)
        #expect(hover.hoveredFileID == fileA.id)
        #expect(hover.handlePointerMoved(to: origin, fileUnderCursor: fileA) == .none)
        hover.handleContentOrScrollDidChange(fileUnderCursor: fileB)
        #expect(hover.handlePointerMoved(to: origin, fileUnderCursor: fileB) == .none)
        hover.handleContentOrScrollDidChange(fileUnderCursor: fileA)
        #expect(hover.handlePointerMoved(to: CGPoint(x: 300.2, y: 300), fileUnderCursor: fileA) == .none)

        #expect(hover.handlePointerMoved(to: CGPoint(x: 315, y: 302), fileUnderCursor: fileA) == .startPreview(fileA))
        #expect(hover.handlePointerMoved(to: CGPoint(x: 340, y: 305), fileUnderCursor: fileA) == .none)
        #expect(hover.handlePointerMoved(to: CGPoint(x: 340, y: 330), fileUnderCursor: fileB) == .startPreview(fileB))
    }

    @Test("Moving intentionally into a different file triggers immediately with zero delay")
    func immediateTriggerOnDifferentFile() {
        let hover = HoverPreviewController(previewMode: .hover)
        hover.handlePanelDidShow(initialPointerScreenPoint: CGPoint(x: 300, y: 300), fileUnderCursor: fileA)

        let action = hover.handlePointerMoved(to: CGPoint(x: 300, y: 270), fileUnderCursor: fileB)
        #expect(action == .startPreview(fileB))

        // Further movement inside B does not re-trigger
        #expect(hover.handlePointerMoved(to: CGPoint(x: 320, y: 272), fileUnderCursor: fileB) == .none)

        // Move back to A triggers A immediately
        #expect(hover.handlePointerMoved(to: CGPoint(x: 320, y: 300), fileUnderCursor: fileA) == .startPreview(fileA))
    }

    @Test("Exiting the list and re-entering the exact same file re-triggers from beginning")
    func reEntryTriggersAgain() {
        let hover = HoverPreviewController(previewMode: .hover)
        hover.handlePanelDidShow(initialPointerScreenPoint: CGPoint(x: 300, y: 300), fileUnderCursor: nil)

        #expect(hover.handlePointerMoved(to: CGPoint(x: 310, y: 300), fileUnderCursor: fileA) == .startPreview(fileA))
        hover.handlePointerExitedList()
        #expect(hover.handlePointerMoved(to: CGPoint(x: 315, y: 300), fileUnderCursor: fileA) == .startPreview(fileA))
    }

    @Test("Scrolling or search updates under stationary cursor do NOT trigger, yet pointer movement during scroll DOES trigger")
    func scrollAndSearchUpdatesVsIntentionalMovement() {
        let hover = HoverPreviewController(previewMode: .hover)
        hover.handlePanelDidShow(initialPointerScreenPoint: CGPoint(x: 300, y: 300), fileUnderCursor: fileA)

        // Scroll causes fileB to slide underneath the stationary cursor -> MUST NOT trigger!
        hover.handleContentOrScrollDidChange(fileUnderCursor: fileB)
        #expect(hover.hoveredFileID == fileB.id)

        // Synthetic mouseMoved at identical coordinates -> MUST NOT trigger!
        #expect(hover.handlePointerMoved(to: CGPoint(x: 300, y: 300), fileUnderCursor: fileB) == .none)

        // Moving within B after scroll now auditions B, without needing another row entry.
        #expect(hover.handlePointerMoved(to: CGPoint(x: 305, y: 300), fileUnderCursor: fileB) == .startPreview(fileB))
        #expect(hover.handlePointerMoved(to: CGPoint(x: 310, y: 300), fileUnderCursor: fileB) == .none)

        // Intentional cursor movement during scroll into fileC -> MUST trigger immediately!
        #expect(hover.handlePointerMoved(to: CGPoint(x: 305, y: 260), fileUnderCursor: fileC) == .startPreview(fileC))
    }

    @Test("Directories do not trigger audio preview, and exiting directory into file triggers cleanly")
    func directoriesIgnored() {
        let hover = HoverPreviewController(previewMode: .hover)
        hover.handlePanelDidShow(initialPointerScreenPoint: CGPoint(x: 100, y: 100), fileUnderCursor: nil)

        #expect(hover.handlePointerMoved(to: CGPoint(x: 110, y: 100), fileUnderCursor: folderX) == .none)
        #expect(hover.handlePointerMoved(to: CGPoint(x: 110, y: 130), fileUnderCursor: fileA) == .startPreview(fileA))
    }

    @Test("Drag start and panel hide stop preview; cancelled drag restore does not auto-play file under cursor")
    func dragAndHideBehavior() {
        let hover = HoverPreviewController(previewMode: .hover)
        hover.handlePanelDidShow(initialPointerScreenPoint: CGPoint(x: 100, y: 100), fileUnderCursor: nil)
        #expect(hover.handlePointerMoved(to: CGPoint(x: 120, y: 100), fileUnderCursor: fileA) == .startPreview(fileA))

        #expect(hover.handleDragBegan() == .stopPreview)
        // Pointer movement during drag is ignored
        #expect(hover.handlePointerMoved(to: CGPoint(x: 200, y: 200), fileUnderCursor: fileB) == .none)

        // Cancelled drag restores panel over fileB -> does not auto-play fileB
        hover.handleDragEnded(panelRestored: true, pointerScreenPoint: CGPoint(x: 200, y: 200), fileUnderCursor: fileB)
        #expect(hover.handlePointerMoved(to: CGPoint(x: 204, y: 200), fileUnderCursor: fileB) == .none)
        // Moving to fileC triggers immediately
        #expect(hover.handlePointerMoved(to: CGPoint(x: 204, y: 230), fileUnderCursor: fileC) == .startPreview(fileC))

        // Panel hide stops preview
        #expect(hover.handlePanelWillHide() == .stopPreview)
        #expect(hover.handlePointerMoved(to: CGPoint(x: 250, y: 250), fileUnderCursor: fileA) == .none)
    }

    @Test("Select auditions selection without responding to hover")
    func previewModes() {
        let hover = HoverPreviewController(previewMode: .selection)
        hover.handlePanelDidShow(initialPointerScreenPoint: CGPoint(x: 10, y: 10), fileUnderCursor: fileA)

        // Hover does not trigger in .selection mode
        #expect(hover.handlePointerMoved(to: CGPoint(x: 20, y: 20), fileUnderCursor: fileA) == .none)
        // Selection DOES trigger in .selection mode
        #expect(hover.handleSelectionChanged(to: fileB) == .startPreview(fileB))

    }

    @Test("Continuous scroll/momentum consumes no movement and auditions only the final hit once")
    func continuousScrollAndSubpixelMovement() {
        let hover = HoverPreviewController()
        let origin = CGPoint(x: 100, y: 100)
        hover.handlePanelDidShow(initialPointerScreenPoint: origin, fileUnderCursor: nil)
        #expect(hover.handlePointerMoved(to: CGPoint(x: 110, y: 100), fileUnderCursor: fileA) == .startPreview(fileA))
        for _ in 0..<200 {
            hover.handleContentOrScrollDidChange(fileUnderCursor: fileB)
            hover.handleContentOrScrollDidChange(fileUnderCursor: fileC)
            #expect(hover.handlePointerMoved(to: CGPoint(x: 110, y: 100), fileUnderCursor: fileC) == .none)
        }
        #expect(hover.handlePointerMoved(to: CGPoint(x: 110.2, y: 100), fileUnderCursor: fileC) == .none)
        #expect(hover.handlePointerMoved(to: CGPoint(x: 110.6, y: 100), fileUnderCursor: fileC) == .startPreview(fileC))
        for x in 111...120 {
            hover.handleContentOrScrollDidChange(fileUnderCursor: fileC)
            #expect(hover.handlePointerMoved(to: CGPoint(x: x, y: 100), fileUnderCursor: fileC) == .none)
        }
    }

    @Test("Returning content to the acknowledged file and same-ID metadata updates never retrigger")
    func contentReturnsToSameFile() {
        let hover = HoverPreviewController()
        hover.handlePanelDidShow(initialPointerScreenPoint: .zero, fileUnderCursor: nil)
        #expect(hover.handlePointerMoved(to: CGPoint(x: 10, y: 0), fileUnderCursor: fileA) == .startPreview(fileA))
        hover.handleContentOrScrollDidChange(fileUnderCursor: fileB)
        hover.handleContentOrScrollDidChange(fileUnderCursor: nil)
        hover.handleContentOrScrollDidChange(fileUnderCursor: fileA)
        #expect(hover.handlePointerMoved(to: CGPoint(x: 12, y: 0), fileUnderCursor: fileA) == .none)
        hover.handleContentOrScrollDidChange(fileUnderCursor: FileEntry(path: fileA.path))
        #expect(hover.handlePointerMoved(to: CGPoint(x: 15, y: 0), fileUnderCursor: fileA) == .none)
    }

    @Test("Hide/reopen and cancelled drag discard pending passive changes")
    func pendingChangesDoNotSurvivePresentation() {
        let hover = HoverPreviewController()
        hover.handlePanelDidShow(initialPointerScreenPoint: .zero, fileUnderCursor: fileB)
        #expect(hover.handlePointerMoved(to: CGPoint(x: 10, y: 0), fileUnderCursor: fileB) == .startPreview(fileB))
        hover.handleContentOrScrollDidChange(fileUnderCursor: fileC)
        #expect(hover.handlePanelWillHide() == .stopPreview)
        hover.handleContentOrScrollDidChange(fileUnderCursor: fileA)
        hover.handlePanelDidShow(initialPointerScreenPoint: .zero, fileUnderCursor: fileB)
        #expect(hover.handlePointerMoved(to: .zero, fileUnderCursor: fileB) == .none)
        #expect(hover.handlePointerMoved(to: CGPoint(x: 10, y: 0), fileUnderCursor: fileB) == .startPreview(fileB))
        #expect(hover.handlePointerMoved(to: CGPoint(x: 12, y: 0), fileUnderCursor: fileB) == .none)
        hover.handleContentOrScrollDidChange(fileUnderCursor: fileC)
        #expect(hover.handleDragBegan() == .stopPreview)
        hover.handleContentOrScrollDidChange(fileUnderCursor: fileA)
        hover.handleDragEnded(panelRestored: true, pointerScreenPoint: .zero, fileUnderCursor: fileC)
        #expect(hover.handlePointerMoved(to: CGPoint(x: 10, y: 0), fileUnderCursor: fileC) == .none)
    }

    @Test("Passive empty/directory changes and non-hover modes never start audition")
    func passiveChangesRespectModesAndDirectories() {
        for mode in PreviewMode.allCases {
            let hover = HoverPreviewController(previewMode: mode)
            hover.handlePanelDidShow(initialPointerScreenPoint: .zero, fileUnderCursor: fileA)
            hover.handleContentOrScrollDidChange(fileUnderCursor: nil)
            #expect(hover.handlePointerMoved(to: CGPoint(x: 10, y: 0), fileUnderCursor: nil) == .none)
            hover.handleContentOrScrollDidChange(fileUnderCursor: folderX)
            #expect(hover.handlePointerMoved(to: CGPoint(x: 20, y: 0), fileUnderCursor: folderX) == .none)
            hover.handleContentOrScrollDidChange(fileUnderCursor: fileB)
            #expect(hover.handlePointerMoved(to: CGPoint(x: 30, y: 0), fileUnderCursor: fileB) == (mode == .hover ? .startPreview(fileB) : .none))
        }
    }
}
