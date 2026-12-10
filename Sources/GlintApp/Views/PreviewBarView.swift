import AppKit
import GlintCore

/// Circular transport button drawn with dynamic system fills (no accent competition with selection).
@MainActor
private final class TransportButton: PanelSymbolButton {
    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
        NSColor.quaternaryLabelColor.setFill()
        circle.fill()
        super.draw(dirtyRect)
    }
}

/// Keep AppKit's alignment rectangle independent of the current glyph's height.
private final class PreviewModeButton: PanelTextButton {
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
}

/// Compact, trackpad-friendly target BPM field supporting:
/// - Vertical trackpad / mouse-wheel scrolling (±1 BPM, Shift/Option ±5 BPM) — also from anywhere in its BPM Sync well
/// - Direct numeric keyboard input (Enter to commit, Esc to cancel)
/// - Right-click quick studio BPM presets & "Match Current Sample BPM"
@MainActor
private final class TrackpadBPMField: NSTextField, NSTextFieldDelegate, NSMenuDelegate {
    var bpmValue: Double = TempoAdaptationConfig.defaultTargetBPM {
        didSet {
            if currentEditor() == nil, bpmValue != oldValue {
                stringValue = TempoAdaptationConfig.formatBPM(bpmValue)
            }
        }
    }
    var isAdaptActive: Bool = false {
        didSet { updateAppearance() }
    }
    var currentSampleBPMProvider: (() -> Double?)?
    var onBPMChanged: ((Double) -> Void)?
    var onFinishEditing: (() -> Void)?

    private var scrollAccumulator: CGFloat = 0
    private var didStartScrollAdjustment = false
    private var isCancellingEdit = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setup() {
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        alignment = .center
        usesSingleLineMode = true
        cell?.isScrollable = true
        font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        stringValue = TempoAdaptationConfig.formatBPM(bpmValue)
        delegate = self
        setAccessibilityLabel("Preview BPM")
        let help = "Preview BPM — sets the audition tempo. Drag & drop uses the original file."
        toolTip = help
        setAccessibilityHelp(help)

        let ctxMenu = NSMenu()
        ctxMenu.delegate = self
        menu = ctxMenu
        updateAppearance()
    }

    override var intrinsicContentSize: NSSize {
        // Three tabular digits plus the optional tenths (still accepted in presets/typed input).
        let textWidth = ("239.9" as NSString).size(withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 12)]).width
        // AppKit adds the text field's outer alignment insets around this width.
        return NSSize(width: ceil(textWidth), height: super.intrinsicContentSize.height)
    }

    func cancelActiveEdit() {
        isCancellingEdit = true
        _ = abortEditing()
        stringValue = TempoAdaptationConfig.formatBPM(bpmValue)
        onFinishEditing?()
        isCancellingEdit = false
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.momentumPhase.isEmpty else { return } // Don't let inertia overshoot the target tempo.
        let phase = event.phase
        let endsGesture = phase.contains(.ended) || phase.contains(.cancelled)
        if phase == .began {
            scrollAccumulator = 0
            didStartScrollAdjustment = false
        } else if endsGesture {
            didStartScrollAdjustment = false
        }
        let rawDelta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10.0
        guard abs(rawDelta) > 0.01 else { return }
        if !endsGesture && (phase.isEmpty || !didStartScrollAdjustment) {
            didStartScrollAdjustment = !phase.isEmpty
            if let panel = window as? GlintPanel, let well = superview {
                panel.hideCursorForBPMScroll(in: well, duringGesture: !phase.isEmpty)
            }
        }
        // A number follows the physical wheel/finger, not the content scroll direction.
        scrollAccumulator += event.isDirectionInvertedFromDevice ? -rawDelta : rawDelta
        let threshold: CGFloat = 10.0
        var steps = 0
        while scrollAccumulator >= threshold {
            steps += 1
            scrollAccumulator -= threshold
        }
        while scrollAccumulator <= -threshold {
            steps -= 1
            scrollAccumulator += threshold
        }
        guard steps != 0 else { return }
        let fineStep: Double = event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.option) ? 5.0 : 1.0
        let updated = TempoAdaptationConfig.clampTargetBPM(bpmValue + Double(steps) * fineStep)
        if abs(updated - bpmValue) >= 0.05 {
            applyBPM(updated, to: currentEditor())
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !isCancellingEdit else { return }
        commitTypedValue()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            // Resigning the native field editor commits its actual string via the delegate.
            onFinishEditing?()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelActiveEdit()
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) || commandSelector == #selector(NSResponder.moveDown(_:)) {
            let step = commandSelector == #selector(NSResponder.moveUp(_:)) ? 1.0 : -1.0
            applyBPM(TempoAdaptationConfig.clampTargetBPM(bpmValue + step), to: textView)
            return true
        }
        return false
    }

    private func commitTypedValue() {
        let cleaned = stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "bpm", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = Double(cleaned).flatMap { $0.isFinite ? $0 : nil }
        applyBPM(parsed.map(TempoAdaptationConfig.clampTargetBPM) ?? bpmValue)
    }

    private func applyBPM(_ value: Double, to editor: NSText? = nil) {
        let changed = bpmValue != value
        bpmValue = value
        let formatted = TempoAdaptationConfig.formatBPM(value)
        if let editor {
            editor.string = formatted
            editor.selectAll(nil)
        } else {
            stringValue = formatted
        }
        if changed { onBPMChanged?(value) }
    }

    private func updateAppearance() {
        textColor = isAdaptActive ? .controlAccentColor : .labelColor
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(.sectionHeader(title: "Preview BPM — Audition Only"))
        if let sampleBPM = currentSampleBPMProvider?(), sampleBPM >= 40 && sampleBPM <= 240 {
            let label = TempoAdaptationConfig.formatBPM(sampleBPM)
            menu.addItem(ActionMenuItem(title: "Match Current Sample (\(label) BPM)", representedObject: sampleBPM) { [weak self] in
                self?.selectBPMValue(sampleBPM)
            })
            menu.addItem(.separator())
        }
        let presets: [Double] = [85, 92, 100, 110, 120, 124, 128, 132, 140, 150, 174]
        for p in presets {
            menu.addItem(ActionMenuItem(
                title: "\(Int(p)) BPM",
                state: abs(p - bpmValue) < 0.3 ? .on : .off,
                representedObject: p
            ) { [weak self] in
                self?.selectBPMValue(p)
            })
        }
    }

    private func selectBPMValue(_ val: Double) {
        applyBPM(TempoAdaptationConfig.clampTargetBPM(val), to: currentEditor())
    }
}

