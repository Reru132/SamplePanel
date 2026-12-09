import AppKit
import GlintCore

/// Dynamic-appearance pill badge that resolves its background tint inside `updateLayer()`
/// instead of freezing a pre-window `.cgColor` (preserves Light/Dark/High-Contrast switching).
@MainActor
private final class DynamicBadgeLabel: NSTextField {
    private let fillBaseColor: NSColor
    private let fillAlpha: CGFloat

    init(text: String, textColor: NSColor, fillBaseColor: NSColor, fillAlpha: CGFloat) {
        self.fillBaseColor = fillBaseColor
        self.fillAlpha = fillAlpha
        super.init(frame: .zero)
        stringValue = " \(text) "
        isEditable = false
        isSelectable = false
        isBordered = false
        drawsBackground = false
        font = .systemFont(ofSize: 9.5, weight: .medium)
        self.textColor = textColor
        wantsLayer = true
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.cornerRadius = 3
            layer?.backgroundColor = fillBaseColor.withAlphaComponent(fillAlpha).cgColor
        }
    }
}

/// Progressive-disclosure detail inspector popover for the active/selected file.
/// Clearly distinguishes embedded metadata, MIDI metadata, filename-extracted info, DSP-analyzed estimates,
/// confidence/conflict details, BPM adaptation state, and separates single-note pitch (`RootNote`) from `MusicalKey`.
@MainActor
public final class MetadataInspectorViewController: NSViewController {
    private struct RowSpec {
        let label: String
        let value: String
        var badge: String? = nil
        var dimmed: Bool = false
        var accentColor: NSColor? = nil
    }

    private struct SectionSpec {
        let title: String?
        let rows: [RowSpec]
    }

    private var entry: FileEntry
    private var metadata: FileMetadataRecord?
    private var usage: FileUsageStats?
    private var embeddingStatus: AnalysisStatus
    private var tempoConfig: TempoAdaptationConfig
    private let midiTempoState: PreviewTempoState

    public var onRequestFindSimilar: ((FileEntry) -> Void)?
    public var onRequestAnalyzeNow: ((FileEntry) -> Void)?
    public var onRequestRevealInFinder: ((FileEntry) -> Void)?

    private let contentStack = NSStackView()
    private var isAnalyzingNow = false

    public init(
        entry: FileEntry,
        metadata: FileMetadataRecord?,
        usage: FileUsageStats?,
        embeddingStatus: AnalysisStatus,
        tempoConfig: TempoAdaptationConfig = TempoAdaptationConfig(),
        midiTempoState: PreviewTempoState = .inactive
    ) {
        self.entry = entry
        self.metadata = metadata
        self.usage = usage
        self.embeddingStatus = embeddingStatus
        self.tempoConfig = tempoConfig
        self.midiTempoState = midiTempoState
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func update(metadata: FileMetadataRecord?, usage: FileUsageStats?, embeddingStatus: AnalysisStatus, analyzing: Bool = false) {
        self.metadata = metadata
        self.usage = usage
        self.embeddingStatus = embeddingStatus
        self.isAnalyzingNow = analyzing
        if isViewLoaded { rebuildContent() }
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 326, height: 290))
        root.translatesAutoresizingMaskIntoConstraints = false

        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 8
        root.addSubview(contentStack)
        contentStack.pinEdges(to: root, insets: NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        root.widthAnchor.constraint(equalToConstant: 326).isActive = true

        self.view = root
        rebuildContent()
    }

