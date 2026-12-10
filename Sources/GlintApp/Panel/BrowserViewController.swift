import AppKit
import GlintCore

/// Empty header areas act as the drag handle of the borderless panel (Spotlight-style repositioning).
private final class DragHandleView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

/// An ordinary NSButton cell with a shared leading icon slot and a fixed label origin.
/// Draw both pieces with AppKit, but keep it from centering different-width image/title pairs.
private final class SearchScopeButtonCell: NSButtonCell {
    static let labelFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    private static let inset: CGFloat = 6
    private static let iconWidth: CGFloat = 17
    private static let titleX: CGFloat = inset + iconWidth + 5

    static func width(titles: [String]) -> CGFloat {
        let widest = titles.map { ($0 as NSString).size(withAttributes: [.font: labelFont]).width }.max() ?? 0
        return ceil(widest) + titleX + inset
    }

    override func imageRect(forBounds bounds: NSRect) -> NSRect {
        let size = image?.size ?? .zero
        return NSRect(x: bounds.minX + Self.inset + (Self.iconWidth - size.width) / 2,
                      y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    override func titleRect(forBounds bounds: NSRect) -> NSRect {
        NSRect(x: bounds.minX + Self.titleX, y: bounds.minY,
               width: max(0, bounds.width - Self.titleX - Self.inset), height: bounds.height)
    }

    override func drawInterior(withFrame frame: NSRect, in controlView: NSView) {
        if let image { drawImage(image, withFrame: imageRect(forBounds: frame), in: controlView) }
        let color = (controlView as? NSButton)?.contentTintColor ?? .secondaryLabelColor
        let label = NSAttributedString(string: title, attributes: [.font: Self.labelFont, .foregroundColor: color])
        _ = drawTitle(label, withFrame: titleRect(forBounds: frame), in: controlView)
    }
}

/// Existing result/pending status reserves its established maximum width only while visible.
/// Counts and scope changes must never alter the search editor's geometry.
private final class SearchStatusLabel: NSTextField {
    override var intrinsicContentSize: NSSize {
        NSSize(width: isHidden ? 0 : 150, height: super.intrinsicContentSize.height)
    }

    override var isHidden: Bool {
        didSet { if isHidden != oldValue { invalidateIntrinsicContentSize() } }
    }
}

/// Compact header strip shown ONLY when Acoustic Similarity Search is active (0pt height otherwise).
/// Lets the user identify & A/B audition the seed sample, navigate chained seeds, and return cleanly.
@MainActor
private final class SimilarContextBannerView: NSView {
    private let backButton = PanelSymbolButton(symbolName: "chevron.left", pointSize: 11, weight: .semibold, accessibilityLabel: "Back")
    private let seedButton = PanelTextButton(title: "", symbolName: "dot.radiowaves.left.and.right", accessibilityLabel: "Audition Seed")
    private let statusLabel = NSTextField(labelWithString: "")
    private let closeButton = PanelSymbolButton(symbolName: "xmark.circle.fill", pointSize: 12.5, weight: .medium, accessibilityLabel: "Exit Similar Search")
    private let bottomDivider = HairlineView()

    var onBack: (() -> Void)?
    var onPreviewSeed: (() -> Void)?
    var onClose: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.07).cgColor
        }
    }

    private func setup() {
        wantsLayer = true
        backButton.onClick = { [weak self] in self?.onBack?() }

        seedButton.offTintColor = .controlAccentColor
        seedButton.lineBreakMode = .byTruncatingMiddle
        seedButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        seedButton.onClick = { [weak self] in self?.onPreviewSeed?() }

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        closeButton.offTintColor = .tertiaryLabelColor
        closeButton.onClick = { [weak self] in self?.onClose?() }

        addSubview(backButton)
        addSubview(seedButton)
        addSubview(statusLabel)
        addSubview(closeButton)
        addSubview(bottomDivider)

        NSLayoutConstraint.activate([
            backButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            backButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            backButton.widthAnchor.constraint(equalToConstant: 22),
            backButton.heightAnchor.constraint(equalToConstant: 22),

            seedButton.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: 2),
            seedButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            seedButton.trailingAnchor.constraint(lessThanOrEqualTo: statusLabel.leadingAnchor, constant: -8),

            statusLabel.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -6),
            statusLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 22),
            closeButton.heightAnchor.constraint(equalToConstant: 22),

            bottomDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomDivider.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    func configure(seedName: String, statusText: String) {
        seedButton.title = "Similar to “\(seedName)”"
        statusLabel.stringValue = statusText
    }
}

/// Main Spotlight-style browser panel.
///
/// Material model: ONE `NSGlassEffectView` (regular) is the panel's only material. Search header, folder
/// sidebar, file list and preview strip are sections of that surface separated by hairlines.
/// No nested glass controls or additional content backdrop.
@MainActor
public final class BrowserViewController: NSViewController, NSTextFieldDelegate, NSSplitViewDelegate, NSPopoverDelegate {
    private struct DirtyFlags: OptionSet {
        let rawValue: UInt8
        static let sidebarTree = DirtyFlags(rawValue: 1 << 0)
        static let sidebarBadges = DirtyFlags(rawValue: 1 << 1)
        static let content = DirtyFlags(rawValue: 1 << 2)
        static let recentCount = DirtyFlags(rawValue: 1 << 3)
    }

    private struct ContentRequest {
        let target: BrowserContentTarget
        let viewport: BrowserViewport
    }

    private let libraryManager: LibraryManager
    private let audioEngine: AudioPreviewEngine
    private let stateStore: BrowserStateStore
    public let hoverController: HoverPreviewController

    // The panel's single material.
    private let panelGlass = NSGlassEffectView()
    private let surface = NSView()

    // Header (search) section
    private let headerBar = DragHandleView()
    private let searchIcon = NSImageView()
    private let searchField = FirstMouseTextField()
    private let searchMetaLabel = SearchStatusLabel(labelWithString: "")
    private let clearSearchButton = PanelSymbolButton(symbolName: "xmark.circle.fill", pointSize: 13, weight: .medium, accessibilityLabel: "Clear Search")
    private let filterButton = PanelSymbolButton(symbolName: "line.3.horizontal.decrease.circle", pointSize: 14, weight: .regular, accessibilityLabel: "Filters")
    private let scopeButton = PanelSymbolButton(symbolName: "books.vertical", pointSize: 11, accessibilityLabel: "Search Scope",
                                                buttonCell: SearchScopeButtonCell(textCell: ""))
    private let settingsButton = PanelSymbolButton(symbolName: "gearshape", pointSize: 13.5, weight: .regular, accessibilityLabel: "Settings")
    private let headerSeparator = HairlineView()

