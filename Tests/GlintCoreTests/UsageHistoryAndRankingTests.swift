import Testing
import Foundation
@testable import GlintCore

@Suite("Usage History Recording & Usage-Frequency Search Ranking Tests")
struct UsageHistoryAndRankingTests {
    @Test("Usage history records accepted drops, deduplicates per drop, tracks recency, and supports remove/clear")
    func usageHistoryLifecycle() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_usage_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileA = dir.appendingPathComponent("Kick A.wav")
        let fileB = dir.appendingPathComponent("Snare B.wav")
        try Data("a".utf8).write(to: fileA)
        try Data("b".utf8).write(to: fileB)

        let entryA = FileEntry(path: fileA.path, displayParentPath: "Drums", fileSize: 100)
        let entryB = FileEntry(path: fileB.path, displayParentPath: "Drums", fileSize: 100)

        let index = try SQLiteSearchIndex(inMemory: true)

        // First accepted drop of A at t=1000 (duplicate in same batch counts once)
        try await index.recordDropUsage(entries: [entryA, entryA], at: 1000)
        #expect(await index.usageStats(forPath: entryA.path)?.useCount == 1)
        #expect(await index.usageStats(forPath: entryA.path)?.firstUsedAt == 1000)

        // Second drop of B at t=2000, third drop of A at t=3000
        try await index.recordDropUsage(entries: [entryB], at: 2000)
        try await index.recordDropUsage(entries: [entryA], at: 3000)

        let statsA = try #require(await index.usageStats(forPath: entryA.path))
        #expect(statsA.useCount == 2)
        #expect(statsA.firstUsedAt == 1000)
        #expect(statsA.lastUsedAt == 3000)

        // Recently Used list ordered by lastUsedAt DESC: A (3000) then B (2000)
        let recent = await index.recentlyUsedEntries(limit: 20)
        #expect(recent.map(\.entry.name) == ["Kick A.wav", "Snare B.wav"])
        #expect(recent.allSatisfy { $0.isAvailableOnDisk })

        // Delete B from disk -> history still reports cleanly with isAvailableOnDisk == false
        try FileManager.default.removeItem(at: fileB)
        let recentAfterDelete = await index.recentlyUsedEntries(limit: 20)
        #expect(recentAfterDelete.first(where: { $0.entry.name == "Snare B.wav" })?.isAvailableOnDisk == false)

        // Remove single entry & clear all
        try await index.removeUsageHistory(path: entryB.path)
        #expect(await index.usageHistoryCount() == 1)
        try await index.clearUsageHistory()
        #expect(await index.usageHistoryCount() == 0)
    }

    @Test("Search ranking reflects frequency & recency while keeping explicit query relevance dominant")
    func relevanceDominantUsageRanking() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()
        let now: TimeInterval = 1_750_000_000

        let entries = [
            // Prefix filename match, NEVER used
            FileEntry(path: "/Lib/Drums/Kick 01.wav", displayParentPath: "Lib/Drums", libraryID: libID, libraryName: "Lib"),
            // Mid-filename match, used 8x today
            FileEntry(path: "/Lib/Drums/Deep Kick 02.wav", displayParentPath: "Lib/Drums", libraryID: libID, libraryName: "Lib"),
            // Mid-filename match, never used
            FileEntry(path: "/Lib/Drums/Deep Kick 03.wav", displayParentPath: "Lib/Drums", libraryID: libID, libraryName: "Lib"),
            // Mid-filename match, used 20x 180 days ago (stale)
            FileEntry(path: "/Lib/Drums/Deep Kick 04.wav", displayParentPath: "Lib/Drums", libraryID: libID, libraryName: "Lib"),
            // Parent-path-only match ("Kick" only in folder name!), heavily used 50x today
            FileEntry(path: "/Lib/Kick Folder/Snare 99.wav", displayParentPath: "Lib/Kick Folder", libraryID: libID, libraryName: "Lib")
        ]
        try await index.syncLibrary(libraryID: libID, entries: entries)

        // Record heavy usage on path-only match (50 drops today)
        for i in 0..<50 {
            try await index.recordDropUsage(entries: [entries[4]], at: now - Double(i) * 60)
        }
        // Record recent frequent usage on Deep Kick 02 (8 drops today)
        for i in 0..<8 {
            try await index.recordDropUsage(entries: [entries[1]], at: now - Double(i) * 60)
        }
        // Record ancient usage on Deep Kick 04 (20 drops 180 days ago)
        let sixMonthsAgo = now - 180 * 86_400
        for i in 0..<20 {
            try await index.recordDropUsage(entries: [entries[3]], at: sixMonthsAgo - Double(i) * 60)
        }

        let results = try await index.search(query: SearchQuery("kick"), activeLibraryIDs: [libID], now: now)
        let names = results.map(\.name)

        // 1. Exact prefix filename match ("Kick 01.wav", unused) MUST STILL beat heavily-used path-only match ("Snare 99.wav")
        //    AND must stay ahead of mid-filename matches (prefix bonus +50 > max usage boost +28!)
        #expect(names.first == "Kick 01.wav")
        #expect(names.last == "Snare 99.wav")

        // 2. Among identical-relevance "Deep Kick XX" files:
        //    Recent frequent (02) > Ancient frequent (04) > Unused (03)
        let deepNames = names.filter { $0.hasPrefix("Deep Kick") }
        #expect(deepNames == ["Deep Kick 02.wav", "Deep Kick 04.wav", "Deep Kick 03.wav"])

        // 3. Usage boost is strictly bounded (<= 28.0) even at extreme usage counts
        let extremeBoost = SearchQuery.usageBoost(for: FileUsageStats(path: "/x.wav", useCount: 10_000, lastUsedAt: now, firstUsedAt: now), now: now)
        #expect(extremeBoost <= 28.01 && extremeBoost > 27.0)
    }

    @Test("Normal folder browsing order is never altered by usage history")
    func normalFolderOrderUnaffectedByUsage() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_order_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let aURL = dir.appendingPathComponent("Alpha.wav")
        let zURL = dir.appendingPathComponent("Zeta.wav")
        try Data("a".utf8).write(to: aURL)
        try Data("z".utf8).write(to: zURL)

        let settings = SettingsStore(storageURL: dir.appendingPathComponent("settings.json"))
        let index = try SQLiteSearchIndex(inMemory: true)
        let manager = LibraryManager(settingsStore: settings, searchIndex: index)

        // Heavily drop Zeta.wav
        for i in 0..<10 {
            try await index.recordDropUsage(entries: [FileEntry(path: zURL.path)], at: 1000 + Double(i))
        }

        let listing = await manager.listDirectoryWithMetadata(at: dir.path)
        #expect(listing.files.map(\.name) == ["Alpha.wav", "Zeta.wav"])
    }
}
