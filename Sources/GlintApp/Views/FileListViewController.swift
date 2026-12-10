import AppKit
import GlintCore

@MainActor
private final class FileListTableView: NSTableView {
    var onPointerMovedScreenPoint: ((NSPoint) -> Void)?
    var onPointerExited: (() -> Void)?

    private var hoverTrackingArea: NSTrackingArea?


    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onPointerMovedScreenPoint?(window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onPointerExited?()
    }
}

/// AppKit help tags share a hover session across nearby views. For file rows only, use a
/// mouse-transparent child window so we can cancel the tag synchronously and re-arm per row.
@MainActor
private final class FileRowToolTipPanel: NSPanel {
    private let label = NSTextField(wrappingLabelWithString: "")

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        label.font = .toolTipsFont(ofSize: 0)
        label.lineBreakMode = .byCharWrapping
        label.setAccessibilityElement(false) // The file cell already exposes the filename.

        let box = NSBox()
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.borderWidth = 1
        box.borderColor = .separatorColor
        box.fillColor = .controlBackgroundColor
        box.cornerRadius = 5
        box.contentViewMargins = .zero
        box.contentView?.addSubview(label)
        contentView = box
    }

    func show(_ text: String, at point: NSPoint, in window: NSWindow) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? window.screen else { return }
        let workArea = screen.visibleFrame.insetBy(dx: 4, dy: 4)
        let naturalWidth = (text as NSString).size(withAttributes: [.font: NSFont.toolTipsFont(ofSize: 0)]).width
        let textWidth = min(ceil(naturalWidth) + 4, workArea.width - 12)
        label.stringValue = text
        let textHeight = ceil(label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: textWidth, height: workArea.height)).height ?? 14)
        let size = NSSize(width: textWidth + 12, height: textHeight + 6)
        let x = max(workArea.minX, min(point.x + 10, workArea.maxX - size.width))
        let below = point.y - 18 - size.height
        let y = below >= workArea.minY ? below : min(point.y + 8, workArea.maxY - size.height)

        appearance = window.effectiveAppearance
        level = window.level
        setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: false)
        label.frame = NSRect(x: 6, y: 3, width: textWidth, height: textHeight)
        window.addChildWindow(self, ordered: .above)
    }
}

/// Shared metrics so rows, columns and the preview strip line up on one grid.
enum FileListMetrics {
    static let minimumPaneWidth: CGFloat = 400  // Preserve usable name space with width-adaptive metadata.
    static let rowInset: CGFloat = 10           // highlight inset from the list edges
    static let contentInset: CGFloat = 0       // native inset style supplies horizontal content padding
    static let singleLineRowHeight: CGFloat = 24
    static let twoLineRowHeight: CGFloat = 36
    static let bpmColumnWidth: CGFloat = 48
    static let keyColumnWidth: CGFloat = 55
    static let lengthColumnWidth: CGFloat = 52
    static let columnGap: CGFloat = 8
    @MainActor static let nameFont = NSFont.systemFont(ofSize: 13, weight: .regular)
    @MainActor static let symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
    static let iconSize: CGFloat = 16

    static func highlightRect(in bounds: NSRect) -> NSRect {
        bounds.insetBy(dx: rowInset, dy: 1)
    }

    static func highlightPath(in bounds: NSRect) -> NSBezierPath {
        NSBezierPath(roundedRect: highlightRect(in: bounds), xRadius: 8, yRadius: 8)
    }
}

/// Width-only breakpoints; never depend on metadata arrival, hover or selection.
private enum FileColumnLayout {
    case compact, medium, full

    init(width: CGFloat) {
        // Leave room for both ends of the name even with native inset padding and a similarity meter.
        // At the ordinary split Length yields to the name; only very narrow panes drop Key.
        self = width < 350 ? .compact : (width < 600 ? .medium : .full)
    }

    var showsKey: Bool { self != .compact }
    var showsLength: Bool { self == .full }
}

/// Single source of truth for horizontal column coordinates shared by `FileColumnGuideView` and `FileRowCellView`.
private struct FileColumnGeometry: Equatable {
    let layout: FileColumnLayout
    let iconX: CGFloat
    let nameX: CGFloat
    let meterX: CGFloat
    let bpmX: CGFloat
    let keyX: CGFloat
    let lengthX: CGFloat
    let keyWidth: CGFloat
    let lengthWidth: CGFloat

    init(rect: CGRect, tableWidth: CGFloat) {
        let layout = FileColumnLayout(width: tableWidth)
        self.layout = layout
        let inset = FileListMetrics.contentInset
        let gap = FileListMetrics.columnGap
        let lengthW = layout.showsLength ? FileListMetrics.lengthColumnWidth : 0
        let keyW = layout.showsKey ? FileListMetrics.keyColumnWidth : 0
        let lengthGap = layout.showsLength ? gap : 0
        let keyGap = layout.showsKey ? gap : 0

        self.lengthWidth = lengthW
        self.keyWidth = keyW
        self.lengthX = rect.maxX - inset - lengthW
        self.keyX = self.lengthX - lengthGap - keyW
        self.bpmX = self.keyX - keyGap - FileListMetrics.bpmColumnWidth
        self.meterX = self.bpmX - 6 - 18
        self.iconX = rect.minX + inset
        self.nameX = self.iconX + FileListMetrics.iconSize + 8
    }

    func nameMaxX(hasSimilarityMeter: Bool) -> CGFloat {
        hasSimilarityMeter ? (meterX - 8) : (bpmX - 10)
    }

