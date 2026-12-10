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

    @Test("Unicode compatibility, canonical composition, and diacritic variants find the same sample")
    func unicodeFoldingSearchSemantics() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()
        let entries = [
            FileEntry(path: "/Samples/Café Noir.wav", displayParentPath: "Samples", libraryID: libID, libraryName: "Samples"),
            FileEntry(path: "/Samples/Cafe\u{0301} Decomposed.wav", displayParentPath: "Samples", libraryID: libID, libraryName: "Samples"),
            FileEntry(path: "/Samples/Cafe Plain.wav", displayParentPath: "Samples", libraryID: libID, libraryName: "Samples"),
            FileEntry(path: "/Samples/ＫＩＣＫ ①.wav", displayParentPath: "Samples", libraryID: libID, libraryName: "Samples"),
            FileEntry(path: "/Samples/ｷｯｸ Snare.wav", displayParentPath: "Samples", libraryID: libID, libraryName: "Samples"),
            FileEntry(path: "/Samples/Straße Bass.wav", displayParentPath: "Samples", libraryID: libID, libraryName: "Samples"),
            FileEntry(path: "/Samples/ガード Synth.wav", displayParentPath: "Samples", libraryID: libID, libraryName: "Samples"),
            FileEntry(path: "/Samples/ｶﾞｰﾄﾞ Pad.wav", displayParentPath: "Samples", libraryID: libID, libraryName: "Samples"),
            FileEntry(path: "/Samples/A´B Hit.wav", displayParentPath: "Samples", libraryID: libID, libraryName: "Samples")
        ]
        try await index.syncLibrary(libraryID: libID, entries: entries)

        func names(_ raw: String) async throws -> Set<String> {
            Set(try await index.search(query: SearchQuery(raw), activeLibraryIDs: [libID]).map(\.name))
        }

        let cafeNames: Set<String> = ["Café Noir.wav", "Cafe\u{0301} Decomposed.wav", "Cafe Plain.wav"]
        #expect(try await names("cafe") == cafeNames)
        #expect(try await names("café") == cafeNames)
        #expect(try await names("cafe\u{0301}") == cafeNames)

        #expect(try await names("kick") == ["ＫＩＣＫ ①.wav"])
        #expect(try await names("ＫＩＣＫ") == ["ＫＩＣＫ ①.wav"])
        #expect(try await names("kick 1") == ["ＫＩＣＫ ①.wav"])

        #expect(try await names("キック") == ["ｷｯｸ Snare.wav"])
        #expect(try await names("ｷｯｸ") == ["ｷｯｸ Snare.wav"])
        #expect(try await names("strasse") == ["Straße Bass.wav"])
        #expect(try await names("straße") == ["Straße Bass.wav"])

        // Japanese voicing marks are phonemic, not optional accents. Half-width voiced
        // katakana must still recompose to the same precomposed full-width spelling.
        let guardNames: Set<String> = ["ガード Synth.wav", "ｶﾞｰﾄﾞ Pad.wav"]
        #expect(try await names("ガード") == guardNames)
        #expect(try await names("ｶﾞｰﾄﾞ") == guardNames)
        #expect(try await names("カード").isEmpty)

        // A standalone spacing accent folds to whitespace in Unicode compatibility form;
        // it must not become a whitespace keyword matching every spaced file name.
        #expect(SearchQuery("´").positiveTokens == ["´"])
        #expect(try await names("´").isEmpty)
        #expect(try await names("a´b") == ["A´B Hit.wav"])

        // Exclusion uses the same folded matching semantics.
        #expect(try await names("noir -cafe").isEmpty)

        // The streaming/unregistered-file fallback uses the identical normalization path.
        let unregistered = entries[0]
        #expect(SearchQuery("cafe").matches(entry: unregistered))
        #expect(SearchQuery("café").matches(entry: unregistered))

        #expect(SearchQuery.normalizeSearchText("ＫＩＣＫ ①") == "kick 1")
        #expect(SearchQuery.normalizeSearchText("ｷｯｸ") == "キック")
        #expect(SearchQuery.normalizeSearchText("Cafe\u{0301}") == "cafe")
    }

    @Test("Real APFS unregistered-folder scans use the same Unicode folding semantics")
    func unicodeFoldingUnregisteredFilesystemScan() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("glint-unicode-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["Cafe\u{0301} ＫＩＣＫ ①.wav", "ｶﾞｰﾄﾞ Pad.wav"] {
            #expect(FileManager.default.createFile(atPath: root.appendingPathComponent(name).path, contents: Data()))
        }

        func scan(_ raw: String) -> [String] {
            var matches: [String] = []
            DirectoryScanner.searchUnregisteredFolder(rootPath: root.path, query: SearchQuery(raw)) { matches.append($0.name) }
            return matches
        }

        #expect(scan("cafe kick 1") == ["Cafe\u{0301} ＫＩＣＫ ①.wav"])
        #expect(scan("café ｋｉｃｋ") == ["Cafe\u{0301} ＫＩＣＫ ①.wav"])
        #expect(scan("ガード") == ["ｶﾞｰﾄﾞ Pad.wav"])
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
