import Foundation
import CoreGraphics

/// Point-space placement: center on the display, then constrain to its usable work area.
public enum PanelGeometry {
    public static let preferredSize = CGSize(width: 800, height: 500)

    /// A fixed panel on ordinary displays, fitted down only when the current work area requires it.
    /// Legacy user-resized dimensions deliberately do not participate in this calculation.
    public static func fittedSize(visibleFrame: CGRect, margin: CGFloat = 12) -> CGSize {
        let usable = usableFrame(visibleFrame, margin: margin)
        return CGSize(width: min(preferredSize.width, usable.width), height: min(preferredSize.height, usable.height))
    }

    public static func frame(
        mode: PanelPositionMode,
        cursor: CGPoint,
        panelSize: CGSize,
        visibleFrame: CGRect,
        screenFrame: CGRect? = nil,
        backingScale: CGFloat = 1,
        margin: CGFloat = 12
    ) -> CGRect {
        let display = screenFrame ?? visibleFrame
        let center = mode == .screenCenter ? CGPoint(x: display.midX, y: display.midY) : cursor
        return centeredFrame(around: center, panelSize: panelSize, visibleFrame: visibleFrame, backingScale: backingScale, margin: margin)
    }

    public static func centeredFrame(
        around center: CGPoint,
        panelSize: CGSize,
        visibleFrame: CGRect,
        backingScale: CGFloat = 1,
        margin: CGFloat = 12
    ) -> CGRect {
        let usable = usableFrame(visibleFrame, margin: margin)
        let scale = backingScale.isFinite && backingScale > 0 ? backingScale : 1
        let width = (min(max(0, panelSize.width), usable.width) * scale).rounded(.down) / scale
        let height = (min(max(0, panelSize.height), usable.height) * scale).rounded(.down) / scale
        // Align the final window origin, not the screen or cursor, to backing pixels. Clamp last
        // so rounding can never push an edge outside visibleFrame (including fractional origins).
        let x = min(max(((center.x - width / 2) * scale).rounded() / scale, usable.minX), usable.maxX - width)
        let y = min(max(((center.y - height / 2) * scale).rounded() / scale, usable.minY), usable.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func usableFrame(_ frame: CGRect, margin: CGFloat) -> CGRect {
        frame.insetBy(dx: max(0, min(margin, frame.width / 2)), dy: max(0, min(margin, frame.height / 2)))
    }
}

/// Deterministic state machine governing panel visibility, drag-hide, drop-complete, and cancel-restore.
public enum PanelVisibilityState: Equatable, Sendable {
    case hidden
    case visible
    case hiddenForDrag
}

public enum PanelAction: Equatable, Sendable {
    case none
    case showImmediately
    case hideImmediately
    case hideImmediatelyForDrag
    case finalizeHideAfterDrag
    case restoreImmediatelyAfterCancelledDrag
}

public final class PanelStateMachine: @unchecked Sendable {
    private enum InternalState {
        case hidden
        case visible
        case hiddenForDrag(restoreOnCancel: Bool)
    }

    private let lock = NSLock()
    private var internalState: InternalState = .hidden

    public init() {}

    public var state: PanelVisibilityState {
        lock.withLock {
            switch internalState {
            case .hidden: return .hidden
            case .visible: return .visible
            case .hiddenForDrag: return .hiddenForDrag
            }
        }
    }

    public func handleFourFingerTap(appAllowed: Bool) -> PanelAction {
        lock.withLock {
            switch internalState {
            case .hidden:
                guard appAllowed else { return .none }
                internalState = .visible
                return .showImmediately
            case .visible:
                internalState = .hidden
                return .hideImmediately
            case .hiddenForDrag:
                return .none
            }
        }
    }

    public func handleManualToggle() -> PanelAction {
        handleFourFingerTap(appAllowed: true)
    }

    public func handleDismissRequest() -> PanelAction {
        lock.withLock {
            guard case .visible = internalState else { return .none }
            internalState = .hidden
            return .hideImmediately
        }
    }

    public func handleActiveSpaceChange() -> PanelAction {
        lock.withLock {
            switch internalState {
            case .hidden:
                return .none
            case .visible:
                internalState = .hidden
                return .hideImmediately
            case .hiddenForDrag:
                // Keep the native session alive. A cancel must not carry the panel into the new Space.
                internalState = .hiddenForDrag(restoreOnCancel: false)
                return .none
            }
        }
    }

    public func handleDragBegan() -> PanelAction {
        lock.withLock {
            guard case .visible = internalState else { return .none }
            internalState = .hiddenForDrag(restoreOnCancel: true)
            return .hideImmediatelyForDrag
        }
    }

    public func handleDragEnded(succeeded: Bool) -> PanelAction {
        lock.withLock {
            guard case .hiddenForDrag(let restoreOnCancel) = internalState else { return .none }
            if succeeded || !restoreOnCancel {
                internalState = .hidden
                return .finalizeHideAfterDrag
            } else {
                internalState = .visible
                return .restoreImmediatelyAfterCancelledDrag
            }
        }
    }
}
