import Foundation
import SQLite3
import Testing
@testable import GlintCore

@Suite("Architecture Redesign Regression & Equivalence Tests")
struct RedesignRegressionTests {
    private let fm = FileManager.default

    private func tempDir(_ prefix: String) throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func execSQL(_ url: URL, _ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw SearchIndexError.openFailed(url.path)
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw SearchIndexError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    // MARK: - 1. LRUCache Zero-Leak & Trim Tests

    private final class WeakBox: @unchecked Sendable {
        let tag: Int
        init(_ tag: Int) { self.tag = tag }
    }

    private struct WeakRef {
        weak var value: WeakBox?
    }

    @Test("LRUCache deallocates all entries on removeAll, capacity eviction, and trim(toCost:)")
    func lruCacheZeroLeakAndTrim() {
        let cache = LRUCache<Int, WeakBox>(maxTotalCost: 100, maxCount: 10)
        var refs: [WeakRef] = []

        // 1. removeAll() must break all node links (no strong doubly-linked retain cycle).
        do {
            for i in 0..<10 {
                let box = WeakBox(i)
                refs.append(WeakRef(value: box))
                cache.setValue(box, forKey: i, cost: 10)
            }
        }
        #expect(refs.filter { $0.value != nil }.count == 10)
        cache.removeAll()
        #expect(cache.count == 0 && cache.currentTotalCost == 0)
        #expect(refs.filter { $0.value != nil }.isEmpty)

        // 2. trim(toCost:) keeps MRU entries and deallocates evicted LRU entries.
        refs.removeAll()
        do {
            for i in 0..<6 {
                let box = WeakBox(i)
                refs.append(WeakRef(value: box))
                cache.setValue(box, forKey: i, cost: 10)
            }
        }
        // Promote key 0 to MRU so keys [0, 5] survive trim(toCost: 25)
        #expect(cache.value(forKey: 0)?.tag == 0)
        cache.trim(toCost: 25)
        #expect(cache.count == 2 && cache.currentTotalCost == 20)
        #expect(cache.value(forKey: 0) != nil)
        #expect(cache.value(forKey: 5) != nil)
        #expect(cache.value(forKey: 1) == nil)
        #expect(refs[1].value == nil && refs[2].value == nil && refs[3].value == nil && refs[4].value == nil)
        #expect(refs[0].value != nil && refs[5].value != nil)

        // 3. Natural capacity eviction deallocates evicted nodes immediately.
        cache.removeAll()
        #expect(refs.filter { $0.value != nil }.isEmpty)
        let small = LRUCache<Int, WeakBox>(maxTotalCost: 20, maxCount: 2)
        var evictedRef: WeakRef
        do {
            let b0 = WeakBox(0)
            evictedRef = WeakRef(value: b0)
            small.setValue(b0, forKey: 0, cost: 10)
            small.setValue(WeakBox(1), forKey: 1, cost: 10)
            small.setValue(WeakBox(2), forKey: 2, cost: 10)
        }
        #expect(small.value(forKey: 0) == nil)
        #expect(evictedRef.value == nil)
    }

    // MARK: - 2. BrowserNavigationState Deterministic Transitions

    @Test("BrowserNavigationState eliminates all 7 folder/search/similar/history desync cases")
    func browserNavigationTransitions() {
        let seedA = FileEntry(path: "/Lib/Kick_A.wav")
        let seedB = FileEntry(path: "/Lib/Kick_B.wav")
        let vpBrowse = BrowserViewport(selectedPaths: ["/Lib/Kick_A.wav"], scrollOffset: 240)
        let vpSearch = BrowserViewport(selectedPaths: ["/Lib/Kick_B.wav"], scrollOffset: 120)

        var nav = BrowserNavigationState(folderPath: "/Lib/Drums", searchScope: .allLibraries)
        #expect(nav.activeContentTarget() == .folder("/Lib/Drums"))

        // Case 1: Enter Similar from browse, then select a new folder -> exits Similar at .top (not stale scroll).
        let tSim = nav.enterSimilar(seed: seedA, currentViewport: vpBrowse)
        #expect(nav.isSimilarModeActive)
        #expect(tSim.viewport == .top)
        let tFolder = nav.selectFolder("/Lib/Synths")
        #expect(!nav.isSimilarModeActive)
        #expect(tFolder.reloadTarget == .folder("/Lib/Synths"))
        #expect(tFolder.viewport == .top)

        // Case 2: Typing a search query while in Similar exits Similar and preserves underlying browse viewport.
        _ = nav.enterSimilar(seed: seedA, currentViewport: vpBrowse)
        let tSearchFromSim = nav.updateSearchQuery("snare", currentViewport: .top)
        #expect(!nav.isSimilarModeActive && nav.isSearchActive)
        if case .search(let raw, _, _, _) = tSearchFromSim.reloadTarget {
            #expect(raw == "snare")
        } else {
            Issue.record("Expected search target")
        }
        // Clearing search restores the pre-similar browse viewport.
        let tClear = nav.updateSearchQuery("", currentViewport: vpSearch)
        #expect(!nav.isSearchActive && tClear.viewport == vpBrowse)

        // Case 3: Folder select while searching resets savedBrowseViewport & only reloads in .currentFolder scope.
        _ = nav.updateSearchQuery("kick", currentViewport: vpBrowse)
        let tFolderAllLib = nav.selectFolder("/Lib/Bass")
        #expect(tFolderAllLib.reloadTarget == nil) // All-libraries search unchanged
        let tClearAfterFolder = nav.updateSearchQuery("", currentViewport: vpSearch)
        #expect(tClearAfterFolder.reloadTarget == .folder("/Lib/Bass"))
        #expect(tClearAfterFolder.viewport == .top) // Reset to .top for the newly chosen folder!

        // Scope == .currentFolder DOES reload search when folder changes.
        _ = nav.toggleScope()
        #expect(nav.searchScope == .currentFolder)
        _ = nav.updateSearchQuery("pad", currentViewport: vpBrowse)
        let tFolderScoped = nav.selectFolder("/Lib/Pads")
        if case .search(let raw, _, let scope, let folder) = tFolderScoped.reloadTarget {
            #expect(raw == "pad" && scope == .currentFolder && folder == "/Lib/Pads")
        } else {
            Issue.record("Expected scoped search reload")
        }

        // Case 4: Chained Similar started from Search steps back B -> A -> Search (with search viewport preserved).
        _ = nav.enterSimilar(seed: seedA, currentViewport: vpSearch)
        _ = nav.enterSimilar(seed: seedB, currentViewport: .top)
        #expect(nav.activeSimilarSeed == seedB)
        let tBack1 = nav.stepBackSimilar()
        #expect(nav.activeSimilarSeed == seedA && tBack1.viewport == .top)
        let tBack2 = nav.stepBackSimilar()
        #expect(!nav.isSimilarModeActive && nav.isSearchActive)
        #expect(tBack2.viewport == vpSearch)

        // Case 5: selectRecentlyUsed clears active search and similar overlays cleanly.
        _ = nav.enterSimilar(seed: seedA, currentViewport: vpSearch)
        let tRecent = nav.selectRecentlyUsed()
        #expect(nav.isViewingRecentlyUsed && !nav.isSearchActive && !nav.isSimilarModeActive)
        #expect(tRecent.reloadTarget == .history && tRecent.searchFieldText == "" && tRecent.viewport == .top)

        // Case 6: openSubfolder exits search & similar cleanly and clears search field.
        _ = nav.selectFolder("/Lib")
        _ = nav.updateSearchQuery("hat", currentViewport: vpBrowse)
        let tSub = nav.openSubfolder("/Lib/Hats")
        #expect(!nav.isSearchActive && tSub.reloadTarget == .folder("/Lib/Hats") && tSub.searchFieldText == "" && tSub.viewport == .top)

        _ = nav.updateSearchQuery("Bass", currentViewport: vpBrowse)
        _ = nav.enterSimilar(seed: seedA, currentViewport: vpSearch)
        _ = nav.updateSearchQuery("", currentViewport: .top)
        #expect(nav.exitSimilar().viewport == vpBrowse) // search viewport no longer has a destination
    }

    @Test("A failed cache rebuild rolls back the schema, index and history before a clean retry")
    func atomicCacheRebuild() async throws {
        let dir = try tempDir("glint-cache-rebuild")
        defer { try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("index.sqlite"), id = UUID()
        let entry = FileEntry(path: "/Fixture/pad.wav", libraryID: id, fileSize: 50, modificationTime: 1)
        let reader = try SQLiteSearchIndex(databaseURL: url)
        try await reader.syncLibrary(libraryID: id, entries: [entry])
        try await reader.upsertMetadata([FileMetadataRecord(path: entry.path, fileSize: 50, mtime: 1, duration: 4,
            bpm: 100, bpmSource: .analyzed, musicalAnalysisStatus: .done)])
        try await reader.recordDropUsage(entries: [entry], at: 5)
        try await reader.recordDropUsage(entries: [entry], at: 7)
        // Fail the final derived CREATE INDEX, after the old tables and FTS have already been dropped in the transaction.
        // Use v7 so this exercises the destructive legacy rebuild path rather than the
        // schema-compatible v8 -> v9 in-place Unicode projection migration.
        let stale: Int32 = 7
        try execSQL(url, """
            PRAGMA user_version = \(stale);
            DROP INDEX idx_meta_duration;
            CREATE INDEX idx_meta_duration ON file_usage(last_used_at);
            """)
        #expect(throws: SearchIndexError.self) { _ = try SQLiteSearchIndex(databaseURL: url) }
        #expect(await reader.schemaVersion() == stale)
        #expect(await reader.metadata(forPath: entry.path)?.bpm == 100)
        #expect(try await reader.search(query: SearchQuery("pad"), activeLibraryIDs: [id]).count == 1)
        let prior = try #require(await reader.usageStats(forPath: entry.path))
        #expect(prior.useCount == 2 && prior.firstUsedAt == 5 && prior.lastUsedAt == 7)

        try execSQL(url, "DROP INDEX idx_meta_duration;")
        async let first = Task.detached { try SQLiteSearchIndex(databaseURL: url) }.value
        async let second = Task.detached { try SQLiteSearchIndex(databaseURL: url) }.value
        for index in try await [first, second] {
            #expect(await index.schemaVersion() == SQLiteSearchIndex.currentSchemaVersion)
            #expect(await index.fileCount() == 0)
            #expect(await index.metadata(forPath: entry.path) == nil)
            #expect(await index.usageStats(forPath: entry.path) == prior)
        }
    }

    @Test("The v8 Unicode projection migration preserves rows, analysis caches, flags, and usage")
    func unicodeProjectionMigrationPreservesCaches() async throws {
        let dir = try tempDir("glint-unicode-migration")
        defer { try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("index.sqlite")
        let libID = UUID()
        let entry = FileEntry(
            path: "/Samples/Café ＫＩＣＫ ①.wav",
            displayParentPath: "Samples",
            libraryID: libID,
            libraryName: "Samples",
            fileSize: 1234,
            modificationTime: 42
        )

        let original = try SQLiteSearchIndex(databaseURL: url)
        try await original.syncLibrary(libraryID: libID, entries: [entry])
        try await original.upsertMetadata([
            FileMetadataRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
                               duration: 1.2, bpm: 128, bpmSource: .analyzed, musicalAnalysisStatus: .done)
        ])
        try await original.upsertEmbedding(
            path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
            modelVersion: FileMetadataRecord.currentEmbeddingModelVersion,
            dimensions: AudioFeatureExtractor.expectedDimensions,
            vectorFloat16Data: Data(repeating: 0x3C, count: AudioFeatureExtractor.expectedDimensions * 2),
            status: .done
        )
        try await original.recordDropUsage(entries: [entry], at: 100)

        // Re-create the v8 persisted projection exactly: canonical lowercase composition,
        // but no compatibility/diacritic folding. Then stamp the database as v8.
        try execSQL(url, """
            UPDATE files SET search_text = 'samples/café ｋｉｃｋ ①.wav' WHERE path = '/Samples/Café ＫＩＣＫ ①.wav';
            PRAGMA user_version = 8;
            """)

        let migrated = try SQLiteSearchIndex(databaseURL: url)
        #expect(await migrated.schemaVersion() == SQLiteSearchIndex.currentSchemaVersion)
        #expect(await migrated.fileCount() == 1)

        for query in ["cafe kick", "café ＫＩＣＫ", "cafe kick 1"] {
            let hits = try await migrated.search(query: SearchQuery(query), activeLibraryIDs: [libID])
            #expect(hits.map(\.path) == [entry.path])
        }

        #expect(await migrated.metadata(forPath: entry.path)?.bpm == 128)
        #expect(await migrated.embeddingStatus(for: entry) == .done)
        #expect(await migrated.embeddingVectorRecord(forPath: entry.path) != nil)
        #expect(await migrated.usageStats(forPath: entry.path)?.useCount == 1)
        let progress = await migrated.analysisProgressSummary(activeLibraryIDs: [libID])
        #expect(progress.metadataIndexedCount == 1)
        #expect(progress.embeddingsReadyCount == 1)

        // Exercise the bounded multi-batch migration path (>512 rows) as well.
        let batchDir = try tempDir("glint-unicode-migration-batch")
        defer { try? fm.removeItem(at: batchDir) }
        let batchURL = batchDir.appendingPathComponent("index.sqlite")
        let batchEntries = (0..<600).map {
            FileEntry(path: "/Samples/ＫＩＣＫ \($0).wav", displayParentPath: "Samples", libraryID: libID, libraryName: "Samples")
        }
        let batchOriginal = try SQLiteSearchIndex(databaseURL: batchURL)
        try await batchOriginal.syncLibrary(libraryID: libID, entries: batchEntries)
        try execSQL(batchURL, """
            UPDATE files SET search_text = replace(search_text, 'kick', 'ｋｉｃｋ');
            PRAGMA user_version = 8;
            """)
        async let firstMigration = Task.detached { try SQLiteSearchIndex(databaseURL: batchURL) }.value
        async let secondMigration = Task.detached { try SQLiteSearchIndex(databaseURL: batchURL) }.value
        let migratedConnections = try await [firstMigration, secondMigration]
        for connection in migratedConnections {
            #expect(await connection.schemaVersion() == SQLiteSearchIndex.currentSchemaVersion)
        }
        let batchHits = try await migratedConnections[0].search(query: SearchQuery("kick"), activeLibraryIDs: [libID])
        #expect(batchHits.count == 600)
    }

    @Test("Benchmark: v8 Unicode projection migration rewrites 20,000 rows in place")
    func unicodeProjectionMigrationBenchmark() async throws {
        let dir = try tempDir("glint-unicode-migration-benchmark")
        defer { try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("index.sqlite")
        let libID = UUID()
        let entries = (0..<20_000).map {
            FileEntry(path: "/Samples/Café ＫＩＣＫ \(String(format: "%04d", $0)).wav",
                      displayParentPath: "Samples", libraryID: libID, libraryName: "Samples")
        }
        let original = try SQLiteSearchIndex(databaseURL: url)
        try await original.syncLibrary(libraryID: libID, entries: entries)
        try execSQL(url, """
            UPDATE files SET search_text = replace(replace(search_text, 'cafe', 'café'), 'kick', 'ｋｉｃｋ');
            PRAGMA user_version = 8;
            """)

        let started = CFAbsoluteTimeGetCurrent()
        let migrated = try SQLiteSearchIndex(databaseURL: url)
        let migrationMs = (CFAbsoluteTimeGetCurrent() - started) * 1000
        let hits = try await migrated.search(query: SearchQuery("cafe kick"), activeLibraryIDs: [libID], limit: 1)
        print(String(format: "[BENCH] 20,000-row all-non-ASCII v8->v9 migration=%.1f ms", migrationMs))
        #expect(hits.count == 1)
        #expect(await migrated.fileCount() == 20_000)
    }

    @Test("An unknown newer cache schema is rejected without rewriting the stored rows")
    func refusesFutureSchema() async throws {
        let dir = try tempDir("glint-future-schema")
        defer { try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("index.sqlite"), id = UUID()
        let entry = FileEntry(path: "/Fixture/hat.wav", libraryID: id)
        let index = try SQLiteSearchIndex(databaseURL: url)
        try await index.syncLibrary(libraryID: id, entries: [entry])
        try await index.recordDropUsage(entries: [entry], at: 11)
        let future = SQLiteSearchIndex.currentSchemaVersion + 1
        try execSQL(url, "PRAGMA user_version = \(future);")
        #expect(throws: SearchIndexError.self) { _ = try SQLiteSearchIndex(databaseURL: url) }
        #expect(await index.schemaVersion() == future)
        #expect(await index.fileCount() == 1)
        #expect(await index.usageStats(forPath: entry.path)?.firstUsedAt == 11)
    }

    @Test("Warm progress follows both connections and the current checkpointed footprint")
    func progressCacheFreshness() async throws {
        let dir = try tempDir("glint-progress")
        defer { try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("index.sqlite"), id = UUID()
        let reader = try SQLiteSearchIndex(databaseURL: url), writer = try SQLiteSearchIndex(databaseURL: url)
        #expect(await reader.analysisProgressSummary(activeLibraryIDs: [id]).totalFiles == 0)
        let entry = FileEntry(path: "/Fixture/a.wav", libraryID: id, fileSize: 20, modificationTime: 1)
        try await writer.syncLibrary(libraryID: id, entries: [entry])
        #expect(await reader.analysisProgressSummary(activeLibraryIDs: [id]).totalFiles == 1)
        try await reader.upsertMetadata([FileMetadataRecord(path: entry.path, fileSize: 20, mtime: 1)])
        let before = await reader.analysisProgressSummary(activeLibraryIDs: [id])
        #expect(before.metadataIndexedCount == 1)
        try execSQL(url, "PRAGMA wal_checkpoint(TRUNCATE);")
        let after = await reader.analysisProgressSummary(activeLibraryIDs: [id])
        #expect(after.databaseSizeBytes < before.databaseSizeBytes)
        #expect(after.metadataIndexedCount == 1)
    }

    // MARK: - 3. Analysis Authority

    @Test("Analysis readiness and DSP writeback both respect source authority")
    func currentAnalysisAuthority() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()
        let auth = FileEntry(path: "/Lib/Loop_128BPM_Am.wav", libraryID: libID, fileSize: 1000, modificationTime: 50)
        let weak = FileEntry(path: "/Lib/Weak_128.wav", libraryID: libID, fileSize: 1500, modificationTime: 55)
        let raw = FileEntry(path: "/Lib/Raw_Loop.wav", libraryID: libID, fileSize: 2000, modificationTime: 60)
        var authMeta = FileMetadataRecord(path: auth.path, fileSize: auth.fileSize, mtime: auth.modificationTime, duration: 4,
            bpm: 128, bpmSource: .filename, bpmConfidence: 0.85,
            musicalKey: MusicalKey(parsing: "Am"), keySource: .filename, keyConfidence: 0.92)
        var weakMeta = FileMetadataRecord(path: weak.path, fileSize: weak.fileSize, mtime: weak.modificationTime, duration: 4,
            bpm: 128, bpmSource: .filename, bpmConfidence: 0.78)
        authMeta.musicalAnalysisStatus = AnalysisAuthority.initialMusicalAnalysisStatus(for: authMeta)
        weakMeta.musicalAnalysisStatus = AnalysisAuthority.initialMusicalAnalysisStatus(for: weakMeta)

        try await index.syncLibrary(libraryID: libID, entries: [auth, weak, raw])
        try await index.upsertMetadata([authMeta, weakMeta,
            FileMetadataRecord(path: raw.path, fileSize: raw.fileSize, mtime: raw.modificationTime, duration: 4)])
        try await index.upsertEmbedding(path: auth.path, fileSize: auth.fileSize, mtime: auth.modificationTime,
            modelVersion: FileMetadataRecord.currentEmbeddingModelVersion,
            dimensions: AudioFeatureExtractor.expectedDimensions,
            vectorFloat16Data: Data(repeating: 0x3C, count: AudioFeatureExtractor.expectedDimensions * 2), status: .done)
        let summary = await index.analysisProgressSummary(activeLibraryIDs: [libID])
        #expect(summary.totalFiles == 3 && summary.metadataIndexedCount == 3)
        #expect(summary.embeddingsReadyCount == 1 && summary.embeddingsPendingCount == 2)
        #expect(summary.musicalAnalyzedCount == 1 && summary.musicalPendingCount == 2)
        #expect(Set(await index.pendingMusicalAnalysisEntries(activeLibraryIDs: [libID]).map(\.path)) == [weak.path, raw.path])

        // In-flight DSP can update the weak guess, but cannot replace strong source tags.
        let commits = [auth, weak].map { file in
            MusicalAnalysisCommitRecord(path: file.path, bpm: 131, bpmConfidence: 0.90,
                musicalKey: MusicalKey(parsing: "C"), keyConfidence: 0.90, rootNote: nil,
                status: .done, source: FileCacheKey(path: file.path, fileSize: file.fileSize, mtime: file.modificationTime))
        }
        try await index.commitMusicalAnalyses(commits)
        let preserved = await index.metadata(forPath: auth.path)
        #expect(preserved?.bpm == 128 && preserved?.bpmSource == .filename)
        #expect(preserved?.musicalKey == MusicalKey(parsing: "Am") && preserved?.keySource == .filename)
        let upgraded = await index.metadata(forPath: weak.path)
        #expect(upgraded?.bpm == 131 && upgraded?.bpmSource == .analyzed)
        #expect(upgraded?.musicalKey == MusicalKey(parsing: "C") && upgraded?.keySource == .analyzed)
    }

    // MARK: - 4. MIDIFileParser.parseMetadata Exact Equivalence

    private func makeSMF(ppqn: UInt16 = 480, tracks: [[UInt8]]) -> Data {
        var bytes: [UInt8] = [0x4D, 0x54, 0x68, 0x64, 0, 0, 0, 6]
        let fmt: UInt16 = tracks.count > 1 ? 1 : 0
        bytes += [UInt8(fmt >> 8), UInt8(fmt & 0xFF)]
        bytes += [UInt8(tracks.count >> 8), UInt8(tracks.count & 0xFF)]
        bytes += [UInt8(ppqn >> 8), UInt8(ppqn & 0xFF)]
        for t in tracks {
            bytes += [0x4D, 0x54, 0x72, 0x6B]
            let n = UInt32(t.count)
            bytes += [UInt8((n >> 24) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)]
            bytes += t
        }
        return Data(bytes)
    }

    @Test("MIDIFileParser.parseMetadata matches full parse(data:).metadata exactly across edge cases")
    func midiParseMetadataEquivalence() throws {
        // Multi-tempo, 6/8 time sig, F#m key sig (sf=3, mi=1), overlapping same-pitch notes, running status, dangling note.
        let t0: [UInt8] = [
            0x00, 0xFF, 0x51, 0x03, 0x07, 0xA1, 0x20,       // 120 BPM
            0x00, 0xFF, 0x58, 0x04, 0x06, 0x03, 0x18, 0x08, // 6/8
            0x00, 0xFF, 0x59, 0x02, 0x03, 0x01,             // F# minor
            0x83, 0x60, 0xFF, 0x51, 0x03, 0x0A, 0x2C, 0x2A, // +480: ~90 BPM
            0x83, 0x60, 0xFF, 0x51, 0x03, 0x06, 0x1A, 0x80, // +480: 150 BPM
            0x00, 0xFF, 0x2F, 0x00
        ]
        let t1: [UInt8] = [
            0x00, 0x90, 60, 100,       // Note On C4
            0x30, 60, 90,              // Overlapping Note On C4 (running status -> ActiveNoteSlot.overflow!)
            0x30, 60, 0,               // Close first C4 (vel=0)
            0x60, 0x80, 60, 0,         // Close second C4
            0x83, 0x60, 0x99, 36, 110, // Dangling kick note (never closed before EOT)
            0x00, 0xFF, 0x2F, 0x00
        ]
        let complex = makeSMF(tracks: [t0, t1])
        let fullComplex = try MIDIFileParser.parse(data: complex)
        let fastComplex = try MIDIFileParser.parseMetadata(data: complex)
        #expect(fastComplex == fullComplex.metadata)
        #expect(fastComplex.noteCount == 3)
        #expect(fastComplex.keySignature == MusicalKey(parsing: "F#m"))
        #expect(fastComplex.timeSignature == "6/8")

        // Implicit tempo + empty track (0 notes)
        let empty = makeSMF(tracks: [[0x00, 0xFF, 0x2F, 0x00]])
        #expect(try MIDIFileParser.parseMetadata(data: empty) == MIDIFileParser.parse(data: empty).metadata)
        #expect(try MIDIFileParser.parseMetadata(data: empty).hasExplicitTempo == false)
    }

    @Test("Dense overlapping voices of one pitch pair in FIFO order across running status")
    func overlappingMIDI() throws {
        let n = 4096
        var track: [UInt8] = [1, 0x90, 60, 1]
        for i in 1..<n { track += [1, 60, UInt8(i % 127 + 1)] }
        for _ in 0..<n { track += [1, 60, 0] }
        track += [0, 0xff, 0x2f, 0]
        let bytes = makeSMF(tracks: [track])
        let full = try MIDIFileParser.parse(data: bytes)
        #expect(try MIDIFileParser.parseMetadata(data: bytes) == full.metadata)
        #expect(full.notes.count == n)
        #expect(full.notes.enumerated().allSatisfy { i, note in
            note.velocity == UInt8(i % 127 + 1) && abs(note.duration - Double(n) / 960) < 1e-10
        })
    }

    // MARK: - 5. FourFingerTapRecognizer Inline 8-Slot & Multi-Device Isolation

    @Test("FourFingerTapRecognizer inline 8-slot storage cycles cleanly across devices and >8 touch IDs")
    func tapRecognizerInlineSlotsAndMultiDevice() {
        let rec = FourFingerTapRecognizer()

        // Cycle 5 consecutive taps using monotonically increasing touch IDs (1..20)
        for tap in 0..<5 {
            let baseID = Int32(tap * 4 + 10)
            let t0 = Double(tap) * 0.5 + 1.0
            let contacts = (0..<4).map { i in
                TouchContact(identifier: baseID + Int32(i), state: .touching,
                             normalizedPosition: TouchPoint(x: 0.2 + Float(i) * 0.15, y: 0.5))
            }
            #expect(rec.process(frame: TouchFrame(deviceID: 1, timestamp: t0, contacts: contacts)) == .none)
            let moved = contacts.map {
                TouchContact(identifier: $0.identifier, state: .touching,
                             normalizedPosition: TouchPoint(x: $0.normalizedPosition.x + 0.01, y: 0.51))
            }
            #expect(rec.process(frame: TouchFrame(deviceID: 1, timestamp: t0 + 0.03, contacts: moved)) == .none)
            let result = rec.process(frame: TouchFrame(deviceID: 1, timestamp: t0 + 0.06, contacts: []))
            guard case .recognized(_, _, let disp) = result else {
                Issue.record("Tap \(tap) failed: \(result)")
                return
            }
            #expect(abs(disp - hypot(0.01, 0.01)) < 0.0005)
        }

        // Device isolation: resting 1 finger on device 2 does not corrupt 4-finger tap on device 1.
        let tBase = 10.0
        let restDev2 = [TouchContact(identifier: 1, state: .touching, normalizedPosition: TouchPoint(x: 0.5, y: 0.5))]
        #expect(rec.process(frame: TouchFrame(deviceID: 2, timestamp: tBase, contacts: restDev2)) == .none)
        let tapDev1 = (0..<4).map { i in
            TouchContact(identifier: Int32(i + 1), state: .touching, normalizedPosition: TouchPoint(x: 0.2 + Float(i) * 0.15, y: 0.5))
        }
        #expect(rec.process(frame: TouchFrame(deviceID: 1, timestamp: tBase + 0.01, contacts: tapDev1)) == .none)
        let resDev1 = rec.process(frame: TouchFrame(deviceID: 1, timestamp: tBase + 0.06, contacts: []))
        if case .recognized = resDev1 {} else { Issue.record("Expected device 1 tap to succeed independently: \(resDev1)") }
    }

    // MARK: - 6. WaveformGenerator Final Bin Boundary Fix

    @Test("WaveformGenerator captures tail peak at final sample on non-divisible frame lengths")
    func waveformTailSampleBinBoundary() {
        var left = [Float](repeating: 0.01, count: 1000)
        let right = [Float](repeating: 0.01, count: 1000)
        left[999] = 0.95 // Previously missed if `bins` truncated last fractional bin
        let audio = StreamableStereoAudio(
            sampleRate: 44_100,
            totalEstimatedFrames: 1000,
            metadata: AudioMetadata(duration: 1000.0 / 44_100.0, sampleRate: 44_100, channelCount: 2, bitDepth: 16, formatLabel: "WAV"),
            cacheKey: FileCacheKey(path: "/Synthetic/tail.wav", fileSize: 4000, mtime: 1)
        )
        audio.appendChunk(left: left, right: right, isFinal: true)
        let wave = WaveformGenerator().compute(from: audio, duration: 1000.0 / 44_100.0, binCount: 240)
        #expect(wave.peaks.count == 240)
        #expect((wave.peaks.last ?? 0) > 0.9)
    }
}