    // Content section
    private let splitView = NSSplitView()
    private let rightPaneHost = NSView()
    private let similarBanner = SimilarContextBannerView()
    private var similarBannerHeightConstraint: NSLayoutConstraint?

    // Preview section
    private let previewSeparator = HairlineView()

    public let sidebarVC: FolderSidebarViewController
    public let fileListVC: FileListViewController
    private let previewBar = PreviewBarView()

    private var filterPopover: NSPopover?
    private var filterPopoverVC: FilterPopoverViewController?
    private var inspectorPopover: NSPopover?
    private var inspectorPopoverVC: MetadataInspectorViewController?

    private var navState: BrowserNavigationState
    private var pendingContent: (request: ContentRequest, task: Task<Void, Never>)?
    private var hasHydratedInitialState = false
    private var isPanelPresented = false
    private var dirtyFlags: DirtyFlags = []
    private var observers: [NSObjectProtocol] = []
    private var isRestoringSplit = false
    /// Ignore the transient equal-halves layout NSSplitView produces before the first real size.
    private var lastSplitLayoutWidth: CGFloat = 0
    private var lastFilterActiveState: Bool?

    public var onRequestOpenSettings: (() -> Void)?
    public var onRequestAddLibrary: (() -> Void)?
    public var onDragBegan: (() -> Void)?
    public var onDragEnded: ((Bool) -> Bool)?

