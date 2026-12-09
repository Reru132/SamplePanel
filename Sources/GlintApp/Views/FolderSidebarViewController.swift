import AppKit
import GlintCore

private final class FirstMouseOutlineView: NSOutlineView {
    var onBeginRowClick: ((Any) -> Void)?
    var onEndRowClick: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0, let item = item(atRow: row) { onBeginRowClick?(item) }
        defer { onEndRowClick?() }
        super.mouseDown(with: event)
    }
}


@MainActor
private final class SidebarHeaderCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("GlintSidebarHeaderCell")

    private let titleLabel = NSTextField(labelWithString: "")
    let addButton = PanelSymbolButton(symbolName: "plus", pointSize: 11, weight: .semibold, accessibilityLabel: "Add Library")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .secondaryLabelColor
        addSubview(titleLabel)

        addSubview(addButton)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            addButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            addButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            addButton.widthAnchor.constraint(equalToConstant: 20),
            addButton.heightAnchor.constraint(equalToConstant: 20)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(title: String, showsAddButton: Bool, onAdd: (() -> Void)?) {
        titleLabel.stringValue = title
        addButton.isHidden = !showsAddButton
        addButton.onClick = showsAddButton ? onAdd : nil
    }
}

@MainActor
private final class SidebarFolderCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("GlintSidebarFolderCell")

    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let badgeField = NSTextField(labelWithString: "")
    private var titleToBadgeConstraint: NSLayoutConstraint!
    private var titleToEdgeConstraint: NSLayoutConstraint!
    private var baseTitleColor: NSColor = .labelColor
    private var baseSymbolColor: NSColor = .secondaryLabelColor

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setAccessibilityElement(false)

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = FileListMetrics.nameFont
        iconView.symbolConfiguration = FileListMetrics.symbolConfiguration
        titleField.lineBreakMode = .byTruncatingTail
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        badgeField.translatesAutoresizingMaskIntoConstraints = false
        badgeField.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        badgeField.setContentCompressionResistancePriority(.required, for: .horizontal)
        badgeField.isHidden = true

        addSubview(iconView)
        addSubview(titleField)
        addSubview(badgeField)
        self.textField = titleField
        self.imageView = iconView

        titleToBadgeConstraint = titleField.trailingAnchor.constraint(lessThanOrEqualTo: badgeField.leadingAnchor, constant: -4)
        titleToEdgeConstraint = titleField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: FileListMetrics.iconSize),
            iconView.heightAnchor.constraint(equalToConstant: FileListMetrics.iconSize),

            titleField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleToEdgeConstraint,

            badgeField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            badgeField.firstBaselineAnchor.constraint(equalTo: titleField.firstBaselineAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    private func applyColors() {
        let selected = backgroundStyle == .emphasized
        iconView.contentTintColor = selected ? .alternateSelectedControlTextColor : baseSymbolColor
        let rowSelected = (superview as? NSTableRowView)?.isSelected == true
        titleField.textColor = selected ? .alternateSelectedControlTextColor : (rowSelected ? .labelColor : baseTitleColor)
        badgeField.textColor = selected ? NSColor.alternateSelectedControlTextColor : .secondaryLabelColor
    }

    func configure(title: String, symbolName: String, symbolColor: NSColor, badgeText: String?, dimmed: Bool, showsFolderToolTip: Bool = true) {
        iconView.image = SymbolCache.image(named: symbolName)
        baseSymbolColor = symbolColor
        baseTitleColor = dimmed ? .secondaryLabelColor : .labelColor
        titleField.stringValue = title
        toolTip = showsFolderToolTip ? title : nil
        applyColors()

        if let badgeText {
            badgeField.stringValue = badgeText
            if badgeField.isHidden {
                badgeField.isHidden = false
                titleToEdgeConstraint.isActive = false
                titleToBadgeConstraint.isActive = true
            }
        } else {
            if !badgeField.isHidden {
                badgeField.isHidden = true
                titleToBadgeConstraint.isActive = false
                titleToEdgeConstraint.isActive = true
            }
        }
    }
}

@MainActor
private final class SidebarNode: NSObject {
    enum Kind {
        case sectionHeader(title: String, showsAddButton: Bool)
        case recentlyUsed
        case libraryRoot(LibraryFolder)
        case locationRoot(title: String, path: String, symbolName: String)
        case directory(path: String, name: String)
    }

    let nodeID: String
    let kind: Kind
    weak var parent: SidebarNode?
    let depth: Int
    var children: [SidebarNode]?
    var cachedIsExpandable: Bool?

    init(nodeID: String, kind: Kind, parent: SidebarNode? = nil, depth: Int = 0) {
        self.nodeID = nodeID
        self.kind = kind
        self.parent = parent
        self.depth = depth
    }