    var subtitleMaxX: CGFloat { bpmX - 10 }
}

/// Static column labels above the native, full-row drag target.
@MainActor
private final class FileColumnGuideView: NSView {
    weak var tableView: NSTableView?
    override var isFlipped: Bool { true }

    private var lastColumnWidth: CGFloat = -1
    private var nativeCellInset: CGFloat = 6

    func updateColumns() {
        guard let tableView else { return }
        let width = tableView.bounds.width
        guard width != lastColumnWidth else { return }
        lastColumnWidth = width
        let column = tableView.rect(ofColumn: 0)
        let cell = tableView.frameOfCell(atColumn: 0, row: 0)
        if cell.width > 0 { nativeCellInset = (column.width - cell.width) / 2 }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let tableView, !tableView.tableColumns.isEmpty else { return }
        // Follow native cell padding as well as the native scrollbar gutter. Retain the measured
        // padding while empty so a zero-result search never moves the column labels.
        let rect = convert(tableView.rect(ofColumn: 0).insetBy(dx: nativeCellInset, dy: 0), from: tableView)
        let geo = FileColumnGeometry(rect: rect, tableWidth: tableView.bounds.width)
        let font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]

        func draw(_ title: String, at x: CGFloat, alignment: NSTextAlignment = .left) {
            let text = title as NSString
            let size = text.size(withAttributes: attributes)
            let textX = switch alignment {
            case .center: x - size.width / 2
            case .right: x - size.width
            default: x
            }
            text.draw(at: NSPoint(x: textX, y: (bounds.midY - size.height / 2).rounded()), withAttributes: attributes)
        }

        draw("Name", at: geo.nameX)
        draw("BPM", at: geo.bpmX + FileListMetrics.bpmColumnWidth / 2, alignment: .center)
        if geo.layout.showsKey { draw("Key", at: geo.keyX + geo.keyWidth / 2, alignment: .center) }
        if geo.layout.showsLength { draw("Length", at: geo.lengthX + geo.lengthWidth, alignment: .right) }
    }
}
/// Native inset selection/context chrome; semantic hover and audition fills stay independent.
/// - Selection: AppKit's standard (un)emphasized rounded inset selection
/// - Auditioning: soft accent wash, distinct from solid selection
/// - Hover: neutral system fill marking the row the pointer will audition / drag
@MainActor
private final class FileRowView: NSTableRowView {
    var isHoveredRow = false {
        didSet { if isHoveredRow != oldValue { needsDisplay = true } }
    }
    var isAuditioningRow = false {
        didSet { if isAuditioningRow != oldValue { needsDisplay = true } }
    }

    private func highlightPath() -> NSBezierPath {
        FileListMetrics.highlightPath(in: bounds)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard !isSelected else { return }
        if isAuditioningRow {
            NSColor.controlAccentColor.withAlphaComponent(0.16).setFill()
            highlightPath().fill()
        } else if isHoveredRow {
            NSColor.quaternaryLabelColor.setFill()
            highlightPath().fill()
        }
    }

}

/// Subtle 5-bar non-probabilistic acoustic proximity indicator shown only in Similar Search results.
@MainActor
private final class SimilarityMeterView: NSView {
    var tier: Int = 0 {
        didSet {
            if tier != oldValue { needsDisplay = true }
        }
    }
    var isSelectedStyle: Bool = false {
        didSet {
            if isSelectedStyle != oldValue { needsDisplay = true }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard tier > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let barCount = 5
        let barW: CGFloat = 2.0
        let gap: CGFloat = 1.5
        let totalW = CGFloat(barCount) * barW + CGFloat(barCount - 1) * gap
        let startX = (bounds.width - totalW) * 0.5
        let baseY = (bounds.height - 10) * 0.5

        let activeColor = (isSelectedStyle ? NSColor.alternateSelectedControlTextColor : NSColor.controlAccentColor).cgColor
        let inactiveColor = (isSelectedStyle ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.3) : NSColor.quaternaryLabelColor).cgColor

        for i in 0..<barCount {
            let h = 3.5 + CGFloat(i) * 1.6
            let x = startX + CGFloat(i) * (barW + gap)
            let rect = CGRect(x: x, y: baseY, width: barW, height: h)
            ctx.setFillColor(i < tier ? activeColor : inactiveColor)
            let path = CGPath(roundedRect: rect, cornerWidth: 1, cornerHeight: 1, transform: nil)
            ctx.addPath(path)
            ctx.fillPath()
        }
    }
}

/// Reusable file row using deterministic frame layout (0 AutoLayout constraints per cell)
/// and shared `FileColumnGeometry`. Metadata columns adapt only at width breakpoints, never as values arrive.
/// Middle truncation preserves both the pack/sample prefix and the variation/extension suffix.
/// The inspector and lazy accessibility label expose full values.
@MainActor
private final class FileRowCellView: NSTableCellView {
    weak var tableView: NSTableView?
    private let iconImageView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let similarityMeter = SimilarityMeterView()
    private let bpmLabel = NSTextField(labelWithString: "")
    private let keyLabel = NSTextField(labelWithString: "")
    private let lengthLabel = NSTextField(labelWithString: "")

    // Cached static state from `configure(...)` so hover/selection/audition/BPM-scrub updates touch colors only.
    private var cachedIsDirectory = false
    private var cachedCategory: MusicFileCategory = .other
    private var cachedBPMText: String?
    private var cachedIsBPMAdapted = false
    private var cachedIsEstimatedBPM = false
    private var cachedKeyText: String?
    private var cachedIsRootPitchOnly = false
    private var cachedLengthText: String?
    private var cachedHasSimilarityTier = false
    private var isAuditioning = false
    private var lastAppliedSignature: Int?

