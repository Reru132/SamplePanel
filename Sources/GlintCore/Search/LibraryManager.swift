import Foundation
import AppKit

public struct DirectoryListing: Sendable {
    public let folderPath: String
    public let subdirectories: [FileEntry]
    public let files: [FileEntry]
    public let errorMessage: String?

    public init(folderPath: String, subdirectories: [FileEntry], files: [FileEntry], errorMessage: String? = nil) {
        self.folderPath = folderPath
        self.subdirectories = subdirectories
        self.files = files
        self.errorMessage = errorMessage
    }
}

/// The observed directories of a committed reconciliation, not a badge/settings change.
public struct LibraryFileChange: Sendable {
    public let directories: [String]
    public let includesDescendants: Bool
    public let mayChangeOutline: Bool

    public func affects(folder path: String, searchingDescendants: Bool = false) -> Bool {
        let path = LibraryFolder.indexPath(path)
        return directories.contains { directory in
            directory == path || (includesDescendants && LibraryFolder.contains(path, under: directory)) ||
                (searchingDescendants && LibraryFolder.contains(directory, under: path))
        }
    }
}

private final class ProgressivePublishCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private let intervalNanos: UInt64
    private var lastPublish: UInt64 = 0
    private var pendingDirectories: Set<String> = []

    init(interval: CFTimeInterval) {
        intervalNanos = UInt64(interval * 1_000_000_000)
    }

    func add(_ directories: [String]) -> [String] {
        lock.lock()
        pendingDirectories.formUnion(directories)
        let now = DispatchTime.now().uptimeNanoseconds
        guard lastPublish == 0 || now - lastPublish >= intervalNanos else {
            lock.unlock()
            return []
        }
        lastPublish = now
        let flushed = Array(pendingDirectories)
        pendingDirectories.removeAll()
        lock.unlock()
        return flushed
    }
}

/// Manages registered libraries, background indexing, FSEvents incremental updates,
/// external volume mount/unmount resilience, and hybrid folder/search queries.
public final class LibraryManager: @unchecked Sendable {
    public static let librariesDidUpdateNotification = Notification.Name("GlintLibrariesDidUpdate")
    public static let libraryStatusDidChangeNotification = Notification.Name("GlintLibraryStatusDidChange")
    public static let fileTreeDidReconcileNotification = Notification.Name("GlintFileTreeDidReconcile")
    public static let volumeDidUnmountNotification = Notification.Name("GlintVolumeDidUnmount")
    public static let usageHistoryDidUpdateNotification = Notification.Name("GlintUsageHistoryDidUpdate")

    private let settingsStore: SettingsStore
    public let searchIndex: SQLiteSearchIndex
    public let similarityEngine: SimilaritySearchEngine
    public let analysisCoordinator: BackgroundAnalysisCoordinator

    private let lock = NSLock()
    private struct SyncSession {
        let id: UUID
        let path: String
        let watcher: FSEventsWatcher
        var pending: FileSystemChangeBatch?
        var drain: Task<Void, Never>?
    }

    private var sessions: [UUID: SyncSession] = [:]
    private var statuses: [UUID: LibraryIndexStatus] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []
    private var settingsObserver: NSObjectProtocol?

    public init(settingsStore: SettingsStore, searchIndex: SQLiteSearchIndex) {
        self.settingsStore = settingsStore
        self.searchIndex = searchIndex
        let simEngine = SimilaritySearchEngine(searchIndex: searchIndex)
        self.similarityEngine = simEngine
        self.analysisCoordinator = BackgroundAnalysisCoordinator(
            searchIndex: searchIndex,
            settingsStore: settingsStore,
            activeLibraryIDsProvider: {
                Set(settingsStore.settings.libraries.filter(\.isAvailable).map(\.id))
            }
        )
    }

    deinit {
        stopMonitoring()
    }

    public var libraries: [LibraryFolder] {
        settingsStore.settings.libraries
    }

    public func status(for libraryID: UUID) -> LibraryIndexStatus {
        lock.lock()
        defer { lock.unlock() }
        return statuses[libraryID] ?? .idle(fileCount: 0)
    }

    public func totalIndexedFileCount() async -> Int {
        await searchIndex.fileCount()
    }