/// Preview strip — the bottom section of the panel's single glass surface (no glass of its own).
///
/// Row 1: filename and musical summary, with the live clock and actions given their own space.
/// Listening controls share this row, or sit beside the canvas on narrow displays.
/// Row 2: transport + full-width waveform / MIDI piano roll for precise scrubbing.
/// The layout is identical in every state (idle / audio / MIDI / non-playable / error), so nothing jumps.
@MainActor
public final class PreviewBarView: NSView {
    private let playButton = TransportButton(symbolName: "play.fill", pointSize: 11, weight: .semibold, accessibilityLabel: "Play")
    private let loopButton = PanelSymbolButton(symbolName: "repeat", pointSize: 12, weight: .medium, accessibilityLabel: "Loop")
    private let modeButton = PreviewModeButton(title: "Hover", symbolName: "cursorarrow.motionlines", accessibilityLabel: "Preview Mode")

    private let titleLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private let similarButton = PanelSymbolButton(symbolName: "dot.radiowaves.left.and.right", pointSize: 11.5, weight: .medium, accessibilityLabel: "Find Similar")
    private let inspectorButton = PanelSymbolButton(symbolName: "info.circle", pointSize: 12, weight: .medium, accessibilityLabel: "Inspect Metadata")
    private let waveformView = WaveformView()
    private let pianoRollView = PianoRollView()
    private let infoLabel = NSTextField(labelWithString: "")

