import AppKit

/// Keyboard and pointer interaction callbacks handled by `PanelController`.
@MainActor
protocol GlintPanelInteractionHandler: AnyObject {
    func panelHandleEscapeKey()
    func panelHandleSpaceKey(repeated: Bool) -> Bool
    func panelHandleArrowNavigation(delta: Int) -> Bool
    func panelHandleFocusSearchShortcut()
    func panelHandleToggleScopeShortcut()
    func panelHandleOpenSettingsShortcut()
    func panelHandlePrintableKeyWhenListFocused(_ chars: String) -> Bool
    func panelHandleMouseDown(_ event: NSEvent) -> Bool
}

/// Borderless, non-activating floating NSPanel designed to sit cleanly over DAWs
/// without stealing full application activation (so floating VST/AU windows remain visible),
/// while still becoming key window for immediate keyboard navigation & search.
@MainActor
public final class GlintPanel: NSPanel {
    weak var interactionHandler: GlintPanelInteractionHandler?
    private enum BPMScrollCursor { case visible, duringGesture, untilMovement }
    private var bpmScrollCursor: BPMScrollCursor = .visible
    private weak var bpmCursorWell: NSView?
    private var routingMarkedTextKey = false

    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        becomesKeyOnlyIfNeeded = false
        // Hit-testing clicks is separate from opting in to mouse-moved events over the panel.
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        // Size is chosen per display at invocation, not restored from legacy resizable windows.
        minSize = .zero
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public override func cancelOperation(_ sender: Any?) {
        // The field editor may send cancelOperation back up the responder chain.
        guard !routingMarkedTextKey, (firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return }
        interactionHandler?.panelHandleEscapeKey()
    }

    func hideCursorForBPMScroll(in well: NSView, duringGesture: Bool) {
        // AppKit can keep sending scroll deltas to the well after the pointer leaves it.
        guard isKeyWindow, isVisible, isOnActiveSpace, !ignoresMouseEvents,
              well.visibleRect.contains(well.convert(mouseLocationOutsideOfEventStream, from: nil)) else { return }
        // Keep one balanced hide across incidental pointer motion during the gesture.
        if bpmScrollCursor == .visible { NSCursor.hide() }
        bpmCursorWell = well
        bpmScrollCursor = duringGesture ? .duringGesture : .untilMovement
    }

    func restoreCursorAfterBPMScroll() {
        guard bpmScrollCursor != .visible else { return }
        bpmScrollCursor = .visible
        bpmCursorWell = nil
        NSCursor.unhide()
    }

    isolated deinit {
        restoreCursorAfterBPMScroll()
    }

    public override func resignKey() {
        restoreCursorAfterBPMScroll()
        super.resignKey()
    }

    public override func orderOut(_ sender: Any?) {
        restoreCursorAfterBPMScroll()
        super.orderOut(sender)
    }

    public override func close() {
        restoreCursorAfterBPMScroll()
        super.close()
    }

    public override func sendEvent(_ event: NSEvent) {
        if bpmScrollCursor != .visible {
            switch event.type {
            case .mouseMoved:
                let insideWell = bpmCursorWell.map { $0.visibleRect.contains($0.convert(event.locationInWindow, from: nil)) } ?? false
                if bpmScrollCursor == .untilMovement || !insideWell { restoreCursorAfterBPMScroll() }
            case .scrollWheel:
                // Zero-delta end packets can go to a different responder. Momentum
                // never owns the cursor: permit the next move to restore it.
                if event.phase.contains(.cancelled) {
                    restoreCursorAfterBPMScroll()
                } else if event.phase.contains(.ended) || !event.momentumPhase.isEmpty {
                    bpmScrollCursor = .untilMovement
                }
            default:
                break
            }
        }
        if event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown {
            restoreCursorAfterBPMScroll()
            if interactionHandler?.panelHandleMouseDown(event) == true { return }
        }
        if event.type == .keyDown {
            restoreCursorAfterBPMScroll()
            // Exclude `.capsLock` so Space, Command shortcuts, arrows, and type-to-search work with Caps Lock on.
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
            if (firstResponder as? NSTextInputClient)?.hasMarkedText() == true {
                let previous = routingMarkedTextKey
                routingMarkedTextKey = true
                defer { routingMarkedTextKey = previous }
                super.sendEvent(event)
                return
            }

            // Outside marked text, Esc dismisses the panel immediately (preserving search state)
            if event.keyCode == 53 {
                interactionHandler?.panelHandleEscapeKey()
                return
            }

            // Command shortcuts
            if flags == .command {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "f", "l":
                    interactionHandler?.panelHandleFocusSearchShortcut()
                    return
                case "k":
                    interactionHandler?.panelHandleToggleScopeShortcut()
                    return
                case ",":
                    interactionHandler?.panelHandleOpenSettingsShortcut()
                    return
                default:
                    break
                }
            }

            // Up (126) / Down (125) arrow keys navigate the file list even from search field
            if flags.isSubset(of: [.numericPad, .function]) {
                if event.keyCode == 125 { // Down
                    if interactionHandler?.panelHandleArrowNavigation(delta: 1) == true { return }
                } else if event.keyCode == 126 { // Up
                    if interactionHandler?.panelHandleArrowNavigation(delta: -1) == true { return }
                }
            }

            // Space key toggles preview unless actively typing a multi-word query in search field
            if event.keyCode == 49 && flags.isEmpty {
                if interactionHandler?.panelHandleSpaceKey(repeated: event.isARepeat) == true { return }
            }

            // Printable character when file list/sidebar is focused -> jump into search field
            if flags.isSubset(of: [.shift]),
               let chars = event.characters,
               chars.count == 1,
               let scalar = chars.unicodeScalars.first,
               scalar.value >= 0x21 && scalar.value != 0x7F {
                if interactionHandler?.panelHandlePrintableKeyWhenListFocused(chars) == true {
                    return
                }
            }
        }

        super.sendEvent(event)
    }
}
