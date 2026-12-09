import AVFAudio
import Foundation
import SQLite3
import Testing
@testable import GlintCore

@Suite("Analysis queue, persistence and recovery", .serialized)
struct AnalysisQueueTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("glint-analysis-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func wave(_ url: URL, silence: Bool = false, duration: Double? = nil) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let frames = AVAudioFrameCount((duration ?? (silence ? 2 : 0.5)) * format.sampleRate)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let pcm = try #require(buffer.floatChannelData?[0])
        for i in 0..<Int(frames) {
            pcm[i] = silence ? 0 : Float(0.6 * cos(2 * .pi * 65.406 * Double(i) / 44_100))
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }

    private func entry(_ path: URL, id: UUID) -> FileEntry {
        let attr = try? FileManager.default.attributesOfItem(atPath: path.path)
        return FileEntry(path: path.path, displayParentPath: "Fixture", libraryID: id, libraryName: "Fixture",
                         fileSize: (attr?[.size] as? NSNumber)?.int64Value ?? 0,
                         modificationTime: (attr?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
    }

    private func coordinator(_ index: SQLiteSearchIndex, _ dir: URL, _ id: UUID) -> BackgroundAnalysisCoordinator {
        BackgroundAnalysisCoordinator(searchIndex: index,
                                      settingsStore: SettingsStore(storageURL: dir.appendingPathComponent("settings.json")),
                                      activeLibraryIDsProvider: { [id] })
    }

    private func sqlite(_ url: URL, _ sql: String) throws {
        var db: OpaquePointer?
        try #require(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    @Test("Missing head pages and invalid WAV do not prevent later analysis or reuse after reopen")
    func mixedBatch() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appendingPathComponent("queue.sqlite")
        let id = UUID()
        let missing = (0..<68).map { entry(dir.appendingPathComponent("missing-\($0).wav"), id: id) }
        let badURL = dir.appendingPathComponent("damaged 128BPM.wav")
        try Data("not a wave header".utf8).write(to: badURL)
        let bad = entry(badURL, id: id)
        let validURL = dir.appendingPathComponent("tuned.wav")
        let silentURL = dir.appendingPathComponent("silent.wav")
        try wave(validURL)
        try wave(silentURL, silence: true)
        let good = entry(validURL, id: id)
        let silent = entry(silentURL, id: id)

        let originalStamp: TimeInterval
        let goodVector: Data
        do {
            let index = try SQLiteSearchIndex(databaseURL: db)
            try await index.syncLibrary(libraryID: id, entries: missing + [bad, good, silent])
            let worker = coordinator(index, dir, id)
            // This models a looping preview: progress must *not* depend on a later busy=false.
            worker.setInteractiveActivityBusy(true)
            await worker.runFullPassSynchronously()
            #expect(await index.embeddingStatus(forPath: bad.path) == .failed)
            #expect(await index.embeddingStatus(forPath: good.path) == .done)
            #expect(await index.metadata(forPath: bad.path)?.musicalAnalysisStatus == .failed)
            #expect(await index.metadata(forPath: bad.path)?.bpm == 128)
            #expect(await index.metadata(forPath: good.path)?.rootNote?.midiNote == 36)
            let silentMeta = try #require(await index.metadata(forPath: silent.path))
            #expect(silentMeta.musicalAnalysisStatus == .done)
            #expect(silentMeta.bpm == nil && silentMeta.musicalKey == nil && silentMeta.rootNote == nil)
            let progress = await index.analysisProgressSummary(activeLibraryIDs: [id])
            #expect(progress.metadataIndexedCount == 3)
            #expect(progress.embeddingsPendingCount == missing.count)
            #expect(progress.embeddingsFailedCount == 1 && progress.musicalFailedCount == 1)
            #expect(progress.musicalAnalyzedCount == 1 && progress.musicalNotApplicableCount == 1)
            originalStamp = try #require(await index.metadata(forPath: good.path)?.updatedAt)
            goodVector = try #require(await index.embeddingVectorRecord(forPath: good.path)?.data)
        }
        let reopened = try SQLiteSearchIndex(databaseURL: db)
        let worker = coordinator(reopened, dir, id)
        let before = try #require(await reopened.metadata(forPath: bad.path))
        try await reopened.syncLibrary(libraryID: id, entries: [bad, good, silent])
        await worker.runFullPassSynchronously()
        #expect(!(await reopened.analysisProgressSummary(activeLibraryIDs: [id])).hasPendingWork)
        #expect(await reopened.metadata(forPath: bad.path) == before)
        #expect(await reopened.metadata(forPath: good.path)?.updatedAt == originalStamp)
        #expect(await reopened.embeddingVectorRecord(forPath: good.path)?.data == goodVector)

        // Changed signature: recover the previously failed source without touching its neighbors.
        try wave(badURL)
        let repaired = entry(badURL, id: id)
        try await reopened.syncLibrary(libraryID: id, entries: [repaired, good, silent])
        let changed = await reopened.analysisProgressSummary(activeLibraryIDs: [id])
        #expect(changed.embeddingsFailedCount == 0 && changed.embeddingsPendingCount == 1)
        await worker.runFullPassSynchronously()
        #expect(await reopened.embeddingStatus(forPath: repaired.path) == .done)
        #expect(!(await reopened.analysisProgressSummary(activeLibraryIDs: [id])).hasPendingWork)
        #expect(await reopened.metadata(forPath: good.path)?.updatedAt == originalStamp)
    }

    @Test("SQLite reports rollback without false progress; reschedule resumes from durable data")
    func storageFailure() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appendingPathComponent("queue.sqlite")
        let id = UUID()
        let url = dir.appendingPathComponent("tuned.wav")
        try wave(url)
        let file = entry(url, id: id)
        let index = try SQLiteSearchIndex(databaseURL: db)
        try await index.syncLibrary(libraryID: id, entries: [file])
        try sqlite(db, "CREATE TRIGGER reject_feature BEFORE INSERT ON audio_embeddings BEGIN SELECT RAISE(ABORT, 'fixture rollback'); END;")
        let worker = coordinator(index, dir, id)
        await worker.runFullPassSynchronously()
        #expect(worker.currentPhase == .storageError)
        #expect(await index.embeddingStatus(forPath: file.path) == .pending)
        #expect(await index.metadata(forPath: file.path)?.musicalAnalysisStatus == .pending)
        let progress = await index.analysisProgressSummary(activeLibraryIDs: [id])
        #expect(progress.embeddingsPendingCount == 1 && progress.musicalPendingCount == 1)
        try sqlite(db, "DROP TRIGGER reject_feature;")
        await worker.runFullPassSynchronously()
        #expect(worker.currentPhase == .idle)
        #expect(await index.embeddingStatus(forPath: file.path) == .done)
        #expect(!(await index.analysisProgressSummary(activeLibraryIDs: [id])).hasPendingWork)
    }

    @Test("A missing source waits for a new observation instead of spinning or becoming a permanent failure")
    func unavailableSourceWaitsForRetry() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let index = try SQLiteSearchIndex(inMemory: true)
        let missing = FileEntry(path: dir.appendingPathComponent("offline.wav").path, libraryID: id)
        try await index.syncLibrary(libraryID: id, entries: [missing])
        let worker = coordinator(index, dir, id)
        await worker.runFullPassSynchronously()
        #expect(worker.currentPhase == .waitingForRetry)
        #expect(await index.embeddingStatus(for: missing) == .pending)
        #expect(await index.metadata(forPath: missing.path) == nil)
    }
    @Test("Pause, immediate resume and then restart preserve completed batches")
    func pauseAndRestart() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let db = dir.appendingPathComponent("queue.sqlite")
        let source = dir.appendingPathComponent("template.wav")
        try wave(source)
        var files: [FileEntry] = []
        for i in 0..<36 {
            let url = dir.appendingPathComponent("sound-\(i).wav")
            try FileManager.default.linkItem(at: source, to: url)
            files.append(entry(url, id: id))
        }
        let firstStamp: TimeInterval
        do {
            let index = try SQLiteSearchIndex(databaseURL: db)
            try await index.syncLibrary(libraryID: id, entries: files)
            let worker = coordinator(index, dir, id)
            defer { worker.stop() }
            worker.setInteractiveActivityBusy(true)
            worker.scheduleAnalysis()
            for _ in 0..<300 {
                if await index.embeddingStatus(forPath: files[0].path) == .done { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let before = await index.analysisProgressSummary(activeLibraryIDs: [id])
            try #require(before.embeddingsReadyCount > 0 && before.embeddingsPendingCount > 0)
            firstStamp = try #require(await index.metadata(forPath: files[0].path)?.updatedAt)
            worker.setPaused(true)
            #expect(worker.currentPhase == .paused)
            worker.setPaused(false)
            // The new schedule cannot clear ownership of the old worker or overwrite committed items.
            for _ in 0..<300 {
                if !(await index.analysisProgressSummary(activeLibraryIDs: [id])).hasPendingWork { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(!(await index.analysisProgressSummary(activeLibraryIDs: [id])).hasPendingWork)
        }
        let reopened = try SQLiteSearchIndex(databaseURL: db)
        await coordinator(reopened, dir, id).runFullPassSynchronously()
        #expect(await reopened.metadata(forPath: files[0].path)?.updatedAt == firstStamp)
        #expect(await reopened.analysisProgressSummary(activeLibraryIDs: [id]).embeddingsReadyCount == files.count)
    }

    @Test("v4 migration adds exact MIDI preview tempo without changing indexed BPM, audio results or usage")
    func midiTempoMigration() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let db = dir.appendingPathComponent("queue.sqlite")
        let midiURL = dir.appendingPathComponent("score 87BPM.mid")
        // SMF 0, implicit 120 BPM, one quarter-note gate at 480 PPQN.
        try Data([0x4d,0x54,0x68,0x64, 0,0,0,6, 0,0, 0,1, 1,224,
                  0x4d,0x54,0x72,0x6b, 0,0,0,13,
                  0,0x90,60,96, 0x83,0x60,0x80,60,0, 0,0xff,0x2f,0]).write(to: midiURL)
        let midi = entry(midiURL, id: id)
        let audio = entry(dir.appendingPathComponent("cached.wav"), id: id)
        let vector = Data(repeating: 1, count: 1024)
        do {
            let prior = try SQLiteSearchIndex(databaseURL: db)
            try await prior.syncLibrary(libraryID: id, entries: [midi, audio])
            try await prior.upsertMetadata([
                FileMetadataRecord(path: midi.path, fileSize: midi.fileSize, mtime: midi.modificationTime, bpm: 87, bpmSource: .filename, musicalAnalysisStatus: .notApplicable),
                FileMetadataRecord(path: audio.path, duration: 2, bpm: 100, bpmSource: .analyzed, musicalKey: MusicalKey(parsing: "Dm"),
                                   musicalAnalysisStatus: .done, musicalAnalysisVersion: 3)
            ])
            try await prior.upsertEmbedding(path: audio.path, fileSize: audio.fileSize, mtime: audio.modificationTime,
                                            modelVersion: 2, dimensions: 512, vectorFloat16Data: vector, status: .done)
            try await prior.recordDropUsage(entries: [audio])
        }
        try sqlite(db, "ALTER TABLE file_metadata DROP COLUMN midi_preview_bpm; PRAGMA user_version = 4;")
        let index = try SQLiteSearchIndex(databaseURL: db)
        let audioBefore = await index.metadata(forPath: audio.path)
        #expect(audioBefore?.musicalKey == MusicalKey(parsing: "Dm"))
        #expect(await index.embeddingVectorRecord(forPath: audio.path)?.data == vector)
        #expect(await index.usageHistoryCount() == 1)
        let jobs = try await index.metadataJobs(activeLibraryIDs: [id], after: 0, limit: 64)
        #expect(jobs.map(\.entry.path) == [midi.path])
        await coordinator(index, dir, id).runFullPassSynchronously()
        let hits = try await index.search(query: SearchQuery("bpm:87"), activeLibraryIDs: [id])
        let meta = try #require(hits.first?.metadata)
        #expect(meta.bpm == 87 && meta.bpmSource == .filename && meta.midiPreviewBPM == 120)
        #expect(TempoAdaptationPolicy.midiPreviewState(sourceBPM: meta.midiPreviewBPM, config: .init(isEnabled: true, targetBPM: 120))
                == .bypassed(sourceBPM: 120, targetBPM: 120))
        #expect(TempoAdaptationPolicy.midiPreviewState(sourceBPM: meta.midiPreviewBPM, config: .init(isEnabled: true, targetBPM: 180))
                == .adapted(sourceBPM: 120, targetBPM: 180, rate: 1.5))
        #expect(await index.metadata(forPath: audio.path) == audioBefore)
        #expect(await index.embeddingVectorRecord(forPath: audio.path)?.data == vector)
        #expect(await index.usageHistoryCount() == 1)
    }

    @Test("Musical refresh keeps cached results readable and queues only stale non-authoritative estimators")
    func tonalAnalysisMigration() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appendingPathComponent("key.sqlite"), id = UUID()
        let legacyKey = try #require(MusicalKey(parsing: "Am"))
        let root = RootNote(pitchClass: 3, octave: 1, midiNote: 27)
        let vector = Data(repeating: 0x3C, count: 1024)
        let fixtures: [(String, MetadataSource, Double?, Double, AnalysisStatus)] = [
            ("inferred", .analyzed, 0.88, 2, .done),
            ("absent", .none, nil, 2, .done),
            ("weak", .filename, 0.89, 2, .done),
            ("embedded", .embedded, nil, 2, .done),
            ("strong", .filename, 0.90, 2, .done),
            ("bpm-tagged", .analyzed, 0.88, 2, .done),
            ("both-tagged", .embedded, nil, 2, .done),
            ("current", .analyzed, 0.88, 2, .done),
            ("stationary", .analyzed, 0.9, 2, .done),
            ("short", .none, nil, 0.5, .notApplicable),
            ("short-absent", .none, nil, 0.5, .notApplicable),
            ("short-tagged", .none, nil, 0.5, .notApplicable),
            ("short-current", .none, nil, 0.5, .notApplicable),
            ("too-short", .none, nil, 0.2, .notApplicable),
            ("corrupt", .analyzed, 0.8, 2, .done)
        ]
        var rows: [FileMetadataRecord] = [], entries: [FileEntry] = []
        for (name, source, confidence, duration, status) in fixtures {
            let url = dir.appendingPathComponent("\(name).wav")
            if name == "corrupt" { try Data("corrupt audio".utf8).write(to: url) }
            else { try wave(url, silence: duration == 2 && name != "stationary", duration: duration) }
            let e = entry(url, id: id)
            entries.append(e)
            let authoritativeBPM = name == "both-tagged" || name == "bpm-tagged"
            let version = switch name {
            case "current": FileMetadataRecord.currentMusicalAnalysisVersion
            case "strong", "bpm-tagged", "both-tagged", "short-current": 5
            default: 4
            }
            rows.append(FileMetadataRecord(path: e.path, fileSize: e.fileSize, mtime: e.modificationTime,
                duration: duration, title: name, bpm: 137.6, bpmSource: authoritativeBPM ? .embedded : .analyzed, bpmConfidence: 0.71,
                bpmConflictNote: "fixture", musicalKey: source == .none ? nil : legacyKey, keySource: source, keyConfidence: confidence,
                rootNote: name == "short-absent" ? nil : root,
                rootNoteSource: name == "short-absent" ? .none : (name == "short-tagged" ? .filename : .analyzed),
                rootNoteConfidence: name == "short-absent" ? nil : 0.92,
                musicalAnalysisStatus: status, musicalAnalysisVersion: version))
        }
        do {
            let old = try SQLiteSearchIndex(databaseURL: db)
            try await old.syncLibrary(libraryID: id, entries: entries)
            try await old.upsertMetadata(rows)
            try await old.recordDropUsage(entries: [entries[0]], at: 500)
            for e in entries {
                try await old.upsertEmbedding(path: e.path, fileSize: e.fileSize, mtime: e.modificationTime,
                    modelVersion: FileMetadataRecord.currentEmbeddingModelVersion, dimensions: 512, vectorFloat16Data: vector, status: .done)
            }
        }
        // Simulate materialized flags before migration, including v5 Root-only completions.
        try sqlite(db, "UPDATE files SET mus_state = CASE WHEN name LIKE 'short%' OR name = 'too-short.wav' THEN 3 ELSE 1 END;")
        try sqlite(db, "CREATE TRIGGER reject_key_queue BEFORE UPDATE OF mus_state ON files BEGIN SELECT RAISE(ABORT, 'injected'); END;")
        #expect(throws: SearchIndexError.self) { _ = try SQLiteSearchIndex(databaseURL: db) }
        try sqlite(db, "DROP TRIGGER reject_key_queue;")
        let index = try SQLiteSearchIndex(databaseURL: db)
        #expect(await index.schemaVersion() == 7)
        let pending = await index.pendingMusicalAnalysisEntries(activeLibraryIDs: [id])
        #expect(Set(pending.map(\.name)) == ["inferred.wav", "absent.wav", "weak.wav", "stationary.wav",
                                          "embedded.wav", "strong.wav", "bpm-tagged.wav",
                                          "short.wav", "short-absent.wav", "corrupt.wav"])
        for row in rows { #expect(await index.metadata(forPath: row.path) == row) }
        #expect(await index.pendingEmbeddingEntries(activeLibraryIDs: [id]).isEmpty)
        // Opening again while work is pending must not rewrite any of the files.
        try sqlite(db, "CREATE TRIGGER reject_rewrite BEFORE UPDATE ON files BEGIN SELECT RAISE(ABORT, 'redundant'); END;")
        _ = try SQLiteSearchIndex(databaseURL: db)
        try sqlite(db, "DROP TRIGGER reject_rewrite;")

        let worker = coordinator(index, dir, id)
        let analyzed = await worker.analyzeFileOnDemand(entries[0], includeEmbedding: false)
        #expect(analyzed.musicalAnalysisVersion == FileMetadataRecord.currentKeyAnalysisVersion)
        #expect(analyzed.musicalKey == nil && analyzed.keyConfidence == nil)
        await worker.runFullPassSynchronously(includeEmbeddings: true, includeMusical: true)
        #expect(await index.pendingMusicalAnalysisEntries(activeLibraryIDs: [id]).isEmpty)
        for row in rows {
            let refreshed = try #require(await index.metadata(forPath: row.path))
            #expect(await index.embeddingVectorRecord(forPath: row.path)?.data == vector)
            let current = FileMetadataRecord.currentMusicalAnalysisVersion
            if row.title == "stationary" {
                #expect(refreshed.bpm == nil && refreshed.bpmSource == MetadataSource.none)
                #expect(refreshed.bpmConfidence == nil && refreshed.bpmConflictNote == nil)
            } else {
                #expect(refreshed.bpm == row.bpm && refreshed.bpmSource == row.bpmSource && refreshed.bpmConfidence == row.bpmConfidence)
                #expect(refreshed.bpmConflictNote == row.bpmConflictNote)
            }
            switch row.title {
            case "inferred", "absent", "weak":
                #expect(refreshed.musicalAnalysisVersion == current)
                #expect(refreshed.musicalKey == nil && refreshed.keySource == MetadataSource.none)
                #expect(refreshed.rootNote == nil && refreshed.rootNoteConfidence == nil)
            case "short", "short-absent", "stationary":
                #expect(refreshed.musicalAnalysisVersion == current)
                #expect(refreshed.musicalAnalysisStatus == row.musicalAnalysisStatus)
                #expect(refreshed.musicalKey == nil && refreshed.rootNote?.midiNote == 36 && refreshed.rootNoteSource == .analyzed)
            case "embedded", "strong", "bpm-tagged":
                #expect(refreshed.musicalAnalysisVersion == current)
                #expect(refreshed.rootNote == row.rootNote && refreshed.rootNoteConfidence == row.rootNoteConfidence)
                if row.title == "bpm-tagged" {
                    #expect(refreshed.musicalKey == nil && refreshed.keySource == MetadataSource.none)
                } else {
                    #expect(refreshed.musicalKey == row.musicalKey && refreshed.keySource == row.keySource)
                }
            case "corrupt":
                #expect(refreshed.musicalAnalysisStatus == .failed && refreshed.musicalAnalysisVersion == 4)
                #expect(refreshed.musicalKey == row.musicalKey && refreshed.keyConfidence == row.keyConfidence)
                #expect(refreshed.rootNote == row.rootNote && refreshed.rootNoteConfidence == row.rootNoteConfidence)
                #expect(refreshed.needsOnDemandMusicalAnalysis(category: .audio, featureStatus: .done))
            default:
                #expect(refreshed == row)
            }
        }
        // Nothing is eligible again, even after a reopen or an explicit inspector request.
        let reopened = try SQLiteSearchIndex(databaseURL: db)
        #expect(await reopened.pendingMusicalAnalysisEntries(activeLibraryIDs: [id]).isEmpty)
        let short = try #require(entries.first { $0.name == "short.wav" })
        let cachedShort = try #require(await reopened.metadata(forPath: short.path))
        #expect(await coordinator(reopened, dir, id).analyzeFileOnDemand(short, includeEmbedding: false) == cachedShort)
        #expect(await index.usageStats(forPath: rows[0].path)?.useCount == 1)
    }

    @Test("An unknown preview preference defaults locally without losing other browser settings")
    func unknownMode() throws {
        let state = BrowserState(selectedFolderPath: "/Samples", expandedFolderPaths: ["/Samples"], fileListScrollOffset: 245,
                                 searchQuery: "drums", searchScope: .currentFolder, selectedFilePaths: ["/Samples/loop.wav"],
                                 isLoopEnabled: true, volume: 0.35, isBPMAdaptEnabled: true, targetBPM: 142.5)
        let data = try JSONEncoder().encode(state)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["previewMode"] = "unrecognized"
        #expect(try JSONDecoder().decode(BrowserState.self, from: JSONSerialization.data(withJSONObject: json)) == state)
        #expect(PreviewMode.allCases == [.hover, .selection])
    }
}
