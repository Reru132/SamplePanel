import Darwin
import Foundation
import SQLite3
import Testing
@testable import GlintCore

@Suite("Optimization correctness and migration")
struct OptimizationRegressionTests {
    private let fm = FileManager.default

    private func fixture() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("glint-opt-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func sql(_ url: URL, _ command: String) throws {
        var handle: OpaquePointer?
        let opened = sqlite3_open(url.path, &handle)
        defer { sqlite3_close(handle) }
        guard opened == SQLITE_OK, let handle else { throw SearchIndexError.openFailed(url.path) }
        guard sqlite3_exec(handle, command, nil, nil, nil) == SQLITE_OK else {
            throw SearchIndexError.stepFailed(String(cString: sqlite3_errmsg(handle)))
        }
    }

    @Test func nfcMigrationIsTransactionalAndRetainsDerivedData() async throws {
        let temp = try fixture()
        defer { try? fm.removeItem(at: temp) }
        let url = temp.appendingPathComponent("index.sqlite")
        let id = UUID()
        // SQLite stores the precise path bytes. Only the search projection is normalized.
        let name = "cafe\u{0301}-カ\u{3099}ート\u{3099}ル-ハ\u{309A}.wav"
        let entry = FileEntry(path: "/Synthetic/\(name)", name: name, libraryID: id, fileSize: 7, modificationTime: 44)
        do {
            let index = try SQLiteSearchIndex(databaseURL: url)
            try await index.syncLibrary(libraryID: id, entries: [entry])
            try await index.upsertMetadata([FileMetadataRecord(path: entry.path, fileSize: 7, mtime: 44,
                                                                duration: 2, bpm: 124, bpmSource: .embedded)])
            try await index.recordDropUsage(entries: [entry], at: 90)
            try await index.upsertEmbedding(path: entry.path, fileSize: 7, mtime: 44,
                                            modelVersion: FileMetadataRecord.currentEmbeddingModelVersion,
                                            dimensions: AudioFeatureExtractor.expectedDimensions, vectorFloat16Data: halfVector([1] + Array(repeating: 0, count: AudioFeatureExtractor.expectedDimensions - 1)), status: .done)
        }
        try sql(url, """
        PRAGMA user_version = 5;
        CREATE INDEX idx_files_parent_path ON files(parent_path);
        UPDATE files SET search_text = '\(name)';
        CREATE TRIGGER block_migration BEFORE UPDATE OF search_text ON files BEGIN SELECT RAISE(ABORT, 'fixture'); END;
        """)
        #expect(throws: SearchIndexError.self) { _ = try SQLiteSearchIndex(databaseURL: url) }
        // It must try to migrate again after the failure. If the version had advanced, NFC would miss.
        try sql(url, "DROP TRIGGER block_migration;")
        let index = try SQLiteSearchIndex(databaseURL: url)
        #expect(await index.schemaVersion() == SQLiteSearchIndex.currentSchemaVersion)
        let hits = try await index.search(query: SearchQuery("café ガードル パ"), activeLibraryIDs: [id])
        #expect(hits.count == 1)
        #expect(hits.first.map { Array($0.path.utf8) } == Array(entry.path.utf8))
        #expect(hits.first?.metadata?.bpmSource == .embedded)
        #expect(hits.first?.usageStats?.useCount == 1)
        #expect(await index.embeddingStatus(for: entry) == .done)
        #expect(try await index.search(query: SearchQuery("café -カ\u{3099}ート\u{3099}ル"), activeLibraryIDs: [id]).isEmpty)
        #expect(try await index.search(query: SearchQuery("ｃａｆé"), activeLibraryIDs: [id]).isEmpty)
        try sql(url, "INSERT INTO files_fts(files_fts, rank) VALUES('integrity-check', 1);")
    }

