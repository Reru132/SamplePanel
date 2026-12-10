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

public struct KeyboardShortcutModifiers: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let command = KeyboardShortcutModifiers(rawValue: 1 << 0)
    public static let option = KeyboardShortcutModifiers(rawValue: 1 << 1)
    public static let control = KeyboardShortcutModifiers(rawValue: 1 << 2)
    public static let shift = KeyboardShortcutModifiers(rawValue: 1 << 3)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(UInt32.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var containsActivationModifier: Bool {
        !intersection([.command, .option, .control]).isEmpty
    }

    public var hasOnlySupportedFlags: Bool {
        rawValue & ~UInt32(0xF) == 0
    }
}

/// A persisted physical-key global shortcut. `keyName` is display metadata; the key code
/// remains stable across input-source changes, matching how macOS global hotkeys are registered.
public struct GlobalKeyboardShortcut: Codable, Equatable, Sendable {
    public var keyCode: UInt16
    public var modifiers: KeyboardShortcutModifiers
    public var keyName: String

    public init?(keyCode: UInt16, modifiers: KeyboardShortcutModifiers, keyName: String) {
        guard modifiers.containsActivationModifier,
              modifiers.hasOnlySupportedFlags,
              !Self.modifierKeyCodes.contains(keyCode),
              !keyName.isEmpty else { return nil }
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyName = keyName
    }

    public var isValid: Bool {
        modifiers.containsActivationModifier && modifiers.hasOnlySupportedFlags &&
            !Self.modifierKeyCodes.contains(keyCode) && !keyName.isEmpty
    }

    public var displayString: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        return text + keyName
    }

    public static func keyName(keyCode: UInt16, charactersIgnoringModifiers characters: String?) -> String {
        if let special = specialKeyNames[keyCode] { return special }
        guard let characters, let scalar = characters.unicodeScalars.first,
              characters.unicodeScalars.count == 1,
              scalar.value >= 0x20, scalar.value != 0x7F else {
            return "Key \(keyCode)"
        }
        return String(characters).uppercased()
    }

    private static let modifierKeyCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]

    private static let specialKeyNames: [UInt16: String] = [
        36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 76: "⌤",
        113: "F15", 114: "Help", 115: "↖", 116: "⇞", 117: "⌦", 119: "↘",
        121: "⇟", 122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5",
        97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11",
        111: "F12", 105: "F13", 107: "F14", 106: "F16", 64: "F17",
        79: "F18", 80: "F19", 90: "F20", 123: "←", 124: "→", 125: "↓", 126: "↑"
    ]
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
    public var globalHotKey: GlobalKeyboardShortcut?

    public init(
        activationMode: ActivationMode = .allowlist,
        panelPositionMode: PanelPositionMode = .screenCenter,
        allowedApps: [AllowedApp] = [],
        libraries: [LibraryFolder] = [],
        tapConfig: FourFingerTapConfig = FourFingerTapConfig(),
        launchAtLogin: Bool = false,
        backgroundAnalysisEnabled: Bool = true,
        globalHotKey: GlobalKeyboardShortcut? = nil
    ) {
        self.activationMode = activationMode
        self.panelPositionMode = panelPositionMode
        self.allowedApps = allowedApps
        self.libraries = libraries
        self.tapConfig = tapConfig
        self.launchAtLogin = launchAtLogin
        self.backgroundAnalysisEnabled = backgroundAnalysisEnabled
        self.globalHotKey = globalHotKey?.isValid == true ? globalHotKey : nil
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
            globalHotKey: (try? c.decodeIfPresent(GlobalKeyboardShortcut.self, forKey: .globalHotKey)) ?? nil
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
