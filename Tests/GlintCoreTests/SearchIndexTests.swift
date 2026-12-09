import Testing
import Foundation
@testable import GlintCore

@Suite("SQLite FTS5 Search Semantics & Performance Tests")
struct SearchIndexTests {
    @Test("Multi-keyword AND search matches prompt specification examples")
    func promptSearchSemantics() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()

        let entries = [
            FileEntry(path: "/Samples/Modern Kick 01.wav", displayParentPath: "Samples", libraryID: libID, libraryName: "Samples"),
            FileEntry(path: "/Samples/Kick Modern 02.wav", displayParentPath: "Samples", libraryID: libID, libraryName: "Samples"),
            FileEntry(path: "/Samples/Modern Drums/Kick 03.wav", displayParentPath: "Samples/Modern Drums", libraryID: libID, libraryName: "Samples"),
            FileEntry(path: "/Samples/Modern Drums/Snare 01.wav", displayParentPath: "Samples/Modern Drums", libraryID: libID, libraryName: "Samples"),
            FileEntry(path: "/Samples/Vintage/Kick 04.wav", displayParentPath: "Samples/Vintage", libraryID: libID, libraryName: "Samples")
        ]
        try await index.syncLibrary(libraryID: libID, entries: entries)

        let results = try await index.search(query: SearchQuery("modern kick"), activeLibraryIDs: [libID])
        let names = Set(results.map(\.name))

        #expect(names == Set(["Modern Kick 01.wav", "Kick Modern 02.wav", "Kick 03.wav"]))
        #expect(!names.contains("Snare 01.wav"))
        #expect(!names.contains("Kick 04.wav"))

        // Order-independent & case-insensitive check
        let reversed = try await index.search(query: SearchQuery("KICK   MODERN"), activeLibraryIDs: [libID])
        #expect(Set(reversed.map(\.name)) == names)

        // Substring (infix) check
        let infix = try await index.search(query: SearchQuery("ick 03"), activeLibraryIDs: [libID])
        #expect(infix.map(\.name) == ["Kick 03.wav"])