    var folderPath: String? {
        switch kind {
        case .sectionHeader, .recentlyUsed: return nil
        case .libraryRoot(let lib): return lib.path
        case .locationRoot(_, let path, _): return path
        case .directory(let path, _): return path
        }
    }

    var isRecentlyUsed: Bool {
        if case .recentlyUsed = kind { return true }
        return false
    }

    var isGroupHeader: Bool {
        if case .sectionHeader = kind { return true }
        return false
    }

    var isAvailable: Bool {
        guard let path = folderPath else { return false }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    func ancestorIDsIncludingSelf() -> Set<String> {
        var ids = Set<String>()
        var cursor: SidebarNode? = self
        while let current = cursor {
            ids.insert(current.nodeID)
            cursor = current.parent
        }
        return ids
    }
}

/// Left pane folder tree combining Registered Libraries and unrestricted File System / External Volumes browsing.
/// Opens folders on navigation and toggles the active folder on re-click, with accordion collapse of unrelated branches.
@MainActor
public final class FolderSidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private let libraryManager: LibraryManager
    private let scrollView = SystemScrollView()
    private let outlineView = FirstMouseOutlineView()

    private struct MountedVolume: Equatable, Sendable {
        let title: String
        let path: String
        let symbolName: String
    }

    private var rootNodes: [SidebarNode] = []
    private var recentlyUsedCount: Int = 0
    private var cachedVolumes: [MountedVolume]?
    private var volumeObservers: [NSObjectProtocol] = []
    private var volumeRefreshTask: Task<Void, Never>?
    private enum InteractionIntent {
        case navigate
        case expand
        case collapse
    }

    private struct RowClick {
        let node: SidebarNode
        let anchor: FolderScrollAnchor
    }
    /// Single mutually exclusive interaction phase — makes overlapping pointer/disclosure/restore/accordion flags unrepresentable.
    private enum InteractionPhase {
        case idle
        case restoring
        case applyingAccordion
        case pointerClick(RowClick, intent: InteractionIntent)
        case disclosureClick(RowClick)

        var isIdle: Bool {
            if case .idle = self { return true }
            return false
        }
    }
    private var interactionPhase: InteractionPhase = .idle
    #if GLINT_UI_TEST_HOOKS
    private(set) var uiTestSelectionNotificationCount = 0
    #endif

    var displayedFolderPathProvider: (() -> String?)?
    public var onSelectFolder: ((String) -> Void)?
    public var onSelectRecentlyUsed: (() -> Void)?
    public var onRequestClearHistory: (() -> Void)?
    public var onRequestAddLibrary: (() -> Void)?
    public var onExpansionChanged: (() -> Void)?

