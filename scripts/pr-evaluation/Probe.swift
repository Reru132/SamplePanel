// Standalone Release probe. Link against the test-enabled GlintCore from each worktree.
// All paths and embeddings are generated. No access to app settings or a real library.
import Darwin
import Foundation
import SQLite3
@testable import GlintCore

private enum ProbeError: Error { case sqlite(String), unexpectedResult(String) }

@main
struct Probe {
    static let root = "/samplepanel-benchmark"
    static let library = UUID(uuidString: "4C1B35A9-928C-4279-967B-ABB1100CD001")!
    static let ids: Set<UUID> = [library]
    static let dims = AudioFeatureExtractor.expectedDimensions

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    static func elapsed(_ start: UInt64) -> Double { Double(now() - start) / 1e6 }

    static func report(_ label: String, _ times: [Double], _ check: String = "") {
        let ordered = times.sorted()
        print("\(label),\(ordered[ordered.count / 2]),\(ordered[Int(Double(ordered.count - 1) * 0.95)]),\(check)")
    }

    static func digest<S: Sequence>(_ parts: S) -> String where S.Element == String {
        var h: UInt64 = 0xcbf29ce484222325
        for part in parts {
            for byte in part.utf8 { h = (h ^ UInt64(byte)) &* 0x100000001b3 }
            h = (h ^ 255) &* 0x100000001b3
        }
        return String(h, radix: 16)
    }

    static func sql(_ url: URL, _ command: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(db); throw ProbeError.sqlite("open")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)
        guard sqlite3_exec(db, command, nil, nil, nil) == SQLITE_OK else {
            throw ProbeError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
    }

    static func queues(_ index: SQLiteSearchIndex, _ state: String) async throws {
        var meta: [Double] = [], audio: [Double] = []
        var counts = ""
        for _ in 0..<121 {
            var start = now()
            #if BASELINE
            let m = try await index.metadataJobs(activeLibraryIDs: ids, after: 0, limit: 192)
            #else
            let m = try await index.metadataJobs(libraryID: library, after: 0, limit: 192)
            #endif
            meta.append(elapsed(start))
            start = now()
            #if BASELINE
            let a = try await index.audioJobs(activeLibraryIDs: ids, after: 0, limit: 16, embeddings: true, musical: true)
            #else
            let a = try await index.audioJobs(libraryID: library, after: 0, limit: 16, embeddings: true, musical: true)
            #endif
            audio.append(elapsed(start))
            counts = "\(m.count)/\(a.count)/\(m.last?.id ?? 0)/\(a.last?.id ?? 0)"
        }
        report("metadata-\(state)", meta, counts)
        report("audio-\(state)", audio, counts)
    }

    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count >= 3, let count = Int(args[2]), count >= 1024 else {
            throw ProbeError.unexpectedResult("usage: probe NEW-DB-PATH ROWS [drop-progress|drop-queues|clustered]")
        }
        let db = URL(fileURLWithPath: args[1])
        guard !FileManager.default.fileExists(atPath: db.path) else { throw ProbeError.unexpectedResult("DB must not exist") }
        print("phase,median_ms,p95_ms,result")
        let index = try SQLiteSearchIndex(databaseURL: db)
        let variant = args.dropFirst(3).first
        switch variant {
        case "drop-progress": try sql(db, "DROP INDEX idx_files_progress;")
        case "drop-queues": try sql(db, "DROP INDEX idx_files_meta_pending; DROP INDEX idx_files_audio_pending;")
        case "clustered", nil: break
        default: throw ProbeError.unexpectedResult("unknown variant")
        }
        let names = ["Modern Kick", "Café Snare", "ＫＩＣＫ", "ｶﾞｰﾄﾞ", "Straße", "キック", "Pad Loop", "Vintage Kick"]
        let folders = ["Small", "Wide", "Other"]
        let entries = (0..<count).map { i -> FileEntry in
            let folder = folders[i % 193 == 0 ? 0 : (i.isMultiple(of: 2) ? 1 : 2)]
            let stem = i % 61 == 0 ? names[(i / 61) % names.count] : (i.isMultiple(of: 4) ? names[7] : names[0])
            let name = "\(stem) " + String(format: "%05d", i) + ".wav"
            let dir = "\(root)/\(folder)"
            return FileEntry(preStandardizedPath: "\(dir)/\(name)", name: name, parentPath: dir, displayParentPath: folder,
                             libraryID: library, libraryName: "Bench", category: .audio, fileSize: 1024,
                             modificationTime: 128, isDirectory: false)
        }
        var start = now()
        try await index.syncLibrary(libraryID: library, entries: entries)
        report("sync", [elapsed(start)])
        try await queues(index, "dense")