        // Short 1-2 char tokens check (non-trigram fallback)
        let shortTok = try await index.search(query: SearchQuery("01"), activeLibraryIDs: [libID])
        #expect(Set(shortTok.map(\.name)) == Set(["Modern Kick 01.wav", "Snare 01.wav"]))
    }

    @Test("Special punctuation in search query never breaks FTS5 syntax")
    func specialCharactersSafety() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()
        let entry = FileEntry(
            path: "/Samples/TR-808 Kick (Dry) \"Punch\" C#1.wav",
            displayParentPath: "Samples",
            libraryID: libID,
            libraryName: "Samples"
        )
        try await index.syncLibrary(libraryID: libID, entries: [entry])

        let r1 = try await index.search(query: SearchQuery("TR-808 (dry)"), activeLibraryIDs: [libID])
        #expect(r1.count == 1)
        let r2 = try await index.search(query: SearchQuery("\"punch\" c#1"), activeLibraryIDs: [libID])
        #expect(r2.count == 1)
    }

    @Test("Current folder prefix scope isolates sibling folders cleanly")
    func folderPrefixScopeIsolation() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()
        let entries = [
            FileEntry(path: "/Samples/Drums/Kick 01.wav", displayParentPath: "Samples/Drums", libraryID: libID, libraryName: "Samples"),
            FileEntry(path: "/Samples/Drums/Sub/Kick 02.wav", displayParentPath: "Samples/Drums/Sub", libraryID: libID, libraryName: "Samples"),
            FileEntry(path: "/Samples/Drums2/Kick 03.wav", displayParentPath: "Samples/Drums2", libraryID: libID, libraryName: "Samples")
        ]
        try await index.syncLibrary(libraryID: libID, entries: entries)

        let scoped = try await index.search(query: SearchQuery("kick"), activeLibraryIDs: [libID], folderPrefix: "/Samples/Drums")
        #expect(Set(scoped.map(\.name)) == Set(["Kick 01.wav", "Kick 02.wav"]))
    }

    @Test("Offline library rows are preserved in SQLite yet hidden from search until reconnected")
    func offlineLibraryFiltering() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let internalLib = UUID()
        let ssdLib = UUID()

        try await index.syncLibrary(libraryID: internalLib, entries: [
            FileEntry(path: "/Internal/Kick A.wav", displayParentPath: "Internal", libraryID: internalLib, libraryName: "Internal")
        ])
        try await index.syncLibrary(libraryID: ssdLib, entries: [
            FileEntry(path: "/Volumes/SSD/Kick B.wav", displayParentPath: "SSD", libraryID: ssdLib, libraryName: "SSD")
        ])

        // SSD offline -> only internal results
        let onlineOnly = try await index.search(query: SearchQuery("kick"), activeLibraryIDs: [internalLib])
        #expect(onlineOnly.map(\.name) == ["Kick A.wav"])

        // SSD back online -> both results immediately without re-indexing!
        let bothOnline = try await index.search(query: SearchQuery("kick"), activeLibraryIDs: [internalLib, ssdLib])
        #expect(Set(bothOnline.map(\.name)) == Set(["Kick A.wav", "Kick B.wav"]))
    }

    @Test("Incremental subtree sync updates added, renamed, and deleted files accurately")
    func incrementalSubtreeSync() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()
        try await index.syncLibrary(libraryID: libID, entries: [
            FileEntry(path: "/Lib/Kicks/Kick 01.wav", displayParentPath: "Lib/Kicks", libraryID: libID, libraryName: "Lib"),
            FileEntry(path: "/Lib/Snares/Snare 01.wav", displayParentPath: "Lib/Snares", libraryID: libID, libraryName: "Lib")
        ])

        // Replace only /Lib/Kicks subtree
        try await index.syncSubtree(libraryID: libID, directoryPath: "/Lib/Kicks", entries: [
            FileEntry(path: "/Lib/Kicks/Kick 99.wav", displayParentPath: "Lib/Kicks", libraryID: libID, libraryName: "Lib")
        ])

        let kicks = try await index.search(query: SearchQuery("kick"), activeLibraryIDs: [libID])
        #expect(kicks.map(\.name) == ["Kick 99.wav"])

        // Unrelated subtree untouched
        let snares = try await index.search(query: SearchQuery("snare"), activeLibraryIDs: [libID])
        #expect(snares.map(\.name) == ["Snare 01.wav"])
    }

    @Test("Benchmark: 20,000 indexed samples search latency")
    func largeLibrarySearchBenchmark() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()

        let genres = ["Modern", "Vintage", "Techno", "House", "DnB", "Trap", "LoFi", "Cinematic", "Analog", "Modular"]
        let types = ["Kick", "Snare", "Hat", "Clap", "Bass", "Lead", "Pad", "Arp", "FX", "Vocal"]
        let exts = ["wav", "wav", "wav", "flac", "aiff", "mid", "sfz", "vstpreset"]

        var entries: [FileEntry] = []
        entries.reserveCapacity(20_000)
        for i in 0..<20_000 {
            let g = genres[i % genres.count]
            let t = types[(i / 10) % types.count]
            let ext = exts[i % exts.count]
            let pack = "Pack_\(i / 500)"
            let path = "/Samples/\(pack)/\(g) \(t)s/\(g)_\(t)_\(String(format: "%04d", i)).\(ext)"
            let displayParent = "Samples/\(pack)/\(g) \(t)s"
            entries.append(FileEntry(path: path, displayParentPath: displayParent, libraryID: libID, libraryName: "Samples", fileSize: 120_000))
        }

        let tIndex0 = CFAbsoluteTimeGetCurrent()
        try await index.syncLibrary(libraryID: libID, entries: entries)
        let indexMs = (CFAbsoluteTimeGetCurrent() - tIndex0) * 1000.0

        let tQuery0 = CFAbsoluteTimeGetCurrent()
        let hits = try await index.search(query: SearchQuery("modern kick 05"), activeLibraryIDs: [libID])
        let queryMs = (CFAbsoluteTimeGetCurrent() - tQuery0) * 1000.0

        print(String(format: "[BENCH] 20,000-file SQLite FTS5 index=%.1f ms, query('modern kick 05')=%.2f ms (%d hits)", indexMs, queryMs, hits.count))
        #expect(!hits.isEmpty)
        #expect(hits.allSatisfy { $0.path.lowercased().contains("modern") && $0.path.lowercased().contains("kick") && $0.path.lowercased().contains("05") })
        #expect(queryMs < 250.0)
    }

    @Test("Incremental syncLibrary skips unchanged rows without rewriting FTS5 and applies minimal deltas")
    func incrementalSyncLibraryNoOpAndDelta() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()
        let initialEntries = [
            FileEntry(path: "/Lib/Drums/Kick_01.wav", displayParentPath: "Lib/Drums", libraryID: libID, libraryName: "Lib", fileSize: 1024, modificationTime: 100.0),
            FileEntry(path: "/Lib/Drums/Snare_01.wav", displayParentPath: "Lib/Drums", libraryID: libID, libraryName: "Lib", fileSize: 2048, modificationTime: 200.0)
        ]

        let firstChanged = try await index.syncLibrary(libraryID: libID, entries: initialEntries)
        #expect(firstChanged == true)

        // Attach metadata cache to verify unchanged sync preserves it
        let meta = FileMetadataRecord(path: "/Lib/Drums/Kick_01.wav", fileSize: 1024, mtime: 100.0, bpm: 128, bpmSource: .analyzed)
        try await index.upsertMetadata([meta])

        // Re-sync identical list -> zero SQLite writes, returns false!
        let unchangedRescan = try await index.syncLibrary(libraryID: libID, entries: initialEntries)
        #expect(unchangedRescan == false)
        let keptMeta = await index.metadata(forPath: "/Lib/Drums/Kick_01.wav")
        #expect(keptMeta?.bpm == 128)

        // Apply delta: delete Snare_01, add Hat_01 -> returns true, keeps Kick_01 cache, prunes Snare_01!
        let deltaEntries = [
            initialEntries[0],
            FileEntry(path: "/Lib/Drums/Hat_01.wav", displayParentPath: "Lib/Drums", libraryID: libID, libraryName: "Lib", fileSize: 512, modificationTime: 300.0)
        ]
        let deltaChanged = try await index.syncLibrary(libraryID: libID, entries: deltaEntries)
        #expect(deltaChanged == true)
        #expect(await index.fileCount(libraryID: libID) == 2)
        #expect(try await index.search(query: SearchQuery("snare"), activeLibraryIDs: [libID]).isEmpty)
        #expect(try await index.search(query: SearchQuery("hat"), activeLibraryIDs: [libID]).count == 1)
        #expect((await index.metadata(forPath: "/Lib/Drums/Kick_01.wav"))?.bpm == 128)
    }
}