    private static let regularNameFont = FileListMetrics.nameFont
    private static let subtitleFont = NSFont.systemFont(ofSize: 11, weight: .regular)
    private static let metaFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)

    private struct LineMetrics {
        let nameHeight: CGFloat
        let subtitleHeight: CGFloat
        let metaHeight: CGFloat
        let metaBaselineDelta: CGFloat
    }

    private static var cachedLineMetrics: LineMetrics?
    private static var lineMetrics: LineMetrics {
        if let cached = cachedLineMetrics { return cached }
        let n = measureLine(regularNameFont)
        let s = measureLine(subtitleFont)
        let m = measureLine(metaFont)
        let delta = ((n.height - n.baselineFromBottom) - (m.height - m.baselineFromBottom)).rounded()
        let metrics = LineMetrics(nameHeight: n.height, subtitleHeight: s.height, metaHeight: m.height, metaBaselineDelta: delta)
        cachedLineMetrics = metrics
        return metrics
    }

    private static func measureLine(_ font: NSFont) -> (height: CGFloat, baselineFromBottom: CGFloat) {
        let f = NSTextField(labelWithString: "Ag0")
        f.font = font
        let size = f.intrinsicContentSize
        return (ceil(size.height), f.lastBaselineOffsetFromBottom)
    }

    private static func cachedSymbol(_ name: String) -> NSImage? {
        SymbolCache.image(named: name, pointSize: 12, weight: .regular)
    }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { if backgroundStyle != oldValue { applyColors() } }
    }

    private func setup() {
        iconImageView.imageScaling = .scaleNone
        iconImageView.setAccessibilityElement(false)
        addSubview(iconImageView)

        nameLabel.font = Self.regularNameFont
        nameLabel.lineBreakMode = .byTruncatingMiddle
        addSubview(nameLabel)
        self.textField = nameLabel

        subtitleLabel.font = Self.subtitleFont
        subtitleLabel.lineBreakMode = .byTruncatingHead
        subtitleLabel.isHidden = true
        addSubview(subtitleLabel)

        similarityMeter.isHidden = true
        addSubview(similarityMeter)

        for (label, alignment) in [(bpmLabel, NSTextAlignment.center), (keyLabel, .center), (lengthLabel, .right)] {
            label.font = Self.metaFont
            label.alignment = alignment
            label.lineBreakMode = .byClipping
            addSubview(label)
        }
    }

    override func layout() {
        super.layout()
        applyFrameLayout()
    }

    private func applyFrameLayout() {
        guard bounds.width > 0 else { return }
        let tableWidth = tableView?.bounds.width ?? bounds.width
        let geo = FileColumnGeometry(rect: bounds, tableWidth: tableWidth)
        let metrics = Self.lineMetrics

        let twoLine = !subtitleLabel.isHidden
        let nameY: CGFloat = twoLine ? 3 : ((bounds.height - metrics.nameHeight) * 0.5).rounded()
        let iconY = (nameY + (metrics.nameHeight - FileListMetrics.iconSize) * 0.5).rounded()
        let meterY = (nameY + (metrics.nameHeight - 14) * 0.5).rounded()
        let metaY = nameY + metrics.metaBaselineDelta

        iconImageView.frame = CGRect(x: geo.iconX, y: iconY, width: FileListMetrics.iconSize, height: FileListMetrics.iconSize)

        let nameMaxX = geo.nameMaxX(hasSimilarityMeter: cachedHasSimilarityTier)
        nameLabel.frame = CGRect(x: geo.nameX, y: nameY, width: max(0, nameMaxX - geo.nameX), height: metrics.nameHeight)

        if twoLine {
            subtitleLabel.frame = CGRect(
                x: geo.nameX,
                y: nameY + metrics.nameHeight,
                width: max(0, geo.subtitleMaxX - geo.nameX),
                height: metrics.subtitleHeight
            )
        }

        if cachedHasSimilarityTier {
            similarityMeter.frame = CGRect(x: geo.meterX, y: meterY, width: 18, height: 14)
        }

        bpmLabel.frame = CGRect(x: geo.bpmX, y: metaY, width: FileListMetrics.bpmColumnWidth, height: metrics.metaHeight)

        keyLabel.isHidden = !geo.layout.showsKey
        keyLabel.frame = CGRect(x: geo.keyX, y: metaY, width: geo.keyWidth, height: metrics.metaHeight)

        lengthLabel.isHidden = !geo.layout.showsLength
        lengthLabel.frame = CGRect(x: geo.lengthX, y: metaY, width: geo.lengthWidth, height: metrics.metaHeight)
    }

    override func accessibilityLabel() -> String? {
        var a11y = nameLabel.stringValue
        if let b = cachedBPMText {
            a11y += ", \(cachedIsEstimatedBPM ? "~" : "")\(b) BPM"
        }
        if let k = cachedKeyText {
            a11y += cachedIsRootPitchOnly ? ", ♪\(k)" : ", \(k)"
        }
        if let l = cachedLengthText { a11y += ", \(l)" }
        return a11y
    }

    override func accessibilityValue() -> Any? {
        isAuditioning ? "Auditioning" : nil
    }

    func configure(
        entry: FileEntry,
        mode: FileListDisplayMode,
        tempoConfig: TempoAdaptationConfig,
        isAuditioning: Bool
    ) {
        nameLabel.stringValue = entry.name

        var layoutChanged = false
        if mode.showsParentPath {
            if mode.showsUsageInSubtitle, let usage = entry.usageStats, usage.useCount > 0 {
                let rel = DisplayFormatters.relativeString(since: usage.lastUsedAt)
                subtitleLabel.stringValue = "\(usage.useCount)× · \(rel) · \(entry.displayParentPath)"
            } else {
                subtitleLabel.stringValue = entry.displayParentPath
            }
            if subtitleLabel.isHidden {
                subtitleLabel.isHidden = false
                layoutChanged = true
            }
        } else if !subtitleLabel.isHidden {
            subtitleLabel.isHidden = true
            layoutChanged = true
        }

        // Similarity visual meter (Similar Mode only) — sits left of the fixed columns.
        if let tier = entry.similarityTier, tier > 0 {
            similarityMeter.tier = tier
            if similarityMeter.isHidden {
                similarityMeter.isHidden = false
                layoutChanged = true
            }
            cachedHasSimilarityTier = true
        } else {
            similarityMeter.tier = 0
            if !similarityMeter.isHidden {
                similarityMeter.isHidden = true
                layoutChanged = true
            }
            cachedHasSimilarityTier = false
        }

        cachedIsDirectory = entry.isDirectory
        cachedCategory = entry.category
        cachedBPMText = nil
        cachedIsBPMAdapted = false
        cachedIsEstimatedBPM = false
        cachedKeyText = nil
        cachedIsRootPitchOnly = false
        cachedLengthText = nil

        if !entry.isDirectory {
            cachedBPMText = entry.metadata?.compactBPMText
            cachedIsEstimatedBPM = entry.metadata?.bpmSource == .analyzed && (entry.metadata?.bpm ?? 0) > 0
            if entry.isPreviewableMIDI, let sourceBPM = entry.metadata?.midiPreviewBPM {
                // Show the implicit tempo if there was no display metadata. Do not index it as a tag.
                cachedBPMText = cachedBPMText ?? TempoAdaptationConfig.formatBPM(sourceBPM)
            }
            cachedIsBPMAdapted = TempoAdaptationPolicy.isAdapted(entry: entry, metadata: entry.metadata, config: tempoConfig)
            // Prefer a musical key; otherwise show the single-note root pitch (including its octave).
            cachedKeyText = entry.metadata?.compactKeyText ?? entry.metadata?.rootNote?.displayName
            cachedIsRootPitchOnly = entry.metadata?.musicalKey == nil
            if let durText = entry.metadata?.compactDurationText {
                cachedLengthText = durText
            } else if entry.fileSize > 0 {
                cachedLengthText = DisplayFormatters.string(fromFileBytes: entry.fileSize)
            }
        }

        bpmLabel.stringValue = cachedBPMText ?? ""
        keyLabel.stringValue = cachedKeyText ?? ""
        lengthLabel.stringValue = cachedLengthText ?? ""

        if layoutChanged || bounds.width > 0 {
            applyFrameLayout()
        }

        self.isAuditioning = isAuditioning
        lastAppliedSignature = nil
        applyColors()
    }

    /// Lightweight update when Target BPM or BPM Sync changes: re-evaluates adaptation only and
    /// mutates `bpmLabel.textColor` only if the row's adapted state actually flipped.
    func updateTempoConfig(entry: FileEntry, tempoConfig: TempoAdaptationConfig) {
        guard !cachedIsDirectory, cachedBPMText != nil else { return }
        let adapted = TempoAdaptationPolicy.isAdapted(entry: entry, metadata: entry.metadata, config: tempoConfig)
        guard adapted != cachedIsBPMAdapted else { return }
        cachedIsBPMAdapted = adapted
        let selected = backgroundStyle == .emphasized
        let primary: NSColor = selected ? .alternateSelectedControlTextColor : .labelColor
        let accent: NSColor = selected ? .alternateSelectedControlTextColor : .controlAccentColor
        bpmLabel.textColor = adapted ? accent : primary
    }

    /// Lightweight visual update for audition transitions without re-parsing policy, symbols, or layout.
    func setAuditioning(_ auditioning: Bool) {
        guard auditioning != isAuditioning else { return }
        isAuditioning = auditioning
        applyColors()
    }

    private func applyColors() {
        let selected = backgroundStyle == .emphasized
        let signature = (selected ? 1 : 0) | (isAuditioning ? 2 : 0)
        guard signature != lastAppliedSignature else { return }
        lastAppliedSignature = signature

        let primary: NSColor = selected ? .alternateSelectedControlTextColor : .labelColor
        let secondary: NSColor = selected ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.78) : .secondaryLabelColor
        let accent: NSColor = selected ? .alternateSelectedControlTextColor : .controlAccentColor

        // Leading glyph doubles as the audition indicator (speaker replaces the category glyph in place).
        if isAuditioning && !cachedIsDirectory {
            iconImageView.image = Self.cachedSymbol("speaker.wave.2.fill")
            iconImageView.contentTintColor = accent
        } else {
            iconImageView.image = Self.cachedSymbol(cachedIsDirectory ? "folder.fill" : cachedCategory.symbolName)
            iconImageView.contentTintColor = selected ? primary : Self.categoryTint(cachedCategory, isDirectory: cachedIsDirectory)
        }

        nameLabel.textColor = primary
        subtitleLabel.textColor = secondary
        similarityMeter.isSelectedStyle = selected && cachedHasSimilarityTier
        bpmLabel.textColor = cachedIsBPMAdapted ? accent : primary
        keyLabel.textColor = primary
        lengthLabel.textColor = primary
    }

    private static func categoryTint(_ category: MusicFileCategory, isDirectory: Bool) -> NSColor {
        if isDirectory { return .secondaryLabelColor }
        switch category {
        case .audio: return .secondaryLabelColor
        case .midi: return .systemPurple
        case .impulseResponse: return .systemTeal
        case .sampler: return .systemOrange
        case .preset: return .systemPink
        case .other: return .tertiaryLabelColor
        }
    }
}

