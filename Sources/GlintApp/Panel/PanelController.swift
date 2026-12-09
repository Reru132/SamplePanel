import AppKit
import GlintCore

/// Orchestrates floating panel presentation, cursor-centered clamping, dismissal monitors,
/// zero-delay drag-start hiding, cancel restoration, and non-disruptive DAW focus handoff.
@MainActor
public final class PanelController: NSObject, NSWindowDelegate, GlintPanelInteractionHandler {
    private let panel: GlintPanel
    public let browserVC: BrowserViewController
    private let settingsStore: SettingsStore
    private let stateMachine = PanelStateMachine()

    private var globalMouseMonitor: Any?
    private var spaceObserver: NSObjectProtocol?
    private var savedFrameBeforeDrag: NSRect?

    public var onRequestOpenSettings: (() -> Void)?
    public var onRequestAddLibrary: (() -> Void)?
    public var onVisibilityChanged: ((Bool) -> Void)?

    public init(
        libraryManager: LibraryManager,
        audioEngine: AudioPreviewEngine,
        stateStore: BrowserStateStore,
        settingsStore: SettingsStore
    ) {
        self.settingsStore = settingsStore
        let initialSize = PanelGeometry.preferredSize
        self.panel = GlintPanel(contentRect: NSRect(origin: .zero, size: initialSize))
        self.browserVC = BrowserViewController(
            libraryManager: libraryManager,
            audioEngine: audioEngine,
            stateStore: stateStore
        )
        super.init()

        panel.contentViewController = browserVC
        panel.delegate = self
        panel.interactionHandler = self

        wireBrowserCallbacks()
    }

    isolated deinit {
        removeDismissMonitors()
        stopObservingSpaces()
    }

    public var isVisible: Bool {
        stateMachine.state == .visible
    }

    public var window: NSPanel { panel }

    // MARK: - GlintPanelInteractionHandler

    func panelHandleMouseDown(_ event: NSEvent) -> Bool {
        browserVC.fileListVC.dismissRowToolTip()
        return browserVC.handleTargetBPMMouseDown(event)
    }

    func panelHandleEscapeKey() {
        if browserVC.cancelTargetBPMEditingIfActive() { return }
        if browserVC.dismissActivePopoversIfAny() { return }
        dismissIfVisible()
    }

    func panelHandleSpaceKey(repeated: Bool) -> Bool {
        browserVC.handleSpaceKey(repeated: repeated)
    }

    func panelHandleArrowNavigation(delta: Int) -> Bool {
        browserVC.handleArrowNavigation(delta: delta)
    }

    func panelHandleFocusSearchShortcut() {
        browserVC.focusSearchField(selectAll: true)
    }

    func panelHandleToggleScopeShortcut() {
        browserVC.toggleSearchScope()
    }

    func panelHandleOpenSettingsShortcut() {
        dismissIfVisible()
        onRequestOpenSettings?()
    }

    func panelHandlePrintableKeyWhenListFocused(_ chars: String) -> Bool {
        browserVC.handlePrintableKeyFromList(chars)
    }

    /// Invoked from `AppDelegate`'s single workspace activation observer so there is no duplicate observer.
    public func handleFrontmostApplicationDidActivate(_ app: NSRunningApplication?) {
        guard stateMachine.state == .visible else { return }
        if app?.bundleIdentifier != Bundle.main.bundleIdentifier {
            dismissIfVisible()
        }
    }

    private func wireBrowserCallbacks() {
        browserVC.onRequestOpenSettings = { [weak self] in
            self?.dismissIfVisible()
            self?.onRequestOpenSettings?()
        }
        browserVC.onRequestAddLibrary = { [weak self] in
            self?.onRequestAddLibrary?()
        }
        browserVC.onDragBegan = { [weak self] in
            self?.handleDragBegan()
        }
        browserVC.onDragEnded = { [weak self] succeeded in
            self?.handleDragEnded(succeeded: succeeded) ?? false
        }
    }

    public func windowDidResignKey(_ notification: Notification) {
        browserVC.fileListVC.dismissRowToolTip()
    }

    // MARK: - Actions

    public func handleFourFingerTap(appAllowed: Bool) {
        let action = stateMachine.handleFourFingerTap(appAllowed: appAllowed)
        execute(action)
    }

    public func toggleManually() {
        let action = stateMachine.handleManualToggle()
        execute(action)
    }

    public func dismissIfVisible() {
        let action = stateMachine.handleDismissRequest()
        execute(action)
    }

    private func handleDragBegan() {
        let action = stateMachine.handleDragBegan()
        execute(action)
        #if GLINT_UI_TEST_HOOKS
        UITestHooks.shared.recordDrag("began", panel: panel)
        #endif
    }

