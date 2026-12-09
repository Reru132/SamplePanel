import AppKit
import GlintCore
import QuartzCore

/// Shared control primitives for the single-surface panel.
///
/// Controls sit directly on the panel's one native `NSGlassEffectView`. Plain fills and semantic
/// label colors avoid nested glass, and let AppKit adapt to appearance and accessibility settings.
enum PanelStyle {
    static let panelCornerRadius: CGFloat = 20
    static let headerHeight: CGFloat = 50
    static let previewStripHeight: CGFloat = 66
    static let horizontalInset: CGFloat = 14

    /// Accent wash used for "on" states (BPM Sync, Loop, active filters) — distinct from solid selection fills.
    static var activeFill: NSColor { NSColor.controlAccentColor.withAlphaComponent(0.18) }
}

/// Shared, cached formatters eliminating per-row/per-popover allocations.
@MainActor
enum DisplayFormatters {
    static let fileSize: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    static let relativeDate: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    static func string(fromFileBytes bytes: Int64) -> String {
        fileSize.string(fromByteCount: bytes)
    }

    static func relativeString(since timestamp: TimeInterval) -> String {
        relativeDate.localizedString(for: Date(timeIntervalSince1970: timestamp), relativeTo: Date())
    }
}

/// Shared SF Symbol image cache keyed by `(name, pointSize, weight)` eliminating duplicate per-view caches.
@MainActor
enum SymbolCache {
    private struct Key: Hashable {
        let name: String
        let pointSize: CGFloat
        let weight: NSFont.Weight
    }
    private static var cache: [Key: NSImage] = [:]

    static func image(named name: String, pointSize: CGFloat = 0, weight: NSFont.Weight = .regular) -> NSImage? {
        let key = Key(name: name, pointSize: pointSize, weight: weight)
        if let existing = cache[key] { return existing }
        guard var img = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        if pointSize > 0 {
            let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            img = img.withSymbolConfiguration(cfg) ?? img
        }
        cache[key] = img
        return img
    }
}

/// Closure-backed `NSMenuItem` eliminating per-menu `@objc` target/action boilerplate while preserving
/// `representedObject` (used by `UITestHooks` inspection) and `NSMenu.performActionForItem(at:)`.
@MainActor
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(
        title: String,
        symbolName: String? = nil,
        keyEquivalent: String = "",
        state: NSControl.StateValue = .off,
        isEnabled: Bool = true,
        representedObject: Any? = nil,
        action handler: @escaping () -> Void
    ) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: keyEquivalent)
        self.target = self
        self.state = state
        self.isEnabled = isEnabled
        self.representedObject = representedObject
        if let symbolName { self.image = SymbolCache.image(named: symbolName) }
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func invoke() { handler() }
}

extension NSView {
    @MainActor
    func pinEdges(to container: NSView, insets: NSEdgeInsets = NSEdgeInsets()) {
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: insets.left),
            trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -insets.right),
            topAnchor.constraint(equalTo: container.topAnchor, constant: insets.top),
            bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -insets.bottom)
        ])
    }
}

extension CATransaction {
    @inline(__always)
    static func withoutActions(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }
}

extension NSTextField {
    @MainActor
    var isActivelyFocused: Bool {
        guard let window else { return false }
        if window.firstResponder === self { return true }
        if let editor = window.firstResponder as? NSTextView, editor === currentEditor() { return true }
        return false
    }
}

extension AllowedApp {
    @MainActor
    static func from(_ app: NSRunningApplication) -> AllowedApp? {
        guard let bid = app.bundleIdentifier, bid != Bundle.main.bundleIdentifier else { return nil }
        return AllowedApp(bundleIdentifier: bid, displayName: app.localizedName ?? bid, appPath: app.bundleURL?.path)
    }
}

extension NSOpenPanel {
    @MainActor
    static func chooseLibraryFolders(title: String = "Register Library Folder", registerInto libraryManager: LibraryManager) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            for url in panel.urls { libraryManager.registerLibrary(at: url.path) }
        }
    }
}

// MARK: - Shared First-Mouse Controls (Non-Activating Panel)

@MainActor class FirstMouseButton: NSButton {
    var onClick: (() -> Void)? {
        didSet {
            target = onClick == nil ? nil : self
            action = onClick == nil ? nil : #selector(invokeClick)
        }
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    @objc private func invokeClick() { onClick?() }
}

@MainActor class FirstMousePopUpButton: NSPopUpButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor class FirstMouseSegmentedControl: NSSegmentedControl {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor class FirstMouseTextField: NSTextField {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor class FirstMouseSlider: NSSlider {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Programmatic NSScrollViews otherwise start with legacy scrollers even on overlay-configured Macs.
/// Follow the OS preference (including input-device changes), with no custom gutter or scroll drawing.
@MainActor
final class SystemScrollView: NSScrollView {
    private var scrollerStyleObserver: NSObjectProtocol?
    var onWillScrollWheel: (() -> Void)?