    public init(
        libraryManager: LibraryManager,
        audioEngine: AudioPreviewEngine,
        stateStore: BrowserStateStore
    ) {
        self.libraryManager = libraryManager
        self.audioEngine = audioEngine
        self.stateStore = stateStore
        let initialState = stateStore.state
        self.hoverController = HoverPreviewController(previewMode: initialState.previewMode)
        self.sidebarVC = FolderSidebarViewController(libraryManager: libraryManager)
        self.fileListVC = FileListViewController()
        self.navState = BrowserNavigationState(
            folderPath: initialState.selectedFolderPath,
            searchScope: initialState.searchScope,
            initialSearchQuery: initialState.searchQuery
        )
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    isolated deinit {
        pendingContent?.task.cancel()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public override func loadView() {
        let container = NSView(frame: NSRect(origin: .zero, size: PanelGeometry.preferredSize))

        // One unmodified native material. AppKit owns tint, transparency and accessibility adaptation.
        panelGlass.style = .regular
        panelGlass.effectIsInteractive = false
        panelGlass.cornerRadius = PanelStyle.panelCornerRadius
        surface.translatesAutoresizingMaskIntoConstraints = false
        panelGlass.contentView = surface
        container.addSubview(panelGlass)
        panelGlass.pinEdges(to: container)

        setupHeader()
        setupContentSplit()
        setupPreviewBar()

        for v in [headerBar, headerSeparator, splitView, previewSeparator, previewBar] as [NSView] {
            surface.addSubview(v)
        }

        NSLayoutConstraint.activate([
            headerBar.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            headerBar.topAnchor.constraint(equalTo: surface.topAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: PanelStyle.headerHeight),

            headerSeparator.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            headerSeparator.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            headerSeparator.topAnchor.constraint(equalTo: headerBar.bottomAnchor),

            splitView.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            splitView.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            splitView.topAnchor.constraint(equalTo: headerSeparator.bottomAnchor),
            splitView.bottomAnchor.constraint(equalTo: previewSeparator.topAnchor),

            previewSeparator.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            previewSeparator.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            previewSeparator.bottomAnchor.constraint(equalTo: previewBar.topAnchor),

            previewBar.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            previewBar.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            previewBar.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
            previewBar.heightAnchor.constraint(equalToConstant: PanelStyle.previewStripHeight)
        ])

        self.view = container
        wireCallbacks()
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        let width = splitView.bounds.width
        guard width > CGFloat(BrowserState.minSidebarWidth) * 2, width != lastSplitLayoutWidth else { return }
        lastSplitLayoutWidth = width
        applySavedSidebarWidth()
    }

    private func applySavedSidebarWidth() {
        let saved = CGFloat(stateStore.state.sidebarWidth)
        let target = min(max(saved, CGFloat(BrowserState.minSidebarWidth)), maximumSidebarWidth)
        isRestoringSplit = true
        splitView.setPosition(target.rounded(), ofDividerAt: 0)
        isRestoringSplit = false
    }

    private func setupHeader() {
        headerBar.translatesAutoresizingMaskIntoConstraints = false

        searchIcon.translatesAutoresizingMaskIntoConstraints = false
        searchIcon.image = SymbolCache.image(named: "magnifyingglass", pointSize: 16, weight: .regular)
        searchIcon.setAccessibilityElement(false)
        searchIcon.contentTintColor = .secondaryLabelColor

        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 18, weight: .regular)
        searchField.cell?.isScrollable = true
        searchField.cell?.wraps = false
        searchField.cell?.usesSingleLineMode = true
        searchField.placeholderString = "Search samples"
        searchField.setAccessibilityLabel("Search samples")
        searchField.delegate = self
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        searchMetaLabel.translatesAutoresizingMaskIntoConstraints = false
        searchMetaLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        searchMetaLabel.textColor = .secondaryLabelColor
        searchMetaLabel.lineBreakMode = .byTruncatingTail
        searchMetaLabel.isHidden = true
        searchMetaLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        clearSearchButton.offTintColor = .tertiaryLabelColor
        clearSearchButton.isHidden = true
        clearSearchButton.onClick = { [weak self] in
            guard let self else { return }
            self.searchField.stringValue = ""
            self.handleSearchTextChanged()
            self.focusSearchField(selectAll: false)
        }

        filterButton.onClick = { [weak self] in self?.toggleFilterPopover() }

        scopeButton.onClick = { [weak self] in self?.toggleSearchScope() }
        scopeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        scopeButton.imagePosition = .imageLeading
        scopeButton.font = SearchScopeButtonCell.labelFont
        let scopeWidth = SearchScopeButtonCell.width(titles: [SearchScope.allLibraries.displayTitle, SearchScope.currentFolder.displayTitle])
        scopeButton.widthAnchor.constraint(equalToConstant: scopeWidth).isActive = true

        settingsButton.onClick = { [weak self] in self?.onRequestOpenSettings?() }

        for v in [searchIcon, searchField, searchMetaLabel, clearSearchButton, filterButton, scopeButton, settingsButton] as [NSView] {
            headerBar.addSubview(v)
        }

        NSLayoutConstraint.activate([
            searchIcon.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: PanelStyle.horizontalInset + 3),
            searchIcon.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            searchIcon.widthAnchor.constraint(equalToConstant: 20),

            searchField.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 9),
            searchField.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            searchField.trailingAnchor.constraint(equalTo: searchMetaLabel.leadingAnchor, constant: -8),

            searchMetaLabel.trailingAnchor.constraint(equalTo: clearSearchButton.leadingAnchor, constant: -4),
            searchMetaLabel.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            searchMetaLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 150),

            clearSearchButton.trailingAnchor.constraint(equalTo: filterButton.leadingAnchor, constant: -6),
            clearSearchButton.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            clearSearchButton.widthAnchor.constraint(equalToConstant: 22),
            clearSearchButton.heightAnchor.constraint(equalToConstant: 22),

            filterButton.trailingAnchor.constraint(equalTo: scopeButton.leadingAnchor, constant: -4),
            filterButton.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            filterButton.widthAnchor.constraint(equalToConstant: 28),
            filterButton.heightAnchor.constraint(equalToConstant: 28),

            scopeButton.trailingAnchor.constraint(equalTo: settingsButton.leadingAnchor, constant: -4),
            scopeButton.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            scopeButton.heightAnchor.constraint(equalToConstant: 28),

            settingsButton.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -10),
            settingsButton.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            settingsButton.widthAnchor.constraint(equalToConstant: 28),
            settingsButton.heightAnchor.constraint(equalToConstant: 28)
        ])

        updateScopeButtonUI()
        updateFilterButtonUI()
    }

    private func setupContentSplit() {
        addChild(sidebarVC)
        addChild(fileListVC)

        // Right pane combines collapsible Similar Context Banner (0pt when inactive) + File List
        rightPaneHost.translatesAutoresizingMaskIntoConstraints = false
        similarBanner.translatesAutoresizingMaskIntoConstraints = false
        similarBanner.isHidden = true
        fileListVC.view.translatesAutoresizingMaskIntoConstraints = false

        rightPaneHost.addSubview(similarBanner)
        rightPaneHost.addSubview(fileListVC.view)

        let bannerHeight = similarBanner.heightAnchor.constraint(equalToConstant: 0)
        self.similarBannerHeightConstraint = bannerHeight

        NSLayoutConstraint.activate([
            similarBanner.leadingAnchor.constraint(equalTo: rightPaneHost.leadingAnchor),
            similarBanner.trailingAnchor.constraint(equalTo: rightPaneHost.trailingAnchor),
            similarBanner.topAnchor.constraint(equalTo: rightPaneHost.topAnchor),
            bannerHeight,

            fileListVC.view.leadingAnchor.constraint(equalTo: rightPaneHost.leadingAnchor),
            fileListVC.view.trailingAnchor.constraint(equalTo: rightPaneHost.trailingAnchor),
            fileListVC.view.topAnchor.constraint(equalTo: similarBanner.bottomAnchor),
            fileListVC.view.bottomAnchor.constraint(equalTo: rightPaneHost.bottomAnchor)
        ])

        splitView.translatesAutoresizingMaskIntoConstraints = false
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.delegate = self

        splitView.addArrangedSubview(sidebarVC.view)
        splitView.addArrangedSubview(rightPaneHost)
        splitView.setHoldingPriority(.init(450), forSubviewAt: 0)
        splitView.setHoldingPriority(.defaultLow, forSubviewAt: 1)
    }

    private func setupPreviewBar() {
        previewBar.translatesAutoresizingMaskIntoConstraints = false
        let state = stateStore.state
        let tempoConfig = TempoAdaptationConfig(isEnabled: state.isBPMAdaptEnabled, targetBPM: state.targetBPM)
        audioEngine.loopEnabled = state.isLoopEnabled
        audioEngine.volume = state.volume
        audioEngine.tempoConfig = tempoConfig
        fileListVC.setTempoConfig(tempoConfig)
        previewBar.configure(
            mode: state.previewMode,
            looping: state.isLoopEnabled,
            volume: state.volume,
            tempoConfig: tempoConfig
        )
        previewBar.playbackProgressProvider = { [weak self] in
            self?.audioEngine.playbackProgress ?? PlaybackProgress(isPlaying: false, currentTime: 0, duration: 0)
        }
        previewBar.apply(snapshot: .idle)
    }

    private func wireCallbacks() {
        sidebarVC.displayedFolderPathProvider = { [weak self] in
            guard let self, case .browse = self.navState.mode,
                  case .folder(let path) = self.navState.activeContentTarget() else { return nil }
            return path
        }

        sidebarVC.onSelectFolder = { [weak self] path in
            guard let self else { return }
            let transition = self.navState.selectFolder(path)
            self.applyNavigationTransition(transition)
            self.persistState()
        }

        sidebarVC.onSelectRecentlyUsed = { [weak self] in
            guard let self else { return }
            let transition = self.navState.selectRecentlyUsed()
            self.applyNavigationTransition(transition)
            self.persistState()
        }

        sidebarVC.onRequestClearHistory = { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.libraryManager.clearUsageHistory()
                if self.navState.isViewingRecentlyUsed && !self.navState.isSearchActive && !self.navState.isSimilarModeActive {
                    self.loadContent(ContentRequest(target: .history, viewport: .top))
                }
            }
        }

        sidebarVC.onRequestAddLibrary = { [weak self] in
            self?.onRequestAddLibrary?()
        }

        sidebarVC.onExpansionChanged = { [weak self] in
            self?.persistState()
        }

        similarBanner.onBack = { [weak self] in
            self?.stepBackFromSimilarMode()
        }
        similarBanner.onPreviewSeed = { [weak self] in
            guard let self, let seed = self.navState.activeSimilarSeed else { return }
            self.audioEngine.preview(entry: seed, autoPlay: true)
        }
        similarBanner.onClose = { [weak self] in
            self?.exitSimilarMode()
        }

        fileListVC.onSelectionChanged = { [weak self] entries in
            guard let self else { return }
            self.applyHoverAction(self.hoverController.handleSelectionChanged(to: entries.first))
            self.persistState()
        }

        fileListVC.onDoubleClickEntry = { [weak self] entry in
            guard let self else { return }
            if entry.isDirectory {
                let transition = self.navState.openSubfolder(entry.path)
                self.sidebarVC.selectFolder(atPath: entry.path, expandAncestors: true, notify: false, applyAccordion: true)
                self.applyNavigationTransition(transition)
                self.persistState()
            } else {
                self.audioEngine.preview(entry: entry, autoPlay: true)
            }
        }

        fileListVC.onPointerMoved = { [weak self] screenPoint, entry in
            guard let self else { return }
            self.applyHoverAction(self.hoverController.handlePointerMoved(to: screenPoint, fileUnderCursor: entry))
        }

        fileListVC.onPointerExited = { [weak self] in
            self?.hoverController.handlePointerExitedList()
        }

        fileListVC.onScrollOrReload = { [weak self] entryUnderCursor in
            self?.hoverController.handleContentOrScrollDidChange(fileUnderCursor: entryUnderCursor)
        }

        fileListVC.onDragBegan = { [weak self] in
            guard let self else { return }
            self.onDragBegan?() // Hide synchronously before audio/analysis housekeeping.
            _ = self.dismissActivePopoversIfAny()
            _ = self.hoverController.handleDragBegan()
            self.audioEngine.stopPlayback()
            self.previewBar.stopPlayheadTimer()
            self.libraryManager.analysisCoordinator.setInteractiveActivityBusy(true)
        }

        fileListVC.onDragEnded = { [weak self] succeeded, draggedEntries in
            guard let self else { return }
            self.libraryManager.analysisCoordinator.setInteractiveActivityBusy(false)
            if succeeded, !draggedEntries.isEmpty {
                self.libraryManager.recordDropUsage(entries: draggedEntries)
            }
            let restored = self.onDragEnded?(succeeded) == true
            if restored {
                self.hoverController.handleDragEnded(
                    panelRestored: true,
                    pointerScreenPoint: NSEvent.mouseLocation,
                    fileUnderCursor: self.fileListVC.fileUnderCurrentCursor()
                )
            } else {
                self.hoverController.handleDragEnded(panelRestored: false, pointerScreenPoint: nil, fileUnderCursor: nil)
            }
        }

        fileListVC.onRequestPlay = { [weak self] entry in
            self?.audioEngine.preview(entry: entry, autoPlay: true)
        }

        fileListVC.onRequestFindSimilar = { [weak self] entry in
            self?.startSimilaritySearch(for: entry)
        }

        fileListVC.onRequestInspectMetadata = { [weak self] entry, anchorView in
            self?.showMetadataInspector(for: entry, relativeTo: anchorView)
        }

        fileListVC.onRequestRemoveFromHistory = { [weak self] entry in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.libraryManager.removeUsageHistory(path: entry.path)
                if self.navState.isViewingRecentlyUsed && !self.navState.isSearchActive && !self.navState.isSimilarModeActive {
                    self.loadContent(ContentRequest(target: .history, viewport: .top))
                }
            }
        }

        previewBar.onTogglePlay = { [weak self] in
            guard let self else { return }
            self.audioEngine.togglePlayPause(for: self.fileListVC.primarySelectedEntry)
        }

        previewBar.onToggleLoop = { [weak self] looping in
            guard let self else { return }
            self.audioEngine.loopEnabled = looping
            self.persistState()
        }

        previewBar.onModeChange = { [weak self] mode in
            guard let self else { return }
            self.hoverController.previewMode = mode
            self.persistState()
        }

        previewBar.onVolumeChange = { [weak self] volume in
            guard let self else { return }
            self.audioEngine.volume = volume
            self.persistState()
        }

        previewBar.onSeek = { [weak self] progress in
            self?.audioEngine.seek(normalizedProgress: progress)
        }

        previewBar.onTempoConfigChange = { [weak self] config in
            guard let self else { return }
            self.audioEngine.tempoConfig = config
            self.fileListVC.setTempoConfig(config)
            self.persistState()
        }

        previewBar.onFinishEditingTargetBPM = { [weak self] in
            self?.fileListVC.focusTable()
        }

        previewBar.onRequestFindSimilar = { [weak self] entry in
            self?.startSimilaritySearch(for: entry)
        }

        previewBar.onRequestInspectMetadata = { [weak self] entry, anchorView in
            self?.showMetadataInspector(for: entry, relativeTo: anchorView)
        }

        audioEngine.onSnapshotChange = { [weak self] snapshot in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.libraryManager.analysisCoordinator.setInteractiveActivityBusy(snapshot.isPlaying || self.hoverController.isDragging)
                guard self.isPanelPresented else { return }
                self.applyPreviewSnapshot(snapshot)
            }
        }
        wireNotifications()
    }

    private func applyHoverAction(_ action: HoverAction) {
        switch action {
        case .startPreview(let entry): audioEngine.preview(entry: entry, autoPlay: true)
        case .stopPreview: audioEngine.stopPlayback()
        case .none: break
        }
    }

    private func applyPreviewSnapshot(_ snapshot: PreviewSnapshot) {
        let knownMeta = snapshot.activeFilePath.flatMap { fileListVC.metadata(forPath: $0) }
        previewBar.apply(snapshot: snapshot, metadata: knownMeta)
        fileListVC.setAuditioningFilePath(snapshot.isPlaying ? snapshot.activeFilePath : nil)
        if knownMeta == nil, let path = snapshot.activeFilePath {
            Task { @MainActor [weak self] in
                guard let self, let rec = await self.hydrateMetadata(forPath: path, priority: .utility) else { return }
                self.previewBar.updateActiveMetadata(rec)
            }
        }
    }

    private func fileEntryWithCurrentSignature(_ base: FileEntry) -> FileEntry {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: base.path) else { return base }
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? base.fileSize
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? base.modificationTime
        guard fileSize != base.fileSize || abs(mtime - base.modificationTime) >= 0.001 else { return base }
        return FileEntry(
            path: base.path,
            name: base.name,
            parentPath: base.parentPath,
            displayParentPath: base.displayParentPath,
            libraryID: base.libraryID,
            libraryName: base.libraryName,
            category: base.category,
            fileSize: fileSize,
            modificationTime: mtime,
            isDirectory: base.isDirectory,
            metadata: base.metadata,
            usageStats: base.usageStats,
            similarityTier: base.similarityTier
        )
    }

    private func hydrateMetadata(forPath path: String, entry: FileEntry? = nil, priority: TaskPriority) async -> FileMetadataRecord? {
        var shouldRepairOverride = false
        if let cached = await libraryManager.searchIndex.metadata(forPath: path) {
            let isStale = entry.map { !cached.matchesFile($0) } ?? false
            guard !cached.hasTechnicalMetadata || isStale, FileManager.default.fileExists(atPath: path) else { return cached }
            shouldRepairOverride = !cached.hasTechnicalMetadata
                || cached.bpmSource == .user || cached.keySource == .user || cached.rootNoteSource == .user
        }
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let target = fileEntryWithCurrentSignature(entry ?? FileEntry(path: path))
        let fast = await Task.detached(priority: priority) {
            MetadataExtractor.extractFastMetadata(for: target)
        }.value
        guard shouldRepairOverride, let override = await libraryManager.searchIndex.userMetadataOverride(forPath: path) else { return fast }
        if let repaired = try? await libraryManager.searchIndex.setUserMetadataOverride(override, for: target, baseMetadata: fast) {
            return repaired
        }
        return override.applying(to: fast)
    }

    private func observe(_ name: Notification.Name, object: Any? = nil, _ body: @escaping @MainActor (BrowserViewController) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { guard let self else { return }; body(self) }
        })
    }

    private func observe<Payload: Sendable>(
        _ name: Notification.Name,
        object: Any? = nil,
        extract: @escaping @Sendable (Notification) -> Payload?,
        _ body: @escaping @MainActor (BrowserViewController, Payload) -> Void
    ) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] note in
            guard let payload = extract(note) else { return }
            MainActor.assumeIsolated { guard let self else { return }; body(self, payload) }
        })
    }

    private func wireNotifications() {
        observe(LibraryManager.librariesDidUpdateNotification) { vc in
            guard vc.isPanelPresented else { vc.dirtyFlags.insert([.sidebarTree, .content]); return }
            vc.sidebarVC.rebuildTree(preservingExpansionAndSelection: true)
            if vc.navState.isSearchActive || vc.navState.isSimilarModeActive {
                vc.reloadCurrentTarget(viewport: vc.currentViewport)
            }
        }
        observe(LibraryManager.fileTreeDidReconcileNotification, object: libraryManager,
                extract: { $0.userInfo?["change"] as? LibraryFileChange }) { vc, change in
            let affectsContent = vc.navState.isAffected(by: change)
            guard vc.isPanelPresented else {
                vc.dirtyFlags.insert(.sidebarTree)
                if affectsContent { vc.dirtyFlags.insert(.content) }
                return
            }
            vc.sidebarVC.reconcileOutline(change)
            if affectsContent { vc.reloadCurrentTarget(viewport: vc.pendingContent?.request.viewport ?? vc.currentViewport) }
        }
        observe(LibraryManager.libraryStatusDidChangeNotification) { vc in
            guard vc.isPanelPresented else { vc.dirtyFlags.insert(.sidebarBadges); return }
            vc.sidebarVC.refreshLibraryStatusBadges()
        }
        observe(LibraryManager.volumeDidUnmountNotification,
                extract: { ($0.userInfo?["volumePath"] as? String) ?? "" }) { vc, rawPath in
            let volPath = rawPath.isEmpty ? nil : rawPath
            vc.audioEngine.handleVolumeUnmounted(volumePath: volPath)
            guard vc.isPanelPresented else { vc.dirtyFlags.insert([.sidebarTree, .content]); return }
            if let folder = vc.navState.currentFolderPath, !FileManager.default.fileExists(atPath: folder) {
                vc.reloadCurrentTarget(viewport: vc.currentViewport)
            }
        }
        // Update visible rows & preview bar IN-PLACE when background metadata/BPM/Key arrives (zero row movement!)
        observe(BackgroundAnalysisCoordinator.metadataDidUpdateNotification,
                extract: { $0.userInfo?[BackgroundAnalysisCoordinator.updatedPathsUserInfoKey] as? [String] }) { vc, updatedPaths in
            guard !updatedPaths.isEmpty else { return }
            guard vc.isPanelPresented else { vc.dirtyFlags.insert(.content); return }
            let activePreviewPath = vc.audioEngine.activeFilePath
            let relevant = updatedPaths.filter { vc.fileListVC.containsPath($0) || $0 == activePreviewPath }
            guard !relevant.isEmpty else { return }
            Task { @MainActor [weak vc] in
                guard let vc else { return }
                let metaMap = await vc.libraryManager.searchIndex.metadataByPaths(relevant)
                guard vc.isPanelPresented else { vc.dirtyFlags.insert(.content); return }
                vc.fileListVC.updateMetadataInPlace(metaMap)
                if let activePath = activePreviewPath, let m = metaMap[activePath] {
                    vc.previewBar.updateActiveMetadata(m)
                    vc.audioEngine.updateActiveMetadata(m)
                }
            }
        }
        observe(LibraryManager.usageHistoryDidUpdateNotification) { vc in
            guard vc.isPanelPresented else { vc.dirtyFlags.insert(.recentCount); return }
            vc.refreshRecentlyUsedCount()
        }
    }

    // MARK: - Panel Visibility Lifecycle

    public func handlePanelWillShow() {
        isPanelPresented = true
        audioEngine.warmUp()
        libraryManager.analysisCoordinator.setPanelVisible(true)

        if !hasHydratedInitialState {
            hasHydratedInitialState = true
            dirtyFlags = []
            restorePersistedState()
            refreshRecentlyUsedCount()
        } else {
            let flags = dirtyFlags
            dirtyFlags = []
            if flags.contains(.sidebarTree) {
                sidebarVC.rebuildTree(preservingExpansionAndSelection: true)
            } else if flags.contains(.sidebarBadges) {
                sidebarVC.refreshLibraryStatusBadges()
            }
            if flags.contains(.recentCount) || navState.isViewingRecentlyUsed {
                refreshRecentlyUsedCount()
            }
            if let pendingContent, pendingContent.task.isCancelled {
                loadContent(pendingContent.request)
            } else if flags.contains(.content) || (navState.isViewingRecentlyUsed && !navState.isSearchActive && !navState.isSimilarModeActive) {
                reloadCurrentTarget(viewport: currentViewport)
            }
        }

        applyPreviewSnapshot(audioEngine.snapshot)
    }

    public func handlePanelDidShow() {
        let underCursor = fileListVC.fileUnderCurrentCursor(includingPresentationFade: true)
        hoverController.handlePanelDidShow(
            initialPointerScreenPoint: NSEvent.mouseLocation,
            fileUnderCursor: underCursor
        )
        if navState.isSearchActive || fileListVC.selectedEntries.isEmpty {
            focusSearchField(selectAll: false)
        } else {
            fileListVC.focusTable()
        }
    }

    public func handlePanelWillHide() {
        isPanelPresented = false
        fileListVC.dismissRowToolTip()
        _ = dismissActivePopoversIfAny()
        persistState(asyncDiskWrite: true)
        _ = hoverController.handlePanelWillHide()
        previewBar.stopPlayheadTimer()
        libraryManager.analysisCoordinator.setPanelVisible(false)
        pendingContent?.task.cancel()
        libraryManager.analysisCoordinator.setInteractiveActivityBusy(false)
        audioEngine.scheduleIdleSleep(after: 0.35, stopAfter: 12.0, trimAfter: 60.0)
        fileListVC.setAuditioningFilePath(nil)

        // Release in-memory similarity matrix while hidden so idle RAM stays minimal.
        Task.detached(priority: .utility) { [similarityEngine = libraryManager.similarityEngine] in
            await similarityEngine.evictCache()
        }
    }

    public func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover else { return }
        if closed === filterPopover {
            filterPopover = nil
            filterPopoverVC = nil
        } else if closed === inspectorPopover {
            inspectorPopover = nil
            inspectorPopoverVC = nil
        }
    }

    @discardableResult
    public func dismissActivePopoversIfAny() -> Bool {
        var dismissed = false
        if let pop = filterPopover, pop.isShown {
            pop.performClose(nil)
            dismissed = true
        }
        if let pop = inspectorPopover, pop.isShown {
            pop.performClose(nil)
            dismissed = true
        }
        return dismissed
    }

    // MARK: - Popovers (Trackpad Filter Popover & Metadata Inspector)

    private func toggleFilterPopover() {
        if let existing = filterPopover, existing.isShown {
            existing.performClose(nil)
            return
        }
        let currentState = SearchQuery(searchField.stringValue).extractedFilterState
        let vc = FilterPopoverViewController(initialState: currentState)
        vc.onFilterStateChanged = { [weak self] newState in
            guard let self else { return }
            let existingQuery = SearchQuery(self.searchField.stringValue)
            let updatedText = existingQuery.applying(filterState: newState)
            guard updatedText != existingQuery.rawQuery else { return }
            self.searchField.stringValue = updatedText
            self.handleSearchTextChanged()
        }
        let pop = NSPopover()
        pop.contentViewController = vc
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self
        self.filterPopoverVC = vc
        self.filterPopover = pop
        pop.show(relativeTo: filterButton.bounds, of: filterButton, preferredEdge: .maxY)
    }

    private func showMetadataInspector(for entry: FileEntry, relativeTo anchorView: NSView) {
        if let existing = inspectorPopover, existing.isShown {
            existing.performClose(nil)
        }

        let snapshot = audioEngine.snapshot
        let midiTempoState: PreviewTempoState
        if case .midi(let auditioned, _) = snapshot.content, auditioned.path == entry.path {
            midiTempoState = snapshot.tempoState
        } else {
            midiTempoState = .inactive
        }
        let vc = MetadataInspectorViewController(
            entry: entry,
            metadata: entry.metadata,
            usage: entry.usageStats,
            embeddingStatus: .pending,
            tempoConfig: audioEngine.tempoConfig,
            midiTempoState: midiTempoState
        )
        let pop = NSPopover()
        pop.contentViewController = vc
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self

        vc.onRequestFindSimilar = { [weak self, weak pop] target in
            pop?.performClose(nil)
            self?.startSimilaritySearch(for: target)
        }
        vc.onRequestRevealInFinder = { [weak pop] target in
            pop?.performClose(nil)
            NSWorkspace.shared.activateFileViewerSelecting([target.url])
        }
        vc.onRequestAnalyzeNow = { [weak self, weak vc] target in
            guard let self else { return }
            Task { @MainActor [weak self, weak vc] in
                guard let self else { return }
                let updated = await self.libraryManager.analysisCoordinator.analyzeFileOnDemand(target)
                let usage = await self.libraryManager.searchIndex.usageStats(forPath: target.path)
                let embStatus = await self.libraryManager.searchIndex.embeddingStatus(forPath: target.path)
                vc?.update(metadata: updated, usage: usage, embeddingStatus: embStatus, analyzing: false)
                self.fileListVC.updateMetadataInPlace([target.path: updated])
                self.previewBar.updateActiveMetadata(updated)
            }
        }
        vc.onSaveUserMetadataOverride = { [weak self, weak vc] target, override, baseMetadata in
            guard let self else { return }
            vc?.markCorrectionSaveStarted()
            Task { @MainActor [weak self, weak vc] in
                guard let self else { return }
                let target = self.fileEntryWithCurrentSignature(target)
                do {
                    // Unregistered files may be corrected before fast metadata hydration finishes.
                    // Persist a reproducible base row first; otherwise the override-only fallback would
                    // suppress future fast extraction and lose the technical metadata forever.
                    var automaticBase = baseMetadata ?? target.metadata
                    if automaticBase == nil, FileManager.default.fileExists(atPath: target.path) {
                        automaticBase = await Task.detached(priority: .userInitiated) {
                            MetadataExtractor.extractFastMetadata(for: target)
                        }.value
                    }
                    let updated = try await self.libraryManager.searchIndex.setUserMetadataOverride(
                        override,
                        for: target,
                        baseMetadata: automaticBase
                    )
                    vc?.applySavedMetadata(updated)
                    if let updated {
                        self.fileListVC.updateMetadataInPlace([target.path: updated])
                    } else {
                        self.fileListVC.clearMetadataInPlace([target.path])
                    }
                    self.previewBar.updateActiveMetadata(updated)
                    self.audioEngine.updateActiveMetadata(updated ?? FileMetadataRecord(
                        path: target.path,
                        fileSize: target.fileSize,
                        mtime: target.modificationTime
                    ))
                    if self.navState.isSearchActive {
                        self.reloadCurrentTarget(viewport: self.currentViewport)
                    }
                } catch {
                    vc?.showCorrectionSaveError("Could not save the correction: \(error.localizedDescription)")
                }
            }
        }

        self.inspectorPopoverVC = vc
        self.inspectorPopover = pop
        pop.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .maxY)

        // Hydrate full DB metadata, usage stats, and embedding status asynchronously (or fast-extract if unregistered)
        let correctionVersionAtHydrationStart = vc.correctionMutationVersion
        Task { @MainActor [weak self, weak vc] in
            guard let self else { return }
            let meta = await self.hydrateMetadata(forPath: entry.path, entry: entry, priority: .userInitiated)
            let usage = await self.libraryManager.searchIndex.usageStats(forPath: entry.path)
            let embStatus = entry.isPreviewableAudio
                ? await self.libraryManager.searchIndex.embeddingStatus(forPath: entry.path)
                : .notApplicable
            guard vc?.correctionMutationVersion == correctionVersionAtHydrationStart else { return }
            vc?.update(metadata: meta, usage: usage, embeddingStatus: embStatus, analyzing: false)
            if let meta {
                self.fileListVC.updateMetadataInPlace([entry.path: meta])
                self.previewBar.updateActiveMetadata(meta)
            }
        }
    }

    // MARK: - Acoustic Similarity Search Mode

    public func startSimilaritySearch(for seed: FileEntry) {
        guard seed.isPreviewableAudio else { return }
        let transition = navState.enterSimilar(seed: seed, currentViewport: currentViewport)
        similarBanner.configure(seedName: seed.name, statusText: "Searching…")
        applyNavigationTransition(transition)
    }

    private func stepBackFromSimilarMode() {
        let transition = navState.stepBackSimilar()
        if let seed = navState.activeSimilarSeed {
            similarBanner.configure(seedName: seed.name, statusText: "Searching…")
        }
        applyNavigationTransition(transition)
    }

    private func exitSimilarMode() {
        let transition = navState.exitSimilar()
        applyNavigationTransition(transition)
    }

    private func setSimilarBannerVisible(_ visible: Bool) {
        similarBanner.isHidden = !visible
        similarBannerHeightConstraint?.constant = visible ? 30 : 0
    }

    // MARK: - Keyboard Helpers (Called from GlintPanel)

    public var isSearchFieldFocused: Bool { searchField.isActivelyFocused }

    public func focusSearchField(selectAll: Bool) {
        view.window?.makeFirstResponder(searchField)
        if selectAll {
            searchField.currentEditor()?.selectAll(nil)
        }
    }

    func handleTargetBPMMouseDown(_ event: NSEvent) -> Bool {
        previewBar.handleTargetBPMMouseDown(event)
    }

    func commitTargetBPMEditing() {
        previewBar.commitTargetBPMEditing()
    }
    public func cancelTargetBPMEditingIfActive() -> Bool {
        previewBar.cancelTargetBPMEditingIfActive()
    }

    public func handleSpaceKey(repeated: Bool = false) -> Bool {
        if previewBar.isTargetBPMFieldFocused || previewBar.isPreviewModeButtonFocused {
            return false
        }
        if isSearchFieldFocused && !searchField.stringValue.isEmpty {
            return false
        }
        if !repeated { audioEngine.togglePlayPause(for: fileListVC.primarySelectedEntry) }
        return true
    }

    public func handleArrowNavigation(delta: Int) -> Bool {
        if previewBar.isTargetBPMFieldFocused || sidebarVC.ownsKeyboardFocus {
            return false
        }
        let moved = fileListVC.moveSelection(by: delta)
        if moved {
            fileListVC.focusTable()
        }
        return moved
    }

    public func handlePrintableKeyFromList(_ chars: String) -> Bool {
        guard !isSearchFieldFocused, !previewBar.isTargetBPMFieldFocused else { return false }
        // Don't hijack typing while a popover text field is focused
        if let pop = filterPopover, pop.isShown { return false }
        searchField.stringValue += chars
        focusSearchField(selectAll: false)
        if let editor = searchField.currentEditor() {
            let end = (searchField.stringValue as NSString).length
            editor.selectedRange = NSRange(location: end, length: 0)
        }
        handleSearchTextChanged()
        return true
    }

    public func toggleSearchScope() {
        let transition = navState.toggleScope()
        applyNavigationTransition(transition)
        persistState()
    }

    // MARK: - Data Loading, Recently Used & Search

    private var currentViewport: BrowserViewport {
        BrowserViewport(selectedPaths: fileListVC.selectedEntries.map(\.path), scrollOffset: fileListVC.scrollOffset)
    }

    private func applyNavigationTransition(_ transition: BrowserNavigationState.Transition, parsedFilters: SearchFilterState? = nil) {
        if let newText = transition.searchFieldText, searchField.stringValue != newText {
            searchField.stringValue = newText
        }
        applyNavigationChrome(parsedFilters: parsedFilters)
        if let target = transition.reloadTarget {
            loadContent(ContentRequest(target: target, viewport: transition.viewport))
        } else if !navState.isSearchActive && !navState.isSimilarModeActive {
            pendingContent?.task.cancel()
            pendingContent = nil
            searchMetaLabel.isHidden = true
        }
    }

    private func applyNavigationChrome(parsedFilters: SearchFilterState? = nil) {
        updateScopeButtonUI()
        setSimilarBannerVisible(navState.isSimilarModeActive)
        clearSearchButton.isHidden = searchField.stringValue.isEmpty
        if !navState.isSearchActive { searchMetaLabel.isHidden = true }
        updateFilterButtonUI(parsedFilters)
    }

    private func reloadCurrentTarget(viewport: BrowserViewport) {
        guard let target = navState.activeContentTarget() else { return }
        loadContent(ContentRequest(target: target, viewport: viewport))
    }

    private func loadContent(_ request: ContentRequest) {
        #if GLINT_UI_TEST_HOOKS
        if case .search = request.target {
            UITestHooks.shared.searchStarts += 1
        }
        #endif
        pendingContent?.task.cancel()
        pendingContent = (request, Task { [weak self] in
            await self?.execute(request)
        })
    }

    private func execute(_ request: ContentRequest) async {
        defer { if !Task.isCancelled { pendingContent = nil } }
        guard !Task.isCancelled else { return }
        let entries: [FileEntry]
        let emptyMessage: String
        let displayMode: FileListDisplayMode
        var searchHint: (count: String, musical: Bool)?
        var similarityStatus: (name: String, text: String)?

        switch request.target {
        case .folder(let path):
            let listing = await libraryManager.listDirectoryWithMetadata(at: path)
            entries = listing.subdirectories + listing.files
            emptyMessage = listing.errorMessage ?? "This folder is empty"
            displayMode = .folder
        case .history:
            entries = await libraryManager.recentlyUsedEntries(limit: 120).map(\.entry)
            emptyMessage = "No recently dropped files yet — drag samples into your DAW to build history"
            displayMode = .history
        case .search(let raw, let query, let scope, let folder):
            entries = await libraryManager.search(query: query, scope: scope, currentFolderPath: folder)
            emptyMessage = scope == .allLibraries && libraryManager.libraries.isEmpty
                ? "No registered libraries yet — click + in Libraries or switch to Current Folder"
                : "No matching files for “\(raw)”"
            displayMode = .search
            searchHint = (entries.count >= 1500 ? "1,500+" : "\(entries.count)",
                          !query.bpmFilters.isEmpty || !query.keyFilters.isEmpty || !query.rootNoteFilters.isEmpty)
        case .similar(let seed, let scope, let folder):
            displayMode = .similar
            do {
                let result = try await libraryManager.findSimilar(to: seed, scope: scope, currentFolderPath: folder, limit: 150)
                entries = result.matches.map(\.entry)
                var status = "\(entries.count) results"
                if result.totalAudioCandidateCount > result.analyzedCandidateCount {
                    status += " · \(result.analyzedCandidateCount)/\(result.totalAudioCandidateCount) analyzed"
                }
                similarityStatus = (seed.name, status)
                if libraryManager.libraries.isEmpty {
                    emptyMessage = "Register a library folder to search acoustically similar samples"
                } else if result.analyzedCandidateCount <= 1 {
                    emptyMessage = "Indexing library audio features in background… Try again shortly"
                } else {
                    emptyMessage = "No other analyzed audio files found in this scope"
                }
            } catch {
                entries = []
                emptyMessage = "Could not extract audio features from “\(seed.name)”"
                similarityStatus = (seed.name, "Could not analyze seed")
            }
        }

        // Producer and consumer are the same task. Even A → B → A cannot re-admit an old A.
        guard !Task.isCancelled else { return }
        let sel = request.viewport.selectedPaths.isEmpty ? nil : request.viewport.selectedPaths
        fileListVC.setEntries(entries, mode: displayMode, emptyMessage: emptyMessage,
                              restoreSelectedPaths: sel, restoreScrollOffset: request.viewport.scrollOffset)
        if let similarityStatus { similarBanner.configure(seedName: similarityStatus.name, statusText: similarityStatus.text) }
        searchMetaLabel.isHidden = searchHint == nil
        if let hint = searchHint {
            searchMetaLabel.stringValue = hint.count
            if hint.musical {
                let pending = await libraryManager.musicalPendingCount()
                guard !Task.isCancelled else { return }
                if pending > 0 { searchMetaLabel.stringValue = "\(hint.count) · \(pending) pending" }
            }
        }
    }

    private func refreshRecentlyUsedCount() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let count = await self.libraryManager.usageHistoryCount()
            self.sidebarVC.updateRecentlyUsedCount(count)
        }
    }

    private func handleSearchTextChanged() {
        let raw = searchField.stringValue
        let parsed = SearchQuery(raw)
        let filters = parsed.extractedFilterState
        if filterPopover?.isShown == true { filterPopoverVC?.updateState(filters) }
        let transition = navState.updateSearchQuery(raw, currentViewport: currentViewport, parsedQuery: parsed)
        applyNavigationTransition(transition, parsedFilters: filters)
        persistState()
    }

    public func controlTextDidChange(_ obj: Notification) {
        handleSearchTextChanged()
    }

    private func updateScopeButtonUI() {
        let scope = navState.searchScope
        let title = scope.displayTitle
        scopeButton.title = title
        scopeButton.image = SymbolCache.image(named: scope == .allLibraries ? "books.vertical" : "folder", pointSize: 11, weight: .medium)
        scopeButton.setAccessibilityValue(title)
    }

    private func updateFilterButtonUI(_ parsedFilters: SearchFilterState? = nil) {
        let filterState = parsedFilters ?? SearchQuery(searchField.stringValue).extractedFilterState
        let active = !filterState.isEmpty
        guard active != lastFilterActiveState else { return }
        lastFilterActiveState = active
        filterButton.image = SymbolCache.image(named: active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        filterButton.isOn = active
    }

    // MARK: - State Persistence & Restoration

    private func restorePersistedState() {
        let saved = stateStore.state

        sidebarVC.restore(
            expandedPaths: saved.expandedFolderPaths,
            selectedPath: saved.selectedFolderPath,
            scrollOffset: saved.folderTreeScrollOffset
        )
        let resolvedFolder = sidebarVC.selectedFolderPath ?? saved.selectedFolderPath
        navState = BrowserNavigationState(
            folderPath: resolvedFolder,
            searchScope: saved.searchScope,
            initialSearchQuery: saved.searchQuery
        )

        searchField.stringValue = saved.searchQuery
        applyNavigationChrome()

        let savedViewport = BrowserViewport(selectedPaths: saved.selectedFilePaths, scrollOffset: saved.fileListScrollOffset)
        reloadCurrentTarget(viewport: savedViewport)
    }

    public func persistState(immediate: Bool = false, asyncDiskWrite: Bool = false) {
        // Never overwrite persisted state if the panel was never shown/hydrated during this session.
        guard hasHydratedInitialState else { return }
        let selectedPaths = fileListVC.selectedEntries.map(\.path)
        let expanded = sidebarVC.expandedFolderPaths()
        let folder = navState.currentFolderPath
        let listScroll = fileListVC.scrollOffset
        let treeScroll = sidebarVC.scrollOffset
        let query = searchField.stringValue
        let scope = navState.searchScope
        let mode = hoverController.previewMode
        let loop = audioEngine.loopEnabled
        let vol = audioEngine.volume
        let tempo = audioEngine.tempoConfig

        let applyMutation: (inout BrowserState) -> Void = { s in
            s.selectedFolderPath = folder
            s.expandedFolderPaths = expanded
            s.fileListScrollOffset = listScroll
            s.folderTreeScrollOffset = treeScroll
            s.searchQuery = query
            s.searchScope = scope
            s.selectedFilePaths = selectedPaths
            s.previewMode = mode
            s.isLoopEnabled = loop
            s.volume = vol
            s.isBPMAdaptEnabled = tempo.isEnabled
            s.targetBPM = tempo.targetBPM
        }

        if immediate {
            stateStore.update(applyMutation)
        } else if asyncDiskWrite {
            stateStore.updateAsync(applyMutation)
        } else {
            stateStore.updateDeferred(applyMutation)
        }
    }

    // MARK: - NSSplitViewDelegate

    public func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        CGFloat(BrowserState.minSidebarWidth)
    }

    private var maximumSidebarWidth: CGFloat {
        // At the smallest window, leave room to read the identifying filename; metadata adapts to the remaining width.
        let remaining = (splitView.bounds.width - splitView.dividerThickness - FileListMetrics.minimumPaneWidth).rounded(.down)
        return max(CGFloat(BrowserState.minSidebarWidth), min(CGFloat(BrowserState.maxSidebarWidth), remaining))
    }

    public func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        maximumSidebarWidth
    }

    public func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        let bounds = splitView.bounds
        guard bounds.width > CGFloat(BrowserState.minSidebarWidth) * 2,
              splitView.arrangedSubviews.count == 2 else {
            splitView.adjustSubviews()
            return
        }
        lastSplitLayoutWidth = bounds.width
        let left = min(max(stateStore.state.sidebarWidth.rounded(), BrowserState.minSidebarWidth), maximumSidebarWidth)
        let rightX = left + splitView.dividerThickness
        sidebarVC.view.frame = NSRect(x: 0, y: 0, width: left, height: bounds.height)
        rightPaneHost.frame = NSRect(x: rightX, y: 0, width: bounds.width - rightX, height: bounds.height)
    }
    public func splitViewDidResizeSubviews(_ notification: Notification) {
        // A window resize can temporarily clamp the split. Preserve the preferred width in that case.
        guard lastSplitLayoutWidth > 0, !isRestoringSplit, splitView.bounds.width == lastSplitLayoutWidth else { return }
        let width = Double(sidebarVC.view.frame.width)
        guard width >= BrowserState.minSidebarWidth, width <= maximumSidebarWidth else { return }
        let preferred = stateStore.state.sidebarWidth
        guard abs(width - min(preferred, maximumSidebarWidth).rounded()) >= 1 else { return }
        stateStore.updateDeferred { $0.sidebarWidth = width }
    }
}
