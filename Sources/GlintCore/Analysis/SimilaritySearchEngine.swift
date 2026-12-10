import Accelerate
import CoreFoundation
import Foundation

public struct SimilaritySearchResult: Sendable {
    public let seedEntry: FileEntry
    public let matches: [AcousticSimilarityMatch]
    public let analyzedCandidateCount: Int
    public let totalAudioCandidateCount: Int
    public let elapsedMs: Double

    public init(
        seedEntry: FileEntry,
        matches: [AcousticSimilarityMatch],
        analyzedCandidateCount: Int,
        totalAudioCandidateCount: Int,
        elapsedMs: Double
    ) {
        self.seedEntry = seedEntry
        self.matches = matches
        self.analyzedCandidateCount = analyzedCandidateCount
        self.totalAudioCandidateCount = totalAudioCandidateCount
        self.elapsedMs = elapsedMs
    }
}

internal struct SimilarityScope: Equatable, Sendable {
    let libraryIDs: Set<UUID>
    let folder: String?
    let dimensions: Int
}

internal struct CompactSimilaritySnapshot: Sendable {
    let scope: SimilarityScope
    var fileIDs: [Int64]
    /// Compact IEEE-754 binary16 matrix (`rowCount * dimensions` `UInt16` elements — 50% of Float32 RAM).
    var float16Matrix: [UInt16]
    let dimensions: Int
    let totalAudio: Int

    var rowCount: Int { fileIDs.count }
}