    public init(libraryManager: LibraryManager) {
        self.libraryManager = libraryManager
        super.init(nibName: nil, bundle: nil)
        startVolumeObservers()
        refreshMountedVolumesAsync(rebuildIfChanged: false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    isolated deinit {
        volumeRefreshTask?.cancel()
        for obs in volumeObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    private func startVolumeObservers() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            volumeObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshMountedVolumesAsync(rebuildIfChanged: true) }
            })
        }
    }

    private func refreshMountedVolumesAsync(rebuildIfChanged: Bool) {
        volumeRefreshTask?.cancel()
        volumeRefreshTask = Task { [weak self] in
            let scanned = await Task.detached(priority: .utility) { Self.scanMountedVolumes() }.value
            guard !Task.isCancelled, let self else { return }
            let changed = self.cachedVolumes != scanned
            self.cachedVolumes = scanned
            if rebuildIfChanged && changed && self.isViewLoaded {
                self.rebuildTree(preservingExpansionAndSelection: true)
            }
        }
    }

    private nonisolated static func scanMountedVolumes() -> [MountedVolume] {
        guard let volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeNameKey, .volumeIsRemovableKey, .volumeIsInternalKey, .volumeIsBrowsableKey],
            options: [.skipHiddenVolumes]
        ) else { return [] }
        return volumes.compactMap { volURL in
            let volPath = volURL.standardizedFileURL.path
            guard volPath != "/" else { return nil }
            let vals = try? volURL.resourceValues(forKeys: [.volumeNameKey, .volumeIsInternalKey])
            let name = vals?.volumeName ?? volURL.lastPathComponent
            let sym = (vals?.volumeIsInternal == false) ? "externaldrive.fill" : "internaldrive.fill"
            return MountedVolume(title: name, path: volPath, symbolName: sym)
        }
    }

    private func withInteractionPhase<R>(_ phase: InteractionPhase, _ body: () -> R) -> R {
        let prev = interactionPhase
        interactionPhase = phase
        defer { interactionPhase = prev }
        return body()
    }

    public override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("FolderColumn"))
        column.resizingMask = .autoresizingMask
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.style = .inset
        outlineView.rowSizeStyle = .custom
        outlineView.rowHeight = FileListMetrics.singleLineRowHeight
        outlineView.usesAutomaticRowHeights = false
        // A deeper expansion must not widen the document beyond the visible sidebar and clip
        // native rounded selection chrome (or prevent long names from truncating in their cells).
        outlineView.autoresizesOutlineColumn = false
        outlineView.intercellSpacing = .zero
        outlineView.indentationPerLevel = 10
        outlineView.backgroundColor = .clear
        outlineView.selectionHighlightStyle = .regular
        outlineView.floatsGroupRows = false
        outlineView.focusRingType = .none
        outlineView.setAccessibilityLabel("Folders")
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.onBeginRowClick = { [weak self] item in
            guard let self, self.interactionPhase.isIdle, let node = item as? SidebarNode, !node.isGroupHeader else { return }
            self.interactionPhase = .pointerClick(self.rowClick(for: node), intent: self.intentForRowClick(on: node))
        }
        outlineView.onEndRowClick = { [weak self] in
            guard let self, case .pointerClick(let click, let intent) = self.interactionPhase else { return }
            self.interactionPhase = .idle
            self.commitInteraction(for: click.node, intent: intent, anchor: click.anchor)
        }

        let menu = NSMenu()
        menu.delegate = self
        outlineView.menu = menu

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 2, left: 0, bottom: 4, right: 0)

        root.addSubview(scrollView)
        scrollView.pinEdges(to: root)

        self.view = root
        rebuildTree(preservingExpansionAndSelection: false)
    }

    public var selectedFolderPath: String? {
        let row = outlineView.selectedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? SidebarNode else { return nil }
        return node.folderPath
    }

    public var scrollOffset: Double {
        get { Double(scrollView.contentView.bounds.origin.y + scrollView.contentInsets.top) }
        set {
            let y = max(0, newValue) - Double(scrollView.contentInsets.top)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    public func expandedFolderPaths() -> [String] {
        var expanded: [String] = []
        for row in 0..<outlineView.numberOfRows {
            if let node = outlineView.item(atRow: row) as? SidebarNode,
               !node.isGroupHeader,
               outlineView.isItemExpanded(node),
               let path = node.folderPath {
                expanded.append(path)
            }
        }
        return expanded
    }

    var ownsKeyboardFocus: Bool {
        guard let responder = outlineView.window?.firstResponder as? NSView else { return false }
        return responder === outlineView || responder.isDescendant(of: outlineView)
    }

    /// Incrementally reloads only topmost affected `SidebarNode` subtrees in place without
    /// rebuilding the whole tree or querying `mountedVolumeURLs` on the main thread.
    func reconcileOutline(_ change: LibraryFileChange) {
        guard change.mayChangeOutline else { return }
        var affectedNodes: [SidebarNode] = []
        var affectedIDs = Set<String>()
        for row in 0..<outlineView.numberOfRows {
            guard let node = outlineView.item(atRow: row) as? SidebarNode,
                  let path = node.folderPath,
                  change.affects(folder: path) else { continue }
            // Skip descendants whose ancestor is already scheduled for reload.
            var hasAffectedAncestor = false
            var cursor = node.parent
            while let parent = cursor {
                if affectedIDs.contains(parent.nodeID) {
                    hasAffectedAncestor = true
                    break
                }
                cursor = parent.parent
            }
            if !hasAffectedAncestor {
                affectedNodes.append(node)
                affectedIDs.insert(node.nodeID)
            }
        }
        guard !affectedNodes.isEmpty else { return }

        let prevExpanded = expandedFolderPaths()
        let prevSelected = selectedFolderPath
        let prevWasRecent = isRecentlyUsedSelected
        let prevScroll = scrollOffset

        withInteractionPhase(.restoring) {
            var reloadedRoots: [String] = []
            for node in affectedNodes {
                let wasExpanded = outlineView.isItemExpanded(node)
                if wasExpanded, let path = node.folderPath { reloadedRoots.append(path) }
                let oldChildren = node.children
                node.children = nil
                node.cachedIsExpandable = nil
                withExtendedLifetime(oldChildren) {
                    outlineView.reloadItem(node, reloadChildren: wasExpanded)
                }
            }

            if !reloadedRoots.isEmpty {
                let toReexpand = prevExpanded
                    .filter { path in
                        reloadedRoots.contains { root in
                            path == root || (root == "/" ? path.hasPrefix("/") : path.hasPrefix(root + "/"))
                        }
                    }
                    .sorted { $0.count < $1.count }
                for path in toReexpand { expandPathIfPossible(path) }
            }

            if prevWasRecent {
                if !isRecentlyUsedSelected { selectRecentlyUsed(notify: false) }
            } else if let prevSelected, selectedFolderPath != prevSelected {
                selectFolder(atPath: prevSelected, expandAncestors: false, notify: false, applyAccordion: false)
            }
            scrollOffset = prevScroll
        }
    }
    public var isRecentlyUsedSelected: Bool {
        let row = outlineView.selectedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? SidebarNode else { return false }
        return node.isRecentlyUsed
    }

    private func configureRecentlyUsedCell(_ cell: SidebarFolderCellView) {
        cell.configure(
            title: "Recently Used",
            symbolName: "clock.arrow.circlepath",
            symbolColor: .controlAccentColor,
            badgeText: recentlyUsedCount > 0 ? "\(recentlyUsedCount)" : nil,
            dimmed: false,
            showsFolderToolTip: false
        )
    }

    public func updateRecentlyUsedCount(_ count: Int) {
        guard recentlyUsedCount != count else { return }
        recentlyUsedCount = count
        if let recentNode = rootNodes.first(where: \.isRecentlyUsed) {
            let row = outlineView.row(forItem: recentNode)
            if row >= 0 {
                if let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarFolderCellView {
                    configureRecentlyUsedCell(cell)
                } else {
                    outlineView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
                }
            }
        }
    }

    /// Updates ONLY library root status badges/icons in-place (e.g., during background indexing progress ticks)
    /// without rebuilding the entire sidebar tree or querying mounted volumes.
    public func refreshLibraryStatusBadges() {
        for node in rootNodes {
            guard case .libraryRoot(let lib) = node.kind else { continue }
            let row = outlineView.row(forItem: node)
            guard row >= 0,
                  let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarFolderCellView else {
                continue
            }
            configureLibraryCell(cell, for: lib)
        }
    }

    public func selectRecentlyUsed(notify: Bool = true) {
        guard let recentNode = rootNodes.first(where: \.isRecentlyUsed) else { return }
        let row = outlineView.row(forItem: recentNode)
        guard row >= 0 else { return }
        withInteractionPhase(.restoring) {
            outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            outlineView.scrollRowToVisible(row)
        }
        if notify { onSelectRecentlyUsed?() }
    }

    public func rebuildTree(preservingExpansionAndSelection: Bool = true) {
        let prevExpanded = preservingExpansionAndSelection ? expandedFolderPaths() : []
        let prevSelected = preservingExpansionAndSelection ? selectedFolderPath : nil
        let prevWasRecent = preservingExpansionAndSelection ? isRecentlyUsedSelected : false
        let prevScroll = preservingExpansionAndSelection ? scrollOffset : 0

        withInteractionPhase(.restoring) {
            var newRoots: [SidebarNode] = []

            newRoots.append(SidebarNode(nodeID: "special:recent", kind: .recentlyUsed))
            newRoots.append(SidebarNode(nodeID: "header:libraries", kind: .sectionHeader(title: "Libraries", showsAddButton: true)))
            for lib in libraryManager.libraries {
                newRoots.append(SidebarNode(nodeID: "lib:\(lib.id.uuidString)", kind: .libraryRoot(lib)))
            }
            newRoots.append(SidebarNode(nodeID: "header:locations", kind: .sectionHeader(title: "Locations", showsAddButton: false)))

            let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
            let standardLocations: [(String, String, String)] = [
                ("Home", home, "house.fill"),
                ("Music", (home as NSString).appendingPathComponent("Music"), "music.note.house.fill"),
                ("Desktop", (home as NSString).appendingPathComponent("Desktop"), "menubar.dock.rectangle"),
                ("Documents", (home as NSString).appendingPathComponent("Documents"), "doc.fill")
            ]
            for (title, path, sym) in standardLocations where FileManager.default.fileExists(atPath: path) {
                newRoots.append(SidebarNode(nodeID: "loc:\(path)", kind: .locationRoot(title: title, path: path, symbolName: sym)))
            }

            let volumes: [MountedVolume]
            if let cached = cachedVolumes {
                volumes = cached
            } else {
                let scanned = Self.scanMountedVolumes()
                cachedVolumes = scanned
                volumes = scanned
            }
            for vol in volumes {
                newRoots.append(SidebarNode(nodeID: "vol:\(vol.path)", kind: .locationRoot(title: vol.title, path: vol.path, symbolName: vol.symbolName)))
            }

            newRoots.append(SidebarNode(nodeID: "loc:/", kind: .locationRoot(title: "Macintosh HD", path: "/", symbolName: "internaldrive.fill")))

            withExtendedLifetime(rootNodes) {
                rootNodes = newRoots
                outlineView.reloadData()
            }

            if preservingExpansionAndSelection {
                restore(expandedPaths: prevExpanded, selectedPath: prevSelected, scrollOffset: prevScroll)
                if prevWasRecent { selectRecentlyUsed(notify: false) }
            }
        }
    }

    public func restore(expandedPaths: [String], selectedPath: String?, scrollOffset: Double) {
        withInteractionPhase(.restoring) {
            let sortedExpanded = Array(Set(expandedPaths)).sorted { $0.count < $1.count }
            for path in sortedExpanded { expandPathIfPossible(path) }

            if let selectedPath {
                selectFolder(atPath: selectedPath, expandAncestors: true, notify: false, applyAccordion: false)
            } else if let firstLib = libraryManager.libraries.first(where: \.isAvailable) {
                selectFolder(atPath: firstLib.path, expandAncestors: false, notify: false, applyAccordion: false)
            } else {
                let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
                selectFolder(atPath: home, expandAncestors: false, notify: false, applyAccordion: false)
            }

            self.scrollOffset = scrollOffset
        }
    }

    @discardableResult
    public func selectFolder(
        atPath targetPath: String,
        expandAncestors: Bool = true,
        notify: Bool = true,
        applyAccordion: Bool = true
    ) -> Bool {
        withInteractionPhase(.restoring) {
            guard let exact = findOrMaterializeNode(forPath: targetPath, expandAncestors: expandAncestors) else { return false }
            if applyAccordion { applyAccordionTransition(for: exact, intent: .navigate) }
            let row = outlineView.row(forItem: exact)
            guard row >= 0 else { return false }
            outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            outlineView.scrollRowToVisible(row)
            if notify { notifySelection(of: exact) }
            return true
        }
    }

    // MARK: - Navigation & Accordion Interactions

    private func intentForRowClick(on node: SidebarNode) -> InteractionIntent {
        // Read both selection and displayed content before AppKit selects the clicked row.
        guard let path = node.folderPath,
              outlineView.isRowSelected(outlineView.row(forItem: node)),
              displayedFolderPathProvider?() == path else { return .navigate }
        return outlineView.isItemExpanded(node) ? .collapse : .expand
    }

    private func rowClick(for node: SidebarNode) -> RowClick {
        RowClick(node: node, anchor: FolderScrollAnchor(
            rowOriginY: outlineView.rect(ofRow: outlineView.row(forItem: node)).minY,
            scrollOriginY: scrollView.contentView.bounds.minY
        ))
    }

    private func notifySelection(of node: SidebarNode) {
        #if GLINT_UI_TEST_HOOKS
        uiTestSelectionNotificationCount += 1
        #endif
        if node.isRecentlyUsed { onSelectRecentlyUsed?() }
        else if let path = node.folderPath { onSelectFolder?(path) }
    }

    private func commitInteraction(for node: SidebarNode, intent: InteractionIntent, anchor: FolderScrollAnchor? = nil) {
        guard interactionPhase.isIdle, !node.isGroupHeader else { return }
        let isFolder = node.folderPath != nil
        if isFolder { applyAccordionTransition(for: node, intent: intent, anchor: anchor) }
        // Native selection/action/disclosure notifications converge here once per interaction.
        notifySelection(of: node)
        if isFolder { onExpansionChanged?() }
    }

    private func applyAccordionTransition(for selectedNode: SidebarNode, intent: InteractionIntent, anchor: FolderScrollAnchor? = nil) {
        if case .applyingAccordion = interactionPhase { return }
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        NSAnimationContext.current.allowsImplicitAnimation = false
        let prevPhase = interactionPhase
        interactionPhase = .applyingAccordion
        defer {
            NSAnimationContext.endGrouping()
            interactionPhase = prevPhase
        }

        // Ensure child folders of selectedNode are loaded so we know if it can expand.
        loadChildrenIfNeeded(for: selectedNode)
        let hasChildren = !(selectedNode.children?.isEmpty ?? true)

        // Collect all currently expanded nodes along with their object references and depths.
        var expandedInfos: [ExpandedTreeNodeInfo] = []
        var expandedByID: [String: SidebarNode] = [:]
        for row in 0..<outlineView.numberOfRows {
            if let item = outlineView.item(atRow: row) as? SidebarNode,
               !item.isGroupHeader,
               outlineView.isItemExpanded(item) {
                expandedInfos.append(ExpandedTreeNodeInfo(id: item.nodeID, depth: item.depth))
                expandedByID[item.nodeID] = item
            }
        }

        // Navigation reveals the target like an explicit expansion; only a collapse closes the target itself.
        let expand = intent != .collapse
        let plan = FolderTreeAccordion.plan(
            selectedNodeID: selectedNode.nodeID,
            ancestorIDsIncludingSelf: selectedNode.ancestorIDsIncludingSelf(),
            currentlyExpanded: expandedInfos,
            selectedNodeHasChildren: hasChildren,
            expandSelectedNode: expand
        )

        // Collapse unrelated branches deepest-first cleanly.
        for collapseID in plan.nodeIDsToCollapse {
            if let nodeToCollapse = expandedByID[collapseID], outlineView.isItemExpanded(nodeToCollapse) {
                outlineView.collapseItem(nodeToCollapse, collapseChildren: true)
            }
        }

        if !expand { outlineView.collapseItem(selectedNode, collapseChildren: true) }
        // Expand the selected folder itself if it has subdirectories.
        if plan.nodeIDToExpand == selectedNode.nodeID && !outlineView.isItemExpanded(selectedNode) {
            outlineView.expandItem(selectedNode)
        }

        // Re-verify selection stays firmly on selectedNode after row indices shift from collapses above.
        let updatedRow = outlineView.row(forItem: selectedNode)
        if updatedRow >= 0 {
            if outlineView.selectedRow != updatedRow {
                outlineView.selectRowIndexes(IndexSet(integer: updatedRow), byExtendingSelection: false)
            }
            if let anchor {
                // No padding, elastic range extension, or animation: use the clip view's native limits.
                outlineView.tile()
                scrollView.layoutSubtreeIfNeeded()
                let clip = scrollView.contentView
                var proposed = clip.bounds
                proposed.origin.y = anchor.proposedScrollOrigin(afterRowOriginY: outlineView.rect(ofRow: updatedRow).minY)
                clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
                // An offscreen collapse may leave AppKit's document temporarily fitted to the old
                // viewport. Retile at the compensated origin, then enforce its final native limits.
                outlineView.tile()
                let finalOrigin = clip.constrainBoundsRect(proposed).origin
                if finalOrigin != clip.bounds.origin { clip.scroll(to: finalOrigin) }
                scrollView.reflectScrolledClipView(clip)
            } else {
                outlineView.scrollRowToVisible(updatedRow)
            }
        }
    }

    private func expandPathIfPossible(_ targetPath: String) {
        if let node = findOrMaterializeNode(forPath: targetPath, expandAncestors: true) {
            loadChildrenIfNeeded(for: node)
            if !(node.children?.isEmpty ?? true) {
                outlineView.expandItem(node)
            }
        }
    }

    private func findOrMaterializeNode(forPath path: String, expandAncestors: Bool) -> SidebarNode? {
        let targetPath = LibraryFolder.normalizePath(path)
        // Choose the most specific root whose path is an ancestor of targetPath
        let candidateRoots = rootNodes
            .filter { node in
                guard let rootPath = node.folderPath else { return false }
                return targetPath == rootPath || (rootPath == "/" ? targetPath.hasPrefix("/") : targetPath.hasPrefix(rootPath + "/"))
            }
            .sorted { ($0.folderPath?.count ?? 0) > ($1.folderPath?.count ?? 0) }

        guard let bestRoot = candidateRoots.first, let rootPath = bestRoot.folderPath else {
            return nil
        }
        if targetPath == rootPath {
            return bestRoot
        }

        var current = bestRoot
        let relative = rootPath == "/"
            ? String(targetPath.dropFirst())
            : String(targetPath.dropFirst(rootPath.count + 1))
        let components = relative.split(separator: "/").map(String.init)

        for comp in components {
            loadChildrenIfNeeded(for: current)
            if expandAncestors && !(current.children?.isEmpty ?? true) {
                outlineView.expandItem(current)
            }
            guard let next = current.children?.first(where: { child in
                guard let p = child.folderPath else { return false }
                return URL(fileURLWithPath: p).lastPathComponent == comp
            }) else {
                return current
            }
            current = next
        }
        return current
    }


    private func loadChildrenIfNeeded(for node: SidebarNode) {
        guard node.children == nil, let path = node.folderPath else { return }
        guard node.isAvailable else {
            node.children = []
            node.cachedIsExpandable = false
            return
        }
        let subdirs = libraryManager.listSubdirectories(at: path)
        node.children = subdirs.map { entry in
            SidebarNode(nodeID: "\(node.nodeID)/\(entry.name)",
                        kind: .directory(path: entry.path, name: entry.name),
                        parent: node, depth: node.depth + 1)
        }
        node.cachedIsExpandable = !(node.children?.isEmpty ?? true)
    }

    // MARK: - NSOutlineViewDataSource

    public func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? SidebarNode else {
            return rootNodes.count
        }
        loadChildrenIfNeeded(for: node)
        return node.children?.count ?? 0
    }

    public func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? SidebarNode else {
            return rootNodes[index]
        }
        loadChildrenIfNeeded(for: node)
        return node.children![index]
    }

    public func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? SidebarNode else { return false }
        if node.isGroupHeader { return false }
        if let cached = node.cachedIsExpandable {
            return cached
        }
        guard let path = node.folderPath, node.isAvailable else {
            node.cachedIsExpandable = false
            return false
        }
        let expandable = libraryManager.hasVisibleSubdirectories(at: path)
        node.cachedIsExpandable = expandable
        return expandable
    }

    // MARK: - NSOutlineViewDelegate

    public func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        (item as? SidebarNode)?.isGroupHeader == true
    }

    public func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        (item as? SidebarNode)?.isGroupHeader == false
    }



    public func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? SidebarNode else { return nil }

        switch node.kind {
        case .sectionHeader(let title, let showsAddButton):
            let cell = (outlineView.makeView(withIdentifier: SidebarHeaderCellView.reuseIdentifier, owner: self) as? SidebarHeaderCellView)
                ?? SidebarHeaderCellView()
            cell.configure(title: title, showsAddButton: showsAddButton) { [weak self] in
                self?.onRequestAddLibrary?()
            }
            return cell

        case .recentlyUsed:
            let cell = (outlineView.makeView(withIdentifier: SidebarFolderCellView.reuseIdentifier, owner: self) as? SidebarFolderCellView)
                ?? SidebarFolderCellView()
            configureRecentlyUsedCell(cell)
            return cell

        case .libraryRoot(let lib):
            let cell = (outlineView.makeView(withIdentifier: SidebarFolderCellView.reuseIdentifier, owner: self) as? SidebarFolderCellView)
                ?? SidebarFolderCellView()
            configureLibraryCell(cell, for: lib)
            return cell

        case .locationRoot(let title, _, let sym):
            return makeFolderCell(title: title, symbolName: sym, symbolColor: .secondaryLabelColor, badgeText: nil, dimmed: false)

        case .directory(_, let name):
            return makeFolderCell(title: name, symbolName: "folder", symbolColor: .secondaryLabelColor, badgeText: nil, dimmed: false)
        }
    }

    private func configureLibraryCell(_ cell: SidebarFolderCellView, for lib: LibraryFolder) {
        let status = libraryManager.status(for: lib.id)
        let isOffline = !lib.isAvailable || status == .offline
        let symbol: String
        let tint: NSColor
        if isOffline {
            symbol = "exclamationmark.triangle.fill"
            tint = .systemOrange
        } else if lib.path.hasPrefix("/Volumes/") {
            symbol = "externaldrive.fill"
            tint = .controlAccentColor
        } else {
            symbol = "folder.fill"
            tint = .controlAccentColor
        }
        let badge: String?
        switch status {
        case .offline: badge = "Offline"
        case .accessDenied: badge = "No Access"
        case .indexing(let c): badge = "\(c)…"
        case .idle(let c) where c > 0: badge = "\(c)"
        default: badge = nil
        }
        cell.configure(title: lib.displayName, symbolName: symbol, symbolColor: tint, badgeText: badge, dimmed: isOffline)
    }

    private func makeFolderCell(
        title: String,
        symbolName: String,
        symbolColor: NSColor,
        badgeText: String?,
        dimmed: Bool,
        showsFolderToolTip: Bool = true
    ) -> NSTableCellView {
        let cell = (outlineView.makeView(withIdentifier: SidebarFolderCellView.reuseIdentifier, owner: self) as? SidebarFolderCellView)
            ?? SidebarFolderCellView()
        cell.configure(title: title, symbolName: symbolName, symbolColor: symbolColor, badgeText: badgeText, dimmed: dimmed, showsFolderToolTip: showsFolderToolTip)
        return cell
    }

    public func outlineViewSelectionDidChange(_ notification: Notification) {
        guard interactionPhase.isIdle else { return }
        let row = outlineView.selectedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? SidebarNode else { return }
        // Keyboard/programmatic selection opens the path; only an explicit row click toggles it.
        commitInteraction(for: node, intent: .navigate)
    }

    public func outlineView(_ outlineView: NSOutlineView, shouldExpandItem item: Any) -> Bool {
        prepareDisclosureClick(item)
        return true
    }

    public func outlineView(_ outlineView: NSOutlineView, shouldCollapseItem item: Any) -> Bool {
        prepareDisclosureClick(item)
        return true
    }

    private func prepareDisclosureClick(_ item: Any) {
        guard interactionPhase.isIdle, let node = item as? SidebarNode else { return }
        interactionPhase = .disclosureClick(rowClick(for: node))
    }

    public func outlineViewItemDidExpand(_ notification: Notification) { finishDisclosureClick(.expand) }
    public func outlineViewItemDidCollapse(_ notification: Notification) { finishDisclosureClick(.collapse) }

    private func finishDisclosureClick(_ intent: InteractionIntent) {
        guard case .disclosureClick(let click) = interactionPhase else { return }
        interactionPhase = .idle
        commitInteraction(for: click.node, intent: intent, anchor: click.anchor)
    }
    #if GLINT_UI_TEST_HOOKS
    func uiTestState() -> [String: Any] {
        let clip = scrollView.contentView
        var low = clip.bounds, high = clip.bounds
        low.origin.y = -outlineView.frame.height - clip.bounds.height - 1000
        high.origin.y = outlineView.frame.height + clip.bounds.height + 1000
        let rectArray: (NSRect) -> [CGFloat] = { [$0.minX, $0.minY, $0.width, $0.height] }
        let rows: [[String: Any]] = (0..<outlineView.numberOfRows).compactMap { row in
            guard let node = outlineView.item(atRow: row) as? SidebarNode else { return nil }
            let r = outlineView.rect(ofRow: row)
            return ["row": row, "id": node.nodeID, "path": node.folderPath ?? "", "group": node.isGroupHeader,
                    "expanded": outlineView.isItemExpanded(node), "expandable": self.outlineView(outlineView, isItemExpandable: node),
                    "selected": outlineView.isRowSelected(row), "documentY": r.minY,
                    "cellWindowRect": rectArray(outlineView.convert(outlineView.frameOfCell(atColumn: 0, row: row), to: nil)),
                    "disclosureWindowRect": rectArray(outlineView.convert(outlineView.frameOfOutlineCell(atRow: row), to: nil)),
                    "viewportY": r.minY - clip.bounds.minY, "windowRect": rectArray(outlineView.convert(r, to: nil))]
        }
        return ["rows": rows, "originY": clip.bounds.minY, "minY": clip.constrainBoundsRect(low).minY,
                "maxY": clip.constrainBoundsRect(high).minY, "documentHeight": outlineView.frame.height,
                "viewportHeight": clip.bounds.height, "viewportWindow": rectArray(clip.convert(clip.bounds, to: nil)),
                "selectedPath": selectedFolderPath ?? "", "notifications": uiTestSelectionNotificationCount,
                "trailingSpace": outlineView.frame.height - outlineView.rect(ofRow: max(0, outlineView.numberOfRows - 1)).maxY,
                "rowHeight": outlineView.rowHeight, "nameFontSize": FileListMetrics.nameFont.pointSize]
    }

    func uiTestRestore(expandedPaths: [String], selectedPath: String?, scrollOrigin: CGFloat) {
        interactionPhase = .restoring
        outlineView.collapseItem(nil, collapseChildren: true)
        interactionPhase = .idle
        restore(expandedPaths: expandedPaths, selectedPath: selectedPath, scrollOffset: 0)
        uiTestScroll(to: scrollOrigin)
    }

    func uiTestScroll(to origin: CGFloat) {
        let clip = scrollView.contentView
        var proposed = clip.bounds
        proposed.origin.y = origin
        clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
        scrollView.reflectScrolledClipView(clip)
    }
    #endif
}