        var rng: UInt64 = 0x093c467b224f57d3
        func noise() -> Float {
            rng = rng &* 6364136223846793005 &+ 1
            return Float(Int32(truncatingIfNeeded: rng >> 32)) / 2147483648
        }
        let query = (0..<dims).map { _ in noise() * 0.075 }
        let metadata = entries.enumerated().map { i, entry in
            FileMetadataRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
                               duration: 4, bpm: i.isMultiple(of: 17) ? 120 : 104, bpmSource: .embedded,
                               musicalAnalysisStatus: .done, updatedAt: 128)
        }
        let features = entries.enumerated().map { i, entry in
            let v: [Float] = i == 0 ? query : query.map { seed in
                // About a third of the rows fit inside a nontrivial screening margin without exact ties.
                if variant == "clustered", i.isMultiple(of: 3) { return noise() * 0.002 + 0.8 * seed }
                return noise() * (i.isMultiple(of: 11) ? 0.12 : 0.075) + (i.isMultiple(of: 31) ? 0.8 * seed : 0)
            }
            return EmbeddingWriteRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
                                        modelVersion: FileMetadataRecord.currentEmbeddingModelVersion, dimensions: dims,
                                        vectorFloat16Data: AudioFeatureExtractor.encodeFloat16Vector(v), status: .done)
        }
        start = now()
        try await index.upsertMetadata(Array(metadata.dropLast(8)))
        report("metadata-write", [elapsed(start)])
        start = now()
        try await index.upsertEmbeddings(Array(features.dropLast(8)))
        report("embedding-write", [elapsed(start)])
        try await queues(index, "sparse")
        try await index.upsertMetadata(Array(metadata.suffix(8)))
        try await index.upsertEmbeddings(Array(features.suffix(8)))
        try await queues(index, "drained")

        start = now()
        let progress = await index.analysisProgressSummary(activeLibraryIDs: ids)
        report("progress-cold", [elapsed(start)], "\(progress.totalFiles)/\(progress.embeddingsReadyCount)")
        var times = [Double]()
        for _ in 0..<121 {
            start = now()
            let pending = await index.musicalPendingCount(activeLibraryIDs: ids)
            times.append(elapsed(start))
            guard pending == 0 else { throw ProbeError.unexpectedResult("musical queue") }
        }
        report("musical-count-drained", times)

        for text in ["modern kick 05", "type:audio", "ki", "bpm:120 type:audio", "cafe", "Café", "ガード", "ｶﾞｰﾄﾞ", "strasse", "キック"] {
            let query = SearchQuery(text)
            var times: [Double] = [], check = ""
            for _ in 0..<31 {
                start = now()
                let result = try await index.search(query: query, activeLibraryIDs: ids, limit: 1500)
                times.append(elapsed(start))
                check = "\(result.count)/\(digest(result.map(\.path)))"
            }
            report("search-\(text)", times, check)
        }

        let engine = SimilaritySearchEngine(searchIndex: index)
        for (label, folder) in [("all", nil), ("small", "\(root)/Small"), ("wide", "\(root)/Wide")] {
            var times: [Double] = [], check = ""
            for i in 0...41 {
                start = now()
                let result = try await engine.findSimilar(to: entries[0], activeLibraryIDs: ids, folderPrefix: folder, limit: 100)
                let ms = elapsed(start)
                if i == 0, folder == nil { report("similarity-cold", [ms]) }
                else if i > 0 { times.append(ms) }
                let hash = digest(result.matches.map { "\($0.entry.path):\($0.cosineSimilarity.bitPattern)" })
                check = "\(result.analyzedCandidateCount)/\(result.matches.count)/\(hash)"
            }
            report("similarity-\(label)", times, check)
        }

        let scope = SimilarityScope(libraryIDs: ids, folder: nil, dimensions: dims)
        let snapshot = try await index.loadCompactSimilaritySnapshot(scope: scope).snapshot
        let decodedSeed = query.map { Float(Float16($0)) }
        times = []
        for _ in 0..<41 {
            start = now()
            let scores = SimilaritySearchEngine.computeCosineScoresTiled(float16Matrix: snapshot.float16Matrix,
                rowCount: snapshot.rowCount, dimensions: dims, query: decodedSeed)
            times.append(elapsed(start))
            guard scores.count == count else { throw ProbeError.unexpectedResult("exact dot") }
        }
        report("exact-all-dots-only", times)
    }
}