/// Exact cosine-similarity search engine over Apple `AudioFeaturePrint` L2-normalized Float16 embeddings.
///
/// Resolves the RAM-vs-speed-vs-exactness tradeoff structurally:
/// - Stores embeddings as compact IEEE-754 binary16 (`−50%` RAM vs Float32), evicted to 0 MB on hide.
/// - Converts rows to Float32 in bounded tiles and computes exact cosine scores with Accelerate `vDSP_mmul`.
/// - Runs on its own actor so similarity compute never blocks `SQLiteSearchIndex` queries.
public actor SimilaritySearchEngine {
    private let searchIndex: SQLiteSearchIndex
    private var cachedSnapshot: CompactSimilaritySnapshot?
    private var cachedGeneration: SQLiteSearchIndex.SimilarityGeneration?

    public init(searchIndex: SQLiteSearchIndex) {
        self.searchIndex = searchIndex
    }

    public func evictCache() {
        cachedSnapshot = nil
        cachedGeneration = nil
    }

    public func findSimilar(
        to seed: FileEntry,
        activeLibraryIDs: Set<UUID>,
        folderPrefix: String? = nil,
        limit: Int = 100
    ) async throws -> SimilaritySearchResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard !activeLibraryIDs.isEmpty, limit > 0 else {
            return SimilaritySearchResult(
                seedEntry: seed, matches: [], analyzedCandidateCount: 0,
                totalAudioCandidateCount: 0, elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            )
        }

        let normalizedFolder = folderPrefix.map { ($0 as NSString).standardizingPath }
        let lookup = await searchIndex.lookupSimilaritySeed(
            path: seed.path, fileSize: seed.fileSize, mtime: seed.modificationTime
        )
        try Task.checkCancellation()

        let queryVector: [Float]
        let seedRowID = lookup.seedRowID
        var generation = lookup.generation

        if let cachedVec = lookup.vector {
            queryVector = cachedVec
        } else {
            let extracted = try await AudioFeatureExtractor.extractEmbedding(from: seed.url)
            try Task.checkCancellation()
            try? await searchIndex.upsertEmbedding(
                path: seed.path, fileSize: seed.fileSize, mtime: seed.modificationTime,
                modelVersion: extracted.modelVersion, dimensions: extracted.dimensions,
                vectorFloat16Data: extracted.vectorFloat16Data, status: .done
            )
            let postGen = await searchIndex.currentSimilarityGeneration()
            if let prevGen = cachedGeneration, prevGen.external == postGen.external,
               postGen.local == prevGen.local &+ 1, var snap = cachedSnapshot,
               snap.dimensions == extracted.dimensions {
                if let rowID = seedRowID,
                   snap.scope.folder == nil || LibraryFolder.contains(seed.path, under: snap.scope.folder!),
                   extracted.vectorFloat16Data.count == snap.dimensions * MemoryLayout<UInt16>.stride {
                    Self.patchSnapshot(&snap, rowID: rowID, float16Data: extracted.vectorFloat16Data)
                }
                cachedSnapshot = snap
                cachedGeneration = postGen
            }
            generation = postGen
            queryVector = extracted.vectorFloat32
        }

        try Task.checkCancellation()
        let scope = SimilarityScope(libraryIDs: activeLibraryIDs, folder: normalizedFolder, dimensions: queryVector.count)

        let snapshot: CompactSimilaritySnapshot
        let allowedIDs: Set<Int64>?
        let analyzedCount: Int
        let totalAudio: Int

        if let warm = cachedSnapshot, cachedGeneration == generation, warm.scope == scope {
            snapshot = warm; allowedIDs = nil; analyzedCount = warm.rowCount; totalAudio = warm.totalAudio
        } else if let folder = normalizedFolder,
                  let warm = cachedSnapshot, cachedGeneration == generation,
                  warm.scope.folder == nil, warm.scope.libraryIDs == activeLibraryIDs, warm.scope.dimensions == scope.dimensions {
            let sub = try await searchIndex.audioFileIDs(activeLibraryIDs: activeLibraryIDs, folderPrefix: folder)
            snapshot = warm; allowedIDs = sub.ids; analyzedCount = sub.ids.count; totalAudio = sub.totalAudio
        } else {
            cachedSnapshot = nil; cachedGeneration = nil
            let loaded = try await searchIndex.loadCompactSimilaritySnapshot(scope: scope)
            try Task.checkCancellation()
            cachedSnapshot = loaded.snapshot; cachedGeneration = loaded.generation
            snapshot = loaded.snapshot; allowedIDs = nil
            analyzedCount = loaded.snapshot.rowCount; totalAudio = loaded.snapshot.totalAudio
        }

        let selection = Self.selectExactTopK(
            snapshot: snapshot, query: queryVector,
            allowedIDs: allowedIDs, excludingRowID: seedRowID, limit: limit
        )

        var chosen: [(fileID: Int64, score: Float)]
        if selection.cutoffTies.isEmpty {
            chosen = selection.winners
        } else {
            let cutoffScore = selection.cutoffScore
            var strictlyBetter: [(fileID: Int64, score: Float)] = []
            var tiedIDs: [Int64] = []
            strictlyBetter.reserveCapacity(limit)
            tiedIDs.reserveCapacity(selection.cutoffTies.count + 4)
            for item in selection.winners {
                if item.score > cutoffScore { strictlyBetter.append(item) } else { tiedIDs.append(item.fileID) }
            }
            tiedIDs.append(contentsOf: selection.cutoffTies)
            let names = await searchIndex.fileNamesByIDs(tiedIDs)
            let cmp = NaturalSortComparator()
            let cfNames = Dictionary(uniqueKeysWithValues: tiedIDs.map { ($0, (names[$0] ?? "") as CFString) })
            tiedIDs.sort { cmp.compare(cfNames[$0]!, cfNames[$1]!) == .compareLessThan }
            chosen = strictlyBetter + tiedIDs.prefix(max(0, limit - strictlyBetter.count)).map { ($0, cutoffScore) }
        }

        let entries = try await searchIndex.hydrateFileIDs(chosen.map(\.fileID))
        var scoredEntries: [(entry: FileEntry, score: Float, cfName: CFString)] = chosen.compactMap { item in
            entries[item.fileID].map { ($0, item.score, $0.name as CFString) }
        }
        let cmp = NaturalSortComparator()
        scoredEntries.sort { a, b in
            a.score != b.score ? a.score > b.score : cmp.compare(a.cfName, b.cfName) == .compareLessThan
        }

        let topScore = scoredEntries.first?.score ?? 1
        let matches = scoredEntries.map { item -> AcousticSimilarityMatch in
            var entry = item.entry
            let tier = AcousticSimilarityMatch.computeProximityTier(cosine: item.score, topScore: topScore)
            entry.similarityTier = tier
            return AcousticSimilarityMatch(entry: entry, cosineSimilarity: item.score, proximityTier: tier)
        }

        return SimilaritySearchResult(
            seedEntry: seed, matches: matches, analyzedCandidateCount: analyzedCount,
            totalAudioCandidateCount: totalAudio, elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        )
    }

    private static func patchSnapshot(_ snap: inout CompactSimilaritySnapshot, rowID: Int64, float16Data: Data) {
        let dims = snap.dimensions
        let byteLen = dims * MemoryLayout<UInt16>.stride
        float16Data.withUnsafeBytes { src in
            guard let base = src.baseAddress else { return }
            let rowOffset: Int
            if let idx = snap.fileIDs.firstIndex(of: rowID) {
                rowOffset = idx * dims
            } else {
                rowOffset = snap.float16Matrix.count
                snap.fileIDs.append(rowID)
                snap.float16Matrix.append(contentsOf: repeatElement(0, count: dims))
            }
            _ = snap.float16Matrix.withUnsafeMutableBufferPointer { dst in
                memcpy(dst.baseAddress!.advanced(by: rowOffset), base, byteLen)
            }
        }
    }

    private static func selectExactTopK(
        snapshot: CompactSimilaritySnapshot,
        query: [Float],
        allowedIDs: Set<Int64>?,
        excludingRowID: Int64?,
        limit: Int
    ) -> (winners: [(fileID: Int64, score: Float)], cutoffScore: Float, cutoffTies: [Int64]) {
        let rows = snapshot.rowCount, dims = snapshot.dimensions
        guard rows > 0, dims > 0, limit > 0, snapshot.float16Matrix.count == rows * dims, query.count == dims else {
            return ([], -.infinity, [])
        }

        let scores = computeCosineScoresTiled(float16Matrix: snapshot.float16Matrix, rowCount: rows, dimensions: dims, query: query)
        return selectTopKByRowID(scores: scores, fileIDs: snapshot.fileIDs, allowedIDs: allowedIDs, excludingRowID: excludingRowID, limit: limit)
    }

    @inline(__always)
    private static func unpackFloat16Rows(
        src: UnsafePointer<UInt16>, dst: UnsafeMutablePointer<Float>, rows: Int, dimensions: Int
    ) {
        var srcV = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src), height: vImagePixelCount(rows),
                                 width: vImagePixelCount(dimensions), rowBytes: dimensions * MemoryLayout<UInt16>.stride)
        var dstV = vImage_Buffer(data: dst, height: vImagePixelCount(rows),
                                 width: vImagePixelCount(dimensions), rowBytes: dimensions * MemoryLayout<Float>.stride)
        vImageConvert_Planar16FtoPlanarF(&srcV, &dstV, vImage_Flags(kvImageDoNotTile))
    }

    internal static func computeCosineScoresTiled(float16Matrix: [UInt16], rowCount: Int, dimensions: Int, query: [Float]) -> [Float] {
        guard rowCount > 0, dimensions > 0, float16Matrix.count == rowCount * dimensions, query.count == dimensions else { return [] }
        let tileRows = min(rowCount, 512)
        var scores = [Float](unsafeUninitializedCapacity: rowCount) { _, c in c = rowCount }
        var tile = [Float](unsafeUninitializedCapacity: tileRows * dimensions) { _, c in c = tileRows * dimensions }
        float16Matrix.withUnsafeBufferPointer { mBuf in
            query.withUnsafeBufferPointer { qBuf in
                tile.withUnsafeMutableBufferPointer { tBuf in
                    scores.withUnsafeMutableBufferPointer { sBuf in
                        guard let mBase = mBuf.baseAddress, let qBase = qBuf.baseAddress,
                              let tBase = tBuf.baseAddress, let sBase = sBuf.baseAddress else { return }
                        var start = 0
                        while start < rowCount {
                            let rows = min(tileRows, rowCount - start)
                            unpackFloat16Rows(src: mBase.advanced(by: start * dimensions), dst: tBase, rows: rows, dimensions: dimensions)
                            vDSP_mmul(tBase, 1, qBase, 1, sBase.advanced(by: start), 1, vDSP_Length(rows), 1, vDSP_Length(dimensions))
                            start += rows
                        }
                    }
                }
            }
        }
        return scores
    }

    /// Direct Accelerate `vDSP_mmul` exact cosine similarity computation (rowCount × dimensions * dimensions × 1).
    public nonisolated static func computeCosineScores(matrix: [Float], rowCount: Int, dimensions: Int, query: [Float]) -> [Float] {
        guard rowCount > 0, dimensions > 0, matrix.count == rowCount * dimensions, query.count == dimensions else { return [] }
        var scores = [Float](unsafeUninitializedCapacity: rowCount) { _, c in c = rowCount }
        matrix.withUnsafeBufferPointer { mBuf in
            query.withUnsafeBufferPointer { qBuf in
                scores.withUnsafeMutableBufferPointer { sBuf in
                    guard let mPtr = mBuf.baseAddress, let qPtr = qBuf.baseAddress, let sPtr = sBuf.baseAddress else { return }
                    vDSP_mmul(mPtr, 1, qPtr, 1, sPtr, 1, vDSP_Length(rowCount), 1, vDSP_Length(dimensions))
                }
            }
        }
        return scores
    }

    private static func selectTopKByRowID(
        scores: [Float], fileIDs: [Int64], allowedIDs: Set<Int64>?, excludingRowID: Int64?, limit: Int
    ) -> (winners: [(fileID: Int64, score: Float)], cutoffScore: Float, cutoffTies: [Int64]) {
        guard limit > 0, !scores.isEmpty else { return ([], -.infinity, []) }
        var heap = TopKHeap<(fileID: Int64, score: Float)>(limit: limit)
        var cutoffTies: [Int64] = []
        var trackedCutoff: Float = -.infinity
        let precedes: ((fileID: Int64, score: Float), (fileID: Int64, score: Float)) -> Bool = { $0.score > $1.score }

        for i in 0..<scores.count {
            let s = scores[i]
            guard s.isFinite else { continue }
            if heap.isFull, let worst = heap.worst(precedes: precedes), s < worst.score { continue }
            let fid = fileIDs[i]
            if fid == excludingRowID || (allowedIDs != nil && !allowedIDs!.contains(fid)) { continue }

            if !heap.isFull {
                heap.appendUnchecked((fid, s))
                if heap.isFull, let w = heap.worst(precedes: precedes) { trackedCutoff = w.score }
            } else if let evicted = heap.worst(precedes: precedes) {
                if s > evicted.score {
                    heap.replaceWorst(with: (fid, s), precedes: precedes)
                    if let newWorst = heap.worst(precedes: precedes) {
                        if newWorst.score > trackedCutoff { cutoffTies.removeAll(keepingCapacity: true); trackedCutoff = newWorst.score }
                        else if evicted.score == newWorst.score { cutoffTies.append(evicted.fileID) }
                    }
                } else {
                    cutoffTies.append(fid)
                }
            }
        }

        let cutoff = heap.worst(precedes: precedes)?.score ?? -.infinity
        return (heap.drainSorted(precedes: precedes), cutoff, cutoffTies)
    }
}