    override func scrollWheel(with event: NSEvent) {
        onWillScrollWheel?()
        super.scrollWheel(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scrollerStyleObserver { NotificationCenter.default.removeObserver(scrollerStyleObserver) }
        scrollerStyleObserver = nil
        guard window != nil else { return }
        scrollerStyle = NSScroller.preferredScrollerStyle
        scrollerStyleObserver = NotificationCenter.default.addObserver(
            forName: NSScroller.preferredScrollerStyleDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scrollerStyle = NSScroller.preferredScrollerStyle }
        }
    }

    isolated deinit {
        if let scrollerStyleObserver { NotificationCenter.default.removeObserver(scrollerStyleObserver) }
    }
}

/// Borderless SF Symbol button with pressed and optional on/off presentation.
/// First-mouse enabled so it works in the non-activating panel.
@MainActor
class PanelSymbolButton: FirstMouseButton {
    var isOn: Bool = false {
        didSet {
            guard isOn != oldValue else { return }
            applyTint()
            needsDisplay = true
        }
    }
    /// Tint used while off. On-state always uses the accent color.
    var offTintColor: NSColor = .secondaryLabelColor {
        didSet { applyTint() }
    }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { applyTint() } }
    }

    init(symbolName: String, pointSize: CGFloat = 13, weight: NSFont.Weight = .medium, accessibilityLabel: String,
         buttonCell: NSButtonCell? = nil) {
        super.init(frame: .zero)
        if let buttonCell { cell = buttonCell }
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .shadowlessSquare
        imagePosition = .imageOnly
        setButtonType(.momentaryChange)
        image = SymbolCache.image(named: symbolName)
        symbolConfiguration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        setAccessibilityLabel(accessibilityLabel)
        applyTint()
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        applyTint()
    }

    private func applyTint() {
        let resting = isOn ? NSColor.controlAccentColor : offTintColor
        let tint: NSColor = isHighlighted ? (resting == .labelColor ? .secondaryLabelColor : .labelColor) : resting
        if contentTintColor != tint { contentTintColor = tint }
    }

    override func draw(_ dirtyRect: NSRect) {
        if isOn {
            let radius = min(6, bounds.height / 2)
            PanelStyle.activeFill.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }
        super.draw(dirtyRect)
    }
}

/// Text + symbol borderless button sharing the press and toggle states of `PanelSymbolButton`.
@MainActor
class PanelTextButton: PanelSymbolButton {
    init(title: String, symbolName: String?, accessibilityLabel: String) {
        super.init(symbolName: symbolName ?? "circle", pointSize: 11, weight: .medium, accessibilityLabel: accessibilityLabel)
        if symbolName == nil { image = nil }
        self.title = title
        imagePosition = symbolName == nil ? .noImage : .imageLeading
        imageHugsTitle = true
        font = .systemFont(ofSize: 12, weight: .medium)
        offTintColor = .secondaryLabelColor
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    override var intrinsicContentSize: NSSize {
        let s = super.intrinsicContentSize
        return NSSize(width: s.width + 14, height: max(s.height, 22))
    }
}

/// 1-px horizontal layer-backed hairline resolving `separatorColor` on appearance changes without CPU rasterization.
@MainActor
final class HairlineView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    override var wantsUpdateLayer: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 1 / (window?.backingScaleFactor ?? 2))
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        invalidateIntrinsicContentSize()
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.separatorColor.cgColor
        }
    }
}

/// Layer-backed rounded well grouping related controls (e.g. BPM Sync) with zero CoreGraphics backing store.
@MainActor
final class ControlWellView: NSView {
    var isActive: Bool = false {
        didSet { if isActive != oldValue { needsDisplay = true } }
    }
    var onScrollWheel: ((NSEvent) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func scrollWheel(with event: NSEvent) {
        if let onScrollWheel { onScrollWheel(event) } else { super.scrollWheel(with: event) }
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.cornerRadius = 7
            layer?.backgroundColor = (isActive ? PanelStyle.activeFill : NSColor.labelColor.withAlphaComponent(0.08)).cgColor
        }
    }
}

/// Shared GPU-composited timeline scrubbing base for `WaveformView` and `PianoRollView`.
/// Keeps trough, hover hairline, and playhead indicator in `CALayer` sublayers so 30 Hz playhead
/// ticks and 120 Hz hover motion update layer geometry with zero CPU rasterization.
@MainActor
public class TimelineScrubView: NSView {
    public var progress: Double = 0 {
        didSet {
            let clamped = min(max(progress, 0), 1)
            progress = clamped
            if clamped != oldValue { updatePlayheadAndSelection() }
        }
    }

