import Foundation

/// Captured selection and scroll position for restoring a list view cleanly across mode transitions.
public struct BrowserViewport: Equatable, Sendable {
    public var selectedPaths: [String]
    public var scrollOffset: Double

    public static let top = BrowserViewport(selectedPaths: [], scrollOffset: 0)

    public init(selectedPaths: [String] = [], scrollOffset: Double = 0) {
        self.selectedPaths = selectedPaths
        self.scrollOffset = scrollOffset
    }
}

/// Active browsing mode. Makes illegal combinations (such as active similarity without a seed
/// or mismatched search/similar return stacks) unrepresentable by construction.
public enum BrowserMode: Equatable, Sendable {
    case browse
    case search(query: String, savedBrowseViewport: BrowserViewport)
    case similar(
        seed: FileEntry,
        history: [FileEntry],
        returnToSearch: SavedSearchContext?,
        savedViewport: BrowserViewport
    )

    public struct SavedSearchContext: Equatable, Sendable {
        public let query: String
        public let savedBrowseViewport: BrowserViewport

        public init(query: String, savedBrowseViewport: BrowserViewport) {
            self.query = query
            self.savedBrowseViewport = savedBrowseViewport
        }
    }
}

/// Concrete data request derived from `BrowserNavigationState`.
public enum BrowserContentTarget: Equatable, Sendable {
    case folder(String)
    case history
    case search(raw: String, query: SearchQuery, scope: SearchScope, folder: String?)
    case similar(seed: FileEntry, scope: SearchScope, folder: String?)
}

/// Pure, deterministic navigation state machine for the browser panel.
/// Eliminates state desynchronization across folder browsing, Recently Used, Search, and Similarity modes.
public struct BrowserNavigationState: Equatable, Sendable {
    public private(set) var isViewingRecentlyUsed = false
    public private(set) var lastFolderPath: String?
    public private(set) var searchScope: SearchScope
    public private(set) var mode: BrowserMode