    private let bpmWell = ControlWellView()
    private lazy var bpmCursorTrackingArea = NSTrackingArea(
        rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited],
        owner: self, userInfo: nil
    )
    private let bpmAdaptButton = PanelSymbolButton(symbolName: "metronome", pointSize: 12, weight: .medium, accessibilityLabel: "Preview BPM Sync")
    private let targetBPMField = TrackpadBPMField()

    private let muteButton = PanelSymbolButton(symbolName: "speaker.wave.2.fill", pointSize: 11.5, weight: .medium, accessibilityLabel: "Volume")
    private let volumeSlider = FirstMouseSlider()

    private static let volumeSymbolNames = ["speaker.slash.fill", "speaker.wave.1.fill", "speaker.wave.2.fill", "speaker.wave.3.fill"]

    private var previewMode: PreviewMode = .hover

    private var savedVolumeBeforeMute: Float = 0.85
    private var lastVolumeIconBucket: Int = -1
    private var lastPlayButtonPlayingState: Bool?
    private var isLoopOn: Bool = false
    private var tempoConfig = TempoAdaptationConfig()
    private var currentSnapshot: PreviewSnapshot = .idle
    private var activeEntry: FileEntry?
    private var activeMetadata: FileMetadataRecord?
    private var lastClockTick: Int?
    private var lastClockDuration: TimeInterval = 0
    private var playheadTimer: Timer?

    private var isCompactLayout = false
    private var normalLayoutConstraints: [NSLayoutConstraint] = []
    private var compactLayoutConstraints: [NSLayoutConstraint] = []
    public var playbackProgressProvider: (() -> PlaybackProgress)?
    public var onTogglePlay: (() -> Void)?
    public var onToggleLoop: ((Bool) -> Void)?
    public var onModeChange: ((PreviewMode) -> Void)?
    public var onVolumeChange: ((Float) -> Void)?
    public var onSeek: ((Double) -> Void)?
    public var onTempoConfigChange: ((TempoAdaptationConfig) -> Void)?
    public var onFinishEditingTargetBPM: (() -> Void)?
    public var onRequestFindSimilar: ((FileEntry) -> Void)?
    public var onRequestInspectMetadata: ((FileEntry, NSView) -> Void)?

    isolated deinit {
        playheadTimer?.invalidate()
        playheadTimer = nil
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopPlayheadTimer() }
    }

    public func stopPlayheadTimer() {
        playheadTimer?.invalidate()
        playheadTimer = nil
    }

    private func syncPlayheadTimer(isPlaying: Bool) {
        guard isPlaying, window?.isVisible == true, playbackProgressProvider != nil else {
            stopPlayheadTimer()
            return
        }
        guard playheadTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.window?.isVisible == true, let prog = self.playbackProgressProvider?() else {
                    self?.stopPlayheadTimer()
                    return
                }
                self.updatePlayhead(currentTime: prog.currentTime, duration: prog.duration, isPlaying: prog.isPlaying)
                if !prog.isPlaying { self.stopPlayheadTimer() }
            }
        }
        timer.tolerance = 0.004
        RunLoop.main.add(timer, forMode: .common)
        playheadTimer = timer
    }

    var isPreviewModeButtonFocused: Bool { window?.firstResponder === modeButton }
    public var isTargetBPMFieldFocused: Bool {
        targetBPMField.isActivelyFocused
    }

    public func cancelTargetBPMEditingIfActive() -> Bool {
        guard targetBPMField.isActivelyFocused else { return false }
        targetBPMField.cancelActiveEdit()
        return true
    }

    func handleTargetBPMMouseDown(_ event: NSEvent) -> Bool {
        let point = targetBPMField.convert(event.locationInWindow, from: nil)
        guard targetBPMField.bounds.contains(point) else {
            // Commit before dispatch so controls that don't take focus still act on the new value.
            commitTargetBPMEditing()
            return false
        }
        guard targetBPMField.isEditable, !targetBPMField.isActivelyFocused,
              event.type == .leftMouseDown, event.clickCount == 1 else { return false }
        // Enter the native field editor without forwarding this click to its caret tracker.
        // Once it is focused, AppKit handles clicks and drag selection as usual.
        targetBPMField.selectText(nil)
        return targetBPMField.currentEditor() != nil
    }

    func commitTargetBPMEditing() {
        guard targetBPMField.isActivelyFocused else { return }
        onFinishEditingTargetBPM?()
    }

    public override func mouseExited(with event: NSEvent) {
        if event.trackingArea === bpmCursorTrackingArea {
            (window as? GlintPanel)?.restoreCursorAfterBPMScroll()
        }
        super.mouseExited(with: event)
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupViews()
    }

    private func setupViews() {
        // Transport
        playButton.onClick = { [weak self] in self?.onTogglePlay?() }
        playButton.offTintColor = .labelColor

        // Header: title + summary + progressive-disclosure actions
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.usesSingleLineMode = true
        titleLabel.setContentCompressionResistancePriority(.init(280), for: .horizontal)
        titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        metaLabel.translatesAutoresizingMaskIntoConstraints = false
        metaLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        metaLabel.textColor = .secondaryLabelColor
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.usesSingleLineMode = true
        metaLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        metaLabel.setContentHuggingPriority(.init(200), for: .horizontal)

        timeLabel.translatesAutoresizingMaskIntoConstraints = false
        timeLabel.font = metaLabel.font
        timeLabel.textColor = .secondaryLabelColor
        timeLabel.alignment = .right
        timeLabel.usesSingleLineMode = true
        timeLabel.setContentCompressionResistancePriority(.init(900), for: .horizontal)
        timeLabel.setAccessibilityLabel("Playback time")

        similarButton.isHidden = true
        similarButton.onClick = { [weak self] in
            guard let self, let entry = self.activeEntry, entry.isPreviewableAudio else { return }
            self.onRequestFindSimilar?(entry)
        }

        inspectorButton.isHidden = true
        inspectorButton.onClick = { [weak self] in
            guard let self, let entry = self.activeEntry else { return }
            self.onRequestInspectMetadata?(entry, self.inspectorButton)
        }

        // Listening controls
        loopButton.onClick = { [weak self] in
            guard let self else { return }
            self.isLoopOn.toggle()
            self.updateLoopAppearance()
            self.onToggleLoop?(self.isLoopOn)
        }

        bpmWell.translatesAutoresizingMaskIntoConstraints = false
        bpmWell.addTrackingArea(bpmCursorTrackingArea)
        bpmWell.onScrollWheel = { [weak self] event in
            self?.targetBPMField.scrollWheel(with: event)
        }
        let bpmSyncHelp = "Preview BPM Sync — matches the audition to the preview tempo. Drag & drop uses the original file."
        bpmAdaptButton.toolTip = bpmSyncHelp
        bpmAdaptButton.setAccessibilityHelp(bpmSyncHelp)
        bpmAdaptButton.onClick = { [weak self] in
            guard let self else { return }
            self.tempoConfig.isEnabled.toggle()
            self.updateBPMAdaptAppearance()
            self.onTempoConfigChange?(self.tempoConfig)
        }

        targetBPMField.translatesAutoresizingMaskIntoConstraints = false
        targetBPMField.currentSampleBPMProvider = { [weak self] in
            guard let self else { return nil }
            if case .midi(_, let data) = self.currentSnapshot.content { return data.initialBPM }
            return self.activeMetadata?.bpm
        }
        targetBPMField.onBPMChanged = { [weak self] newBPM in
            guard let self else { return }
            self.tempoConfig.targetBPM = newBPM
            self.updateBPMAdaptAppearance()
            self.onTempoConfigChange?(self.tempoConfig)
        }
        targetBPMField.onFinishEditing = { [weak self] in
            self?.onFinishEditingTargetBPM?()
        }

        bpmWell.addSubview(bpmAdaptButton)
        bpmWell.addSubview(targetBPMField)

        muteButton.onClick = { [weak self] in
            guard let self else { return }
            let current = Float(self.volumeSlider.doubleValue)
            let target: Float = current > 0.01 ? 0.0 : max(0.25, self.savedVolumeBeforeMute)
            self.volumeSlider.doubleValue = Double(target)
            self.updateVolumeIcon(target)
            self.onVolumeChange?(target)
        }

        volumeSlider.translatesAutoresizingMaskIntoConstraints = false
        volumeSlider.minValue = 0
        volumeSlider.maxValue = 1
        volumeSlider.doubleValue = 0.85
        volumeSlider.controlSize = .mini
        volumeSlider.isContinuous = true
        volumeSlider.tintProminence = .none
        volumeSlider.setAccessibilityLabel("Preview Volume")
        volumeSlider.target = self
        volumeSlider.action = #selector(handleVolumeChanged)

        modeButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        modeButton.setAccessibilityElement(true)
        modeButton.setAccessibilityRole(.button)
        modeButton.setAccessibilityHelp("Preview Mode — Hover: instant audition on pointer entry · Select: play on click / arrow keys")
        modeButton.onClick = { [weak self] in
            guard let self else { return }
            self.updateModeButton(self.previewMode == .hover ? .selection : .hover)
            NSAccessibility.post(element: self.modeButton, notification: .valueChanged)
            self.onModeChange?(self.previewMode)
        }
        let modeSizes = PreviewMode.allCases.map { mode in
            updateModeButton(mode)
            return modeButton.intrinsicContentSize
        }
        updateModeButton(.hover)
        NSLayoutConstraint.activate([
            modeButton.widthAnchor.constraint(equalToConstant: ceil(modeSizes.map(\.width).max() ?? 0)),
            modeButton.heightAnchor.constraint(equalToConstant: ceil(modeSizes.map(\.height).max() ?? 22))
        ])

        // Canvas (waveform / piano roll / info)
        waveformView.translatesAutoresizingMaskIntoConstraints = false
        waveformView.onSeek = { [weak self] p in self?.onSeek?(p) }
        pianoRollView.translatesAutoresizingMaskIntoConstraints = false
        pianoRollView.isHidden = true
        pianoRollView.onSeek = { [weak self] p in self?.onSeek?(p) }

        infoLabel.translatesAutoresizingMaskIntoConstraints = false
        infoLabel.font = .systemFont(ofSize: 11, weight: .regular)
        infoLabel.textColor = .secondaryLabelColor
        infoLabel.usesSingleLineMode = true
        infoLabel.alignment = .left
        infoLabel.lineBreakMode = .byTruncatingTail

        let leftHeader = NSView()
        leftHeader.translatesAutoresizingMaskIntoConstraints = false
        for v in [titleLabel, metaLabel, timeLabel, similarButton, inspectorButton] as [NSView] {
            leftHeader.addSubview(v)
        }

        let controls = NSView()
        controls.translatesAutoresizingMaskIntoConstraints = false
        for v in [loopButton, bpmWell, muteButton, volumeSlider, modeButton] as [NSView] {
            controls.addSubview(v)
        }
        controls.setContentCompressionResistancePriority(.required, for: .horizontal)

        for v in [playButton, leftHeader, controls, waveformView, pianoRollView, infoLabel] as [NSView] {
            addSubview(v)
        }

        let inset = PanelStyle.horizontalInset
        normalLayoutConstraints = [
            leftHeader.trailingAnchor.constraint(equalTo: controls.leadingAnchor, constant: -10),
            controls.centerYAnchor.constraint(equalTo: leftHeader.centerYAnchor),
            waveformView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset)
        ]
        compactLayoutConstraints = [
            leftHeader.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            controls.centerYAnchor.constraint(equalTo: waveformView.centerYAnchor),
            waveformView.trailingAnchor.constraint(equalTo: controls.leadingAnchor, constant: -10)
        ]
        NSLayoutConstraint.activate(normalLayoutConstraints)
        NSLayoutConstraint.activate([
            // Row 1 — header (aligned with the transport button's leading edge)
            leftHeader.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            leftHeader.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            leftHeader.heightAnchor.constraint(equalToConstant: 24),

            titleLabel.leadingAnchor.constraint(equalTo: leftHeader.leadingAnchor, constant: 2),
            titleLabel.centerYAnchor.constraint(equalTo: leftHeader.centerYAnchor),
            metaLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 8),
            metaLabel.firstBaselineAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor),
            metaLabel.trailingAnchor.constraint(lessThanOrEqualTo: timeLabel.leadingAnchor, constant: -10),
            timeLabel.firstBaselineAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor),
            timeLabel.trailingAnchor.constraint(equalTo: similarButton.leadingAnchor, constant: -4),
            similarButton.centerYAnchor.constraint(equalTo: leftHeader.centerYAnchor),
            similarButton.widthAnchor.constraint(equalToConstant: 22),
            similarButton.heightAnchor.constraint(equalToConstant: 22),
            inspectorButton.leadingAnchor.constraint(equalTo: similarButton.trailingAnchor, constant: 2),
            inspectorButton.centerYAnchor.constraint(equalTo: leftHeader.centerYAnchor),
            inspectorButton.widthAnchor.constraint(equalToConstant: 22),
            inspectorButton.heightAnchor.constraint(equalToConstant: 22),
            inspectorButton.trailingAnchor.constraint(equalTo: leftHeader.trailingAnchor),

            controls.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(inset - 4)),
            controls.heightAnchor.constraint(equalToConstant: 24),

            loopButton.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            loopButton.centerYAnchor.constraint(equalTo: controls.centerYAnchor),
            loopButton.widthAnchor.constraint(equalToConstant: 26),
            loopButton.heightAnchor.constraint(equalToConstant: 22),

            bpmWell.leadingAnchor.constraint(equalTo: loopButton.trailingAnchor, constant: 6),
            bpmWell.centerYAnchor.constraint(equalTo: controls.centerYAnchor),
            bpmWell.heightAnchor.constraint(equalToConstant: 24),
            bpmAdaptButton.leadingAnchor.constraint(equalTo: bpmWell.leadingAnchor, constant: 2),
            bpmAdaptButton.centerYAnchor.constraint(equalTo: bpmWell.centerYAnchor),
            bpmAdaptButton.widthAnchor.constraint(equalToConstant: 20),
            bpmAdaptButton.heightAnchor.constraint(equalToConstant: 20),
            targetBPMField.leadingAnchor.constraint(equalTo: bpmAdaptButton.trailingAnchor),
            targetBPMField.centerYAnchor.constraint(equalTo: bpmWell.centerYAnchor),
            targetBPMField.widthAnchor.constraint(equalToConstant: targetBPMField.intrinsicContentSize.width),
            targetBPMField.trailingAnchor.constraint(equalTo: bpmWell.trailingAnchor, constant: -4),

            muteButton.leadingAnchor.constraint(equalTo: bpmWell.trailingAnchor, constant: 10),
            muteButton.centerYAnchor.constraint(equalTo: controls.centerYAnchor),
            muteButton.widthAnchor.constraint(equalToConstant: 24),
            muteButton.heightAnchor.constraint(equalToConstant: 22),
            volumeSlider.leadingAnchor.constraint(equalTo: muteButton.trailingAnchor, constant: 2),
            volumeSlider.centerYAnchor.constraint(equalTo: controls.centerYAnchor),
            volumeSlider.widthAnchor.constraint(equalToConstant: 60),

            modeButton.leadingAnchor.constraint(equalTo: volumeSlider.trailingAnchor, constant: 10),
            modeButton.centerYAnchor.constraint(equalTo: controls.centerYAnchor),
            modeButton.trailingAnchor.constraint(equalTo: controls.trailingAnchor),

            // Row 2 — transport + full-width canvas
            playButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            playButton.centerYAnchor.constraint(equalTo: waveformView.centerYAnchor),
            playButton.widthAnchor.constraint(equalToConstant: 24),
            playButton.heightAnchor.constraint(equalToConstant: 24),

            waveformView.leadingAnchor.constraint(equalTo: playButton.trailingAnchor, constant: 8),
            waveformView.topAnchor.constraint(equalTo: leftHeader.bottomAnchor, constant: 3),
            waveformView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),

            pianoRollView.leadingAnchor.constraint(equalTo: waveformView.leadingAnchor),
            pianoRollView.trailingAnchor.constraint(equalTo: waveformView.trailingAnchor),
            pianoRollView.topAnchor.constraint(equalTo: waveformView.topAnchor),
            pianoRollView.bottomAnchor.constraint(equalTo: waveformView.bottomAnchor),

            infoLabel.leadingAnchor.constraint(equalTo: waveformView.leadingAnchor, constant: 10),
            infoLabel.trailingAnchor.constraint(lessThanOrEqualTo: waveformView.trailingAnchor, constant: -10),
            infoLabel.centerYAnchor.constraint(equalTo: waveformView.centerYAnchor)
        ])

        updateLoopAppearance()
        updateBPMAdaptAppearance()
        apply(snapshot: .idle)
    }

    public override func layout() {
        let compact = bounds.width < 680
        if compact != isCompactLayout {
            isCompactLayout = compact
            NSLayoutConstraint.deactivate(compact ? normalLayoutConstraints : compactLayoutConstraints)
            NSLayoutConstraint.activate(compact ? compactLayoutConstraints : normalLayoutConstraints)
        }
        super.layout()
    }

    public func configure(
        mode: PreviewMode,
        looping: Bool,
        volume: Float,
        tempoConfig: TempoAdaptationConfig = TempoAdaptationConfig()
    ) {
        updateModeButton(mode)
        isLoopOn = looping
        updateLoopAppearance()
        self.tempoConfig = tempoConfig
        targetBPMField.bpmValue = tempoConfig.targetBPM
        updateBPMAdaptAppearance()
        volumeSlider.doubleValue = Double(volume)
        if volume > 0.01 { savedVolumeBeforeMute = volume }
        updateVolumeIcon(volume)
    }

    private struct Presentation {
        let entry: FileEntry?
        let title: String
        let titleColor: NSColor
        let showsSimilar: Bool
        let showsInspector: Bool
        let canvas: Canvas
        let peaks: [Float]
        let midiData: MIDIFileData?
        let infoText: String
        let infoColor: NSColor
    }

    private func project(_ content: PreviewContent) -> Presentation {
        switch content {
        case .empty:
            return Presentation(
                entry: nil, title: previewMode == .hover ? "Hover a file to audition" : "Select a file to audition",
                titleColor: .secondaryLabelColor, showsSimilar: false, showsInspector: false,
                canvas: .info, peaks: [], midiData: nil, infoText: "", infoColor: .secondaryLabelColor
            )
        case .audio(let entry, _, let waveform):
            return Presentation(
                entry: entry, title: entry.name, titleColor: .labelColor,
                showsSimilar: true, showsInspector: true, canvas: .waveform,
                peaks: waveform?.peaks ?? [], midiData: nil, infoText: "", infoColor: .secondaryLabelColor
            )
        case .midi(let entry, let data):
            return Presentation(
                entry: entry, title: entry.name, titleColor: .labelColor,
                showsSimilar: false, showsInspector: true, canvas: .pianoRoll,
                peaks: [], midiData: data, infoText: "", infoColor: .secondaryLabelColor
            )
        case .nonPlayable(let entry, let infoText):
            return Presentation(
                entry: entry, title: entry.name, titleColor: .labelColor,
                showsSimilar: false, showsInspector: true, canvas: .info,
                peaks: [], midiData: nil, infoText: "\(infoText) — Ready for drag & drop", infoColor: .secondaryLabelColor
            )
        case .error(let entry, let message):
            return Presentation(
                entry: entry, title: entry.name, titleColor: .labelColor,
                showsSimilar: false, showsInspector: false, canvas: .info,
                peaks: [], midiData: nil, infoText: message, infoColor: .systemOrange
            )
        }
    }

    public func apply(snapshot: PreviewSnapshot, metadata: FileMetadataRecord? = nil) {
        self.currentSnapshot = snapshot
        if let metadata {
            self.activeMetadata = metadata
        } else if snapshot.activeFilePath != activeMetadata?.path {
            self.activeMetadata = nil
        }

        if lastPlayButtonPlayingState != snapshot.isPlaying {
            lastPlayButtonPlayingState = snapshot.isPlaying
            playButton.image = SymbolCache.image(named: snapshot.isPlaying ? "stop.fill" : "play.fill")
            playButton.setAccessibilityLabel(snapshot.isPlaying ? "Stop" : "Play")
        }

        let p = project(snapshot.content)
        activeEntry = p.entry
        if activeMetadata == nil, let entry = p.entry, p.showsInspector { activeMetadata = entry.metadata }
        similarButton.isHidden = !p.showsSimilar
        inspectorButton.isHidden = !p.showsInspector
        titleLabel.stringValue = p.title
        titleLabel.textColor = p.titleColor
        refreshMetaLabel()
        showCanvas(p.canvas)

        let progress = snapshot.duration > 0 ? min(max(snapshot.currentTime / snapshot.duration, 0), 1) : 0
        switch p.canvas {
        case .waveform:
            waveformView.peaks = p.peaks
            waveformView.isPlaying = snapshot.isPlaying
            waveformView.progress = progress
        case .pianoRoll:
            pianoRollView.midiData = p.midiData
            pianoRollView.isPlaying = snapshot.isPlaying
            pianoRollView.progress = progress
        case .info:
            waveformView.peaks = []
            infoLabel.stringValue = p.infoText
            infoLabel.textColor = p.infoColor
        }

        let filename = activeEntry?.name
        if titleLabel.toolTip != filename { titleLabel.toolTip = filename }
        updateClock(currentTime: snapshot.currentTime, duration: snapshot.duration)
        syncPlayheadTimer(isPlaying: snapshot.isPlaying)
    }

    private enum Canvas { case waveform, pianoRoll, info }

    /// The waveform well stays visible in every state (as a resting trough) so the strip never changes shape.
    private func showCanvas(_ canvas: Canvas) {
        pianoRollView.isHidden = canvas != .pianoRoll
        waveformView.isHidden = canvas == .pianoRoll
        infoLabel.isHidden = canvas != .info
        if canvas != .waveform {
            waveformView.isPlaying = false
            waveformView.progress = 0
        }
        if canvas != .pianoRoll {
            pianoRollView.isPlaying = false
            pianoRollView.progress = 0
            pianoRollView.midiData = nil
        }
    }

    public func updateActiveMetadata(_ record: FileMetadataRecord?) {
        guard let entry = activeEntry else { return }
        if let record {
            guard record.matchesFile(entry), record != activeMetadata else { return }
            activeMetadata = record
        } else {
            guard activeMetadata != nil else { return }
            activeMetadata = nil
        }
        refreshMetaLabel()
    }

    private func refreshMetaLabel() {
        switch currentSnapshot.content {
        case .empty:
            metaLabel.stringValue = ""
            metaLabel.textColor = .secondaryLabelColor

        case .audio:
            formatMusicalSummary(sourceBPM: activeMetadata?.bpm, key: nil)

        case .midi(_, let data):
            formatMusicalSummary(sourceBPM: data.hasExplicitTempo ? data.initialBPM : nil, key: data.keySignature?.displayName)

        case .nonPlayable(let entry, _):
            metaLabel.stringValue = entry.badgeText
            metaLabel.textColor = .secondaryLabelColor

        case .error:
            metaLabel.stringValue = "Error"
            metaLabel.textColor = .systemOrange
        }
    }

    private func formatMusicalSummary(sourceBPM: Double?, key: String?) {
        // Technical data (rate, bit depth, channels, MIDI note/track counts) remain in Info.
        // Keep only the musical context here, with elapsed/total in its own unclipped field.
        let tempoText: String?
        let tempoColor: NSColor
        switch currentSnapshot.tempoState {
        case .adapted(let source, let target, _):
            tempoText = "\(TempoAdaptationConfig.formatBPM(source)) → \(TempoAdaptationConfig.formatBPM(target)) BPM"
            tempoColor = .controlAccentColor
        case .bypassed(let source, _):
            tempoText = "\(TempoAdaptationConfig.formatBPM(source)) BPM"
            tempoColor = .controlAccentColor
        case .inactive, .ineligible:
            tempoText = sourceBPM.map { "\(TempoAdaptationConfig.formatBPM($0)) BPM" }
            tempoColor = .secondaryLabelColor
        }
        let pitchText = key ?? activeMetadata?.compactKeyText ?? activeMetadata?.compactRootNoteText.map { "♪\($0)" }
        let result = NSMutableAttributedString()
        let font = metaLabel.font ?? NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        if let tempoText {
            result.append(NSAttributedString(string: tempoText, attributes: [.font: font, .foregroundColor: tempoColor]))
        }
        if let pitchText {
            result.append(NSAttributedString(string: (result.length == 0 ? "" : " · ") + pitchText,
                                             attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        }
        metaLabel.attributedStringValue = result
    }

    private func updateClock(currentTime: TimeInterval, duration: TimeInterval) {
        guard duration > 0, duration < Double(Int.max / 10), currentTime.isFinite else {
            if lastClockTick != nil { timeLabel.stringValue = ""; lastClockTick = nil }
            return
        }
        let tenths = duration < 10
        let scale = tenths ? 10.0 : 1.0
        func ticks(_ seconds: TimeInterval) -> Int { Int(seconds * scale + 1e-9) }
        let tick = ticks(min(max(currentTime, 0), duration))
        guard tick != lastClockTick || duration != lastClockDuration else { return }
        lastClockTick = tick
        lastClockDuration = duration
        func format(_ count: Int) -> String {
            let seconds = tenths ? count / 10 : count
            let text = String(format: "%lld:%02lld", seconds / 60, seconds % 60)
            return tenths ? "\(text).\(count % 10)" : text
        }
        timeLabel.stringValue = "\(format(tick)) / \(format(ticks(duration)))"
    }

    public func updatePlayhead(currentTime: TimeInterval, duration: TimeInterval, isPlaying: Bool) {
        updateClock(currentTime: currentTime, duration: duration)
        let progress = duration > 0 ? min(max(currentTime / duration, 0), 1) : 0
        if !pianoRollView.isHidden {
            pianoRollView.isPlaying = isPlaying
            pianoRollView.progress = progress
        } else if !waveformView.isHidden {
            waveformView.isPlaying = isPlaying
            waveformView.progress = progress
        }
    }

    private func updateLoopAppearance() {
        loopButton.isOn = isLoopOn
        loopButton.setAccessibilityValue(isLoopOn ? "On" : "Off")
    }

    private func updateBPMAdaptAppearance() {
        let enabled = tempoConfig.isEnabled
        bpmWell.isActive = enabled
        bpmAdaptButton.offTintColor = enabled ? .controlAccentColor : .secondaryLabelColor
        bpmAdaptButton.setAccessibilityValue(enabled ? "On" : "Off")
        targetBPMField.isAdaptActive = enabled
        refreshMetaLabel()
    }

    private func updateVolumeIcon(_ vol: Float) {
        let bucket = vol <= 0.001 ? 0 : (vol < 0.35 ? 1 : (vol < 0.72 ? 2 : 3))
        guard bucket != lastVolumeIconBucket else { return }
        lastVolumeIconBucket = bucket
        muteButton.image = SymbolCache.image(named: Self.volumeSymbolNames[bucket])
        muteButton.setAccessibilityLabel(bucket == 0 ? "Unmute preview" : "Mute preview")
    }

    private func updateModeButton(_ mode: PreviewMode) {
        previewMode = mode
        let title = mode == .hover ? "Hover" : "Select"
        modeButton.title = title
        modeButton.image = SymbolCache.image(named: mode == .hover ? "cursorarrow.motionlines" : "hand.tap")
        modeButton.setAccessibilityValue(title)
        if case .empty = currentSnapshot.content {
            titleLabel.stringValue = mode == .hover ? "Hover a file to audition" : "Select a file to audition"
            titleLabel.textColor = .secondaryLabelColor
        }
    }

    @objc private func handleVolumeChanged() {
        let vol = Float(volumeSlider.doubleValue)
        if vol > 0.01 { savedVolumeBeforeMute = vol }
        updateVolumeIcon(vol)
        onVolumeChange?(vol)
    }
}