public enum FileListDisplayMode: Equatable, Sendable {
    case folder
    case search
    case similar
    case history

    var showsParentPath: Bool { self != .folder }
    var showsUsageInSubtitle: Bool { self == .history }
    var isHistory: Bool { self == .history }
}

/// Primary file list implementing:
/// - Zero-delay hover auditioning strictly decoupled from file selection
/// - Distinct Selected (solid system selection) / Auditioning (accent wash + speaker glyph) / Hovered (neutral fill) states
/// - Width-adaptive, stable-position comparative metadata columns (BPM, Key/Root, Length, Similarity gauge) with in-place non-disruptive updates
/// - Row-wide native multi-file Drag & Drop with instant 0ms panel hide, original file URLs, and accepted-drop tracking
@MainActor
public final class FileListViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let scrollView = SystemScrollView()
    private let tableView = FileListTableView()
    private let columnGuide = FileColumnGuideView()
    private let emptyStateLabel = NSTextField(wrappingLabelWithString: "")

    private var entries: [FileEntry] = []
    private var rowIndexByPath: [String: Int] = [:]
    private var displayMode: FileListDisplayMode = .folder
    private var tempoConfig: TempoAdaptationConfig = TempoAdaptationConfig()
    private var hoveredFileID: String?
    private var auditioningFilePath: String?
    private var isProgrammaticSelection = false
    private var scrollObserver: NSObjectProtocol?
    private var activeDraggedEntries: [FileEntry] = []
    private var rowToolTipPath: String?
    private var rowToolTipTimer: Timer?
    private var rowToolTipPanel: FileRowToolTipPanel?

    public var onSelectionChanged: (([FileEntry]) -> Void)?
    public var onDoubleClickEntry: ((FileEntry) -> Void)?
    public var onPointerMoved: ((CGPoint, FileEntry?) -> Void)?
    public var onPointerExited: (() -> Void)?
    public var onScrollOrReload: ((FileEntry?) -> Void)?
    public var onDragBegan: (() -> Void)?
    /// Reports whether the drop was accepted and which source entries were dragged.
    public var onDragEnded: ((Bool, [FileEntry]) -> Void)?
    public var onRequestPlay: ((FileEntry) -> Void)?
    public var onRequestFindSimilar: ((FileEntry) -> Void)?
    public var onRequestInspectMetadata: ((FileEntry, NSView) -> Void)?
    public var onRequestRemoveFromHistory: ((FileEntry) -> Void)?

    public var currentEntries: [FileEntry] { entries }

    public func containsPath(_ path: String) -> Bool {
        rowIndexByPath[path] != nil
    }

    public func metadata(forPath path: String) -> FileMetadataRecord? {
        guard let idx = rowIndexByPath[path], idx < entries.count else { return nil }
        return entries[idx].metadata
    }

    public var selectedEntries: [FileEntry] {
        tableView.selectedRowIndexes.compactMap { idx in
            (idx >= 0 && idx < entries.count) ? entries[idx] : nil
        }
    }

    public var primarySelectedEntry: FileEntry? {
        let row = tableView.selectedRow
        guard row >= 0, row < entries.count else { return nil }
        return entries[row]
    }

    public var scrollOffset: Double {
        get { Double(scrollView.contentView.bounds.origin.y + scrollView.contentInsets.top) }
        set {
            let clip = scrollView.contentView
            var proposed = clip.bounds
            proposed.origin = NSPoint(x: 0, y: max(0, newValue) - scrollView.contentInsets.top)
            let origin = clip.constrainBoundsRect(proposed).origin
            guard origin != clip.bounds.origin else { return }
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
        }
    }

    public var isTableFirstResponder: Bool {
        view.window?.firstResponder === tableView
    }

    public func focusTable() {
        view.window?.makeFirstResponder(tableView)
    }

    public override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("FileColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.style = .inset
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.rowHeight = FileListMetrics.singleLineRowHeight
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.usesAutomaticRowHeights = false
        tableView.selectionHighlightStyle = .regular
        tableView.focusRingType = .none
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(handleDoubleClick)
        tableView.setAccessibilityLabel("Samples and files")

        // Native Finder-compatible copy/generic drag out to any DAW; never allow move/delete of user files!
        tableView.setDraggingSourceOperationMask([.copy, .generic], forLocal: false)
        tableView.setDraggingSourceOperationMask([], forLocal: true)

        tableView.onPointerMovedScreenPoint = { [weak self] screenPoint in
            guard let self else { return }
            let entry = self.entryAtScreenPoint(screenPoint)
            self.updateHoveredVisual(newID: entry?.id)
            self.onPointerMoved?(screenPoint, entry)
            self.trackRowToolTip(for: entry?.path)
        }
        tableView.onPointerExited = { [weak self] in
            guard let self else { return }
            self.dismissRowToolTip()
            self.updateHoveredVisual(newID: nil)
            self.onPointerExited?()
        }

        let contextMenu = NSMenu()
        contextMenu.delegate = self
        tableView.menu = contextMenu

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 4, right: 0)
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.onWillScrollWheel = { [weak self] in self?.dismissRowToolTip() }

        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.dismissRowToolTip()
                self.columnGuide.updateColumns()
                let entry = self.fileUnderCurrentCursor()
                self.updateHoveredVisual(newID: entry?.id)
                self.onScrollOrReload?(entry)
            }
        }

        emptyStateLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyStateLabel.font = .systemFont(ofSize: 13, weight: .regular)
        emptyStateLabel.textColor = .secondaryLabelColor
        emptyStateLabel.alignment = .center
        emptyStateLabel.isHidden = true

        columnGuide.translatesAutoresizingMaskIntoConstraints = false
        columnGuide.tableView = tableView
        columnGuide.setAccessibilityElement(false)
        root.addSubview(scrollView)
        root.addSubview(columnGuide)
        root.addSubview(emptyStateLabel)

        NSLayoutConstraint.activate([
            columnGuide.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            columnGuide.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            columnGuide.topAnchor.constraint(equalTo: root.topAnchor),
            columnGuide.heightAnchor.constraint(equalToConstant: 22),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: columnGuide.bottomAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            emptyStateLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            emptyStateLabel.centerYAnchor.constraint(equalTo: root.centerYAnchor, constant: -8),
            emptyStateLabel.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 28),
            emptyStateLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -28)
        ])

        self.view = root
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        columnGuide.updateColumns()
    }

    isolated deinit {
        rowToolTipTimer?.invalidate()
        rowToolTipPanel?.orderOut(nil)
        if let scrollObserver {
            NotificationCenter.default.removeObserver(scrollObserver)
        }
    }

    public func setEntries(
        _ newEntries: [FileEntry],
        mode: FileListDisplayMode,
        emptyMessage: String = "No files in this folder",
        restoreSelectedPaths: [String]? = nil,
        restoreScrollOffset: Double? = nil
    ) {
        #if GLINT_UI_TEST_HOOKS
        UITestHooks.shared.listReplacements += 1
        #endif
        dismissRowToolTip()
        let requestedOffset = restoreScrollOffset ?? scrollOffset
        self.entries = newEntries
        self.rowIndexByPath.removeAll(keepingCapacity: true)
        self.rowIndexByPath.reserveCapacity(newEntries.count)
        for (idx, e) in newEntries.enumerated() {
            self.rowIndexByPath[e.path] = idx
        }
        self.displayMode = mode
        tableView.rowHeight = mode.showsParentPath ? FileListMetrics.twoLineRowHeight : FileListMetrics.singleLineRowHeight
        tableView.reloadData()

        emptyStateLabel.stringValue = emptyMessage
        emptyStateLabel.isHidden = !newEntries.isEmpty

        if let restoreSelectedPaths, !restoreSelectedPaths.isEmpty {
            var indexes = IndexSet()
            for p in restoreSelectedPaths {
                if let idx = rowIndexByPath[p] {
                    indexes.insert(idx)
                }
            }
            if !indexes.isEmpty {
                isProgrammaticSelection = true
                tableView.selectRowIndexes(indexes, byExtendingSelection: false)
                isProgrammaticSelection = false
            }
        }

        // Commit the new table and viewport geometry before restoring the logical offset.
        // Do this on list replacement, not during live scrolling (AppKit owns rubber-banding).
        view.layoutSubtreeIfNeeded()
        scrollOffset = requestedOffset

        let underCursor = fileUnderCurrentCursor()
        updateHoveredVisual(newID: underCursor?.id)
        onScrollOrReload?(underCursor)
    }

    /// Updates metadata for currently displayed rows strictly in-place without reordering or calling `reloadData()`,
    /// ensuring background analysis never causes row jumps that disrupt hover auditioning or D&D.
    public func updateMetadataInPlace(_ updates: [String: FileMetadataRecord]) {
        guard !updates.isEmpty, !entries.isEmpty else { return }
        var rowsToRefresh = IndexSet()
        for (path, updatedMeta) in updates {
            if let idx = rowIndexByPath[path], idx < entries.count, updatedMeta.matchesFile(entries[idx]), entries[idx].metadata != updatedMeta {
                entries[idx].metadata = updatedMeta
                rowsToRefresh.insert(idx)
            }
        }
        if !rowsToRefresh.isEmpty {
            if let path = rowToolTipPath, let row = rowIndexByPath[path], rowsToRefresh.contains(row) {
                dismissRowToolTip()
            }
            refreshVisibleCells(for: rowsToRefresh)
        }
    }

    public func clearMetadataInPlace(_ paths: Set<String>) {
        guard !paths.isEmpty, !entries.isEmpty else { return }
        var rowsToRefresh = IndexSet()
        for path in paths {
            if let idx = rowIndexByPath[path], idx < entries.count, entries[idx].metadata != nil {
                entries[idx].metadata = nil
                rowsToRefresh.insert(idx)
            }
        }
        if !rowsToRefresh.isEmpty {
            if let path = rowToolTipPath, let row = rowIndexByPath[path], rowsToRefresh.contains(row) {
                dismissRowToolTip()
            }
            refreshVisibleCells(for: rowsToRefresh)
        }
    }

    public func setTempoConfig(_ config: TempoAdaptationConfig) {
        guard tempoConfig != config else { return }
        tempoConfig = config
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.length > 0 else { return }
        let upper = min(visible.location + visible.length, entries.count)
        for row in visible.location..<upper {
            if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? FileRowCellView {
                cell.updateTempoConfig(entry: entries[row], tempoConfig: config)
            }
        }
    }

    public func setAuditioningFilePath(_ path: String?) {
        guard auditioningFilePath != path else { return }
        let oldPath = auditioningFilePath
        auditioningFilePath = path

        var rowsToRefresh = IndexSet()
        if let oldPath, let idx = rowIndexByPath[oldPath] {
            rowsToRefresh.insert(idx)
        }
        if let path, let idx = rowIndexByPath[path] {
            rowsToRefresh.insert(idx)
        }
        if !rowsToRefresh.isEmpty {
            refreshInteractionStateForVisibleCells(for: rowsToRefresh)
        }
    }

    public func moveSelection(by delta: Int) -> Bool {
        guard !entries.isEmpty else { return false }
        let current = tableView.selectedRow
        let target: Int
        if current < 0 {
            target = delta > 0 ? 0 : entries.count - 1
        } else {
            target = min(max(current + delta, 0), entries.count - 1)
        }
        tableView.selectRowIndexes(IndexSet(integer: target), byExtendingSelection: false)
        tableView.scrollRowToVisible(target)
        return true
    }

    /// The show-time seed must hit-test even during the panel's initial alpha=0 fade-in.
    public func fileUnderCurrentCursor(includingPresentationFade: Bool = false) -> FileEntry? {
        entryAtScreenPoint(NSEvent.mouseLocation, includingPresentationFade: includingPresentationFade)
    }

    private func entryAtScreenPoint(_ screenPoint: NSPoint, includingPresentationFade: Bool = false) -> FileEntry? {
        guard let window = view.window, window.isVisible,
              includingPresentationFade || window.alphaValue > 0.01 else { return nil }
        let winPt = window.convertPoint(fromScreen: screenPoint)
        let clipPt = scrollView.contentView.convert(winPt, from: nil)
        guard scrollView.contentView.bounds.contains(clipPt) else { return nil }
        let tablePt = tableView.convert(winPt, from: nil)
        let row = tableView.row(at: tablePt)
        guard row >= 0, row < entries.count else { return nil }
        return entries[row]
    }

    private func trackRowToolTip(for path: String?) {
        guard path != rowToolTipPath else { return }
        dismissRowToolTip()
        guard let path, view.window?.isKeyWindow == true else { return }
        rowToolTipPath = path
        // One cancellable dwell timer. Motion within the same row does not restart it.
        rowToolTipTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.showRowToolTip(for: path) }
        }
    }

    private func showRowToolTip(for path: String) {
        rowToolTipTimer = nil
        let point = NSEvent.mouseLocation
        guard rowToolTipPath == path, let window = view.window,
              window.isKeyWindow, window.isOnActiveSpace, !window.ignoresMouseEvents,
              NSEvent.pressedMouseButtons == 0,
              let entry = entryAtScreenPoint(point), entry.path == path else {
            dismissRowToolTip()
            return
        }
        let tip = rowToolTipPanel ?? FileRowToolTipPanel()
        rowToolTipPanel = tip
        tip.show(entry.name, at: point, in: window)
    }

    func dismissRowToolTip() {
        rowToolTipPath = nil
        rowToolTipTimer?.invalidate()
        rowToolTipTimer = nil
        if let tip = rowToolTipPanel, let parent = tip.parent {
            tip.orderOut(nil)
            parent.removeChildWindow(tip)
        }
    }

    private func updateHoveredVisual(newID: String?) {
        guard hoveredFileID != newID else { return }
        let oldID = hoveredFileID
        hoveredFileID = newID
        var rows = IndexSet()
        if let oldID, let idx = rowIndexByPath[oldID] {
            rows.insert(idx)
        }
        if let newID, let idx = rowIndexByPath[newID] {
            rows.insert(idx)
        }
        if !rows.isEmpty {
            refreshInteractionStateForVisibleCells(for: rows)
        }
    }

    private func refreshInteractionStateForVisibleCells(for rows: IndexSet) {
        for row in rows where row >= 0 && row < entries.count {
            let entry = entries[row]
            let auditioning = entry.path == auditioningFilePath
            if let rowView = tableView.rowView(atRow: row, makeIfNecessary: false) as? FileRowView {
                rowView.isHoveredRow = entry.id == hoveredFileID
                rowView.isAuditioningRow = auditioning
            }
            if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? FileRowCellView {
                cell.setAuditioning(auditioning)
            }
        }
    }

    private func refreshVisibleCells(for rows: IndexSet) {
        for row in rows where row >= 0 && row < entries.count {
            if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? FileRowCellView {
                let entry = entries[row]
                cell.configure(entry: entry, mode: displayMode, tempoConfig: tempoConfig, isAuditioning: entry.path == auditioningFilePath)
            }
        }
    }

    @objc private func handleDoubleClick() {
        let row = tableView.clickedRow
        guard row >= 0, row < entries.count else { return }
        onDoubleClickEntry?(entries[row])
    }

    // MARK: - NSTableViewDataSource

    public func numberOfRows(in tableView: NSTableView) -> Int {
        entries.count
    }

    public func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard row >= 0, row < entries.count else { return nil }
        let entry = entries[row]
        guard !entry.isDirectory, FileManager.default.fileExists(atPath: entry.path) else {
            return nil
        }
        // Preview tempo never changes the file handed to the drop target.
        return entry.url as NSURL
    }

    /// Generated only when AppKit starts a native drag; never snapshot the wide metadata row.
    /// Uses `NSImage(size:flipped:drawingHandler:)` for crisp Retina rasterization.
    static func dragImage(for entry: FileEntry, appearance: NSAppearance) -> NSImage {
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
        ]
        let textWidth = min(226, ceil((entry.name as NSString).size(withAttributes: attributes).width))
        let size = NSSize(width: textWidth + 38, height: 28)
        let fileIcon = NSWorkspace.shared.icon(forFile: entry.path)
        let name = entry.name as NSString
        return NSImage(size: size, flipped: false) { rect in
            appearance.performAsCurrentDrawingAppearance {
                let pill = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
                NSColor.controlBackgroundColor.setFill()
                pill.fill()
                NSColor.separatorColor.setStroke()
                pill.stroke()
                fileIcon.draw(in: NSRect(x: 8, y: 6, width: 16, height: 16))
                name.draw(in: NSRect(x: 30, y: 6, width: textWidth, height: 16), withAttributes: attributes)
            }
            return true
        }
    }

    public func tableView(
        _ tableView: NSTableView,
        draggingSession session: NSDraggingSession,
        willBeginAt screenPoint: NSPoint,
        forRowIndexes rowIndexes: IndexSet
    ) {
        activeDraggedEntries = rowIndexes.compactMap { idx in
            guard idx >= 0, idx < entries.count else { return nil }
            let e = entries[idx]
            return e.isDirectory ? nil : e
        }
        // Avoid delayed slide-back animation so cancelling restores the panel instantaneously.
        session.animatesToStartingPositionsOnCancelOrFail = false
        session.draggingFormation = .pile
        let pointer = tableView.convert(tableView.window?.convertPoint(fromScreen: NSEvent.mouseLocation) ?? .zero, from: nil)
        let draggedEntries = activeDraggedEntries
        session.enumerateDraggingItems(options: [], for: tableView, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, index, _ in
            guard draggedEntries.indices.contains(index) else { return }
            let image = Self.dragImage(for: draggedEntries[index], appearance: tableView.effectiveAppearance)
            // Keep the drop point unobstructed. AppKit still owns the multi-file pile/count badge.
            let origin = NSPoint(x: pointer.x + 12, y: pointer.y + 12 + CGFloat(min(index, 3)) * 3)
            item.setDraggingFrame(NSRect(origin: origin, size: image.size), contents: image)
        }
        #if GLINT_UI_TEST_HOOKS
        UITestHooks.shared.recordDragImages(session, in: tableView)
        #endif
        onDragBegan?()
    }

    public func tableView(
        _ tableView: NSTableView,
        draggingSession session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        let succeeded = !operation.isEmpty
        let dragged = activeDraggedEntries
        activeDraggedEntries = []
        onDragEnded?(succeeded, dragged)
    }

    // MARK: - NSTableViewDelegate

    public func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let id = NSUserInterfaceItemIdentifier("GlintFileRowView")
        let rowView = (tableView.makeView(withIdentifier: id, owner: self) as? FileRowView) ?? {
            let v = FileRowView()
            v.identifier = id
            return v
        }()
        if row >= 0, row < entries.count {
            let entry = entries[row]
            rowView.isHoveredRow = entry.id == hoveredFileID
            rowView.isAuditioningRow = entry.path == auditioningFilePath
        }
        return rowView
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < entries.count else { return nil }
        let id = NSUserInterfaceItemIdentifier("GlintFileRowCell")
        let cell = (tableView.makeView(withIdentifier: id, owner: self) as? FileRowCellView) ?? {
            let v = FileRowCellView()
            v.identifier = id
            return v
        }()
        cell.tableView = tableView
        let entry = entries[row]
        cell.configure(entry: entry, mode: displayMode, tempoConfig: tempoConfig, isAuditioning: entry.path == auditioningFilePath)
        return cell
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isProgrammaticSelection else { return }
        onSelectionChanged?(selectedEntries)
    }
}