    private func handleDragEnded(succeeded: Bool) -> Bool {
        // Cancellation can race the workspace notification while the window is already off-Space.
        if !panel.isOnActiveSpace { execute(stateMachine.handleActiveSpaceChange()) }
        let action = stateMachine.handleDragEnded(succeeded: succeeded)
        execute(action)
        #if GLINT_UI_TEST_HOOKS
        UITestHooks.shared.recordDrag(succeeded ? "dropped" : "cancelled", panel: panel)
        #endif
        return action == .restoreImmediatelyAfterCancelledDrag
    }

    private func execute(_ action: PanelAction) {
        switch action {
        case .none:
            break
        case .showImmediately:
            showPanelCenteredOnCursor()
        case .hideImmediately:
            hidePanelImmediately()
        case .hideImmediatelyForDrag:
            hideImmediatelyForDrag()
        case .finalizeHideAfterDrag:
            finalizeHideAfterDrag()
        case .restoreImmediatelyAfterCancelledDrag:
            restoreImmediatelyAfterCancelledDrag()
        }
    }

    // MARK: - Presentation & Hiding

    private func showPanelCenteredOnCursor() {
        let mouse = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let visibleFrame = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let displayFrame = targetScreen?.frame ?? visibleFrame
        let panelSize = PanelGeometry.fittedSize(visibleFrame: visibleFrame)

        let frame = PanelGeometry.frame(
            mode: settingsStore.settings.panelPositionMode,
            cursor: mouse,
            panelSize: panelSize,
            visibleFrame: visibleFrame,
            screenFrame: displayFrame,
            backingScale: targetScreen?.backingScaleFactor ?? 1,
            margin: 12
        )

        panel.setFrame(frame, display: false)
        panel.ignoresMouseEvents = false
        panel.hasShadow = true
        panel.alphaValue = 1

        browserVC.handlePanelWillShow()
        panel.orderFrontRegardless()
        panel.makeKey()
        browserVC.handlePanelDidShow()
        observeSpaces()
        installDismissMonitors()
        onVisibilityChanged?(true)
    }

    private func hidePanelImmediately() {
        browserVC.commitTargetBPMEditing()
        removeDismissMonitors()
        stopObservingSpaces()
        // Don't leave a fading, ordered-in floating window for the WindowServer to show again
        // after a Space transition. AppKit and the logical state change in the same main turn.
        panel.resignKey()
        panel.orderOut(nil)
        browserVC.handlePanelWillHide()
        onVisibilityChanged?(false)
    }

    /// Zero-delay instant disappearance when dragging begins.
    /// Keeps the NSWindow alive and ordered in at alpha=0 + ignoresMouseEvents=true so:
    /// 1. The user sees the panel vanish instantaneously with zero animation lag.
    /// 2. Hit-testing passes straight through to the DAW window behind the panel.
    /// 3. AppKit's NSDraggingSession continues uninterrupted until drop or cancel.
    private func hideImmediatelyForDrag() {
        browserVC.fileListVC.dismissRowToolTip()
        removeDismissMonitors()
        savedFrameBeforeDrag = panel.frame
        panel.alphaValue = 0.0
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.resignKey()
    }

    private func finalizeHideAfterDrag() {
        stopObservingSpaces()
        panel.orderOut(nil)
        browserVC.handlePanelWillHide()
        panel.alphaValue = 1.0
        panel.ignoresMouseEvents = false
        panel.hasShadow = true
        savedFrameBeforeDrag = nil
        onVisibilityChanged?(false)
    }

    private func restoreImmediatelyAfterCancelledDrag() {
        defer { savedFrameBeforeDrag = nil }
        if let saved = savedFrameBeforeDrag {
            panel.setFrame(saved, display: false)
        }
        panel.ignoresMouseEvents = false
        panel.hasShadow = true
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()
        panel.makeKey()
        installDismissMonitors()
    }

    private func observeSpaces() {
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.execute(self.stateMachine.handleActiveSpaceChange())
            }
        }
    }

    private func stopObservingSpaces() {
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
            self.spaceObserver = nil
        }
    }

    // MARK: - Dismissal Monitors (Active ONLY while visible)

    private func installDismissMonitors() {
        removeDismissMonitors()

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.stateMachine.state == .visible else { return }
                let clickPt = NSEvent.mouseLocation
                let insidePanel = self.panel.frame.contains(clickPt)
                let insideChild = self.panel.childWindows?.contains(where: { $0.isVisible && $0.frame.contains(clickPt) }) ?? false
                if !insidePanel && !insideChild {
                    self.dismissIfVisible()
                }
            }
        }
    }

    private func removeDismissMonitors() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
    }

    // Window geometry is derived at invocation. Keep legacy panelWidth/panelHeight in persisted
    // state for compatibility, but do not overwrite them with programmatic display fitting.
}