    public init(
        folderPath: String? = nil,
        searchScope: SearchScope = .allLibraries,
        initialSearchQuery: String = ""
    ) {
        self.lastFolderPath = folderPath
        self.searchScope = searchScope
        if !initialSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.mode = .search(query: initialSearchQuery, savedBrowseViewport: .top)
        } else {
            self.mode = .browse
        }
    }

    public var currentFolderPath: String? { lastFolderPath }


    public var isSearchActive: Bool {
        if case .search = mode { return true }
        return false
    }

    public var isSimilarModeActive: Bool {
        if case .similar = mode { return true }
        return false
    }

    public var activeSimilarSeed: FileEntry? {
        if case .similar(let seed, _, _, _) = mode { return seed }
        return nil
    }

    public var activeSearchQuery: String {
        switch mode {
        case .browse:
            return ""
        case .search(let query, _):
            return query
        case .similar(_, _, let returnToSearch, _):
            return returnToSearch?.query ?? ""
        }
    }

    /// Derives the exact content target currently represented by this navigation state.
    public func activeContentTarget(parsedQuery: SearchQuery? = nil) -> BrowserContentTarget? {
        switch mode {
        case .similar(let seed, _, _, _):
            return .similar(seed: seed, scope: searchScope, folder: lastFolderPath)
        case .search(let raw, _):
            return .search(raw: raw, query: parsedQuery ?? SearchQuery(raw), scope: searchScope, folder: lastFolderPath)
        case .browse:
            if isViewingRecentlyUsed { return .history }
            return lastFolderPath.map(BrowserContentTarget.folder)
        }
    }

    /// True if a committed library file-tree reconciliation affects the currently displayed content.
    public func isAffected(by change: LibraryFileChange) -> Bool {
        switch mode {
        case .similar:
            return false
        case .search:
            if searchScope == .allLibraries { return true }
            return lastFolderPath.map { change.affects(folder: $0, searchingDescendants: true) } ?? false
        case .browse:
            guard !isViewingRecentlyUsed, let folder = lastFolderPath else { return false }
            return change.affects(folder: folder)
        }
    }

    public struct Transition: Equatable, Sendable {
        public let reloadTarget: BrowserContentTarget?
        public let viewport: BrowserViewport
        public let searchFieldText: String?

        public init(reloadTarget: BrowserContentTarget? = nil, viewport: BrowserViewport = .top, searchFieldText: String? = nil) {
            self.reloadTarget = reloadTarget
            self.viewport = viewport
            self.searchFieldText = searchFieldText
        }
    }

    /// Selects a folder in the sidebar.
    /// - Exiting Similar mode opens the newly selected folder cleanly at `.top` (never applying old pre-similar scroll).
    /// - While searching, resets `savedBrowseViewport` to `.top` so later clearing search opens the new folder cleanly,
    ///   and re-runs search only when `searchScope == .currentFolder`.
    @discardableResult
    public mutating func selectFolder(_ path: String) -> Transition {
        isViewingRecentlyUsed = false
        lastFolderPath = path
        switch mode {
        case .browse:
            return Transition(reloadTarget: .folder(path), viewport: .top)
        case .search(let query, _):
            mode = .search(query: query, savedBrowseViewport: .top)
            if searchScope == .currentFolder {
                return Transition(reloadTarget: activeContentTarget(), viewport: .top)
            }
            return Transition(reloadTarget: nil, viewport: .top)
        case .similar(_, _, let returnToSearch, _):
            if let returnToSearch {
                mode = .search(query: returnToSearch.query, savedBrowseViewport: .top)
                return Transition(reloadTarget: activeContentTarget(), viewport: .top)
            } else {
                mode = .browse
                return Transition(reloadTarget: .folder(path), viewport: .top)
            }
        }
    }

    /// Opens a subfolder from the file list (double-click), exiting any Search or Similar overlay cleanly.
    @discardableResult
    public mutating func openSubfolder(_ path: String) -> Transition {
        let hadSearch = !activeSearchQuery.isEmpty
        isViewingRecentlyUsed = false
        lastFolderPath = path
        mode = .browse
        return Transition(
            reloadTarget: .folder(path),
            viewport: .top,
            searchFieldText: hadSearch ? "" : nil
        )
    }

    /// Selects the Recently Used sidebar row, exiting any Search or Similar overlay cleanly.
    @discardableResult
    public mutating func selectRecentlyUsed() -> Transition {
        let hadSearch = !activeSearchQuery.isEmpty
        isViewingRecentlyUsed = true
        mode = .browse
        return Transition(
            reloadTarget: .history,
            viewport: .top,
            searchFieldText: hadSearch ? "" : nil
        )
    }

    /// Applies an edit to the search field text.
    @discardableResult
    public mutating func updateSearchQuery(
        _ raw: String,
        currentViewport: BrowserViewport,
        parsedQuery: SearchQuery? = nil
    ) -> Transition {
        let trimmedEmpty = raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !trimmedEmpty {
            let savedBrowse: BrowserViewport
            switch mode {
            case .browse:
                savedBrowse = currentViewport
            case .search(_, let existing):
                savedBrowse = existing
            case .similar(_, _, let returnToSearch, let savedSimilar):
                savedBrowse = returnToSearch?.savedBrowseViewport ?? savedSimilar
            }
            mode = .search(query: raw, savedBrowseViewport: savedBrowse)
            return Transition(reloadTarget: activeContentTarget(parsedQuery: parsedQuery), viewport: .top)
        } else {
            switch mode {
            case .browse:
                return Transition(reloadTarget: nil, viewport: currentViewport)
            case .search(_, let savedBrowse):
                mode = .browse
                return Transition(reloadTarget: activeContentTarget(), viewport: savedBrowse)
            case .similar(let seed, let history, let search, let savedViewport):
                mode = .similar(seed: seed, history: history, returnToSearch: nil,
                                savedViewport: search?.savedBrowseViewport ?? savedViewport)
                return Transition(reloadTarget: nil, viewport: currentViewport)
            }
        }
    }

    /// Enters or chains Acoustic Similarity Search for `seed`.
    @discardableResult
    public mutating func enterSimilar(seed: FileEntry, currentViewport: BrowserViewport) -> Transition {
        switch mode {
        case .browse:
            mode = .similar(seed: seed, history: [], returnToSearch: nil, savedViewport: currentViewport)
        case .search(let query, let savedBrowse):
            mode = .similar(
                seed: seed,
                history: [],
                returnToSearch: .init(query: query, savedBrowseViewport: savedBrowse),
                savedViewport: currentViewport
            )
        case .similar(let current, var history, let returnToSearch, let savedViewport):
            if current.path != seed.path {
                history.append(current)
            }
            mode = .similar(seed: seed, history: history, returnToSearch: returnToSearch, savedViewport: savedViewport)
        }
        return Transition(reloadTarget: activeContentTarget(), viewport: .top)
    }

    /// Steps back to the previous chained similarity seed, or exits Similar mode when at root seed.
    @discardableResult
    public mutating func stepBackSimilar() -> Transition {
        guard case .similar(_, var history, let returnToSearch, let savedViewport) = mode else {
            return Transition()
        }
        if let prevSeed = history.popLast() {
            mode = .similar(seed: prevSeed, history: history, returnToSearch: returnToSearch, savedViewport: savedViewport)
            return Transition(reloadTarget: activeContentTarget(), viewport: .top)
        }
        return exitSimilar()
    }

    /// Exits Acoustic Similarity Mode, restoring the exact underlying search or browse view and viewport.
    @discardableResult
    public mutating func exitSimilar() -> Transition {
        guard case .similar(_, _, let returnToSearch, let savedViewport) = mode else {
            return Transition()
        }
        if let returnToSearch {
            mode = .search(query: returnToSearch.query, savedBrowseViewport: returnToSearch.savedBrowseViewport)
            return Transition(reloadTarget: activeContentTarget(), viewport: savedViewport)
        } else {
            mode = .browse
            return Transition(reloadTarget: activeContentTarget(), viewport: savedViewport)
        }
    }

    /// Toggles search/similarity scope between All Libraries and Current Folder.
    @discardableResult
    public mutating func toggleScope() -> Transition {
        searchScope = (searchScope == .allLibraries) ? .currentFolder : .allLibraries
        if isSimilarModeActive || isSearchActive {
            return Transition(reloadTarget: activeContentTarget(), viewport: .top)
        }
        return Transition(reloadTarget: nil, viewport: .top)
    }
}
