import Foundation
import Testing
@testable import GlintCore

@Suite("Progressive Library Indexing Tests")
struct ProgressiveIndexingTests {
    private let fm = FileManager.default

    private final class BatchRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var sizes: [Int] = []
        private var firstCommit: CFAbsoluteTime?
        private var commitDurations: [CFTimeInterval] = []
        func append(_ count: Int) {
            lock.lock(); sizes.append(count); lock.unlock()
        }
        func recordFirstCommit() {
            lock.lock()
            if firstCommit == nil { firstCommit = CFAbsoluteTimeGetCurrent() }
            lock.unlock()
        }
        func recordCommit(duration: CFTimeInterval) {
            lock.lock()
            if firstCommit == nil { firstCommit = CFAbsoluteTimeGetCurrent() }
            commitDurations.append(duration)
            lock.unlock()
        }
        func snapshot() -> (sizes: [Int], firstCommit: CFAbsoluteTime?) {
            lock.lock(); defer { lock.unlock() }
            return (sizes, firstCommit)
        }
        func commitSnapshot() -> (count: Int, maxDuration: CFTimeInterval?) {
            lock.lock(); defer { lock.unlock() }
            return (commitDurations.count, commitDurations.max())
        }
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let raw = fm.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: raw, withIntermediateDirectories: false)
        return URL(fileURLWithPath: LibraryFolder.canonicalRoot(raw.path), isDirectory: true)
    }

    private func makeLinkedSamples(root: URL, count: Int) throws -> URL {
        let library = root.appendingPathComponent("Samples", isDirectory: true)
        try fm.createDirectory(at: library, withIntermediateDirectories: false)
        let source = root.appendingPathComponent("source-bytes")
        try Data(count: 256).write(to: source)
        for i in 0..<count {
            let name = String(format: "sample_%05d.wav", i)
            try fm.linkItem(at: source, to: library.appendingPathComponent(name))
        }
        return library
    }

    private func progressiveSync(index: SQLiteSearchIndex, libraryID: UUID, entries: [FileEntry], batchSize: Int = 2) async throws {
        let token = try await index.beginProgressiveScan(libraryID: libraryID)
        do {
            for start in stride(from: 0, to: entries.count, by: batchSize) {
                let end = min(entries.count, start + batchSize)
                _ = try await index.ingestProgressiveScanBatch(token: token, libraryID: libraryID, entries: Array(entries[start..<end]))
            }
            _ = try await index.finishProgressiveScan(token: token, retainingCachesUnder: [])
        } catch {
            await index.abortProgressiveScan(token: token)
            throw error
        }
    }

    @Test("Progressive batches are visible early while deletions wait for the completed scan")
    func progressiveVisibilityAndDeferredDeletion() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libraryID = UUID()
        let initial = [
            FileEntry(path: "/Lib/A.wav", displayParentPath: "Lib", libraryID: libraryID, libraryName: "Lib", fileSize: 1, modificationTime: 10),
            FileEntry(path: "/Lib/B.wav", displayParentPath: "Lib", libraryID: libraryID, libraryName: "Lib", fileSize: 1, modificationTime: 10),
            FileEntry(path: "/Lib/C.wav", displayParentPath: "Lib", libraryID: libraryID, libraryName: "Lib", fileSize: 1, modificationTime: 10),
            FileEntry(path: "/Lib/Deleted.wav", displayParentPath: "Lib", libraryID: libraryID, libraryName: "Lib", fileSize: 1, modificationTime: 10)
        ]
        try await index.syncLibrary(libraryID: libraryID, entries: initial)

        let scanned = Array(initial.prefix(3))
        let token = try await index.beginProgressiveScan(libraryID: libraryID)
        #expect(try await index.ingestProgressiveScanBatch(token: token, libraryID: libraryID, entries: Array(scanned.prefix(2))) == false)
        #expect(await index.fileCount(libraryID: libraryID) == 4)
        #expect(try await index.ingestProgressiveScanBatch(token: token, libraryID: libraryID, entries: [scanned[2]]) == false)
        #expect(await index.fileCount(libraryID: libraryID) == 4)

        #expect(try await index.finishProgressiveScan(token: token, retainingCachesUnder: []) == true)
        #expect(await index.fileCount(libraryID: libraryID) == 3)
        #expect(try await index.search(query: SearchQuery("deleted"), activeLibraryIDs: [libraryID]).isEmpty)
    }

    @Test("Aborted progressive scans keep partial truth but never delete unscanned files")
    func abortedProgressiveScanDoesNotDelete() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libraryID = UUID()
        let entries = [
            FileEntry(path: "/Lib/A.wav", displayParentPath: "Lib", libraryID: libraryID, libraryName: "Lib"),
            FileEntry(path: "/Lib/B.wav", displayParentPath: "Lib", libraryID: libraryID, libraryName: "Lib")
        ]
        try await index.syncLibrary(libraryID: libraryID, entries: entries)

        let token = try await index.beginProgressiveScan(libraryID: libraryID)
        #expect(try await index.ingestProgressiveScanBatch(token: token, libraryID: libraryID, entries: [entries[0]]) == false)
        await index.abortProgressiveScan(token: token)
        var finishError: Error?
        do {
            _ = try await index.finishProgressiveScan(token: token, retainingCachesUnder: [])
        } catch {
            finishError = error
        }
        #expect(finishError is SearchIndexError)
        #expect(await index.fileCount(libraryID: libraryID) == 2)
    }

    @Test("Progressive subtree scans delete only missing rows inside the scanned scope")
    func progressiveSubtreeScopeIsolation() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libraryID = UUID()
        let scoped = FileEntry(path: "/Lib/A/Old.wav", displayParentPath: "Lib/A", libraryID: libraryID, libraryName: "Lib")
        let sibling = FileEntry(path: "/Lib/B/Kept.wav", displayParentPath: "Lib/B", libraryID: libraryID, libraryName: "Lib")
        try await index.syncLibrary(libraryID: libraryID, entries: [scoped, sibling])

        let token = try await index.beginProgressiveScan(libraryID: libraryID, directory: "/Lib/A")
        #expect(try await index.finishProgressiveScan(token: token, retainingCachesUnder: []) == true)
        #expect(try await index.search(query: SearchQuery("old"), activeLibraryIDs: [libraryID]).isEmpty)
        #expect(try await index.search(query: SearchQuery("kept"), activeLibraryIDs: [libraryID]).count == 1)
    }

    @Test("Unchanged progressive rescans retain analysis metadata and unchanged rows")
    func unchangedProgressiveRescanRetainsMetadata() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libraryID = UUID()
        let entries = [
            FileEntry(path: "/Lib/Kick.wav", displayParentPath: "Lib", libraryID: libraryID, libraryName: "Lib", fileSize: 1024, modificationTime: 100),
            FileEntry(path: "/Lib/Snare.wav", displayParentPath: "Lib", libraryID: libraryID, libraryName: "Lib", fileSize: 2048, modificationTime: 200)
        ]
        try await index.syncLibrary(libraryID: libraryID, entries: entries)
        try await index.upsertMetadata([FileMetadataRecord(path: entries[0].path, fileSize: 1024, mtime: 100, bpm: 128, bpmSource: .analyzed)])

        try await progressiveSync(index: index, libraryID: libraryID, entries: entries)
        #expect((await index.metadata(forPath: entries[0].path))?.bpm == 128)
        #expect(await index.fileCount(libraryID: libraryID) == 2)
    }

    @Test("Rows claimed by a nested library during a progressive parent scan are preserved")
    func progressiveFinishPreservesReassignedNestedRows() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let parentID = UUID()
        let childID = UUID()
        let parentEntry = FileEntry(path: "/Parent/Child/Kick.wav", displayParentPath: "Child", libraryID: parentID, libraryName: "Parent", fileSize: 1024, modificationTime: 100)
        let sibling = FileEntry(path: "/Parent/Other/Snare.wav", displayParentPath: "Other", libraryID: parentID, libraryName: "Parent", fileSize: 1024, modificationTime: 100)
        try await index.syncLibrary(libraryID: parentID, entries: [parentEntry, sibling])

        let token = try await index.beginProgressiveScan(libraryID: parentID)
        #expect(try await index.ingestProgressiveScanBatch(token: token, libraryID: parentID, entries: [sibling]) == false)

        let childEntry = FileEntry(path: parentEntry.path, displayParentPath: parentEntry.displayParentPath, libraryID: childID, libraryName: "Child", fileSize: parentEntry.fileSize, modificationTime: parentEntry.modificationTime)
        try await progressiveSync(index: index, libraryID: childID, entries: [childEntry], batchSize: 1)
        try await index.upsertMetadata([
            FileMetadataRecord(path: childEntry.path, fileSize: childEntry.fileSize, mtime: childEntry.modificationTime, duration: 0.25, bpm: 128, bpmSource: .analyzed, musicalAnalysisStatus: .done)
        ])

        _ = try await index.finishProgressiveScan(token: token, retainingCachesUnder: ["/Parent/Child"])
        #expect(await index.fileCount(libraryID: childID) == 1)
        #expect(await index.fileCount(libraryID: parentID) == 1)
        #expect((await index.metadata(forPath: childEntry.path))?.bpm == 128)
        #expect(try await index.search(query: SearchQuery("kick"), activeLibraryIDs: [childID]).count == 1)
    }

    @Test("Interleaved upserts are not deleted as unscanned leftovers")
    func progressiveFinishPreservesInterleavedUpsert() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libraryID = UUID()
        let original = FileEntry(path: "/Lib/Recreated.wav", displayParentPath: "Lib", libraryID: libraryID, libraryName: "Lib", fileSize: 1024, modificationTime: 100)
        try await index.syncLibrary(libraryID: libraryID, entries: [original])

        let token = try await index.beginProgressiveScan(libraryID: libraryID)
        let recreated = FileEntry(path: original.path, displayParentPath: original.displayParentPath, libraryID: libraryID, libraryName: original.libraryName, fileSize: 2048, modificationTime: 200)
        #expect(try await index.applyFileDeltas(libraryID: libraryID, upserts: [recreated], deletes: [], retainingCachesUnder: []))

        #expect(try await index.finishProgressiveScan(token: token, retainingCachesUnder: []) == false)
        #expect(await index.fileCount(libraryID: libraryID) == 1)
        let rows = try await index.search(query: SearchQuery("recreated"), activeLibraryIDs: [libraryID])
        #expect(rows.count == 1 && rows[0].fileSize == 2048)
    }

    @Test("Stale progressive batches cannot reclaim ownership after an interleaved parent upsert")
    func staleProgressiveBatchCannotReclaimOwnership() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let parentID = UUID()
        let childID = UUID()
        let childEntry = FileEntry(path: "/Parent/Child/Kick.wav", displayParentPath: "Child", libraryID: childID, libraryName: "Child", fileSize: 1024, modificationTime: 100)
        try await index.syncLibrary(libraryID: childID, entries: [childEntry])

        let childToken = try await index.beginProgressiveScan(libraryID: childID)
        let parentEntry = FileEntry(path: childEntry.path, displayParentPath: childEntry.displayParentPath, libraryID: parentID, libraryName: "Parent", fileSize: childEntry.fileSize, modificationTime: childEntry.modificationTime)
        #expect(try await index.applyFileDeltas(libraryID: parentID, upserts: [parentEntry], deletes: [], retainingCachesUnder: []))
        #expect(await index.fileCount(libraryID: parentID) == 1)

        #expect(try await index.ingestProgressiveScanBatch(token: childToken, libraryID: childID, entries: [childEntry]) == false)
        #expect(try await index.finishProgressiveScan(token: childToken, retainingCachesUnder: []) == false)
        try await index.removeLibrary(libraryID: childID, retainingCachesUnder: ["/Parent"])
        #expect(await index.fileCount(libraryID: parentID) == 1)
        #expect(await index.fileCount(libraryID: childID) == 0)
        #expect(try await index.search(query: SearchQuery("kick"), activeLibraryIDs: [parentID]).count == 1)
    }


    @Test("Stale progressive batches cannot resurrect externally deleted files")
    func staleProgressiveBatchCannotResurrectDeletion() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libraryID = UUID()
        let original = FileEntry(path: "/DeleteRace/Kick.wav", displayParentPath: "DeleteRace", libraryID: libraryID, libraryName: "Library", fileSize: 1024, modificationTime: 100)
        try await index.syncLibrary(libraryID: libraryID, entries: [original])
        let token = try await index.beginProgressiveScan(libraryID: libraryID)

        try await index.applyFileDeltas(libraryID: libraryID, upserts: [], deletes: [original.path], retainingCachesUnder: [])
        #expect(await index.fileCount(libraryID: libraryID) == 0)
        #expect(try await index.ingestProgressiveScanBatch(token: token, libraryID: libraryID, entries: [original]) == false)
        #expect(try await index.finishProgressiveScan(token: token, retainingCachesUnder: []) == false)
        #expect(await index.fileCount(libraryID: libraryID) == 0)
    }

    @Test("Removing a library aborts its active progressive scan")
    func removeLibraryAbortsProgressiveScan() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libraryID = UUID()
        let entry = FileEntry(path: "/Removed/Kick.wav", displayParentPath: "Removed", libraryID: libraryID, libraryName: "Library", fileSize: 1024, modificationTime: 100)
        try await index.syncLibrary(libraryID: libraryID, entries: [entry])
        let token = try await index.beginProgressiveScan(libraryID: libraryID)

        try await index.removeLibrary(libraryID: libraryID, retainingCachesUnder: [])
        do {
            _ = try await index.ingestProgressiveScanBatch(token: token, libraryID: libraryID, entries: [entry])
            Issue.record("Expected removed library scan token to be invalid")
        } catch {}
        #expect(await index.fileCount(libraryID: libraryID) == 0)
    }

    @Test("Changed progressive rows are queued for analysis again")
    func changedProgressiveRescanQueuesReanalysis() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libraryID = UUID()
        let original = FileEntry(path: "/Lib/Kick.wav", displayParentPath: "Lib", libraryID: libraryID, libraryName: "Lib", fileSize: 1024, modificationTime: 100)
        try await index.syncLibrary(libraryID: libraryID, entries: [original])
        try await index.upsertMetadata([
            FileMetadataRecord(path: original.path, fileSize: 1024, mtime: 100, duration: 0.25, bpm: 128, bpmSource: .analyzed, musicalAnalysisStatus: .done)
        ])
        #expect(await index.analysisProgressSummary(activeLibraryIDs: [libraryID]).metadataIndexedCount == 1)

        let changed = FileEntry(path: original.path, displayParentPath: original.displayParentPath, libraryID: libraryID, libraryName: original.libraryName, fileSize: 2048, modificationTime: 200)
        try await progressiveSync(index: index, libraryID: libraryID, entries: [changed], batchSize: 1)
        #expect(await index.analysisProgressSummary(activeLibraryIDs: [libraryID]).metadataIndexedCount == 0)
    }

    @Test("Concurrent progressive scans in one connection remain isolated by token")
    func concurrentProgressiveTokensAreIsolated() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let firstLibrary = UUID()
        let secondLibrary = UUID()
        let first = FileEntry(path: "/First/A.wav", displayParentPath: "First", libraryID: firstLibrary, libraryName: "First")
        let second = FileEntry(path: "/Second/B.wav", displayParentPath: "Second", libraryID: secondLibrary, libraryName: "Second")
        let firstToken = try await index.beginProgressiveScan(libraryID: firstLibrary)
        let secondToken = try await index.beginProgressiveScan(libraryID: secondLibrary)

        #expect(try await index.ingestProgressiveScanBatch(token: firstToken, libraryID: firstLibrary, entries: [first]) == true)
        #expect(try await index.ingestProgressiveScanBatch(token: secondToken, libraryID: secondLibrary, entries: [second]) == true)
        #expect(await index.fileCount(libraryID: firstLibrary) == 1)
        #expect(await index.fileCount(libraryID: secondLibrary) == 1)
        #expect(try await index.finishProgressiveScan(token: firstToken, retainingCachesUnder: []) == true)
        #expect(await index.fileCount(libraryID: firstLibrary) == 1)
        #expect(await index.fileCount(libraryID: secondLibrary) == 1)
        #expect(try await index.finishProgressiveScan(token: secondToken, retainingCachesUnder: []) == true)
        #expect(await index.fileCount(libraryID: secondLibrary) == 1)
    }

    @Test("Filesystem scan emits bounded batches and the progressive index matches final tree state")
    func filesystemProgressiveScanEndToEnd() async throws {
        let root = try makeTempDir("glint-progressive-scan")
        defer { try? fm.removeItem(at: root) }
        let libraryRoot = try makeLinkedSamples(root: root, count: 1537)
        let library = LibraryFolder(path: libraryRoot.path)
        let recorder = BatchRecorder()
        let index = try SQLiteSearchIndex(inMemory: true)
        let token = try await index.beginProgressiveScan(libraryID: library.id)

        let scanned = try await DirectoryScanner.scanCompleteTreeBatches(
            rootPath: library.path, library: library, excluding: [], progress: nil, batchSize: 512
        ) { batch in
            _ = try await index.ingestProgressiveScanBatch(token: token, libraryID: library.id, entries: batch)
            recorder.append(batch.count)
        }
        _ = try await index.finishProgressiveScan(token: token, retainingCachesUnder: [])

        #expect(scanned == 1537)
        let batchSizes = recorder.snapshot().sizes
        #expect(batchSizes.reduce(0, +) == 1537)
        #expect(batchSizes.allSatisfy { $0 > 0 && $0 <= 2048 })
        #expect(await index.fileCount(libraryID: library.id) == 1537)
        #expect(try await index.search(query: SearchQuery("sample_00000"), activeLibraryIDs: [library.id]).count == 1)

        try fm.removeItem(at: libraryRoot.appendingPathComponent("sample_00000.wav"))
        let secondToken = try await index.beginProgressiveScan(libraryID: library.id)
        _ = try await DirectoryScanner.scanCompleteTreeBatches(
            rootPath: library.path, library: library, excluding: [], progress: nil, batchSize: 512
        ) { batch in
            _ = try await index.ingestProgressiveScanBatch(token: secondToken, libraryID: library.id, entries: batch)
        }
        #expect(try await index.finishProgressiveScan(token: secondToken, retainingCachesUnder: []) == true)
        #expect(await index.fileCount(libraryID: library.id) == 1536)
        #expect(try await index.search(query: SearchQuery("sample_00000"), activeLibraryIDs: [library.id]).isEmpty)
    }

    @Test("Consumer failure aborts the producer scan without deadlock")
    func consumerFailureAbortsScan() async throws {
        struct ProbeFailure: Error {}
        let root = try makeTempDir("glint-progressive-failure")
        defer { try? fm.removeItem(at: root) }
        let libraryRoot = try makeLinkedSamples(root: root, count: 2048)
        let library = LibraryFolder(path: libraryRoot.path)

        var scanError: Error?
        do {
            _ = try await DirectoryScanner.scanCompleteTreeBatches(
                rootPath: library.path, library: library, excluding: [], progress: nil,
                batchSize: 256, steadyBatchSize: 4096
            ) { _ in
                throw ProbeFailure()
            }
        } catch {
            scanError = error
        }
        #expect(scanError is ProbeFailure)
    }

    @Test("Cancelling a piped filesystem scan stops promptly without deadlock")
    func cancellingPipedScanStops() async throws {
        let root = try makeTempDir("glint-progressive-cancel")
        defer { try? fm.removeItem(at: root) }
        let libraryRoot = try makeLinkedSamples(root: root, count: 4096)
        let library = LibraryFolder(path: libraryRoot.path)
        let recorder = BatchRecorder()

        let scanTask = Task {
            try await DirectoryScanner.scanCompleteTreeBatches(
                rootPath: library.path, library: library, excluding: [], progress: nil,
                batchSize: 256, steadyBatchSize: 4096
            ) { batch in
                recorder.recordFirstCommit()
                if batch.count == 256 {
                    try? await Task.sleep(nanoseconds: 80_000_000)
                }
            }
        }

        let waitStart = CFAbsoluteTimeGetCurrent()
        while recorder.snapshot().firstCommit == nil, CFAbsoluteTimeGetCurrent() - waitStart < 2 {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(recorder.snapshot().firstCommit != nil)
        scanTask.cancel()

        var scanError: Error?
        do {
            _ = try await scanTask.value
        } catch {
            scanError = error
        }
        #expect(scanError is CancellationError)
    }

    @Test("Benchmark: progressive complete-scan first visibility and total indexing time")
    func progressiveIndexingBenchmark() async throws {
        let root = try makeTempDir("glint-progressive-bench")
        defer { try? fm.removeItem(at: root) }
        let fileCount = Int(ProcessInfo.processInfo.environment["GLINT_PROGRESSIVE_BENCH_COUNT"] ?? "") ?? 4096
        precondition(fileCount > 0)
        let libraryRoot = try makeLinkedSamples(root: root, count: fileCount)
        let library = LibraryFolder(path: libraryRoot.path)
        let batchSize = 256

        func baseline() async throws -> Double {
            let dbURL = root.appendingPathComponent("bench-base-\(UUID().uuidString).sqlite")
            defer { for suffix in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: dbURL.path + suffix) } }
            let index = try SQLiteSearchIndex(databaseURL: dbURL)
            let start = CFAbsoluteTimeGetCurrent()
            let entries = try await DirectoryScanner.scanCompleteTree(rootPath: library.path, library: library, excluding: [], progress: nil)
            try await index.syncLibrary(libraryID: library.id, entries: entries)
            return CFAbsoluteTimeGetCurrent() - start
        }

        func progressive() async throws -> (first: Double, total: Double, commits: Int, maxCommit: Double) {
            let dbURL = root.appendingPathComponent("bench-prog-\(UUID().uuidString).sqlite")
            defer { for suffix in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: dbURL.path + suffix) } }
            let index = try SQLiteSearchIndex(databaseURL: dbURL)
            let start = CFAbsoluteTimeGetCurrent()
            let recorder = BatchRecorder()
            let token = try await index.beginProgressiveScan(libraryID: library.id)
            _ = try await DirectoryScanner.scanCompleteTreeBatches(
                rootPath: library.path, library: library, excluding: [], progress: nil, batchSize: batchSize, steadyBatchSize: 2048
            ) { batch in
                let commitStart = CFAbsoluteTimeGetCurrent()
                _ = try await index.ingestProgressiveScanBatch(token: token, libraryID: library.id, entries: batch)
                recorder.recordCommit(duration: CFAbsoluteTimeGetCurrent() - commitStart)
            }
            _ = try await index.finishProgressiveScan(token: token, retainingCachesUnder: [])
            let total = CFAbsoluteTimeGetCurrent() - start
            let commits = recorder.commitSnapshot()
            guard let first = recorder.snapshot().firstCommit else { throw SearchIndexError.invalidProgressiveScan }
            return (first - start, total, commits.count, commits.maxDuration ?? 0)
        }

        var baselineTotals: [Double] = []
        var progressiveFirsts: [Double] = []
        var progressiveTotals: [Double] = []
        var progressiveMaxCommits: [Double] = []
        var progressiveCommitCounts: [Int] = []
        for round in 0..<6 {
            if round.isMultiple(of: 2) {
                baselineTotals.append(try await baseline())
                let progressiveResult = try await progressive()
                progressiveFirsts.append(progressiveResult.first)
                progressiveTotals.append(progressiveResult.total)
                progressiveMaxCommits.append(progressiveResult.maxCommit)
                progressiveCommitCounts.append(progressiveResult.commits)
            } else {
                let progressiveResult = try await progressive()
                progressiveFirsts.append(progressiveResult.first)
                progressiveTotals.append(progressiveResult.total)
                progressiveMaxCommits.append(progressiveResult.maxCommit)
                progressiveCommitCounts.append(progressiveResult.commits)
                baselineTotals.append(try await baseline())
            }
        }
        baselineTotals.sort(); progressiveFirsts.sort(); progressiveTotals.sort(); progressiveMaxCommits.sort()
        let baseMedian = baselineTotals[baselineTotals.count / 2]
        let firstMedian = progressiveFirsts[progressiveFirsts.count / 2]
        let totalMedian = progressiveTotals[progressiveTotals.count / 2]
        let maxCommitMedian = progressiveMaxCommits[progressiveMaxCommits.count / 2]
        let commitCounts = progressiveCommitCounts.map(String.init).joined(separator: ",")
        print(String(format: "[BENCH] \(fileCount)-file file-backed progressive first-visible=%.1f ms, total=%.1f ms, max-commit=%.1f ms, commits=[%@]; monolithic first-visible=total=%.1f ms", firstMedian * 1000, totalMedian * 1000, maxCommitMedian * 1000, commitCounts, baseMedian * 1000))
        #expect(firstMedian < baseMedian * 0.5)
        #expect(totalMedian < baseMedian * 1.5)
    }
}