extension FileListViewController: NSMenuDelegate {
    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = tableView.clickedRow
        guard row >= 0, row < entries.count else { return }
        let entry = entries[row]

        if entry.isPreviewableAudio || entry.isPreviewableMIDI {
            menu.addItem(ActionMenuItem(title: "Play Preview", symbolName: "play", representedObject: entry) { [weak self] in
                self?.onRequestPlay?(entry)
            })
        }
        if entry.isPreviewableAudio {
            menu.addItem(ActionMenuItem(title: "Find Similar Samples", symbolName: "dot.radiowaves.left.and.right", representedObject: entry) { [weak self] in
                self?.onRequestFindSimilar?(entry)
            })
        }
        if !entry.isDirectory {
            menu.addItem(ActionMenuItem(title: "Inspect Metadata…", symbolName: "info.circle", representedObject: (entry, row)) { [weak self] in
                guard let self else { return }
                let anchor = self.tableView.view(atColumn: 0, row: row, makeIfNecessary: false) ?? self.tableView
                self.onRequestInspectMetadata?(entry, anchor)
            })
            menu.addItem(.separator())
        }
        if displayMode.isHistory {
            menu.addItem(ActionMenuItem(title: "Remove from Recently Used", representedObject: entry) { [weak self] in
                self?.onRequestRemoveFromHistory?(entry)
            })
            menu.addItem(.separator())
        }
        menu.addItem(ActionMenuItem(title: "Reveal in Finder", representedObject: entry.path) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
        })
        menu.addItem(ActionMenuItem(title: "Copy Path", representedObject: entry.path) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(entry.path, forType: .string)
        })
    }
}