    public func startMonitoring() {
        let nc = NSWorkspace.shared.notificationCenter
        let mountObs = nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            self?.reconcileAllLibraries()
            NotificationCenter.default.post(name: Self.librariesDidUpdateNotification, object: self)
        }
        let willUnmountObs = nc.addObserver(forName: NSWorkspace.willUnmountNotification, object: nil, queue: .main) { [weak self] note in
            let volURL = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            self?.handleVolumeUnmount(volumeURL: volURL)
        }
        let didUnmountObs = nc.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] note in
            let volURL = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            self?.handleVolumeUnmount(volumeURL: volURL)
        }

        let sObs = NotificationCenter.default.addObserver(
            forName: SettingsStore.didChangeNotification,
            object: settingsStore,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.analysisCoordinator.setPaused(!self.settingsStore.settings.backgroundAnalysisEnabled)
        }

        lock.lock()
        workspaceObservers = [mountObs, willUnmountObs, didUnmountObs]
        settingsObserver = sObs
        lock.unlock()

        reconcileAllLibraries()
    }

    public func stopMonitoring() {
        analysisCoordinator.stop()

        lock.lock()
        let current = sessions
        sessions.removeAll()
        let obs = workspaceObservers
        workspaceObservers.removeAll()
        let sObs = settingsObserver
        settingsObserver = nil
        lock.unlock()

        for session in current.values {
            session.drain?.cancel()
            session.watcher.stop()
        }
        for o in obs {
            NSWorkspace.shared.notificationCenter.removeObserver(o)
        }
        if let sObs {
            NotificationCenter.default.removeObserver(sObs)
        }
    }

    @discardableResult
    public func registerLibrary(at path: String, displayName: String? = nil) -> LibraryFolder? {
        guard let library = settingsStore.addLibrary(path: path, displayName: displayName) else {
            return nil
        }
        // Repartition only the registered roots whose ownership can change.
        for candidate in libraries where LibraryFolder.contains(library.path, under: candidate.path) {
            startLibrarySync(candidate)
        }
        NotificationCenter.default.post(name: Self.librariesDidUpdateNotification, object: self)
        return library
    }

    public func unregisterLibrary(id: UUID) {
        let removed = libraries.first { $0.id == id }
        stopWatcherAndTask(for: id)
        settingsStore.removeLibrary(id: id)
        lock.lock()
        statuses.removeValue(forKey: id)
        lock.unlock()

        let remaining = libraries
        if let removed {
            for candidate in remaining where LibraryFolder.contains(removed.path, under: candidate.path) {
                startLibrarySync(candidate)
            }
        }
        Task(priority: .utility) { [searchIndex] in
            try? await searchIndex.removeLibrary(libraryID: id, retainingCachesUnder: remaining.map(\.path))
        }
        NotificationCenter.default.post(name: Self.librariesDidUpdateNotification, object: self)
    }

    public func reindexLibrary(id: UUID) {
        guard let library = libraries.first(where: { $0.id == id }) else { return }
        startLibrarySync(library)
    }

    public func reconcileAllLibraries() {
        settingsStore.resolveLibraryPaths()
        let libs = libraries
        let libIDs = Set(libs.map(\.id))
        for id in lock.withLock({ sessions.keys.filter { !libIDs.contains($0) } }) {
            stopWatcherAndTask(for: id)
        }
        for lib in libs {
            if lib.isAvailable {
                if lock.withLock({ sessions[lib.id]?.path != lib.path }) { startLibrarySync(lib) }
            } else {
                stopWatcherAndTask(for: lib.id)
                setStatus(.offline, for: lib.id)
            }
        }
    }

    private func handleVolumeUnmount(volumeURL: URL?) {
        let volumePath = volumeURL.map { LibraryFolder.indexPath($0.standardizedFileURL.path) }
        var changed = false
        for lib in libraries where !lib.isAvailable || volumePath.map({ LibraryFolder.contains(lib.path, under: $0) }) == true {
            stopWatcherAndTask(for: lib.id)
            if setStatus(.offline, for: lib.id) { changed = true }
        }
        if changed {
            analysisCoordinator.handleVolumeUnmounted()
            NotificationCenter.default.post(name: Self.librariesDidUpdateNotification, object: self)
        }
        // Unregistered audition paths are also affected. Retain will- and did-unmount delivery.
        NotificationCenter.default.post(name: Self.volumeDidUnmountNotification, object: self,
                                        userInfo: volumePath.map { ["volumePath": $0] })
    }

    private func stopWatcherAndTask(for id: UUID) {
        let previous = lock.withLock { sessions.removeValue(forKey: id) }
        previous?.drain?.cancel()
        previous?.watcher.stop()
    }

    @discardableResult
    private func setStatus(_ status: LibraryIndexStatus, for id: UUID, session: UUID? = nil) -> Bool {
        let changed = lock.withLock {
            guard session == nil || sessions[id]?.id == session, statuses[id] != status else { return false }
            statuses[id] = status
            return true
        }
        if changed {
            NotificationCenter.default.post(name: Self.libraryStatusDidChangeNotification, object: self, userInfo: ["libraryID": id])
        }
        return changed
    }

    private func startLibrarySync(_ library: LibraryFolder) {
        stopWatcherAndTask(for: library.id)
        guard library.isAvailable else { setStatus(.offline, for: library.id); return }
        guard FileManager.default.isReadableFile(atPath: library.path) else { setStatus(.accessDenied, for: library.id); return }
        let token = UUID()
        let watcher = FSEventsWatcher(path: library.path) { [weak self] batch in
            self?.enqueue(batch, for: library, session: token)
        }
        lock.withLock {
            sessions[library.id] = SyncSession(id: token, path: library.path, watcher: watcher)
        }
        watcher.start() // SinceNow first; events arriving during the complete scan are queued behind it.
        enqueue(FileSystemChangeBatch(paths: [], requiresFullRescan: true), for: library, session: token)
    }

    private func enqueue(_ batch: FileSystemChangeBatch, for library: LibraryFolder, session token: UUID) {
        lock.withLock {
            guard var session = sessions[library.id], session.id == token else { return }
            if session.pending == nil { session.pending = FileSystemChangeBatch(paths: [], requiresFullRescan: false) }
            session.pending?.merge(batch)
            if session.drain == nil {
                session.drain = Task.detached(priority: .utility) { [weak self] in
                    await self?.drain(library, session: token)
                }
            }
            sessions[library.id] = session
        }
    }

    private func drain(_ library: LibraryFolder, session token: UUID) async {
        while let batch = takePending(for: library.id, session: token) {
            if batch.requiresFullRescan { setStatus(.indexing(scannedCount: 0), for: library.id, session: token) }
            do {
                defer {
                    if batch.requiresFullRescan { analysisCoordinator.scheduleAnalysis() }
                }
                let result = try await reconcile(batch, in: library) { count in
                    if batch.requiresFullRescan, count % 500 == 0 {
                        self.setStatus(.indexing(scannedCount: count), for: library.id, session: token)
                    }
                }
                try Task.checkCancellation()
                if result.includesDescendants {
                    let total = await searchIndex.fileCount(libraryID: library.id)
                    setStatus(.idle(fileCount: total), for: library.id, session: token)
                }
            } catch is CancellationError {
                return
            } catch {
                setStatus(library.isAvailable ? .error(error.localizedDescription) : .offline, for: library.id, session: token)
            }
        }
    }

    private func takePending(for id: UUID, session token: UUID) -> FileSystemChangeBatch? {
        lock.withLock {
            guard sessions[id]?.id == token else { return nil }
            let pending = sessions[id]?.pending
            sessions[id]?.pending = nil
            if pending == nil { sessions[id]?.drain = nil }
            return pending
        }
    }

    @discardableResult
    func reconcile(_ batch: FileSystemChangeBatch, in library: LibraryFolder,
                   progress: ((Int) -> Void)? = nil) async throws -> LibraryFileChange {
        try Task.checkCancellation()
        let root = library.path
        let registered = libraries
        // The most specific registered root owns a file; settings order breaks ties in legacy duplicates.
        let excluded = registered.filter { $0.id != library.id && LibraryFolder.contains($0.path, under: root)
            && ($0.path != root || Self.owner(of: root, in: registered)?.id == $0.id) }.map(\.path)
        let observations = batch.observations.filter { path, _ in
            LibraryFolder.contains(path, under: root) && !excluded.contains { LibraryFolder.contains(path, under: $0) }
        }
        if !batch.requiresFullRescan, !observations.isEmpty, observations.values.allSatisfy({ $0 != .unknown }) {
            if observations.values.allSatisfy({ $0 == .contentOnly }) {
                let files = observations.keys.compactMap(Self.observeRegularFile)
                if files.count == observations.count,
                   let changed = try await searchIndex.updateKnownFiles(libraryID: library.id, files: files) {
                    let event = LibraryFileChange(directories: Array(Set(files.map { ($0.path as NSString).deletingLastPathComponent })),
                                                  includesDescendants: false, mayChangeOutline: false)
                    publishReconciliation(event, indexChanged: changed, publishTree: changed)
                    return event
                }
            }
            // Unified point-level delta path for regular-file creates/edits/renames/deletes without walking sibling files.
            if let delta = Self.observePointDeltas(observations: observations, library: library) {
                let changed = try await searchIndex.applyFileDeltas(
                    libraryID: library.id, upserts: delta.upserts, deletes: delta.deletes, retainingCachesUnder: excluded
                )
                let event = LibraryFileChange(directories: delta.directories, includesDescendants: false, mayChangeOutline: false)
                publishReconciliation(event, indexChanged: changed, publishTree: changed)
                return event
            }
        }

        var scopes = Set<String>()
        if batch.requiresFullRescan {
            scopes.insert(root)
        } else {
            for path in observations.keys {
                var parent = path == root ? root : (path as NSString).deletingLastPathComponent
                while parent != root {
                    var info = stat()
                    if lstat(parent, &info) == 0 {
                        if (info.st_mode & S_IFMT) == S_IFDIR { break }
                    } else if errno != ENOENT && errno != ENOTDIR { break }
                    parent = (parent as NSString).deletingLastPathComponent
                }
                scopes.insert(parent)
            }
        }
        let mayChangeOutline = batch.requiresFullRescan || observations.values.contains(.unknown)
        var complete: [String] = []
        var changed = false
        analysisCoordinator.beginLibraryScan()
        defer { analysisCoordinator.endLibraryScan() }
        defer {
            let event = LibraryFileChange(directories: complete, includesDescendants: true, mayChangeOutline: mayChangeOutline)
            publishReconciliation(event, indexChanged: changed, publishTree: !complete.isEmpty)
        }
        var failure: Error?
        for directory in scopes.sorted(by: { $0.count < $1.count }) {
            if complete.contains(where: { LibraryFolder.contains(directory, under: $0) }) { continue }
            do {
                let token = try await searchIndex.beginProgressiveScan(libraryID: library.id, directory: directory == root ? nil : directory)
                do {
                    let publishCoalescer = ProgressivePublishCoalescer(interval: 0.12)
                    _ = try await DirectoryScanner.scanCompleteTreeBatches(
                        rootPath: directory, library: library, excluding: excluded, progress: progress,
                        batchSize: 256, steadyBatchSize: 2048
                    ) { batch in
                        let batchChanged = try await self.searchIndex.ingestProgressiveScanBatch(
                            token: token, libraryID: library.id, entries: batch
                        )
                        guard batchChanged, !Task.isCancelled else { return }
                        let directories = publishCoalescer.add(batch.map { ($0.path as NSString).deletingLastPathComponent })
                        guard !directories.isEmpty else { return }
                        let event = LibraryFileChange(
                            directories: directories,
                            includesDescendants: false,
                            mayChangeOutline: false
                        )
                        self.publishReconciliation(event, indexChanged: false, publishTree: true)
                    }
                    let scanChanged = try await searchIndex.finishProgressiveScan(
                        token: token, retainingCachesUnder: excluded
                    )
                    changed = changed || scanChanged
                    complete.append(directory)
                } catch {
                    await searchIndex.abortProgressiveScan(token: token)
                    throw error
                }
            } catch is CancellationError { throw CancellationError() }
            catch { failure = error }
        }
        if let failure { throw failure }
        return LibraryFileChange(directories: complete, includesDescendants: true, mayChangeOutline: mayChangeOutline)
    }

    private func publishReconciliation(_ event: LibraryFileChange, indexChanged: Bool, publishTree: Bool) {
        guard !Task.isCancelled else { return }
        if indexChanged { analysisCoordinator.scheduleAnalysis() }
        if publishTree {
            NotificationCenter.default.post(name: Self.fileTreeDidReconcileNotification, object: self,
                                            userInfo: ["change": event])
        }
    }

    private static func observeRegularFile(_ path: String) -> FileCacheKey? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              (info.st_flags & UInt32(UF_HIDDEN)) == 0,
              LibraryFolder.canonicalRoot(path) == path else { return nil }
        let mtime = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) * 1e-9
        return FileCacheKey(path: path, fileSize: info.st_size, mtime: mtime)
    }

    /// Inspects regular-file FSEvents observations via `lstat(2)` for O(|changed|) point reconciliation.
    /// Returns `nil` (escalating to complete scope scan) on any directory, symlink, hard link, missing parent,
    /// hidden/package ancestor, or non-`ENOENT` I/O error.
    private static func observePointDeltas(
        observations: [String: FileSystemChangeBatch.Observation],
        library: LibraryFolder
    ) -> (upserts: [FileEntry], deletes: [String], directories: [String])? {
        guard (try? DirectoryScanner.directoryIdentity(library.path)) != nil else { return nil }
        var verifiedParents: [String: Bool] = [library.path: true]
        var upserts: [FileEntry] = []
        var deletes: [String] = []
        var dirs = Set<String>()

        func isHealthyVisibleParent(_ dir: String) -> Bool {
            if let cached = verifiedParents[dir] { return cached }
            guard LibraryFolder.contains(dir, under: library.path),
                  LibraryFolder.canonicalRoot(dir) == dir,
                  (try? DirectoryScanner.isVisibleIndexableDirectory(dir)) == true else {
                verifiedParents[dir] = false
                return false
            }
            let ok = dir == library.path ? true : isHealthyVisibleParent((dir as NSString).deletingLastPathComponent)
            verifiedParents[dir] = ok
            return ok
        }

        for path in observations.keys {
            guard path != library.path else { return nil }
            let parent = (path as NSString).deletingLastPathComponent
            guard isHealthyVisibleParent(parent) else { return nil }
            dirs.insert(parent)

            var info = stat()
            if lstat(path, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
                      LibraryFolder.canonicalRoot(path) == path else { return nil }
                let name = (path as NSString).lastPathComponent
                if (info.st_flags & UInt32(UF_HIDDEN)) != 0 || name.hasPrefix(".") {
                    deletes.append(path)
                    continue
                }
                let isIRDir = MusicFileCategory.isImpulseResponseDirectory(parent)
                let ext = FileEntry.extractLowercasedExtension(from: name)
                let category = MusicFileCategory.classify(lowercasedExtension: ext, isIRDirectory: isIRDir)
                guard category.isMusicProductionFile else {
                    deletes.append(path)
                    continue
                }
                let mtime = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) * 1e-9
                upserts.append(FileEntry(
                    preStandardizedPath: path, name: name, parentPath: parent,
                    displayParentPath: displayParentPath(forParent: parent, library: library),
                    libraryID: library.id, libraryName: library.displayName, category: category,
                    fileSize: info.st_size, modificationTime: mtime, isDirectory: false
                ))
            } else if errno == ENOENT {
                deletes.append(path)
            } else {
                return nil
            }
        }
        return (upserts, deletes, Array(dirs))
    }

    // MARK: - Directory Browsing (Registered & Unregistered)

    public func listDirectory(at folderPath: String) -> DirectoryListing {
        let standardized = LibraryFolder.canonicalRoot(folderPath)
        let owningLib = owningLibrary(for: standardized)
        let displayParent = Self.displayParentPath(forParent: standardized, library: owningLib)
        return DirectoryScanner.listDirectory(at: standardized, owningLibrary: owningLib, displayParentPath: displayParent)
    }

    /// Fast POSIX `opendir`/`readdir` subdirectory enumeration for the sidebar outline view.
    public func listSubdirectories(at folderPath: String) -> [FileEntry] {
        let standardized = LibraryFolder.canonicalRoot(folderPath)
        let owningLib = owningLibrary(for: standardized)
        let displayParent = Self.displayParentPath(forParent: standardized, library: owningLib)
        return DirectoryScanner.enumerateSubdirectories(at: standardized, stopAfterFirst: false,
                                                        owningLibrary: owningLib, displayParentPath: displayParent)
    }

    /// Lightweight check for whether a directory contains at least one non-hidden, non-package subdirectory.
    public func hasVisibleSubdirectories(at folderPath: String) -> Bool {
        !DirectoryScanner.enumerateSubdirectories(at: folderPath, stopAfterFirst: true,
                                                  owningLibrary: nil, displayParentPath: "").isEmpty
    }

    /// Lists a directory and enriches file entries with cached metadata from SQLite without altering normal folder order.
    @concurrent
    public func listDirectoryWithMetadata(at folderPath: String) async -> DirectoryListing {
        let listing = listDirectory(at: folderPath)
        guard !Task.isCancelled, !listing.files.isEmpty else { return listing }
        let paths = listing.files.map(\.path)
        let metaMap = await searchIndex.metadataByPaths(paths)
        guard !metaMap.isEmpty else { return listing }
        let enriched = listing.files.map { entry -> FileEntry in
            var copy = entry
            copy.metadata = metaMap[entry.path].flatMap { $0.matchesFile(entry) ? $0 : nil }
            return copy
        }
        return DirectoryListing(
            folderPath: listing.folderPath,
            subdirectories: listing.subdirectories,
            files: enriched,
            errorMessage: listing.errorMessage
        )
    }

    // MARK: - Acoustic Similarity Search, Usage History & Diagnostics

    public func findSimilar(
        to seed: FileEntry,
        scope: SearchScope,
        currentFolderPath: String?,
        limit: Int = 100
    ) async throws -> SimilaritySearchResult {
        let mountedLibs = libraries.filter(\.isAvailable)
        let mountedIDs = Set(mountedLibs.map(\.id))

        let folderPrefix: String?
        if scope == .currentFolder, let currentFolderPath, !currentFolderPath.isEmpty {
            let std = LibraryFolder.canonicalRoot(currentFolderPath)
            if mountedLibs.contains(where: { LibraryFolder.contains(std, under: $0.path) }) {
                folderPrefix = std
            } else {
                folderPrefix = nil
            }
        } else {
            folderPrefix = nil
        }

        return try await similarityEngine.findSimilar(
            to: seed,
            activeLibraryIDs: mountedIDs,
            folderPrefix: folderPrefix,
            limit: limit
        )
    }

    /// Records usage strictly after macOS reports an accepted external drop (`!operation.isEmpty`).
    public func recordDropUsage(entries: [FileEntry], at timestamp: TimeInterval = Date().timeIntervalSince1970) {
        let files = entries.filter { !$0.isDirectory }
        guard !files.isEmpty else { return }
        Task.detached(priority: .utility) { [searchIndex] in
            try? await searchIndex.recordDropUsage(entries: files, at: timestamp)
            await MainActor.run {
                NotificationCenter.default.post(name: Self.usageHistoryDidUpdateNotification, object: nil)
            }
        }
    }

    public func recentlyUsedEntries(limit: Int = 120) async -> [RecentlyUsedEntry] {
        await searchIndex.recentlyUsedEntries(limit: limit)
    }

    public func usageHistoryCount() async -> Int {
        await searchIndex.usageHistoryCount()
    }

    public func removeUsageHistory(path: String) async {
        try? await searchIndex.removeUsageHistory(path: path)
        await MainActor.run {
            NotificationCenter.default.post(name: Self.usageHistoryDidUpdateNotification, object: nil)
        }
    }

    public func clearUsageHistory() async {
        try? await searchIndex.clearUsageHistory()
        await MainActor.run {
            NotificationCenter.default.post(name: Self.usageHistoryDidUpdateNotification, object: nil)
        }
    }

    public func analysisProgressSummary() async -> AnalysisProgressSummary {
        let mountedIDs = Set(libraries.filter(\.isAvailable).map(\.id))
        return await searchIndex.analysisProgressSummary(activeLibraryIDs: mountedIDs)
    }


    public func musicalPendingCount() async -> Int {
        await searchIndex.musicalPendingCount(activeLibraryIDs: Set(libraries.filter(\.isAvailable).map(\.id)))
    }
    public func reanalyzeAllLibraries() async {
        try? await searchIndex.resetAnalysisCaches()
        analysisCoordinator.scheduleAnalysis()
    }

    // MARK: - Hybrid Search (SQLite FTS5 for Libraries + Direct Stream for Unregistered Folders)

    public func search(
        query rawQuery: String,
        scope: SearchScope,
        currentFolderPath: String?,
        limit: Int = 1500
    ) async -> [FileEntry] {
        await search(query: SearchQuery(rawQuery), scope: scope, currentFolderPath: currentFolderPath, limit: limit)
    }

    @concurrent
    public func search(query: SearchQuery, scope: SearchScope, currentFolderPath: String?, limit: Int = 1500) async -> [FileEntry] {
        guard !query.isEmpty else { return [] }

        let mountedLibs = libraries.filter(\.isAvailable)
        let mountedIDs = Set(mountedLibs.map(\.id))

        switch scope {
        case .allLibraries:
            guard !mountedIDs.isEmpty else { return [] }
            return (try? await searchIndex.search(query: query, activeLibraryIDs: mountedIDs, folderPrefix: nil, limit: limit)) ?? []

        case .currentFolder:
            guard let currentFolderPath, !currentFolderPath.isEmpty else { return [] }
            let stdFolder = LibraryFolder.canonicalRoot(currentFolderPath)

            // Fast path: if current folder belongs to a mounted registered library, use SQLite index!
            if let owningLib = Self.owner(of: stdFolder, in: mountedLibs) {
                let indexed = (try? await searchIndex.search(
                    query: query,
                    activeLibraryIDs: mountedIDs,
                    folderPrefix: stdFolder,
                    limit: limit
                )) ?? []
                if !indexed.isEmpty {
                    return indexed
                }
                let indexedCount = await searchIndex.fileCount(libraryID: owningLib.id)
                if indexedCount > 0 {
                    return indexed
                }
            }

            // Fallback / Unregistered folder path: complete cancellable `getattrlistbulk` scan + streaming `TopKHeap`
            // (never truncates before metadata filtering or relevance ranking).
            var rawMatches: [FileEntry] = []
            rawMatches.reserveCapacity(256)
            DirectoryScanner.searchUnregisteredFolder(rootPath: stdFolder, query: query) { candidate in
                rawMatches.append(candidate)
            }
            guard !Task.isCancelled, !rawMatches.isEmpty else { return [] }

            let paths = rawMatches.map(\.path)
            let usageMap = await searchIndex.usageStatsByPaths(paths)
            let cachedMeta = await searchIndex.metadataByPaths(paths)
            let now = Date().timeIntervalSince1970
            let cmp = NaturalSortComparator()
            var heap = TopKHeap<(rank: SearchQuery.Rank, cfName: CFString, entry: FileEntry)>(limit: limit)
            let precedes: (
                (rank: SearchQuery.Rank, cfName: CFString, entry: FileEntry),
                (rank: SearchQuery.Rank, cfName: CFString, entry: FileEntry)
            ) -> Bool = { a, b in
                a.rank.precedes(b.rank, cfNameA: a.cfName, cfNameB: b.cfName, comparator: cmp)
            }

            for item in rawMatches {
                if Task.isCancelled { return [] }
                var enriched = item
                enriched.usageStats = usageMap[item.path]
                if let cached = cachedMeta[item.path], cached.matchesFile(item) {
                    enriched.metadata = cached
                } else if query.requiresFileMetadata {
                    enriched.metadata = MetadataExtractor.extractFastMetadata(for: item)
                }
                guard query.matches(entry: enriched) else { continue }
                let score = query.combinedRankScore(entry: enriched, usage: enriched.usageStats, now: now)
                let rank = SearchQuery.Rank(score: score, name: enriched.name, path: enriched.path)
                heap.insert((rank, enriched.name as CFString, enriched), precedes: precedes)
            }
            return heap.drainSorted(precedes: precedes).map(\.entry)
        }
    }

    public func owningLibrary(for path: String) -> LibraryFolder? {
        Self.owner(of: LibraryFolder.normalizePath(path), in: libraries)
    }

    private static func owner(of path: String, in libraries: [LibraryFolder]) -> LibraryFolder? {
        var owner: LibraryFolder?
        for library in libraries where LibraryFolder.contains(path, under: library.path) {
            if library.path.count > (owner?.path.count ?? 0) { owner = library }
        }
        return owner
    }

    // MARK: - Scanning Helpers

    public static func displayParentPath(forParent parentPath: String, library: LibraryFolder?) -> String {
        guard let library else {
            return (parentPath as NSString).abbreviatingWithTildeInPath
        }
        if parentPath == library.path {
            return library.displayName
        }
        if LibraryFolder.contains(parentPath, under: library.path) {
            let rel = String(parentPath.dropFirst(library.path == "/" ? 1 : library.path.count + 1))
            return "\(library.displayName)/\(rel)"
        }
        return (parentPath as NSString).abbreviatingWithTildeInPath
    }

    public static func scanDirectoryTree(
        rootPath: String,
        library: LibraryFolder,
        progress: ((Int) -> Void)? = nil
    ) async -> [FileEntry] {
        (try? await DirectoryScanner.scanCompleteTree(rootPath: rootPath, library: library, excluding: [], progress: progress)) ?? []
    }
}
