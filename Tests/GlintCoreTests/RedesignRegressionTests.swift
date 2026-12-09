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

    @Test("Open-time maintenance rolls back together with derived flags and does not rewrite cleared work")
    func atomicCacheMaintenance() async throws {
        let dir = try tempDir("glint-cache-maintenance")
        defer { try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("index.sqlite"), id = UUID()
        let entry = FileEntry(path: "/Fixture/pad.wav", libraryID: id, fileSize: 50, modificationTime: 1)
        let reader = try SQLiteSearchIndex(databaseURL: url)
        try await reader.syncLibrary(libraryID: id, entries: [entry])
        try await reader.upsertMetadata([FileMetadataRecord(path: entry.path, fileSize: 50, mtime: 1, duration: 4,
            bpm: 100, bpmSource: .analyzed, musicalAnalysisStatus: .done, musicalAnalysisVersion: 2)])
        try execSQL(url, "CREATE TRIGGER reject_flags BEFORE UPDATE OF meta_ok ON files BEGIN SELECT RAISE(ABORT, 'injected'); END;")
        #expect(throws: SearchIndexError.self) { _ = try SQLiteSearchIndex(databaseURL: url) }
        #expect(await reader.metadata(forPath: entry.path)?.bpm == 100)
        try execSQL(url, "DROP TRIGGER reject_flags;")
        _ = try SQLiteSearchIndex(databaseURL: url)
        #expect(await reader.metadata(forPath: entry.path)?.bpm == nil)
        try execSQL(url, "CREATE TRIGGER no_rewrite BEFORE UPDATE ON files BEGIN SELECT RAISE(ABORT, 'redundant rewrite'); END;")
        _ = try SQLiteSearchIndex(databaseURL: url) // still queued; nothing more to migrate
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

    // MARK: - 3. Schema v6 -> v7 Migration & AnalysisAuthority Consistency

    @Test("Schema v6 -> v7 migration preserves data, builds materialized flags, and honors unified AnalysisAuthority")
    func schemaV6ToV7MigrationAndAuthority() async throws {
        let dir = try tempDir("glint-v6-v7")
        defer { try? fm.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("index.sqlite")
        let libID = UUID()

        let authEntry = FileEntry(path: "/Lib/Loop_128BPM_Am.wav", libraryID: libID, fileSize: 1000, modificationTime: 50)
        let weakEntry = FileEntry(path: "/Lib/Weak_128.wav", libraryID: libID, fileSize: 1500, modificationTime: 55)
        let pendingEntry = FileEntry(path: "/Lib/Raw_Loop.wav", libraryID: libID, fileSize: 2000, modificationTime: 60)

        do {
            let idx = try SQLiteSearchIndex(databaseURL: dbURL)
            try await idx.syncLibrary(libraryID: libID, entries: [authEntry, weakEntry, pendingEntry])
            try await idx.upsertMetadata([
                // Authoritative filename BPM (>= 0.80) and Key (>= 0.90) -> fast-forwarded across migration & preserved.
                FileMetadataRecord(
                    path: authEntry.path, fileSize: 1000, mtime: 50, duration: 4.0,
                    bpm: 128, bpmSource: .filename, bpmConfidence: 0.85,
                    musicalKey: MusicalKey(parsing: "Am"), keySource: .filename, keyConfidence: 0.92,
                    musicalAnalysisStatus: .done, musicalAnalysisVersion: 2
                ),
                // Weak filename BPM (0.78 < 0.80) -> NOT authoritative under unified AnalysisAuthority, so re-queued.
                FileMetadataRecord(
                    path: weakEntry.path, fileSize: 1500, mtime: 55, duration: 4.0,
                    bpm: 128, bpmSource: .filename, bpmConfidence: 0.78,
                    musicalAnalysisStatus: .done, musicalAnalysisVersion: 2
                ),
                FileMetadataRecord(
                    path: pendingEntry.path, fileSize: 2000, mtime: 60, duration: 4.0,
                    musicalAnalysisStatus: .pending, musicalAnalysisVersion: 0
                )
            ])
            let vec = Data(repeating: 0x3C, count: AudioFeatureExtractor.expectedDimensions * 2)
            try await idx.upsertEmbedding(
                path: authEntry.path, fileSize: 1000, mtime: 50,
                modelVersion: FileMetadataRecord.currentEmbeddingModelVersion,
                dimensions: AudioFeatureExtractor.expectedDimensions,
                vectorFloat16Data: vec, status: .done
            )
            try await idx.recordDropUsage(entries: [authEntry], at: 100)
        }

        // Simulate a genuine v6 database (no meta_ok/feat_state/mus_state columns, legacy indexes, user_version = 6).
        try execSQL(dbURL, """
        DROP TRIGGER IF EXISTS files_ai;
        DROP TRIGGER IF EXISTS files_ad;
        DROP TRIGGER IF EXISTS files_au;
        CREATE TABLE files_v6 (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            library_id TEXT NOT NULL,
            library_name TEXT NOT NULL,
            path TEXT NOT NULL UNIQUE,
            name TEXT NOT NULL,
            parent_path TEXT NOT NULL,
            display_parent_path TEXT NOT NULL,
            search_text TEXT NOT NULL,
            category TEXT NOT NULL,
            file_size INTEGER NOT NULL,
            mtime REAL NOT NULL
        );
        INSERT INTO files_v6 (id, library_id, library_name, path, name, parent_path, display_parent_path, search_text, category, file_size, mtime)
        SELECT id, library_id, library_name, path, name, parent_path, display_parent_path, search_text, category, file_size, mtime FROM files;
        DROP TABLE files;
        ALTER TABLE files_v6 RENAME TO files;
        CREATE INDEX idx_files_library_id ON files(library_id);
        CREATE INDEX idx_files_category ON files(category);
        PRAGMA user_version = 6;
        """)

        // Re-open -> migrates cleanly to v7.
        let migrated = try SQLiteSearchIndex(databaseURL: dbURL)
        #expect(await migrated.schemaVersion() == 7)
        let summary = await migrated.analysisProgressSummary(activeLibraryIDs: [libID])
        #expect(summary.totalFiles == 3)
        #expect(summary.metadataIndexedCount == 3)
        #expect(summary.embeddingsReadyCount == 1)
        #expect(summary.embeddingsPendingCount == 2)
        #expect(summary.musicalAnalyzedCount == 1) // authEntry fast-forwarded (0.85 >= 0.80)
        #expect(summary.musicalPendingCount == 2)  // weakEntry (0.78 < 0.80) + pendingEntry
        #expect(await migrated.usageHistoryCount() == 1)

        // Attempting to overwrite authEntry's authoritative filename BPM/Key with DSP preserves filename tags,
        // while weakEntry's 0.78 filename BPM is upgraded by DSP!
        let commitTime = Date().timeIntervalSince1970 + 10
        try await migrated.commitMusicalAnalyses([
            MusicalAnalysisCommitRecord(
                path: authEntry.path, bpm: 131.0, bpmConfidence: 0.90,
                musicalKey: MusicalKey(parsing: "C"), keyConfidence: 0.90,
                rootNote: nil, rootNoteConfidence: nil, bpmConflictNote: nil,
                status: .done, version: FileMetadataRecord.currentMusicalAnalysisVersion,
                updatedAt: commitTime, source: FileCacheKey(path: authEntry.path, fileSize: 1000, mtime: 50)
            ),
            MusicalAnalysisCommitRecord(
                path: weakEntry.path, bpm: 131.0, bpmConfidence: 0.90,
                musicalKey: nil, keyConfidence: nil,
                rootNote: nil, rootNoteConfidence: nil, bpmConflictNote: nil,
                status: .done, version: FileMetadataRecord.currentMusicalAnalysisVersion,
                updatedAt: commitTime, source: FileCacheKey(path: weakEntry.path, fileSize: 1500, mtime: 55)
            )
        ])
        let preserved = await migrated.metadata(forPath: authEntry.path)
        #expect(preserved?.bpm == 128 && preserved?.bpmSource == .filename)
        #expect(preserved?.musicalKey == MusicalKey(parsing: "Am") && preserved?.keySource == .filename)
        let upgraded = await migrated.metadata(forPath: weakEntry.path)
        #expect(upgraded?.bpm == 131.0 && upgraded?.bpmSource == .analyzed)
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
