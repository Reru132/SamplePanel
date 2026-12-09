import Foundation
import CoreGraphics

public enum HoverAction: Equatable, Sendable {
    case none
    case startPreview(FileEntry)
    case stopPreview
}

/// Deterministic controller enforcing every hover-preview invariant:
/// - No auto-play on show; the first intentional move can audition the file already under the cursor
/// - Immediate audition on that move and on entry into a different file (no debounce)
/// - No re-trigger while moving within the same file
/// - Re-entering a file (after leaving it) replays from the beginning
/// - Scroll or search/list updates that change the file under a stationary cursor do NOT trigger playback
/// - Intentional cursor movement over a new file after/during scrolling DOES trigger playback
/// - Stops immediately on drag start or panel hide
/// - Completely decoupled from file selection state
public final class HoverPreviewController: @unchecked Sendable {
    private enum Session {
        case hidden
        case visible(hoveredFileID: String?, lastPointerFileID: String?, lastPointerScreenPoint: CGPoint?)
        case dragging
    }

    private let lock = NSLock()
    private var _previewMode: PreviewMode = .hover
    private var session: Session = .hidden
    private let movementEpsilon: CGFloat

    public init(previewMode: PreviewMode = .hover, movementEpsilon: CGFloat = 0.5) {
        self._previewMode = previewMode
        self.movementEpsilon = movementEpsilon
    }

    public var previewMode: PreviewMode {
        get { lock.withLock { _previewMode } }
        set { lock.withLock { _previewMode = newValue } }
    }

    public var hoveredFileID: String? {
        lock.withLock {
            if case .visible(let hovered, _, _) = session { return hovered }
            return nil
        }
    }

    public var isDragging: Bool {
        lock.withLock {
            if case .dragging = session { return true }
            return false
        }
    }

    /// Seed the position and passive hit, but leave the file unacknowledged until the
    /// first intentional move (which may still be within the same row).
    public func handlePanelDidShow(initialPointerScreenPoint: CGPoint, fileUnderCursor: FileEntry?) {
        lock.withLock {
            session = .visible(
                hoveredFileID: fileUnderCursor?.id,
                lastPointerFileID: nil,
                lastPointerScreenPoint: initialPointerScreenPoint
            )
        }
    }

    public func handlePanelWillHide() -> HoverAction {
        lock.withLock { session = .hidden }
        return .stopPreview
    }

    public func handleDragBegan() -> HoverAction {
        lock.withLock { session = .dragging }
        return .stopPreview
    }

    public func handleDragEnded(panelRestored: Bool, pointerScreenPoint: CGPoint?, fileUnderCursor: FileEntry?) {
        lock.withLock {
            if panelRestored {
                session = .visible(
                    hoveredFileID: fileUnderCursor?.id,
                    lastPointerFileID: fileUnderCursor?.id,
                    lastPointerScreenPoint: pointerScreenPoint
                )
            } else {
                session = .hidden
            }
        }
    }

    /// Passive hit-test synchronization only. Continuous scroll/momentum and reloads must never
    /// consume the next intentional movement, nor arm a timer or cause playback on their own.
    public func handleContentOrScrollDidChange(fileUnderCursor: FileEntry?) {
        lock.withLock {
            guard case .visible(_, let lastPointerID, let lastPoint) = session else { return }
            session = .visible(
                hoveredFileID: fileUnderCursor?.id,
                lastPointerFileID: lastPointerID,
                lastPointerScreenPoint: lastPoint
            )
        }
    }

    /// Called when the pointer leaves the file list area. Clears `hoveredFileID` so re-entry
    /// into the same file triggers from the beginning, without interrupting ongoing auditioning.
    public func handlePointerExitedList() {
        lock.withLock {
            guard case .visible(_, _, let lastPoint) = session else { return }
            session = .visible(hoveredFileID: nil, lastPointerFileID: nil, lastPointerScreenPoint: lastPoint)
        }
    }

    /// Called on real `mouseMoved` events with the current screen-space pointer coordinates
    /// and the file entry currently hit-tested beneath the cursor.
    public func handlePointerMoved(to screenPoint: CGPoint, fileUnderCursor: FileEntry?) -> HoverAction {
        lock.withLock {
            guard case .visible(_, let lastPointerID, let lastPoint) = session else {
                return .none
            }
            if let last = lastPoint {
                let dx = screenPoint.x - last.x
                let dy = screenPoint.y - last.y
                if hypot(dx, dy) < movementEpsilon {
                    return .none
                }
            }
            let newID = fileUnderCursor?.id
            guard newID != lastPointerID else {
                session = .visible(hoveredFileID: newID, lastPointerFileID: lastPointerID, lastPointerScreenPoint: screenPoint)
                return .none
            }
            session = .visible(hoveredFileID: newID, lastPointerFileID: newID, lastPointerScreenPoint: screenPoint)
            guard _previewMode == .hover, let entry = fileUnderCursor, !entry.isDirectory else {
                return .none
            }
            return .startPreview(entry)
        }
    }

    /// Called when the user explicitly selects a file (click or Up/Down arrow key).
    public func handleSelectionChanged(to selectedEntry: FileEntry?) -> HoverAction {
        let allowed: Bool = lock.withLock {
            guard case .visible = session, _previewMode == .selection else { return false }
            return true
        }
        guard allowed, let entry = selectedEntry, !entry.isDirectory else { return .none }
        return .startPreview(entry)
    }
}
