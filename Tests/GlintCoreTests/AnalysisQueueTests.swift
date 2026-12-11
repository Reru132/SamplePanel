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

    @Test("Queue cursors seek one root and preserve eligibility across cached statements")
    func libraryScopedQueueCursors() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let a = UUID(), b = UUID()
        let raw = FileEntry(path: "/A/raw.wav", libraryID: a)
        let midi = FileEntry(path: "/A/score.mid", libraryID: a)
        let ready = FileEntry(path: "/A/ready.wav", libraryID: a)
        let musical = FileEntry(path: "/A/needs-tempo.wav", libraryID: a)
        let other = FileEntry(path: "/B/other.wav", libraryID: b)
        try await index.syncLibrary(libraryID: a, entries: [raw, midi, ready, musical])
        try await index.syncLibrary(libraryID: b, entries: [other])
        try await index.upsertMetadata([
            FileMetadataRecord(path: ready.path, fileSize: ready.fileSize, mtime: ready.modificationTime,
                               musicalAnalysisStatus: .done),
            FileMetadataRecord(path: musical.path, fileSize: musical.fileSize, mtime: musical.modificationTime)
        ])
        for file in [ready, musical] {
            let dims = AudioFeatureExtractor.expectedDimensions
            try await index.upsertEmbedding(path: file.path, fileSize: file.fileSize, mtime: file.modificationTime,
                                            modelVersion: FileMetadataRecord.currentEmbeddingModelVersion, dimensions: dims,
                                            vectorFloat16Data: Data(repeating: 0, count: dims * 2), status: .done)
        }

        let head = try #require(try await index.metadataJobs(libraryID: a, after: 0, limit: 1).first)
        #expect(head.entry.path == raw.path)
        #expect(try await index.metadataJobs(libraryID: b, after: 0, limit: 1).map(\.entry.path) == [other.path])
        #expect(try await index.metadataJobs(libraryID: a, after: head.id, limit: 8).map(\.entry.path) == [midi.path])
        let first = try #require(try await index.audioJobs(libraryID: a, after: 0, limit: 1, embeddings: true, musical: true).first)
        #expect(first.entry.path == raw.path && first.needsEmbedding && !first.needsMusical)
        let second = try #require(try await index.audioJobs(libraryID: a, after: first.id, limit: 1, embeddings: true, musical: true).first)
        #expect(second.entry.path == musical.path && second.needsMusical && !second.needsEmbedding)
        #expect(try await index.audioJobs(libraryID: a, after: second.id, limit: 8, embeddings: true, musical: true).isEmpty)
        #expect(try await index.audioJobs(libraryID: a, after: 0, limit: 8, embeddings: true, musical: false).map(\.entry.path) == [raw.path])
        #expect(try await index.audioJobs(libraryID: a, after: 0, limit: 8, embeddings: false, musical: true).map(\.entry.path) == [musical.path])
        #expect(try await index.audioJobs(libraryID: a, after: 0, limit: 8, embeddings: false, musical: false).isEmpty)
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

    @Test("The metadata queue keeps searchable MIDI BPM separate from the exact audition tempo")
    func indexesMIDIPreviewTempo() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let midiURL = dir.appendingPathComponent("score 87BPM.mid")
        // SMF 0, implicit 120 BPM, one quarter-note gate at 480 PPQN.
        try Data([0x4d,0x54,0x68,0x64, 0,0,0,6, 0,0, 0,1, 1,224,
                  0x4d,0x54,0x72,0x6b, 0,0,0,13,
                  0,0x90,60,96, 0x83,0x60,0x80,60,0, 0,0xff,0x2f,0]).write(to: midiURL)
        let index = try SQLiteSearchIndex(inMemory: true)
        try await index.syncLibrary(libraryID: id, entries: [entry(midiURL, id: id)])
        await coordinator(index, dir, id).runFullPassSynchronously()
        let hits = try await index.search(query: SearchQuery("bpm:87"), activeLibraryIDs: [id])
        let meta = try #require(hits.first?.metadata)
        #expect(meta.bpm == 87 && meta.bpmSource == .filename && meta.midiPreviewBPM == 120)
        #expect(TempoAdaptationPolicy.midiPreviewState(sourceBPM: meta.midiPreviewBPM, config: .init(isEnabled: true, targetBPM: 120))
                == .bypassed(sourceBPM: 120, targetBPM: 120))
        #expect(TempoAdaptationPolicy.midiPreviewState(sourceBPM: meta.midiPreviewBPM, config: .init(isEnabled: true, targetBPM: 180))
                == .adapted(sourceBPM: 120, targetBPM: 180, rate: 1.5))
        #expect(try await index.metadataJobs(libraryID: id, after: 0, limit: 64).isEmpty)
    }

    @Test("A failed musical pass preserves the last result and is retried only on request")
    func preservesResultsOnDecodeFailure() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appendingPathComponent("analysis.sqlite"), id = UUID()
        let url = dir.appendingPathComponent("corrupt.wav")
        try Data("corrupt audio".utf8).write(to: url)
        let file = entry(url, id: id)
        let prior = FileMetadataRecord(path: file.path, fileSize: file.fileSize, mtime: file.modificationTime,
            duration: 2, bpm: 137, bpmSource: .analyzed, bpmConfidence: 0.77,
            musicalKey: MusicalKey(parsing: "Am"), keySource: .analyzed, keyConfidence: 0.83,
            rootNote: RootNote(midiNote: 36), rootNoteSource: .analyzed, rootNoteConfidence: 0.92,
            musicalAnalysisStatus: .pending, updatedAt: 100)
        let index = try SQLiteSearchIndex(databaseURL: db)
        try await index.syncLibrary(libraryID: id, entries: [file])
        try await index.upsertMetadata([prior])
        let worker = coordinator(index, dir, id)
        await worker.runFullPassSynchronously(includeEmbeddings: false)
        var failed = try #require(await index.metadata(forPath: file.path))
        #expect(failed.musicalAnalysisStatus == .failed)
        #expect(failed.updatedAt > prior.updatedAt)
        #expect(try await index.audioJobs(libraryID: id, after: 0, limit: 50, embeddings: false, musical: true).isEmpty)
        #expect(failed.needsOnDemandMusicalAnalysis(category: .audio))
        let reopened = try SQLiteSearchIndex(databaseURL: db)
        await coordinator(reopened, dir, id).runFullPassSynchronously(includeEmbeddings: false)
        #expect(await reopened.metadata(forPath: file.path) == failed)
        let retried = await coordinator(reopened, dir, id).analyzeFileOnDemand(file, includeEmbedding: false)
        #expect(retried.musicalAnalysisStatus == .failed && retried.updatedAt > failed.updatedAt)
        failed.musicalAnalysisStatus = prior.musicalAnalysisStatus
        failed.updatedAt = prior.updatedAt
        #expect(failed == prior)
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