    private func buildSections() -> [SectionSpec] {
        var sections: [SectionSpec] = []

        if entry.isPreviewableAudio || entry.isPreviewableMIDI {
            var rows: [RowSpec] = []
            if let bpm = metadata?.bpm {
                rows.append(RowSpec(
                    label: "BPM", value: "\(TempoAdaptationConfig.formatBPM(bpm)) BPM",
                    badge: formatSourceBadge(source: metadata?.bpmSource ?? .none, confidence: metadata?.bpmConfidence)
                ))
            } else {
                rows.append(RowSpec(label: "BPM", value: musicalUnsetLabel(), dimmed: true))
            }
            if let conflict = metadata?.bpmConflictNote, !conflict.isEmpty {
                rows.append(RowSpec(label: "BPM Note", value: conflict, accentColor: .systemOrange))
            }
            if let key = metadata?.musicalKey {
                rows.append(RowSpec(
                    label: "Key (Tonality)", value: "\(key.displayName) (\(key.longDisplayName))",
                    badge: formatSourceBadge(source: metadata?.keySource ?? .none, confidence: metadata?.keyConfidence)
                ))
            } else {
                rows.append(RowSpec(label: "Key (Tonality)", value: musicalUnsetLabel(), dimmed: true))
            }
            if let root = metadata?.rootNote {
                rows.append(RowSpec(
                    label: "Root Pitch (Note)", value: root.displayName,
                    badge: formatSourceBadge(source: metadata?.rootNoteSource ?? .none, confidence: metadata?.rootNoteConfidence)
                ))
            }
            if let ts = metadata?.timeSignature, !ts.isEmpty {
                rows.append(RowSpec(label: "Time Signature", value: ts))
            }
            if entry.isPreviewableMIDI {
                switch midiTempoState {
                case .adapted(let src, let tgt, _):
                    rows.append(RowSpec(label: "Preview BPM", value: "\(TempoAdaptationConfig.formatBPM(src)) → \(TempoAdaptationConfig.formatBPM(tgt)) BPM", badge: "Active", accentColor: .controlAccentColor))
                case .bypassed(_, let tgt):
                    rows.append(RowSpec(label: "Preview BPM", value: "Matched (\(TempoAdaptationConfig.formatBPM(tgt)) BPM)", badge: "1:1", accentColor: .controlAccentColor))
                case .inactive, .ineligible: break
                }
            } else if tempoConfig.isEnabled {
                switch TempoAdaptationPolicy.evaluate(entry: entry, metadata: metadata, config: tempoConfig) {
                case .stretch(let src, let tgt, let rate):
                    rows.append(RowSpec(label: "Preview BPM", value: "\(TempoAdaptationConfig.formatBPM(src)) → \(TempoAdaptationConfig.formatBPM(tgt)) BPM (\(String(format: "%.2f×", rate)))", badge: "Active", accentColor: .controlAccentColor))
                case .bypassAlreadyAtTarget(_, let tgt):
                    rows.append(RowSpec(label: "Preview BPM", value: "Matched (\(TempoAdaptationConfig.formatBPM(tgt)) BPM)", badge: "1:1", accentColor: .controlAccentColor))
                case .ineligible(let reason):
                    rows.append(RowSpec(label: "Preview BPM", value: reason.displayLabel, dimmed: true))
                case .disabled: break
                }
            }
            sections.append(SectionSpec(title: "Musical", rows: rows))
        }

        var tech: [RowSpec] = [RowSpec(label: "Format", value: "\(metadata?.formatLabel ?? entry.badgeText) (\(entry.category.displayName))")]
        if let dur = metadata?.duration, dur > 0 {
            tech.append(RowSpec(label: "Duration", value: "\(AudioMetadata.formatDuration(dur)) (\(String(format: "%.2fs", dur)))"))
        }
        if let sr = metadata?.sampleRateLabel { tech.append(RowSpec(label: "Sample Rate", value: sr)) }
        if let bd = metadata?.bitDepth, bd > 0 { tech.append(RowSpec(label: "Bit Depth", value: "\(bd)-bit")) }
        if let ch = metadata?.channelLabel { tech.append(RowSpec(label: "Channels", value: ch)) }
        if let br = metadata?.bitRate, br > 0 { tech.append(RowSpec(label: "Bit Rate", value: "\(br / 1000) kbps")) }
        if let notes = metadata?.noteCount {
            let trks = metadata?.trackCount ?? 1
            tech.append(RowSpec(label: "MIDI Content", value: "\(notes) notes · \(trks) track\(trks == 1 ? "" : "s")"))
        }
        tech.append(RowSpec(label: "File Size", value: DisplayFormatters.string(fromFileBytes: entry.fileSize)))
        sections.append(SectionSpec(title: "Technical", rows: tech))

        let tagRows: [RowSpec] = [
            ("Title", metadata?.title), ("Artist", metadata?.artist), ("Album", metadata?.album),
            ("Genre", metadata?.genre), ("Comment", metadata?.comment)
        ].compactMap { k, v in
            guard let v, !v.isEmpty else { return nil }
            return RowSpec(label: k, value: v)
        }
        if !tagRows.isEmpty { sections.append(SectionSpec(title: "Embedded Tags", rows: tagRows)) }

        var footer: [RowSpec] = []
        if let usage, usage.useCount > 0 {
            footer.append(RowSpec(label: "DAW Drops", value: "\(usage.useCount)× · \(DisplayFormatters.relativeString(since: usage.lastUsedAt))"))
        }
        if entry.isPreviewableAudio {
            footer.append(RowSpec(label: "Audio Feature", value: isAnalyzingNow ? "Analyzing…" : embeddingStatus.displayLabel, dimmed: embeddingStatus != .done))
        }
        sections.append(SectionSpec(title: nil, rows: footer))
        return sections
    }

