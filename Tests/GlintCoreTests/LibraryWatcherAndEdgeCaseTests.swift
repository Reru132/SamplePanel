import Testing
import Foundation
@testable import GlintCore

@Suite("LibraryManager, FSEvents Live Sync & Edge-Case Tests")
struct LibraryWatcherAndEdgeCaseTests {
    @Test("Registers library, indexes files, and reflects live FSEvents additions & deletions")
    func liveFSEventsSync() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("glint_fs_\(UUID().uuidString)")
        let libDir = root.appendingPathComponent("MyPack")
        let drumsDir = libDir.appendingPathComponent("Modern Drums")
        try FileManager.default.createDirectory(at: drumsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let initialFile = drumsDir.appendingPathComponent("Kick 01.wav")
        try Data("RIFF".utf8).write(to: initialFile)

        let settingsStore = SettingsStore(storageURL: root.appendingPathComponent("settings.json"))
        let index = try SQLiteSearchIndex(databaseURL: root.appendingPathComponent("index.sqlite"))
        let manager = LibraryManager(settingsStore: settingsStore, searchIndex: index)
        manager.startMonitoring()
        defer { manager.stopMonitoring() }

        let lib = try #require(manager.registerLibrary(at: libDir.path))

        // Wait for initial async index
        var initialHits: [FileEntry] = []
        for _ in 0..<40 {
            initialHits = await manager.search(query: "modern kick", scope: .allLibraries, currentFolderPath: nil)
            if !initialHits.isEmpty { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(initialHits.map(\.name) == ["Kick 01.wav"])
        #expect(initialHits.first?.libraryID == lib.id)

        // Add a new file on disk -> FSEvents detects & updates SQLite index automatically
        let addedFile = drumsDir.appendingPathComponent("Kick 02 Added.wav")
        try Data("RIFF".utf8).write(to: addedFile)

        var addedHits: [FileEntry] = []
        for _ in 0..<50 {
            addedHits = await manager.search(query: "kick 02 added", scope: .allLibraries, currentFolderPath: nil)
            if !addedHits.isEmpty { break }
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        #expect(addedHits.map(\.name) == ["Kick 02 Added.wav"])

        // Delete the file on disk -> FSEvents removes it from SQLite index automatically
        try FileManager.default.removeItem(at: addedFile)
        var afterDelete: [FileEntry] = addedHits
        for _ in 0..<50 {
            afterDelete = await manager.search(query: "kick 02 added", scope: .allLibraries, currentFolderPath: nil)
            if afterDelete.isEmpty { break }
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        #expect(afterDelete.isEmpty)
    }

    @Test("Browses and searches unregistered folders and gracefully handles missing/disconnected folders")
    func unregisteredFolderAndDisconnectedHandling() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("glint_unreg_\(UUID().uuidString)")
        let sub = root.appendingPathComponent("Acoustic Kits")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("x".utf8).write(to: sub.appendingPathComponent("Warm Snare.aiff"))
        try Data("x".utf8).write(to: sub.appendingPathComponent("Bright Hat.mid"))
        try Data("x".utf8).write(to: sub.appendingPathComponent("Synth.vstpreset"))

        let settingsStore = SettingsStore(storageURL: root.appendingPathComponent("settings.json"))
        let index = try SQLiteSearchIndex(inMemory: true)
        let manager = LibraryManager(settingsStore: settingsStore, searchIndex: index)

        // Browse unregistered folder
        let listing = manager.listDirectory(at: sub.path)
        #expect(listing.errorMessage == nil)
        #expect(listing.files.count == 3)
        #expect(listing.files.first(where: { $0.name == "Warm Snare.aiff" })?.category == .audio)
        #expect(listing.files.first(where: { $0.name == "Bright Hat.mid" })?.category == .midi)
        #expect(listing.files.first(where: { $0.name == "Synth.vstpreset" })?.category == .preset)

        // Search inside unregistered folder
        let unregResults = await manager.search(query: "acoustic snare", scope: .currentFolder, currentFolderPath: root.path)
        #expect(unregResults.map(\.name) == ["Warm Snare.aiff"])

        let warm = try #require(listing.files.first { $0.name == "Warm Snare.aiff" })
        try Data("x".utf8).write(to: sub.appendingPathComponent("Wet Snare.aiff"))
        try await index.upsertMetadata([FileMetadataRecord(path: warm.path, fileSize: warm.fileSize,
            mtime: warm.modificationTime, bpm: 123, bpmSource: .filename)])
        let filtered = await manager.search(query: "acoustic snare -wet type:audio bpm:123",
                                             scope: .currentFolder, currentFolderPath: root.path)
        #expect(filtered.map(\.path) == [warm.path])
        let rejected = await manager.search(query: "acoustic snare -wet type:audio -bpm:123",
                                             scope: .currentFolder, currentFolderPath: root.path)
        #expect(rejected.isEmpty)

        // Disconnected/non-existent path handled cleanly
        let missingListing = manager.listDirectory(at: "/Volumes/DisconnectedSSD_DoesNotExist/Samples")
        #expect(missingListing.files.isEmpty)
        #expect(missingListing.errorMessage != nil)
    }

    @Test("Music production file filter is strictly enforced and consistent across folder listing, indexed search, and unregistered search")
    func musicOnlyFileFilteringConsistency() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("glint_filter_\(UUID().uuidString)")
        let pack = root.appendingPathComponent("HybridPack")
        let subDrums = pack.appendingPathComponent("Drums")
        let leafFolder = subDrums.appendingPathComponent("Kicks")
        try FileManager.default.createDirectory(at: leafFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Supported music production files
        let expectedNames = [
            "Kick 01.wav",
            "Snare 01.aiff",
            "Loop 01.flac",
            "Melody.mid",
            "Hall.sdir",
            "Piano.sfz",
            "Synth.vstpreset",
            "Bass.aupreset"
        ]
        for name in expectedNames {
            try Data("music".utf8).write(to: leafFolder.appendingPathComponent(name))
        }

        // General / non-music files that MUST be hidden everywhere
        let excludedNames = [
            "Cover.png",
            "Artwork.jpg",
            "Manual.pdf",
            "License.txt",
            "README.md",
            "metadata.json",
            "Archive.zip",
            "Kick 01.wav.reapeaks",
            "Kick 01.wav.asd",
            "script.sh"
        ]
        for name in excludedNames {
            try Data("other".utf8).write(to: leafFolder.appendingPathComponent(name))
        }

        let settingsStore = SettingsStore(storageURL: root.appendingPathComponent("settings.json"))
        let index = try SQLiteSearchIndex(databaseURL: root.appendingPathComponent("index.sqlite"))
        let manager = LibraryManager(settingsStore: settingsStore, searchIndex: index)

        // 1. Subdirectory detection helper works accurately for branch vs leaf
        #expect(manager.hasVisibleSubdirectories(at: pack.path) == true)
        #expect(manager.hasVisibleSubdirectories(at: subDrums.path) == true)
        #expect(manager.hasVisibleSubdirectories(at: leafFolder.path) == false)

        // 2. Normal folder listing shows subdirectories and ONLY music production files
        let parentListing = manager.listDirectory(at: subDrums.path)
        #expect(parentListing.subdirectories.map(\.name) == ["Kicks"])

        let leafListing = manager.listDirectory(at: leafFolder.path)
        #expect(Set(leafListing.files.map(\.name)) == Set(expectedNames))

        // 3. Unregistered folder search excludes all non-music files (even though they sit inside "Kicks/")
        let unregCover = await manager.search(query: "cover", scope: .currentFolder, currentFolderPath: pack.path)
        #expect(unregCover.isEmpty)
        let unregReapeaks = await manager.search(query: "reapeaks", scope: .currentFolder, currentFolderPath: pack.path)
        #expect(unregReapeaks.isEmpty)
        let unregKickFolder = await manager.search(query: "kick", scope: .currentFolder, currentFolderPath: pack.path)
        #expect(Set(unregKickFolder.map(\.name)) == Set(expectedNames))
        // Specific query "wav" matches Kick 01.wav but NEVER Kick 01.wav.reapeaks or Kick 01.wav.asd
        let unregWav = await manager.search(query: "wav", scope: .currentFolder, currentFolderPath: pack.path)
        #expect(unregWav.map(\.name) == ["Kick 01.wav"])

        // 4. Registered library SQLite index matches folder listing & unregistered search 1:1
        let lib = try #require(manager.registerLibrary(at: pack.path))
        var indexedWav: [FileEntry] = []
        for _ in 0..<40 {
            indexedWav = await manager.search(query: "wav", scope: .allLibraries, currentFolderPath: nil)
            if !indexedWav.isEmpty { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(indexedWav.map(\.name) == ["Kick 01.wav"])
        let indexedKickFolder = await manager.search(query: "kick", scope: .allLibraries, currentFolderPath: nil)
        #expect(Set(indexedKickFolder.map(\.name)) == Set(expectedNames))
        let indexedPdf = await manager.search(query: "manual", scope: .allLibraries, currentFolderPath: nil)
        #expect(indexedPdf.isEmpty)
        let indexedCount = await index.fileCount(libraryID: lib.id)
        #expect(indexedCount == expectedNames.count)
        manager.stopMonitoring()
    }

    @Test("POSIX listSubdirectories skips audio files, hidden directories, and app bundles while returning sorted visible folders")
    func posixListSubdirectoriesFastPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("glint_subdirs_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Create visible subdirs, hidden dir, package (.app), and many files
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Z_Synths"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("A_Drums"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("10_Loops"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("2_Kicks"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".hidden_dir"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Plugin.app"), withIntermediateDirectories: true)
        for i in 0..<25 {
            try Data("wav".utf8).write(to: root.appendingPathComponent("sample_\(i).wav"))
        }

        let settingsStore = SettingsStore(storageURL: root.appendingPathComponent("settings.json"))
        let index = try SQLiteSearchIndex(inMemory: true)
        let manager = LibraryManager(settingsStore: settingsStore, searchIndex: index)

        let fastDirs = manager.listSubdirectories(at: root.path)
        let fullListingDirs = manager.listDirectory(at: root.path).subdirectories

        // Localized standard numeric sort: 2_Kicks < 10_Loops < A_Drums < Z_Synths; excludes .hidden_dir, Plugin.app, and all WAVs
        #expect(fastDirs.map(\.name) == ["2_Kicks", "10_Loops", "A_Drums", "Z_Synths"])
        #expect(fastDirs.map(\.path) == fullListingDirs.map(\.path))
        #expect(fastDirs.allSatisfy { $0.isDirectory })
    }
}
