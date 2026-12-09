import AppKit
import GlintCore

/// Compact, trackpad-friendly metadata & exclusion filter popover that stays bidirectionally synchronized
/// with `SearchQuery`'s text syntax so keyboard queries and GUI filtering share identical semantics.
@MainActor
public final class FilterPopoverViewController: NSViewController, NSTextFieldDelegate {
    private var state: SearchFilterState
    public var onFilterStateChanged: ((SearchFilterState) -> Void)?

    private let typeControl = FirstMouseSegmentedControl()
    private let bpmMinField = FirstMouseTextField()
    private let bpmMaxField = FirstMouseTextField()
    private let keyTonicPopup = FirstMousePopUpButton()
    private let keyModeControl = FirstMouseSegmentedControl()
    private let excludeField = FirstMouseTextField()
    private let resetButton = FirstMouseButton()

    private var isSyncingUI = false

    private let typeOptions: [(String, MusicFileCategory?)] = [
        ("Any", nil),
        ("Audio", .audio),
        ("MIDI", .midi),
        ("IR", .impulseResponse),
        ("Sampler", .sampler),
        ("Preset", .preset)
    ]

    private let tonicLabels = ["Any", "C", "C# / Db", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]

    public init(initialState: SearchFilterState) {
        self.state = initialState
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func updateState(_ newState: SearchFilterState) {
        guard newState != state else { return }
        self.state = newState
        if isViewLoaded {
            syncUIFromState()
        }
    }

    public override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        root.addSubview(stack)
        stack.pinEdges(to: root, insets: NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))