    public var isPlaying: Bool = false {
        didSet {
            if isPlaying != oldValue {
                updatePlayheadAndSelection()
                needsDisplay = true
            }
        }
    }

    public var onSeek: ((Double) -> Void)?

    let bgLayer = CALayer()
    let hoverLineLayer = CALayer()
    let playheadLayer = CALayer()

    private var hoverX: CGFloat?
    private var trackingArea: NSTrackingArea?
    private var lastLayoutSize: CGSize = .zero

    /// Unified scrub & draw coordinate frame (2pt trough + 5pt inner margin = 7pt X, 6pt Y).
    var troughRect: CGRect { bounds.insetBy(dx: 2, dy: 2) }
    var timelineRect: CGRect { bounds.insetBy(dx: 7, dy: 6) }
    var hasSeekableContent: Bool { false }
    var troughBackgroundAlpha: CGFloat { 0.05 }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupBaseLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupBaseLayers()
    }

    public override var wantsUpdateLayer: Bool { true }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setupBaseLayers() {
        wantsLayer = true
        guard let root = layer else { return }
        bgLayer.cornerRadius = 6
        hoverLineLayer.isHidden = true
        playheadLayer.isHidden = true
        root.addSublayer(bgLayer)
        root.addSublayer(hoverLineLayer)
        root.addSublayer(playheadLayer)
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public override func mouseMoved(with event: NSEvent) {
        guard hasSeekableContent else { return }
        hoverX = convert(event.locationInWindow, from: nil).x
        CATransaction.withoutActions { updateHoverLineGeometry() }
    }

    public override func mouseExited(with event: NSEvent) {
        hoverX = nil
        CATransaction.withoutActions { updateHoverLineGeometry() }
    }

    public override func mouseDown(with event: NSEvent) { seek(with: event) }
    public override func mouseDragged(with event: NSEvent) { seek(with: event) }

    private func seek(with event: NSEvent) {
        let timeline = timelineRect
        guard timeline.width > 1, hasSeekableContent else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let norm = Double(min(max((pt.x - timeline.minX) / timeline.width, 0), 1))
        progress = norm
        hoverX = pt.x
        CATransaction.withoutActions { updateHoverLineGeometry() }
        onSeek?(norm)
    }

    public override func layout() {
        super.layout()
        let size = bounds.size
        guard size != lastLayoutSize else { return }
        lastLayoutSize = size
        CATransaction.withoutActions {
            let rect = troughRect
            bgLayer.frame = (rect.width > 4 && rect.height > 4) ? rect : .zero
            layoutContentLayers()
            updateHoverLineGeometry()
            updatePlayheadGeometry()
        }
    }

    public override func updateLayer() {
        CATransaction.withoutActions {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                bgLayer.backgroundColor = NSColor.labelColor.withAlphaComponent(troughBackgroundAlpha).cgColor
                hoverLineLayer.backgroundColor = NSColor.labelColor.withAlphaComponent(0.28).cgColor
                playheadLayer.backgroundColor = NSColor.controlAccentColor.cgColor
                updateContentColors()
            }
        }
    }

    func layoutContentLayers() {}
    func updateContentColors() {}
    func updatePlayheadContent(playheadX: CGFloat, drawRect: CGRect) {}

    func updatePlayheadAndSelection() {
        CATransaction.withoutActions { updatePlayheadGeometry() }
    }

    private func updateHoverLineGeometry() {
        let drawRect = timelineRect
        let rect = troughRect
        if let hoverX, hasSeekableContent, hoverX >= drawRect.minX, hoverX <= drawRect.maxX, rect.height > 4 {
            hoverLineLayer.isHidden = false
            hoverLineLayer.frame = CGRect(x: hoverX - 0.5, y: rect.minY + 2, width: 1.0, height: rect.height - 4)
        } else {
            hoverLineLayer.isHidden = true
        }
    }

    private func updatePlayheadGeometry() {
        let drawRect = timelineRect
        let rect = troughRect
        guard hasSeekableContent, drawRect.width > 1, rect.height > 4 else {
            playheadLayer.isHidden = true
            updatePlayheadContent(playheadX: drawRect.minX, drawRect: drawRect)
            return
        }
        let clamped = CGFloat(min(max(progress, 0), 1))
        let playheadX = drawRect.minX + drawRect.width * clamped
        if isPlaying || progress > 0.001 {
            playheadLayer.isHidden = false
            playheadLayer.frame = CGRect(x: playheadX - 0.75, y: rect.minY + 1, width: 1.5, height: rect.height - 2)
        } else {
            playheadLayer.isHidden = true
        }
        updatePlayheadContent(playheadX: playheadX, drawRect: drawRect)
    }
}
