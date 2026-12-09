import Foundation

public enum SearchScope: String, Codable, Sendable, CaseIterable {
    case allLibraries
    case currentFolder

    public var displayTitle: String {
        switch self {
        case .allLibraries: return "All Libraries"
        case .currentFolder: return "This Folder"
        }
    }
}

public enum PreviewMode: String, Codable, Sendable, CaseIterable {
    case hover
    case selection

    public var displayTitle: String {
        switch self {
        case .hover: return "Hover"
        case .selection: return "Select"
        }
    }
}

public struct BrowserState: Codable, Equatable, Sendable {
    public var selectedFolderPath: String?
    public var expandedFolderPaths: [String]
    public var fileListScrollOffset: Double
    public var folderTreeScrollOffset: Double
    public var searchQuery: String
    public var searchScope: SearchScope
    public var selectedFilePaths: [String]
    public var sidebarWidth: Double
    public var previewMode: PreviewMode
    public var isLoopEnabled: Bool
    public var volume: Float
    public var isBPMAdaptEnabled: Bool
    public var targetBPM: Double

    public static let defaultSidebarWidth: Double = 215
    public static let minSidebarWidth: Double = 145
    public static let maxSidebarWidth: Double = 380
    public static let minTargetBPM: Double = TempoAdaptationConfig.minTargetBPM
    public static let maxTargetBPM: Double = TempoAdaptationConfig.maxTargetBPM
    public static let defaultTargetBPM: Double = TempoAdaptationConfig.defaultTargetBPM

    public init(
        selectedFolderPath: String? = nil,
        expandedFolderPaths: [String] = [],
        fileListScrollOffset: Double = 0,
        folderTreeScrollOffset: Double = 0,
        searchQuery: String = "",
        searchScope: SearchScope = .allLibraries,
        selectedFilePaths: [String] = [],
        sidebarWidth: Double = defaultSidebarWidth,
        previewMode: PreviewMode = .hover,
        isLoopEnabled: Bool = false,
        volume: Float = 0.85,
        isBPMAdaptEnabled: Bool = false,
        targetBPM: Double = defaultTargetBPM
    ) {
        self.selectedFolderPath = selectedFolderPath
        self.expandedFolderPaths = expandedFolderPaths
        self.fileListScrollOffset = fileListScrollOffset
        self.folderTreeScrollOffset = folderTreeScrollOffset
        self.searchQuery = searchQuery
        self.searchScope = searchScope
        self.selectedFilePaths = selectedFilePaths
        self.sidebarWidth = sidebarWidth
        self.previewMode = previewMode
        self.isLoopEnabled = isLoopEnabled
        self.volume = min(max(volume, 0), 1)
        self.isBPMAdaptEnabled = isBPMAdaptEnabled
        self.targetBPM = min(max(targetBPM, Self.minTargetBPM), Self.maxTargetBPM)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            selectedFolderPath: try c.decodeIfPresent(String.self, forKey: .selectedFolderPath),
            expandedFolderPaths: try c.decodeIfPresent([String].self, forKey: .expandedFolderPaths) ?? [],
            fileListScrollOffset: try c.decodeIfPresent(Double.self, forKey: .fileListScrollOffset) ?? 0,
            folderTreeScrollOffset: try c.decodeIfPresent(Double.self, forKey: .folderTreeScrollOffset) ?? 0,
            searchQuery: try c.decodeIfPresent(String.self, forKey: .searchQuery) ?? "",
            searchScope: try c.decodeIfPresent(SearchScope.self, forKey: .searchScope) ?? .allLibraries,
            selectedFilePaths: try c.decodeIfPresent([String].self, forKey: .selectedFilePaths) ?? [],
            sidebarWidth: try c.decodeIfPresent(Double.self, forKey: .sidebarWidth) ?? Self.defaultSidebarWidth,
            previewMode: (try? c.decode(PreviewMode.self, forKey: .previewMode)) ?? .hover,
            isLoopEnabled: try c.decodeIfPresent(Bool.self, forKey: .isLoopEnabled) ?? false,
            volume: try c.decodeIfPresent(Float.self, forKey: .volume) ?? 0.85,
            isBPMAdaptEnabled: try c.decodeIfPresent(Bool.self, forKey: .isBPMAdaptEnabled) ?? false,
            targetBPM: try c.decodeIfPresent(Double.self, forKey: .targetBPM) ?? Self.defaultTargetBPM
        )
    }
}

public final class BrowserStateStore: @unchecked Sendable {
    private let store: JSONFileStore<BrowserState>

    public init(storageURL: URL? = nil) {
        self.store = JSONFileStore(
            fileURL: storageURL ?? AppStorageDirectory.fileURL(named: "browser_state.json"),
            queueLabel: "com.glint.state.persist",
            defaultValue: { BrowserState() }
        )
    }

    public var state: BrowserState { store.value }

    /// Updates state and persists synchronously when changed or pending deferred writes exist.
    public func update(_ transform: (inout BrowserState) -> Void) {
        store.updateSync(transform)
    }

    /// Updates in-memory state immediately and persists asynchronously off the main thread when changed.
    public func updateAsync(_ transform: (inout BrowserState) -> Void) {
        store.updateAsync(transform)
    }

    /// Updates in-memory state immediately and coalesces atomic disk persistence off the main thread.
    public func updateDeferred(_ transform: (inout BrowserState) -> Void, debounceSeconds: TimeInterval = 0.25) {
        store.updateDeferred(transform, debounceSeconds: debounceSeconds)
    }

    /// Synchronously writes any pending deferred state changes to disk (call on app termination).
    public func flush() {
        store.flush()
    }
}