extension FolderSidebarViewController: NSMenuDelegate {
    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let clicked = outlineView.clickedRow
        guard clicked >= 0, let node = outlineView.item(atRow: clicked) as? SidebarNode else { return }

        if case .recentlyUsed = node.kind {
            menu.addItem(ActionMenuItem(title: "Clear Recently Used History", isEnabled: recentlyUsedCount > 0) { [weak self] in
                self?.onRequestClearHistory?()
            })
            return
        }

        if let path = node.folderPath {
            menu.addItem(ActionMenuItem(title: "Reveal in Finder", representedObject: path) {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
            })
        }

        if case .libraryRoot(let lib) = node.kind {
            menu.addItem(.separator())
            menu.addItem(ActionMenuItem(title: "Re-index Library", representedObject: lib.id) { [weak self] in
                self?.libraryManager.reindexLibrary(id: lib.id)
            })
            menu.addItem(ActionMenuItem(title: "Remove from Libraries", representedObject: lib.id) { [weak self] in
                self?.libraryManager.unregisterLibrary(id: lib.id)
            })
        } else if let path = node.folderPath, libraryManager.owningLibrary(for: path) == nil {
            menu.addItem(.separator())
            menu.addItem(ActionMenuItem(title: "Register as Library", representedObject: path) { [weak self] in
                self?.libraryManager.registerLibrary(at: path)
            })
        }
    }
}
