import AVFAudio
import Darwin
import Foundation
import Testing
@testable import GlintCore

@Suite("Algorithmic Redesign Regression & Invariant Tests")
struct AlgorithmicRedesignTests {
    private let fm = FileManager.default

    private func makeTempDir(_ prefix: String) throws -> URL {
        let raw = fm.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: raw, withIntermediateDirectories: false)
        return URL(fileURLWithPath: LibraryFolder.canonicalRoot(raw.path), isDirectory: true)
    }

    private func writeMinimalWAV(to url: URL, sampleRate: Double = 44_100, frames: Int = 4410, freq: Double = 440) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        pcm.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames {
            pcm.floatChannelData![0][i] = Float(0.5 * sin(2 * .pi * freq * Double(i) / sampleRate))
        }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false
        ])
        try file.write(from: pcm)
    }

    private func synthesizeAMinorProgression(sampleRate: Double, duration: Double = 4.0) -> [Float] {
        // 4 chords strictly in A natural minor (Am -> F -> Dm -> Em), 1 second each, with harmonics.
        let chords: [[Double]] = [
            [110.00, 220.00, 261.63, 329.63, 440.00], // Am (A2, A3, C4, E4, A4)
            [174.61, 220.00, 261.63, 349.23, 440.00], // F  (F3, A3, C4, F4, A4)
            [146.83, 220.00, 293.66, 349.23, 440.00], // Dm (D3, A3, D4, F4, A4)
            [164.81, 246.94, 329.63, 392.00, 493.88], // Em (E3, B3, E4, G4, B4)
        ]
        let total = Int(sampleRate * duration)
        let segLen = total / chords.count
        var out = [Float](repeating: 0, count: total)
        for i in 0..<total {
            let seg = min(chords.count - 1, i / max(1, segLen))
            let local = Double(i % max(1, segLen)) / Double(max(1, segLen))
            let env = min(1.0, local * 20.0) * min(1.0, (1.0 - local) * 20.0)
            let t = Double(i) / sampleRate
            var acc = 0.0
            for f in chords[seg] {
                acc += sin(2.0 * .pi * f * t)
                    + 0.45 * sin(2.0 * .pi * f * 2.0 * t)
                    + 0.20 * sin(2.0 * .pi * f * 3.0 * t)
            }
            out[i] = Float(0.12 * env * acc)
        }
        return out
    }

    // MARK: - 1. Hi-Res (>=80 kHz) Key Detection

    @Test("Hi-res 96 kHz audio decimation preserves tonal chroma and matches 48 kHz key detection")
    func hiRes96kHzKeyDetectionMatches48kHz() {
        let pcm48 = synthesizeAMinorProgression(sampleRate: 48_000, duration: 4.0)
        let pcm96 = synthesizeAMinorProgression(sampleRate: 96_000, duration: 4.0)

        let out48 = MusicalAnalyzer.analyze(monoSamples: pcm48, sampleRate: 48_000, fileDuration: 4.0)
        let out96 = MusicalAnalyzer.analyze(monoSamples: pcm96, sampleRate: 96_000, fileDuration: 4.0)

        #expect(out48.musicalKey == MusicalKey(parsing: "Am"))
        #expect(out96.musicalKey == out48.musicalKey)
    }

    // MARK: - 2. Unregistered Folder Complete Ranking (No Early Truncation)

    @Test("Unregistered folder search ranks all candidates before applying limit without early truncation")
    func unregisteredFolderSearchDoesNotTruncateBestMatches() async throws {
        let root = try makeTempDir("glint-unreg-rank")
        defer { try? fm.removeItem(at: root) }

        let dirA = root.appendingPathComponent("a_bulk", isDirectory: true)
        let dirZ = root.appendingPathComponent("z_best", isDirectory: true)
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirZ, withIntermediateDirectories: true)

        for i in 1...24 {
            let name = String(format: "bulk_loop_%02d_kick_extra.wav", i)
            try Data("RIFF".utf8).write(to: dirA.appendingPathComponent(name))
        }
        // Exact stem match placed in a later-traversed folder so old limit*2 early stop would miss it.
        try Data("RIFF".utf8).write(to: dirZ.appendingPathComponent("kick.wav"))

        let dbURL = root.appendingPathComponent("index.sqlite")
        let settings = SettingsStore(storageURL: root.appendingPathComponent("settings.json"))
        let index = try SQLiteSearchIndex(databaseURL: dbURL)
        let manager = LibraryManager(settingsStore: settings, searchIndex: index)

        let results = await manager.search(
            query: "kick",
            scope: .currentFolder,
            currentFolderPath: root.path,
            limit: 5
        )
        #expect(results.count == 5)
        #expect(results.first?.name == "kick.wav")
    }

    // MARK: - 3. macOS UF_HIDDEN Subdirectory Exclusion

    @Test("Directory enumeration excludes macOS UF_HIDDEN subdirectories in both hasVisible and listSubdirectories")
    func ufHiddenSubdirectoriesAreExcluded() throws {
        let root = try makeTempDir("glint-ufhidden")
        defer { try? fm.removeItem(at: root) }

        let hiddenDir = root.appendingPathComponent("HiddenNoDot", isDirectory: true)
        try fm.createDirectory(at: hiddenDir, withIntermediateDirectories: false)
        #expect(Darwin.chflags(hiddenDir.path, UInt32(UF_HIDDEN)) == 0)

        let settings = SettingsStore(storageURL: root.appendingPathComponent("settings.json"))
        let index = try SQLiteSearchIndex(databaseURL: root.appendingPathComponent("index.sqlite"))
        let manager = LibraryManager(settingsStore: settings, searchIndex: index)

        #expect(!manager.hasVisibleSubdirectories(at: root.path))
        #expect(manager.listSubdirectories(at: root.path).isEmpty)

        let visibleDir = root.appendingPathComponent("Drums", isDirectory: true)
        try fm.createDirectory(at: visibleDir, withIntermediateDirectories: false)

        #expect(manager.hasVisibleSubdirectories(at: root.path))
        let visibleNames = manager.listSubdirectories(at: root.path).map(\.name)
        #expect(visibleNames == ["Drums"])
    }

    // MARK: - 4. Point-Level FSEvents File Delta Reconciliation

    @Test("Point-level FSEvents .file delta updates added/modified/deleted files without touching sibling caches")
    func pointDeltaReconciliationUpdatesOnlyChangedFiles() async throws {
        let root = try makeTempDir("glint-point-delta")
        defer { try? fm.removeItem(at: root) }

        let libRoot = root.appendingPathComponent("Lib", isDirectory: true)
        try fm.createDirectory(at: libRoot, withIntermediateDirectories: true)
        let fileA = libRoot.appendingPathComponent("A_Kick.wav")
        let fileB = libRoot.appendingPathComponent("B_Snare.wav")
        let fileC = libRoot.appendingPathComponent("C_Hat.wav")
        try writeMinimalWAV(to: fileA, frames: 2000)
        try writeMinimalWAV(to: fileB, frames: 2000)

        let settings = SettingsStore(storageURL: root.appendingPathComponent("settings.json"))
        let index = try SQLiteSearchIndex(databaseURL: root.appendingPathComponent("index.sqlite"))
        let manager = LibraryManager(settingsStore: settings, searchIndex: index)
        let lib = try #require(settings.addLibrary(path: libRoot.path, displayName: "Lib"))

        let initial = LibraryManager.scanDirectoryTree(rootPath: lib.path, library: lib)
        _ = try await index.sync(libraryID: lib.id, directory: nil, entries: initial, retainingCachesUnder: [])
        let entryA = try #require(initial.first(where: { $0.name == "A_Kick.wav" }))

        let seededMeta = FileMetadataRecord(
            path: entryA.path, fileSize: entryA.fileSize, mtime: entryA.modificationTime,
            duration: 2.5, bpm: 128, bpmSource: .analyzed, bpmConfidence: 0.91,
            musicalKey: MusicalKey(parsing: "Fm"), keySource: .analyzed, keyConfidence: 0.88,
            musicalAnalysisStatus: .done
        )
        try await index.upsertMetadata([seededMeta])

        // Modify B (grow payload) and create C, then reconcile point-level `.file` deltas.
        try writeMinimalWAV(to: fileB, frames: 6000)
        try writeMinimalWAV(to: fileC, frames: 3000)
        let batch1 = FileSystemChangeBatch(
            observations: [fileB.path: .file, fileC.path: .file],
            requiresFullRescan: false
        )
        let event1 = try await manager.reconcile(batch1, in: lib)
        #expect(!event1.includesDescendants)
        #expect(!event1.mayChangeOutline)

        #expect(await index.fileCount(libraryID: lib.id) == 3)
        let metaMap = await index.metadataByPaths([entryA.path])
        #expect(metaMap[entryA.path]?.bpm == 128)
        #expect(metaMap[entryA.path]?.musicalKey == MusicalKey(parsing: "Fm"))
        let hitsC = try await index.search(query: SearchQuery("Hat"), activeLibraryIDs: [lib.id])
        #expect(hitsC.map(\.name) == ["C_Hat.wav"])

        // Delete C and reconcile point-level `.file` delta.
        try fm.removeItem(at: fileC)
        let batch2 = FileSystemChangeBatch(
            observations: [fileC.path: .file],
            requiresFullRescan: false
        )
        let event2 = try await manager.reconcile(batch2, in: lib)
        #expect(!event2.includesDescendants)
        #expect(!event2.mayChangeOutline)
        #expect(await index.fileCount(libraryID: lib.id) == 2)
        let hitsCAfter = try await index.search(query: SearchQuery("Hat"), activeLibraryIDs: [lib.id])
        #expect(hitsCAfter.isEmpty)
    }

    // MARK: - 5. Invalid >4-Byte MIDI VLQ Safety

    @Test("MIDI parser safely rejects >4-byte invalid VLQ without misparsing trailing bytes as events")
    func invalidOverlongMIDIVLQFailsSafelyWithoutMisparsing() throws {
        // Track starts with an illegal 5-byte VLQ (4 continuation bytes + terminator),
        // followed by a Note On C4 and End-of-Track.
        let track: [UInt8] = [
            0x81, 0x81, 0x81, 0x81, 0x00, // illegal 5-byte VLQ
            0x90, 60, 100,                // Note On C4 (must NOT be parsed after invalid VLQ)
            0x00, 0x80, 60, 0,
            0x00, 0xFF, 0x2F, 0x00
        ]
        var bytes: [UInt8] = [
            0x4D, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 0x01, 0xE0,
            0x4D, 0x54, 0x72, 0x6B,
            0, 0, 0, UInt8(track.count)
        ]
        bytes.append(contentsOf: track)
        let data = Data(bytes)

        let full = try MIDIFileParser.parse(data: data)
        #expect(full.notes.isEmpty)

        let meta = try MIDIFileParser.parseMetadata(data: data)
        #expect(meta.noteCount == 0)
    }

    // MARK: - 6. AnalysisAuthority & Two-Stage Exact FP16 Similarity Equivalence

    @Test("AnalysisAuthority enforces precedence/freshness and two-stage FP16 similarity matches brute-force Float32 bit-for-bit")
    func analysisAuthorityAndTwoStageFP16SimilarityExactEquivalence() async throws {
        // Part A: AnalysisAuthority invariants
        let embedded = FileMetadataRecord(
            path: "/lib/loop.wav", fileSize: 1000, mtime: 50.0, duration: 4.0,
            bpm: 124, bpmSource: .embedded, bpmConfidence: 1.0,
            musicalKey: MusicalKey(parsing: "Cm"), keySource: .embedded, keyConfidence: 1.0,
            musicalAnalysisStatus: .pending, updatedAt: 100.0
        )
        let flags = AnalysisAuthority.computeFlags(category: .audio, fileSize: 1000, mtime: 50.0, metadataStatus: embedded.musicalAnalysisStatus, embedding: nil)
        #expect(flags.metaOK == 1 && flags.featState == 0 && flags.musState == 0)

        let staleCommit = MusicalAnalysisCommitRecord(
            path: "/lib/loop.wav", bpm: 130, bpmConfidence: 0.9,
            musicalKey: MusicalKey(parsing: "Dm"), keyConfidence: 0.9,
            rootNote: nil, rootNoteConfidence: nil, bpmConflictNote: nil,
            status: .done, updatedAt: 101.0,
            source: FileCacheKey(path: "/lib/loop.wav", fileSize: 999, mtime: 50.0)
        )
        #expect(AnalysisAuthority.mergeMusicalCommit(staleCommit, into: embedded) == nil)

        let freshCommit = MusicalAnalysisCommitRecord(
            path: "/lib/loop.wav", bpm: 130, bpmConfidence: 0.9,
            musicalKey: MusicalKey(parsing: "Dm"), keyConfidence: 0.9,
            rootNote: RootNote(pitchClass: 0, octave: 2, midiNote: 36), rootNoteConfidence: 0.85,
            bpmConflictNote: "conflict",
            status: .done, updatedAt: 101.0,
            source: FileCacheKey(path: "/lib/loop.wav", fileSize: 1000, mtime: 50.0)
        )
        let merged = try #require(AnalysisAuthority.mergeMusicalCommit(freshCommit, into: embedded))
        #expect(merged.bpm == 124 && merged.bpmSource == MetadataSource.embedded)
        #expect(merged.musicalKey == MusicalKey(parsing: "Cm") && merged.keySource == MetadataSource.embedded)
        #expect(merged.rootNote?.midiNote == 36 && merged.rootNoteSource == MetadataSource.analyzed)
        #expect(merged.bpmConflictNote == nil)

        // Part B: Two-stage FP16 similarity screening exactness (unit + non-unit + cutoff ties + folder subsumption)
        let root = try makeTempDir("glint-fp16-exact")
        defer { try? fm.removeItem(at: root) }

        let index = try SQLiteSearchIndex(databaseURL: root.appendingPathComponent("sim.sqlite"))
        let engine = SimilaritySearchEngine(searchIndex: index)
        let libID = UUID()
        let dims = AudioFeatureExtractor.expectedDimensions
        let rowCount = 240

        var entries: [FileEntry] = []
        entries.reserveCapacity(rowCount)
        var rawFloat32Matrix = [Float]()
        rawFloat32Matrix.reserveCapacity(rowCount * dims)

        // Deterministic PRNG (xorshift64*) so test is 100% repeatable.
        var rng: UInt64 = 0x9E3779B97F4A7C15
        func nextUnitFloat() -> Float {
            rng ^= rng >> 12; rng ^= rng << 25; rng ^= rng >> 27
            let val = rng &* 2685821657736338717
            return Float(Double(val >> 11) / Double(1 << 53)) * 2.0 - 1.0
        }

        func quantizeToFP16(_ vec: [Float]) -> (data: Data, quantized: [Float]) {
            var data = Data(capacity: vec.count * 2)
            var quantized = [Float](repeating: 0, count: vec.count)
            for j in 0..<vec.count {
                let h = Float16(vec[j])
                var bits = h.bitPattern
                withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
                quantized[j] = Float(h)
            }
            return (data, quantized)
        }

        for i in 0..<rowCount {
            let folder = i < 120 ? "subA" : "subB"
            // Reverse numbering on ties (11..15) so natural-sort tie-breaking order differs from row order.
            let name = (11...15).contains(i)
                ? String(format: "tie_%d.wav", 20 - i)
                : String(format: "sample_%03d.wav", i)
            let path = "\(root.path)/\(folder)/\(name)"
            entries.append(FileEntry(
                preStandardizedPath: path, name: name, parentPath: "\(root.path)/\(folder)",
                displayParentPath: "Lib/\(folder)", libraryID: libID, libraryName: "Lib",
                category: .audio, fileSize: 4096, modificationTime: 1000.0, isDirectory: false
            ))
        }
        _ = try await index.sync(libraryID: libID, directory: nil, entries: entries, retainingCachesUnder: [])

        // Seed vector (row 0)
        var seedRaw = [Float](repeating: 0, count: dims)
        var seedNormSq: Float = 0
        for j in 0..<dims { let v = nextUnitFloat(); seedRaw[j] = v; seedNormSq += v * v }
        let seedInv = 1.0 / sqrt(seedNormSq)
        for j in 0..<dims { seedRaw[j] *= seedInv }
        let (seedData, seedVector) = quantizeToFP16(seedRaw)

        // Construct exact 5-way tie vector straddling the top-12 cutoff (cosine ~ 0.85 with seed).
        var tieRaw = [Float](repeating: 0, count: dims)
        for j in 0..<dims { tieRaw[j] = 0.85 * seedVector[j] + 0.01 * nextUnitFloat() }
        let (tiedFP16Data, tiedFloat32) = quantizeToFP16(tieRaw)

        for i in 0..<rowCount {
            let payload: Data
            let qVec: [Float]
            if i == 0 {
                payload = seedData; qVec = seedVector
            } else if (1...10).contains(i) {
                // Strictly better than the tie group (cosine ~ 0.92..0.98)
                let mix: Float = 0.92 + Float(i) * 0.005
                var v = [Float](repeating: 0, count: dims)
                for j in 0..<dims { v[j] = mix * seedVector[j] + 0.01 * nextUnitFloat() }
                (payload, qVec) = quantizeToFP16(v)
            } else if (11...15).contains(i) {
                // 5-way exact tie right across the limit=12 cutoff!
                payload = tiedFP16Data; qVec = tiedFloat32
            } else {
                var v = [Float](repeating: 0, count: dims)
                var normSq: Float = 0
                for j in 0..<dims { let x = nextUnitFloat(); v[j] = x; normSq += x * x }
                // Mix unit and non-unit scaled vectors (norm up to 2.2) to stress Higham bound.
                let scale: Float = (i % 7 == 0) ? 2.2 : 1.0
                let inv = scale / max(1e-6, sqrt(normSq))
                for j in 0..<dims { v[j] *= inv }
                (payload, qVec) = quantizeToFP16(v)
            }
            rawFloat32Matrix.append(contentsOf: qVec)
            try await index.upsertEmbedding(
                path: entries[i].path, fileSize: 4096, mtime: 1000.0,
                modelVersion: FileMetadataRecord.currentEmbeddingModelVersion,
                dimensions: dims, vectorFloat16Data: payload, status: .done
            )
        }

        // Brute-force Float32 oracle.
        let allScores = SimilaritySearchEngine.computeCosineScores(
            matrix: rawFloat32Matrix, rowCount: rowCount, dimensions: dims, query: seedVector
        )
        let cmp = NaturalSortComparator()
        let expectedAll = (1..<rowCount)
            .map { (entry: entries[$0], score: allScores[$0]) }
            .sorted { a, b in
                a.score != b.score
                    ? a.score > b.score
                    : cmp.compare(a.entry.name as CFString, b.entry.name as CFString) == .compareLessThan
            }
            .prefix(12)

        // Cold load + two-stage FP16 screening (must match brute-force Float32 ordering & scores within FP32 ULP)
        let coldRes = try await engine.findSimilar(to: entries[0], activeLibraryIDs: [libID], folderPrefix: nil, limit: 12)
        #expect(coldRes.matches.count == 12)
        for (actual, exp) in zip(coldRes.matches, expectedAll) {
            #expect(actual.entry.path == exp.entry.path)
            #expect(abs(actual.cosineSimilarity - exp.score) < 1e-6)
        }
        // Verify identical vectors remain bit-identical and natural-sort tie-breaking picked tie_5.wav and tie_6.wav
        #expect(coldRes.matches[10].entry.name == "tie_5.wav")
        #expect(coldRes.matches[11].entry.name == "tie_6.wav")
        #expect(coldRes.matches[10].cosineSimilarity.bitPattern == coldRes.matches[11].cosineSimilarity.bitPattern)

        // Warm hit + folder-scope subsumption (`subA` subset without reloading DB)
        let expectedSubA = (1..<120)
            .map { (entry: entries[$0], score: allScores[$0]) }
            .sorted { a, b in
                a.score != b.score
                    ? a.score > b.score
                    : cmp.compare(a.entry.name as CFString, b.entry.name as CFString) == .compareLessThan
            }
            .prefix(10)
        let subRes = try await engine.findSimilar(
            to: entries[0], activeLibraryIDs: [libID], folderPrefix: "\(root.path)/subA", limit: 10
        )
        #expect(subRes.matches.count == 10)
        for (actual, exp) in zip(subRes.matches, expectedSubA) {
            #expect(actual.entry.path == exp.entry.path)
            #expect(abs(actual.cosineSimilarity - exp.score) < 1e-6)
        }
    }

    @Test("Dense and gathered exact dots agree across tile boundaries")
    func exactTileBoundaries() {
        let dimensions = 512, count = 1_557
        let matrix = (0..<(count * dimensions)).map { Float(($0 &* 17 ^ ($0 >> 7)) % 31 - 15) / 32 }
        let query = (0..<dimensions).map { Float($0 % 9 - 4) / 8 }
        let packed = matrix.map { Float16($0).bitPattern }
        let selected = (0..<count).filter { !$0.isMultiple(of: 3) }
        let oracle = SimilaritySearchEngine.computeCosineScores(matrix: matrix, rowCount: count, dimensions: dimensions, query: query)
        #expect(SimilaritySearchEngine.computeCosineScoresTiled(float16Matrix: packed, rowCount: count,
            dimensions: dimensions, query: query) == oracle)
        #expect(SimilaritySearchEngine.computeCosineScoresTiled(float16Matrix: packed, rowCount: count,
            dimensions: dimensions, query: query, selecting: selected) == selected.map { oracle[$0] })
    }

    @Test("Existing v8 non-unit vectors require screening bounds from the actual data")
    func nonUnitScreeningAndSmallFolder() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let lib = UUID(), dims = AudioFeatureExtractor.expectedDimensions
        let entries = (0..<32).map { i in
            FileEntry(path: "/Lib/\(i < 3 ? "Small" : "Large")/sample-\(i).wav", libraryID: lib)
        }
        try await index.syncLibrary(libraryID: lib, entries: entries)
        try await index.upsertEmbeddings(entries.enumerated().map { i, entry in
            // In the half-precision screen, 1/4096 increments disappear after 1 in each lane.
            // Exact scores are 8 + 248/4096 for row 1 and 8 + 1/32 for row 2.
            let v = (0..<dims).map { j -> Float in
                switch i {
                case 0: return 1 / 32
                case 1: return j < 8 ? 32 : (j % 16 < 8 ? 1 / 128 : 0)
                case 2: return j < 8 ? 32.125 : 0
                default: return 0
                }
            }
            return EmbeddingWriteRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
                modelVersion: FileMetadataRecord.currentEmbeddingModelVersion, dimensions: dims,
                vectorFloat16Data: AudioFeatureExtractor.encodeFloat16Vector(v), status: .done)
        })
        let engine = SimilaritySearchEngine(searchIndex: index)
        let all = try await engine.findSimilar(to: entries[0], activeLibraryIDs: [lib], limit: 1)
        let small = try await engine.findSimilar(to: entries[0], activeLibraryIDs: [lib], folderPrefix: "/Lib/Small", limit: 1)
        #expect(all.analyzedCandidateCount == 32 && small.analyzedCandidateCount == 3)
        for result in [all, small] {
            #expect(result.matches.map(\.entry.path) == [entries[1].path])
            #expect(result.matches.first?.cosineSimilarity == 8 + 248.0 / 4096)
        }
    }

    // MARK: - 7. FourFingerTapRecognizer Bounded Device Table

    @Test("FourFingerTapRecognizer evicts idle devices across >8 device IDs without interrupting an active gesture")
    func fourFingerTapRecognizerEvictsIdleDevicesWithoutDroppingActiveGesture() {
        let recognizer = FourFingerTapRecognizer()
        let fourContacts: [TouchContact] = (0..<4).map { i in
            TouchContact(
                identifier: Int32(i + 1),
                state: .touching,
                normalizedPosition: TouchPoint(x: 0.2 + Float(i) * 0.18, y: 0.5),
                size: 1.0,
                majorAxis: 10.0
            )
        }

        // Start an active 4-finger touch on deviceID 1.
        #expect(recognizer.process(frame: TouchFrame(deviceID: 1, timestamp: 10.000, contacts: fourContacts)) == .none)

        // Cycle 16 unrelated idle devices through complete tap lifecycles (>8 device table cap).
        for dev in UInt64(100)..<UInt64(116) {
            let t = 10.005 + Double(dev - 100) * 0.002
            _ = recognizer.process(frame: TouchFrame(deviceID: dev, timestamp: t, contacts: fourContacts))
            _ = recognizer.process(frame: TouchFrame(deviceID: dev, timestamp: t + 0.001, contacts: []))
        }

        // Lift deviceID 1 within tap duration — must still be tracked and recognized.
        let outcome = recognizer.process(frame: TouchFrame(deviceID: 1, timestamp: 10.080, contacts: []))
        if case .recognized = outcome {
            // Expected
        } else {
            Issue.record("Expected active deviceID 1 gesture to survive idle device eviction, got \(outcome)")
        }
    }
}