    private func rebuildContent() {
        for sub in contentStack.arrangedSubviews {
            contentStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }

        let titleLabel = NSTextField(labelWithString: entry.name)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        addFullWidth(titleLabel)

        let pathLabel = NSTextField(labelWithString: entry.displayParentPath)
        pathLabel.font = .systemFont(ofSize: 10.5)
        pathLabel.textColor = .secondaryLabelColor
        pathLabel.lineBreakMode = .byTruncatingHead
        addFullWidth(pathLabel)

        for section in buildSections() {
            addSeparator()
            if let title = section.title {
                let hdr = NSTextField(labelWithString: title.uppercased())
                hdr.font = .systemFont(ofSize: 9.5, weight: .semibold)
                hdr.textColor = .tertiaryLabelColor
                contentStack.addArrangedSubview(hdr)
            }
            for row in section.rows { addRow(row) }
        }

        // Actions
        let actionRow = NSStackView()
        actionRow.orientation = .horizontal
        actionRow.spacing = 6
        actionRow.alignment = .centerY

        func makeActionButton(_ title: String, symbol: String? = nil, action: @escaping () -> Void) -> FirstMouseButton {
            let btn = FirstMouseButton()
            btn.title = title
            if let symbol {
                btn.image = SymbolCache.image(named: symbol)
                btn.imagePosition = .imageLeading
            }
            btn.bezelStyle = .rounded
            btn.controlSize = .small
            btn.onClick = action
            return btn
        }

        if entry.isPreviewableAudio {
            actionRow.addArrangedSubview(makeActionButton("Find Similar", symbol: "dot.radiowaves.left.and.right") { [weak self] in
                guard let self else { return }
                self.onRequestFindSimilar?(self.entry)
            })
            let needsMusicalRefresh = metadata?.needsOnDemandMusicalAnalysis(
                category: entry.category, featureStatus: embeddingStatus) ?? true
            if !isAnalyzingNow && (needsMusicalRefresh || embeddingStatus != .done) {
                actionRow.addArrangedSubview(makeActionButton("Analyze Now") { [weak self] in
                    guard let self else { return }
                    self.isAnalyzingNow = true
                    self.rebuildContent()
                    self.onRequestAnalyzeNow?(self.entry)
                })
            }
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        actionRow.addArrangedSubview(spacer)
        actionRow.addArrangedSubview(makeActionButton("Finder") { [weak self] in
            guard let self else { return }
            self.onRequestRevealInFinder?(self.entry)
        })
        addFullWidth(actionRow)
    }

    private func addFullWidth(_ view: NSView) {
        contentStack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
    }

    private func addSeparator() {
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        addFullWidth(sep)
    }

    private func addRow(_ spec: RowSpec) {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 6
        row.alignment = .firstBaseline

        let keyLbl = NSTextField(labelWithString: spec.label)
        keyLbl.font = .systemFont(ofSize: 11, weight: .medium)
        keyLbl.textColor = .secondaryLabelColor
        keyLbl.setContentCompressionResistancePriority(.required, for: .horizontal)

        let valLbl = NSTextField(labelWithString: spec.value)
        valLbl.font = .monospacedDigitSystemFont(ofSize: 11, weight: spec.accentColor != nil ? .medium : .regular)
        valLbl.textColor = spec.accentColor ?? (spec.dimmed ? .tertiaryLabelColor : .labelColor)
        valLbl.alignment = .right
        valLbl.lineBreakMode = .byTruncatingTail
        valLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let flex = NSView()
        flex.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(keyLbl)
        row.addArrangedSubview(flex)
        row.addArrangedSubview(valLbl)

        if let badge = spec.badge {
            row.addArrangedSubview(DynamicBadgeLabel(
                text: badge,
                textColor: spec.accentColor ?? .secondaryLabelColor,
                fillBaseColor: spec.accentColor ?? .labelColor,
                fillAlpha: spec.accentColor != nil ? 0.14 : 0.08
            ))
        }
        addFullWidth(row)
    }

    private func formatSourceBadge(source: MetadataSource, confidence: Double?) -> String {
        let base = source.displayLabel
        if (source == .analyzed || source == .filename), let conf = confidence, conf > 0 && conf < 0.99 {
            return "\(base) \(Int((conf * 100.0).rounded()))%"
        }
        return base
    }

    private func musicalUnsetLabel() -> String {
        if isAnalyzingNow { return "Analyzing…" }
        guard let status = metadata?.musicalAnalysisStatus else { return "Not analyzed" }
        switch status {
        case .pending: return "Pending analysis"
        case .done: return "Not detected"
        case .notApplicable: return "Not applicable"
        case .failed: return "Unavailable"
        }
    }
}