        // Header
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: "Search Filters")
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)

        resetButton.title = "Reset"
        resetButton.bezelStyle = .inline
        resetButton.font = .systemFont(ofSize: 11, weight: .medium)
        resetButton.onClick = { [weak self] in
            guard let self else { return }
            self.state = SearchFilterState()
            self.syncUIFromState()
            self.emitChange()
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headerRow.addArrangedSubview(titleLabel)
        headerRow.addArrangedSubview(spacer)
        headerRow.addArrangedSubview(resetButton)
        stack.addArrangedSubview(headerRow)

        // 1. Type
        stack.addArrangedSubview(makeSectionLabel("File Type"))
        typeControl.segmentCount = typeOptions.count
        typeControl.segmentStyle = .rounded
        typeControl.trackingMode = .selectOne
        typeControl.controlSize = .small
        for (i, opt) in typeOptions.enumerated() {
            typeControl.setLabel(opt.0, forSegment: i)
        }
        typeControl.target = self
        typeControl.action = #selector(handleTypeChanged)
        stack.addArrangedSubview(typeControl)

        // 2. BPM
        stack.addArrangedSubview(makeSectionLabel("BPM"))
        let bpmRow = NSStackView()
        bpmRow.orientation = .horizontal
        bpmRow.spacing = 6
        bpmRow.alignment = .centerY

        bpmMinField.placeholderString = "Min BPM"
        bpmMinField.controlSize = .small
        bpmMinField.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        bpmMinField.setAccessibilityLabel("Min BPM")

        let dashLbl = NSTextField(labelWithString: "–")
        dashLbl.textColor = .secondaryLabelColor

        bpmMaxField.placeholderString = "Max BPM"
        bpmMaxField.controlSize = .small
        bpmMaxField.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        bpmMaxField.setAccessibilityLabel("Max BPM")

        let clearBPMBtn = FirstMouseButton()
        clearBPMBtn.isBordered = false
        clearBPMBtn.image = SymbolCache.image(named: "xmark.circle.fill")
        clearBPMBtn.setAccessibilityLabel("Clear BPM")
        clearBPMBtn.contentTintColor = .tertiaryLabelColor
        clearBPMBtn.onClick = { [weak self] in
            guard let self else { return }
            self.state.bpmMin = nil
            self.state.bpmMax = nil
            self.bpmMinField.stringValue = ""
            self.bpmMaxField.stringValue = ""
            self.emitChange()
        }

        bpmRow.addArrangedSubview(bpmMinField)
        bpmRow.addArrangedSubview(dashLbl)
        bpmRow.addArrangedSubview(bpmMaxField)
        bpmRow.addArrangedSubview(clearBPMBtn)
        stack.addArrangedSubview(bpmRow)

        // 3. Musical Key
        stack.addArrangedSubview(makeSectionLabel("Key"))
        let keyRow = NSStackView()
        keyRow.orientation = .horizontal
        keyRow.spacing = 8
        keyRow.alignment = .centerY

        keyTonicPopup.controlSize = .small
        keyTonicPopup.addItems(withTitles: tonicLabels)
        keyTonicPopup.target = self
        keyTonicPopup.action = #selector(handleKeyChanged)

        keyModeControl.segmentCount = 2
        keyModeControl.segmentStyle = .rounded
        keyModeControl.trackingMode = .selectOne
        keyModeControl.controlSize = .small
        keyModeControl.setLabel("Major", forSegment: 0)
        keyModeControl.setLabel("Minor", forSegment: 1)
        keyModeControl.selectedSegment = 1
        keyModeControl.target = self
        keyModeControl.action = #selector(handleKeyChanged)

        keyRow.addArrangedSubview(keyTonicPopup)
        keyRow.addArrangedSubview(keyModeControl)
        stack.addArrangedSubview(keyRow)

        // 4. Exclusions
        stack.addArrangedSubview(makeSectionLabel("Exclude Words"))
        excludeField.setAccessibilityLabel("Exclude Words")
        excludeField.controlSize = .small
        excludeField.font = .systemFont(ofSize: 11.5)
        stack.addArrangedSubview(excludeField)

        for field in [bpmMinField, bpmMaxField, excludeField] {
            field.delegate = self
            field.focusRingType = .none
        }

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 326),
            headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bpmMinField.widthAnchor.constraint(equalToConstant: 86),
            bpmMaxField.widthAnchor.constraint(equalToConstant: 86),
            keyTonicPopup.widthAnchor.constraint(equalToConstant: 108),
            excludeField.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        root.setFrameSize(root.fittingSize)
        self.view = root
        syncUIFromState()
    }

    private func makeSectionLabel(_ text: String) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = .systemFont(ofSize: 10.5, weight: .semibold)
        lbl.textColor = .secondaryLabelColor
        return lbl
    }

    private func syncUIFromState() {
        isSyncingUI = true
        defer { isSyncingUI = false }

        // Type
        if let idx = typeOptions.firstIndex(where: { $0.1 == state.category }) {
            typeControl.selectedSegment = idx
        } else {
            typeControl.selectedSegment = 0
        }

        // BPM
        bpmMinField.stringValue = state.bpmMin.map(TempoAdaptationConfig.formatBPM) ?? ""
        bpmMaxField.stringValue = state.bpmMax.map(TempoAdaptationConfig.formatBPM) ?? ""

        // Key
        if let key = state.key {
            keyTonicPopup.selectItem(at: key.tonic + 1)
            keyModeControl.selectedSegment = (key.mode == .major) ? 0 : 1
            keyModeControl.isEnabled = true
        } else {
            keyTonicPopup.selectItem(at: 0)
            keyModeControl.isEnabled = false
        }

        // Exclusions
        excludeField.stringValue = state.excludedKeywords.joined(separator: " ")
        resetButton.isEnabled = !state.isEmpty
    }

    private func emitChange() {
        guard !isSyncingUI else { return }
        resetButton.isEnabled = !state.isEmpty
        onFilterStateChanged?(state)
    }

    @objc private func handleTypeChanged() {
        let idx = typeControl.selectedSegment
        guard idx >= 0, idx < typeOptions.count else { return }
        state.category = typeOptions[idx].1
        emitChange()
    }

    @objc private func handleKeyChanged() {
        let idx = keyTonicPopup.indexOfSelectedItem
        if idx <= 0 {
            state.key = nil
            keyModeControl.isEnabled = false
        } else {
            keyModeControl.isEnabled = true
            let mode: MusicalMode = (keyModeControl.selectedSegment == 0) ? .major : .minor
            state.key = MusicalKey(tonic: idx - 1, mode: mode)
        }
        emitChange()
    }

    public func controlTextDidChange(_ obj: Notification) {
        guard !isSyncingUI, let field = obj.object as? NSTextField else { return }
        if field === bpmMinField {
            state.bpmMin = readBPMBound(from: field)
            emitChange()
        } else if field === bpmMaxField {
            state.bpmMax = readBPMBound(from: field)
            emitChange()
        } else if field === excludeField {
            let words = excludeField.stringValue
                .components(separatedBy: .whitespacesAndNewlines)
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-")).lowercased() }
                .filter { !$0.isEmpty }
            state.excludedKeywords = words
            emitChange()
        }
    }

    private func readBPMBound(from field: NSTextField) -> Double? {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Double(text), value.isFinite, value >= 0 else { return nil }
        return value
    }
}
