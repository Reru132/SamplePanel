import Foundation

public enum ActivationMode: String, Codable, Sendable, CaseIterable {
    case allowlist
    case global

    public var displayTitle: String {
        switch self {
        case .allowlist: return "Allowed Apps Only"
        case .global: return "All Apps (Global)"
        }
    }
}

public enum PanelPositionMode: String, Codable, Sendable, CaseIterable {
    case screenCenter
    case cursorCentered

    public var displayTitle: String {
        switch self {
        case .screenCenter: return "Screen Center"
        case .cursorCentered: return "Cursor Centered"
        }
    }
}

public struct AllowedApp: Identifiable, Hashable, Codable, Sendable {
    public var id: String { bundleIdentifier }
    public let bundleIdentifier: String
    public var displayName: String
    public var appPath: String?

    public init(bundleIdentifier: String, displayName: String, appPath: String? = nil) {
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
        self.appPath = appPath
    }
}

public struct FourFingerTapConfig: Codable, Equatable, Sendable {
    public var minTapDuration: TimeInterval
    public var maxTapDuration: TimeInterval
    public var maxNormalizedMovement: Float
    public var maxFingerSize: Float
    public var maxMajorAxis: Float
    public var cooldownDuration: TimeInterval

    public init(
        minTapDuration: TimeInterval = 0.012,
        maxTapDuration: TimeInterval = 0.35,
        maxNormalizedMovement: Float = 0.055,
        maxFingerSize: Float = 3.5,
        maxMajorAxis: Float = 26.0,
        cooldownDuration: TimeInterval = 0.18
    ) {
        self.minTapDuration = minTapDuration
        self.maxTapDuration = maxTapDuration
        self.maxNormalizedMovement = maxNormalizedMovement
        self.maxFingerSize = maxFingerSize
        self.maxMajorAxis = maxMajorAxis
        self.cooldownDuration = cooldownDuration
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var activationMode: ActivationMode
    public var panelPositionMode: PanelPositionMode
    public var allowedApps: [AllowedApp]
    public var libraries: [LibraryFolder]
    public var tapConfig: FourFingerTapConfig
    public var launchAtLogin: Bool
    public var backgroundAnalysisEnabled: Bool
    public var previewLoudnessMatchingEnabled: Bool

    public init(
        activationMode: ActivationMode = .allowlist,
        panelPositionMode: PanelPositionMode = .screenCenter,
        allowedApps: [AllowedApp] = [],
        libraries: [LibraryFolder] = [],
        tapConfig: FourFingerTapConfig = FourFingerTapConfig(),
        launchAtLogin: Bool = false,
        backgroundAnalysisEnabled: Bool = true,
        previewLoudnessMatchingEnabled: Bool = true
    ) {
        self.activationMode = activationMode
        self.panelPositionMode = panelPositionMode
        self.allowedApps = allowedApps
        self.libraries = libraries
        self.tapConfig = tapConfig
        self.launchAtLogin = launchAtLogin
        self.backgroundAnalysisEnabled = backgroundAnalysisEnabled
        self.previewLoudnessMatchingEnabled = previewLoudnessMatchingEnabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            activationMode: try c.decodeIfPresent(ActivationMode.self, forKey: .activationMode) ?? .allowlist,
            panelPositionMode: try c.decodeIfPresent(PanelPositionMode.self, forKey: .panelPositionMode) ?? .screenCenter,
            allowedApps: try c.decodeIfPresent([AllowedApp].self, forKey: .allowedApps) ?? [],
            libraries: try c.decodeIfPresent([LibraryFolder].self, forKey: .libraries) ?? [],
            tapConfig: try c.decodeIfPresent(FourFingerTapConfig.self, forKey: .tapConfig) ?? FourFingerTapConfig(),
            launchAtLogin: try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false,
            backgroundAnalysisEnabled: try c.decodeIfPresent(Bool.self, forKey: .backgroundAnalysisEnabled) ?? true,
            previewLoudnessMatchingEnabled: try c.decodeIfPresent(Bool.self, forKey: .previewLoudnessMatchingEnabled) ?? true
        )
    }

    public func shouldActivateForFrontmostApp(bundleIdentifier: String?) -> Bool {
        switch activationMode {
        case .global:
            return true
        case .allowlist:
            guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return false }
            return allowedApps.contains { $0.bundleIdentifier.caseInsensitiveCompare(bundleIdentifier) == .orderedSame }
        }
    }
}

// Keep the storage location of user settings, state and accumulated file usage.
enum AppStorageDirectory {
    static func fileURL(named fileName: String) -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("Glint", isDirectory: true).appendingPathComponent(fileName)
    }
}

public final class SettingsStore: @unchecked Sendable {
    public static let didChangeNotification = Notification.Name("GlintSettingsStoreDidChange")

    private let store: JSONFileStore<AppSettings>

    public init(storageURL: URL? = nil) {
        self.store = JSONFileStore(
            fileURL: storageURL ?? AppStorageDirectory.fileURL(named: "settings.json"),
            queueLabel: "com.glint.settings.persist",
            prettyPrinted: true,
            defaultValue: { AppSettings() }
        )
        resolveLibraryPaths()
    }

    // Volume roots can become resolvable after mounting. Keep library IDs and names
    // so rescans continue to associate the same user settings and usage history.
    func resolveLibraryPaths() {
        store.mutateInMemory { settings in
            for i in settings.libraries.indices {
                settings.libraries[i].path = LibraryFolder.canonicalRoot(settings.libraries[i].path)
            }
        }
    }

    public var settings: AppSettings { store.value }

    public func update(_ mutate: (inout AppSettings) -> Void) {
        if store.updateSync(mutate) {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    public func addAllowedApp(_ app: AllowedApp) {
        update { s in
            if !s.allowedApps.contains(where: { $0.bundleIdentifier == app.bundleIdentifier }) {
                s.allowedApps.append(app)
                s.allowedApps.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
            }
        }
    }

    public func removeAllowedApp(bundleIdentifier: String) {
        update { s in s.allowedApps.removeAll { $0.bundleIdentifier == bundleIdentifier } }
    }

    @discardableResult
    public func addLibrary(path: String, displayName: String? = nil) -> LibraryFolder? {
        let folder = LibraryFolder(path: path, displayName: displayName)
        var created: LibraryFolder?
        update { s in
            if let existing = s.libraries.first(where: { $0.path == folder.path }) {
                created = existing
                return
            }
            s.libraries.append(folder)
            created = folder
        }
        return created
    }

    public func removeLibrary(id: UUID) {
        update { s in s.libraries.removeAll { $0.id == id } }
    }
}