    @Test func ranksBeforeApplyingTheCap() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let id = UUID()
        var entries = (0..<3_321).map {
            FileEntry(path: "/Synthetic/kick/pattern \($0).wav", libraryID: id)
        }
        let frequent = FileEntry(path: "/Synthetic/late/kick 3800.wav", libraryID: id)
        let strong = FileEntry(path: "/Synthetic/late/kick.wav", libraryID: id)
        entries += [frequent, strong]
        try await index.syncLibrary(libraryID: id, entries: entries)
        let now: TimeInterval = 1234
        for _ in 0..<17 { try await index.recordDropUsage(entries: [frequent], at: now) }
        let query = SearchQuery("kick")
        let all = await index.entriesWithMetadataByPaths(entries.map(\.path))
        let oracle = query.sortEntries(entries.compactMap { all[$0.path] }, now: now)
        let hits = try await index.search(query: query, activeLibraryIDs: [id], limit: 80, now: now)
        #expect(hits.map(\.path) == oracle.prefix(80).map(\.path))
        #expect(hits.prefix(2).map(\.path) == [strong.path, frequent.path])
    }

    @Test func confirmsOwnershipAndRetainsCachesAcrossNestedRoots() async throws {
        let temp = try fixture()
        defer { try? fm.removeItem(at: temp) }
        let root = temp.appendingPathComponent("Library")
        let nested = root.appendingPathComponent("Packs/Drums")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let alias = temp.appendingPathComponent("Alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        let asset = nested.appendingPathComponent("kick.wav")
        try Data([0]).write(to: asset)
        let settings = SettingsStore(storageURL: temp.appendingPathComponent("settings.json"))
        let parent = try #require(settings.addLibrary(path: alias.path))
        #expect(parent.path == LibraryFolder.canonicalRoot(root.path))
        #expect(settings.addLibrary(path: root.path)?.id == parent.id)
        let index = try SQLiteSearchIndex(inMemory: true)
        let manager = LibraryManager(settingsStore: settings, searchIndex: index)
        manager.analysisCoordinator.setPaused(true)
        defer { manager.stopMonitoring() }
        let full = FileSystemChangeBatch(paths: [], requiresFullRescan: true)
        try await manager.reconcile(full, in: parent)
        let entry = try #require(try await index.search(query: SearchQuery("kick"), activeLibraryIDs: [parent.id]).first)
        try await index.recordDropUsage(entries: [entry], at: 55)
        try await index.upsertMetadata([FileMetadataRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
                                                          bpm: 123, bpmSource: .embedded)])
        let child = try #require(settings.addLibrary(path: nested.path))
        try await manager.reconcile(full, in: parent) // parent can hand off before the child has written anything
        try await manager.reconcile(full, in: child)
        #expect(manager.owningLibrary(for: entry.path)?.id == child.id)
        #expect(await index.fileCount(libraryID: parent.id) == 0)
        #expect(await index.fileCount(libraryID: child.id) == 1)
        #expect(await index.metadata(forPath: entry.path)?.bpm == 123)
        #expect(await index.usageHistoryCount() == 1)
        settings.removeLibrary(id: child.id)
        try await index.removeLibrary(libraryID: child.id, retainingCachesUnder: [parent.path])
        try await manager.reconcile(full, in: parent)
        #expect(await index.fileCount(libraryID: parent.id) == 1)
        #expect(await index.metadata(forPath: entry.path)?.bpm == 123)
        #expect(await index.usageHistoryCount() == 1)
    }

    @Test func pointChangesCancellationAndReconciledRename() async throws {
        let temp = try fixture()
        defer { try? fm.removeItem(at: temp) }
        let directory = temp.appendingPathComponent("Library/Deep/Leaf")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let old = directory.appendingPathComponent("loop.wav")
        try Data([0]).write(to: old)
        let settings = SettingsStore(storageURL: temp.appendingPathComponent("settings.json"))
        let root = directory.deletingLastPathComponent().deletingLastPathComponent()
        let lib = try #require(settings.addLibrary(path: root.path))
        let index = try SQLiteSearchIndex(inMemory: true)
        let manager = LibraryManager(settingsStore: settings, searchIndex: index)
        manager.analysisCoordinator.setPaused(true)
        defer { manager.stopMonitoring() }
        let full = FileSystemChangeBatch(paths: [], requiresFullRescan: true)
        try await manager.reconcile(full, in: lib)
        let path = LibraryFolder.canonicalRoot(old.path)
        try Data([0, 1]).write(to: old)
        let point = FileSystemChangeBatch(observations: [path: .contentOnly], requiresFullRescan: false)
        let changed = try await manager.reconcile(point, in: lib) { _ in Issue.record("Content-only change walked the tree") }
        #expect(!changed.includesDescendants && changed.affects(folder: LibraryFolder.canonicalRoot(directory.path)))
        #expect(changed.affects(folder: lib.path, searchingDescendants: true))
        let current = try #require(await index.entriesWithMetadataByPaths([path])[path])
        #expect(current.fileSize == 2)
        try await index.recordDropUsage(entries: [current], at: 55)

        let moved = directory.deletingLastPathComponent().appendingPathComponent("NewLeaf")
        try fm.moveItem(at: directory, to: moved)
        let move = FileSystemChangeBatch(paths: [LibraryFolder.indexPath(directory.path), LibraryFolder.indexPath(moved.path)], requiresFullRescan: false)
        let cancelled = Task {
            try await manager.reconcile(move, in: lib) { _ in withUnsafeCurrentTask { $0?.cancel() } }
        }
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        #expect(await index.entriesWithMetadataByPaths([path])[path] != nil)
        try await manager.reconcile(move, in: lib)
        #expect(await index.entriesWithMetadataByPaths([path])[path] == nil)
        #expect(await index.fileCount(libraryID: lib.id) == 1)
        #expect(await index.usageHistoryCount() == 1)

        if geteuid() != 0 {
            #expect(chmod(moved.path, 0) == 0)
            defer { _ = chmod(moved.path, 0o755) }
            await #expect(throws: (any Error).self) { _ = try await manager.reconcile(full, in: lib) }
            #expect(await index.fileCount(libraryID: lib.id) == 1)
        }
        try fm.moveItem(at: root, to: temp.appendingPathComponent("Offline"))
        await #expect(throws: (any Error).self) { _ = try await manager.reconcile(full, in: lib) }
        #expect(await index.fileCount(libraryID: lib.id) == 1)
    }

    @Test func similaritySnapshotDropsStaleCandidatesAndCountsScope() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let engine = SimilaritySearchEngine(searchIndex: index)
        let id = UUID()
        let seed = FileEntry(path: "/Synthetic/Inside/Seed.wav", libraryID: id, fileSize: 5, modificationTime: 30)
        let match = FileEntry(path: "/Synthetic/Inside/Match.wav", libraryID: id, fileSize: 10, modificationTime: 40)
        let outside = FileEntry(path: "/Synthetic/InsideElse/Else.wav", libraryID: id, fileSize: 11, modificationTime: 41)
        try await index.syncLibrary(libraryID: id, entries: [seed, match, outside])
        for file in [seed, match, outside] {
            try await index.upsertEmbedding(path: file.path, fileSize: file.fileSize, mtime: file.modificationTime,
                                            modelVersion: FileMetadataRecord.currentEmbeddingModelVersion,
                                            dimensions: 2, vectorFloat16Data: halfVector([1, 0]), status: .done)
        }
        let before = try await engine.findSimilar(to: seed, activeLibraryIDs: [id], folderPrefix: "/Synthetic/Inside")
        #expect(before.totalAudioCandidateCount == 2 && before.analyzedCandidateCount == 2)
        #expect(before.matches.map(\.entry.path) == [match.path])
        try await index.upsertMetadata([FileMetadataRecord(path: match.path, fileSize: 10, mtime: 40, bpm: 90)])
        let changed = FileCacheKey(path: match.path, fileSize: 12, mtime: 45)
        #expect(try await index.updateKnownFiles(libraryID: id, files: [changed]) == true)
        let after = try await engine.findSimilar(to: seed, activeLibraryIDs: [id], folderPrefix: "/Synthetic/Inside")
        #expect(after.totalAudioCandidateCount == 2 && after.analyzedCandidateCount == 1 && after.matches.isEmpty)
        #expect(await index.entriesWithMetadataByPaths([match.path])[match.path]?.metadata == nil)

        let current = FileMetadataRecord(path: match.path, fileSize: 12, mtime: 45, bpm: 132, bpmSource: .embedded)
        try await index.upsertMetadata([current])
        try await index.upsertMetadata([FileMetadataRecord(path: match.path, fileSize: 10, mtime: 40, bpm: 85)])
        #expect(await index.metadata(forPath: match.path)?.bpm == 132)
        await engine.evictCache()
    }

    @Test(arguments: [44_100.0, 88_200.0, 96_000.0, 192_000.0])
    func lowRootPitchAcrossSampleRates(_ sampleRate: Double) {
        for (frequency, expected) in [(27.5, 21), (55.0, 33)] {
            let samples = (0..<Int(0.95 * sampleRate)).map { i in Float(0.7 * sin(2 * .pi * frequency * Double(i) / sampleRate)) }
            let (root, _) = MusicalAnalyzer.analyzeShortOneShotRootPitch(monoSamples: samples, sampleRate: sampleRate)
            #expect(root?.midiNote == expected)
        }
    }

    @Test func dspDoesNotRelabelAFilenameGuess() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let path = "/Synthetic/ambient_127.wav"
        let seed = FileMetadataRecord(path: path, fileSize: 8, mtime: 20, duration: 4, bpm: 127, bpmSource: .filename, bpmConfidence: 0.62)
        let samples = (0..<176_400).map { i in Float(0.5 * sin(2 * .pi * 110 * Double(i) / 44_100)) }
        let result = MusicalAnalyzer.analyze(monoSamples: samples, sampleRate: 44_100, fileDuration: 4, existingMetadata: seed)
        #expect(result.bpm == nil && result.rootNote?.pitchClass == 9)
        try await index.upsertMetadata([seed])
        try await index.commitAudioAnalysis(embeddings: [], musical: [MusicalAnalysisCommitRecord(
            path: seed.path, bpm: result.bpm, bpmConfidence: result.bpmConfidence, musicalKey: result.musicalKey, keyConfidence: result.keyConfidence,
            rootNote: result.rootNote, rootNoteConfidence: result.rootNoteConfidence, bpmConflictNote: result.bpmConflictNote, status: result.status,
            version: FileMetadataRecord.currentMusicalAnalysisVersion, updatedAt: 50, source: FileCacheKey(path: path, fileSize: 8, mtime: 20))])
        let retained = await index.metadata(forPath: seed.path)
        #expect(retained?.bpm == 127 && retained?.bpmSource == .filename && retained?.bpmConfidence == 0.62)
    }

    private func halfVector(_ values: [Float16]) -> Data { values.withUnsafeBytes { Data($0) } }
}
