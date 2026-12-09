import Foundation

public struct LibraryFolder: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var path: String
    public var displayName: String
    public var addedDate: Date

    public var url: URL {
        URL(fileURLWithPath: path, isDirectory: true)
    }

    public init(id: UUID = UUID(), path: String, displayName: String? = nil, addedDate: Date = Date()) {
        let standardized = Self.canonicalRoot(path)
        self.id = id
        self.path = standardized
        self.displayName = displayName ?? URL(fileURLWithPath: path).lastPathComponent
        self.addedDate = addedDate
    }

    /// Standardizes paths and macOS system aliases without resolving other symlinks by default.
    public static func normalizePath(_ path: String, resolveSymlinks: Bool = false) -> String {
        let std = (path as NSString).standardizingPath
        guard resolveSymlinks, let resolved = realpath(std, nil) else { return indexPath(std) }
        defer { free(resolved) }
        return indexPath(String(cString: resolved))
    }

    static func canonicalRoot(_ path: String) -> String {
        normalizePath(path, resolveSymlinks: true)
    }

    // Follow a root alias once, not every descendant. FSEvents reports the kernel
    // path, including these macOS system aliases, even after an item was removed.
    static func indexPath(_ path: String) -> String {
        for alias in ["/tmp", "/var", "/etc"] where contains(path, under: "/private" + alias) {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    static func contains(_ path: String, under root: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? root : root + "/")
    }
    public var isAvailable: Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }
}

public enum LibraryIndexStatus: Equatable, Sendable {
    case idle(fileCount: Int)
    case indexing(scannedCount: Int)
    case offline
    case accessDenied
    case error(String)
}
