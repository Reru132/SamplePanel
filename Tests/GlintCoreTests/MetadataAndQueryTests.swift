import Testing
import Foundation
import SQLite3
@testable import GlintCore

@Suite("Metadata Extraction, Extended Query Syntax, Exclusion & DB Migration Tests")
struct MetadataAndQueryTests {
    // MARK: - Query Syntax & Bidirectional Filter Popover Sync

    @Test("Parses all prompt search examples: keywords, exclusions, BPM, Key, Duration, Type, and edge cases")
    func parsesExtendedQuerySyntax() throws {
        // 1. kick -loop
        let q1 = SearchQuery("kick -loop")
        #expect(q1.positiveTokens == ["kick"])
        #expect(q1.excludedTokens == ["loop"])

        // 2. loop bpm:128
        let q2 = SearchQuery("loop bpm:128")
        #expect(q2.positiveTokens == ["loop"])
        #expect(q2.bpmFilters.count == 1)
        #expect(q2.bpmFilters[0].matches(128.0))
        #expect(q2.bpmFilters[0].matches(127.7))
        #expect(q2.bpmFilters[0].matches(128.3))
        #expect(!q2.bpmFilters[0].matches(120.0))
        #expect(!q2.bpmFilters[0].matches(nil))

        // 3. drums bpm:120-140
        let q3 = SearchQuery("drums bpm:120-140")
        #expect(q3.positiveTokens == ["drums"])
        #expect(q3.bpmFilters[0].matches(120.0))
        #expect(q3.bpmFilters[0].matches(132.5))
        #expect(q3.bpmFilters[0].matches(140.0))
        #expect(!q3.bpmFilters[0].matches(119.9))
        #expect(!q3.bpmFilters[0].matches(140.1))

        // 4. vocal key:Am -wet
        let q4 = SearchQuery("vocal key:Am -wet")
        #expect(q4.positiveTokens == ["vocal"])
        #expect(q4.excludedTokens == ["wet"])
        #expect(q4.keyFilters.first?.key == MusicalKey(tonic: 9, mode: .minor))
        #expect(q4.keyFilters[0].matches(MusicalKey(parsing: "A minor")))
        #expect(!q4.keyFilters[0].matches(MusicalKey(parsing: "A major")))
        #expect(!q4.keyFilters[0].matches(nil))

        // Enharmonic key equivalence: C#m == Dbm
        let qEnharmonic = SearchQuery("key:C#m")
        #expect(qEnharmonic.keyFilters[0].matches(MusicalKey(parsing: "Dbm")))
        #expect(qEnharmonic.keyFilters[0].matches(MusicalKey(parsing: "cSharp minor")))

        // 5. kick dur:<0.3s and dur:<300ms
        let q5 = SearchQuery("kick dur:<0.3s")
        #expect(q5.durationFilters[0].matches(0.25))
        #expect(!q5.durationFilters[0].matches(0.30))
        #expect(!q5.durationFilters[0].matches(nil))

        let q5ms = SearchQuery("dur:<=300ms")
        #expect(q5ms.durationFilters[0].matches(0.30))
        #expect(!q5ms.durationFilters[0].matches(0.31))

        // 6. chord type:midi
        let q6 = SearchQuery("chord type:midi")
        #expect(q6.positiveTokens == ["chord"])
        #expect(q6.typeFilters.first?.target == .category(.midi))

        // 7. Edge cases: hyphen inside word (TR-808), bare "-", incomplete filter while typing, unknown prefix
        let qEdge = SearchQuery("TR-808 - bpm: key: unknown:val")
        #expect(qEdge.positiveTokens == ["tr-808", "unknown:val"])
        #expect(qEdge.excludedTokens.isEmpty)
        #expect(qEdge.bpmFilters.isEmpty)
        #expect(qEdge.keyFilters.isEmpty)
    }

    @Test("GUI SearchFilterState syncs bidirectionally with SearchQuery preserving text tokens")
    func filterPopoverRoundTrip() {
        let initial = SearchQuery("modern vocal")
        var filters = initial.extractedFilterState
        filters.category = .audio
        filters.bpmMin = 120
        filters.bpmMax = 130
        filters.key = MusicalKey(parsing: "Am")
        filters.excludedKeywords = ["wet", "loop"]

        let rebuiltText = initial.applying(filterState: filters)
        let reparsed = SearchQuery(rebuiltText)
        #expect(reparsed.positiveTokens == ["modern", "vocal"])
        #expect(reparsed.extractedFilterState == filters)
    }

    @Test("Unchanged GUI filters retain the exact text and do not canonicalize equivalent input")
    func unchangedPopoverFilters() {
        let noBPM = SearchQuery("  StudioAtlas\tlength:<=300ms Channels:Mono -ch:stereo -tempo:128 ext:wav -Wet -Loop  ")
        var filters = noBPM.extractedFilterState
        #expect(filters.bpmMin == nil && filters.bpmMax == nil)
        #expect(noBPM.applying(filterState: filters) == noBPM.rawQuery)
        filters.excludedKeywords = ["loop", "wet", "wet"]
        #expect(noBPM.applying(filterState: filters) == noBPM.rawQuery)
        #expect(SearchQuery("").applying(filterState: SearchFilterState()) == "")

        let rounded = SearchQuery("Loop  tempo:>=124.5")
        var equivalent = rounded.extractedFilterState
        equivalent.bpmMin = 124.51
        #expect(rounded.applying(filterState: equivalent) == rounded.rawQuery)
    }

    @Test("Popover edits and Reset preserve text-only syntax and the precision of untouched sections")
    func filterPopoverPreservesTypedConditions() {
        let typed = "dry LENGTH:<=300ms ch:mono -dur:<5ms -ch:stereo ext:wav -type:ir sr:48k bit:24 note:C#1 -key:Am -bpm:90"
        let initial = SearchQuery(typed + " cat:sample tempo:>124.35 bpm:<=132 key:F#m -Wet")
        var filters = initial.extractedFilterState
        #expect(filters.category == .audio) // Even with ext:wav before cat:sample.
        #expect(SearchQuery(typed).extractedFilterState.isEmpty)

        filters.key = MusicalKey(parsing: "F#")
        let edited = SearchQuery(initial.applying(filterState: filters))
        #expect(edited.rawQuery == typed + " cat:sample tempo:>124.35 bpm:<=132 -Wet key:F#")
        #expect(edited.bpmFilters == initial.bpmFilters)
        #expect(edited.durationFilters == initial.durationFilters)
        #expect(edited.channelFilters == initial.channelFilters)

        filters.bpmMin = nil
        filters.bpmMax = nil
        let cleared = SearchQuery(edited.applying(filterState: filters))
        #expect(cleared.rawQuery == typed + " cat:sample -Wet key:F#")
        #expect(cleared.bpmFilters == initial.bpmFilters.filter(\.isNegated))
        #expect(edited.applying(filterState: SearchFilterState()) == typed)
        #expect(cleared.applying(filterState: SearchFilterState()) == typed)
    }

    @Test("List tempo rendering is source-independent and does not change tempo metadata",
          arguments: [MetadataSource.embedded, .filename, .midi, .analyzed, .user])
    func compactTempoRendering(source: MetadataSource) {
        let metadata = FileMetadataRecord(path: "/Lib/Phrase.wav", bpm: 100.25, bpmSource: source, bpmConfidence: 0.92)
        #expect(metadata.compactBPMText == "100")
        #expect(metadata.bpm == 100.25)
        #expect(metadata.bpmSource == source)
        #expect(metadata.bpmConfidence == 0.92)
    }

    @Test("Compact analyzed Key text omits the estimate marker and preserves metadata")
    func compactAnalyzedKeyRendering() {
        let key = MusicalKey(tonic: 6, mode: .minor)
        let metadata = FileMetadataRecord(path: "/Lib/Phrase.wav", musicalKey: key, keySource: .analyzed, keyConfidence: 0.87)
        #expect(metadata.compactKeyText == "F#m")
        #expect(metadata.musicalKey == key && metadata.keySource == .analyzed && metadata.keyConfidence == 0.87)
    }

    @Test("Compact root pitch keeps the octave without a glyph and is distinct from Key")
    func compactRootPitchRendering() {
        let root = RootNote(pitchClass: 1, octave: 1)
        let key = MusicalKey(tonic: 6, mode: .minor)
        let metadata = FileMetadataRecord(path: "/Lib/Bass.wav", musicalKey: key, keySource: .filename,
                                          rootNote: root, rootNoteSource: .embedded)
        #expect(metadata.compactRootNoteText == "C#1")
        #expect(metadata.compactKeyText == "F#m")
        #expect(metadata.rootNote == root && metadata.musicalKey == key)
        let estimated = FileMetadataRecord(path: "/Lib/Bass.wav", rootNote: root, rootNoteSource: .analyzed)
        #expect(estimated.compactRootNoteText == "~C#1")
        #expect(estimated.compactKeyText == nil && estimated.compactBPMText == nil)
    }

    // MARK: - SQLite Combined Metadata + Exclusion + Missing-Metadata Semantics

    @Test("SQLite search executes combined keyword, exclusion, BPM, Key, Duration, Type, and missing-metadata queries accurately")
    func sqliteMetadataAndExclusionSearch() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()

        let entries = [
            FileEntry(path: "/Lib/Drums/Kick Punchy.wav", displayParentPath: "Lib/Drums", libraryID: libID, libraryName: "Lib", fileSize: 50_000, modificationTime: 100),
            FileEntry(path: "/Lib/Drums/Kick Loop 128.wav", displayParentPath: "Lib/Drums", libraryID: libID, libraryName: "Lib", fileSize: 200_000, modificationTime: 100),
            FileEntry(path: "/Lib/Drums/Drum Loop 135.wav", displayParentPath: "Lib/Drums", libraryID: libID, libraryName: "Lib", fileSize: 250_000, modificationTime: 100),
            FileEntry(path: "/Lib/Vocals/Vocal Dry Am.wav", displayParentPath: "Lib/Vocals", libraryID: libID, libraryName: "Lib", fileSize: 400_000, modificationTime: 100),
            FileEntry(path: "/Lib/Vocals/Vocal Wet Am.wav", displayParentPath: "Lib/Vocals", libraryID: libID, libraryName: "Lib", fileSize: 420_000, modificationTime: 100),
            FileEntry(path: "/Lib/MIDI/Chord Prog C#m.mid", displayParentPath: "Lib/MIDI", libraryID: libID, libraryName: "Lib", fileSize: 1_200, modificationTime: 100),
            FileEntry(path: "/Lib/Unanalyzed/Kick Raw.wav", displayParentPath: "Lib/Unanalyzed", libraryID: libID, libraryName: "Lib", fileSize: 40_000, modificationTime: 100)
        ]
        try await index.syncLibrary(libraryID: libID, entries: entries)

        // Populate metadata for first 6 files; leave "Kick Raw.wav" completely unanalyzed!
        let metas: [FileMetadataRecord] = [
            FileMetadataRecord(path: "/Lib/Drums/Kick Punchy.wav", fileSize: 50_000, mtime: 100, duration: 0.24, sampleRate: 48000, bitDepth: 24, channels: 1, formatLabel: "WAV", rootNote: RootNote(midiNote: 36), rootNoteSource: .embedded, musicalAnalysisStatus: .notApplicable),
            FileMetadataRecord(path: "/Lib/Drums/Kick Loop 128.wav", fileSize: 200_000, mtime: 100, duration: 3.75, sampleRate: 44100, bitDepth: 16, channels: 2, formatLabel: "WAV", bpm: 128.1, bpmSource: .analyzed, musicalAnalysisStatus: .done),
            FileMetadataRecord(path: "/Lib/Drums/Drum Loop 135.wav", fileSize: 250_000, mtime: 100, duration: 7.1, sampleRate: 48000, bitDepth: 24, channels: 2, formatLabel: "WAV", bpm: 135.0, bpmSource: .embedded, musicalAnalysisStatus: .done),
            FileMetadataRecord(path: "/Lib/Vocals/Vocal Dry Am.wav", fileSize: 400_000, mtime: 100, duration: 6.0, sampleRate: 48000, bitDepth: 24, channels: 1, formatLabel: "WAV", bpm: 124.0, bpmSource: .analyzed, musicalKey: MusicalKey(parsing: "Am"), keySource: .analyzed, musicalAnalysisStatus: .done),
            FileMetadataRecord(path: "/Lib/Vocals/Vocal Wet Am.wav", fileSize: 420_000, mtime: 100, duration: 6.2, sampleRate: 48000, bitDepth: 24, channels: 2, formatLabel: "WAV", bpm: 124.0, bpmSource: .analyzed, musicalKey: MusicalKey(parsing: "Am"), keySource: .analyzed, musicalAnalysisStatus: .done),
            FileMetadataRecord(path: "/Lib/MIDI/Chord Prog C#m.mid", fileSize: 1_200, mtime: 100, duration: 8.0, formatLabel: "MIDI", noteCount: 24, trackCount: 2, bpm: 128.0, bpmSource: .midi, musicalKey: MusicalKey(parsing: "Dbm"), keySource: .midi, musicalAnalysisStatus: .notApplicable)
        ]
        try await index.upsertMetadata(metas)

        // kick -loop -> includes Kick Punchy AND unanalyzed Kick Raw, excludes Kick Loop 128
        let r1 = try await index.search(query: SearchQuery("kick -loop"), activeLibraryIDs: [libID])
        #expect(Set(r1.map(\.name)) == Set(["Kick Punchy.wav", "Kick Raw.wav"]))

        // loop bpm:128 -> matches Kick Loop 128 (128.1 rounds to 128), excludes Drum Loop 135
        let r2 = try await index.search(query: SearchQuery("loop bpm:128"), activeLibraryIDs: [libID])
        #expect(r2.map(\.name) == ["Kick Loop 128.wav"])

        // drums bpm:120-140 -> matches both 128.1 and 135.0, excludes Kick Punchy (nil BPM)
        let r3 = try await index.search(query: SearchQuery("drums bpm:120-140"), activeLibraryIDs: [libID])
        #expect(Set(r3.map(\.name)) == Set(["Kick Loop 128.wav", "Drum Loop 135.wav"]))

        // vocal key:Am -wet -> matches only Vocal Dry Am
        let r4 = try await index.search(query: SearchQuery("vocal key:Am -wet"), activeLibraryIDs: [libID])
        #expect(r4.map(\.name) == ["Vocal Dry Am.wav"])

        // kick dur:<0.3s -> matches Kick Punchy (0.24s), excludes Kick Loop (3.75s) AND unanalyzed Kick Raw (nil dur)
        let r5 = try await index.search(query: SearchQuery("kick dur:<0.3s"), activeLibraryIDs: [libID])
        #expect(r5.map(\.name) == ["Kick Punchy.wav"])

        // chord type:midi -> matches MIDI chord file, AND enharmonic key:C#m matches stored Dbm!
        let r6 = try await index.search(query: SearchQuery("chord type:midi key:C#m"), activeLibraryIDs: [libID])
        #expect(r6.map(\.name) == ["Chord Prog C#m.mid"])

        // Sample rate, bit depth, channels
        let r7 = try await index.search(query: SearchQuery("sr:48k bit:24 ch:mono"), activeLibraryIDs: [libID])
        #expect(Set(r7.map(\.name)) == Set(["Kick Punchy.wav", "Vocal Dry Am.wav"]))

        // Negated type & key filters
        let r8 = try await index.search(query: SearchQuery("bpm:128 -type:midi"), activeLibraryIDs: [libID])
        #expect(r8.map(\.name) == ["Kick Loop 128.wav"])
    }

    // MARK: - User Metadata Corrections

    @Test("User BPM, Key, and Root corrections drive reads and search while automatic metadata stays reversible")
    func userMetadataOverridesDriveEffectiveSearchAndRemainReversible() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()
        let entry = FileEntry(path: "/Lib/Loops/Bass Loop.wav", displayParentPath: "Lib/Loops", libraryID: libID, libraryName: "Lib", fileSize: 200_000, modificationTime: 100)
        let other = FileEntry(path: "/Lib/Loops/Other Loop.wav", displayParentPath: "Lib/Loops", libraryID: libID, libraryName: "Lib", fileSize: 100_000, modificationTime: 100)
        try await index.syncLibrary(libraryID: libID, entries: [entry, other])
        try await index.upsertMetadata([
            FileMetadataRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
                               duration: 4, bpm: 100, bpmSource: .analyzed, bpmConfidence: 0.7,
                               musicalKey: MusicalKey(parsing: "Am"), keySource: .analyzed, keyConfidence: 0.7,
                               rootNote: RootNote(midiNote: 36), rootNoteSource: .analyzed, musicalAnalysisStatus: .done),
            FileMetadataRecord(path: other.path, fileSize: other.fileSize, mtime: other.modificationTime,
                               duration: 4, bpm: 126, bpmSource: .embedded, musicalAnalysisStatus: .done)
        ])

        let override = UserMetadataOverride(
            bpm: .set(126),
            key: .set(MusicalKey(parsing: "Cm")!),
            rootNote: .set(RootNote(midiNote: 48)!)
        )
        let effective = try await index.setUserMetadataOverride(override, for: entry)
        #expect(effective?.bpm == 126 && effective?.bpmSource == .user)
        #expect(effective?.musicalKey == MusicalKey(parsing: "Cm") && effective?.keySource == .user)
        #expect(effective?.rootNote == RootNote(midiNote: 48) && effective?.rootNoteSource == .user)
        #expect(await index.userMetadataOverride(forPath: entry.path) == override)

        #expect(try await index.search(query: SearchQuery("bass bpm:126"), activeLibraryIDs: [libID]).map(\.path) == [entry.path])
        #expect(try await index.search(query: SearchQuery("bass bpm:100"), activeLibraryIDs: [libID]).isEmpty)
        #expect(try await index.search(query: SearchQuery("bass key:Cm"), activeLibraryIDs: [libID]).map(\.path) == [entry.path])
        #expect(try await index.search(query: SearchQuery("bass key:Am"), activeLibraryIDs: [libID]).isEmpty)
        #expect(try await index.search(query: SearchQuery("bass root:C3"), activeLibraryIDs: [libID]).map(\.path) == [entry.path])

        // A later automatic analysis commit updates the reproducible row but cannot alter the effective user correction.
        try await index.commitMusicalAnalyses([
            MusicalAnalysisCommitRecord(path: entry.path, bpm: 97, bpmConfidence: 0.9,
                                        musicalKey: MusicalKey(parsing: "Dm"), keyConfidence: 0.9,
                                        rootNote: RootNote(midiNote: 38), rootNoteConfidence: 0.9,
                                        status: .done, source: FileCacheKey(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime))
        ])
        let stillEffective = await index.metadata(forPath: entry.path)
        #expect(stillEffective?.bpm == 126 && stillEffective?.musicalKey == MusicalKey(parsing: "Cm"))
        #expect(stillEffective?.rootNote == RootNote(midiNote: 48))

        // Reset removes the user overlay and reveals the latest automatic analysis rather than destroying it.
        let reverted = try await index.setUserMetadataOverride(nil, for: entry)
        #expect(reverted?.bpm == 97 && reverted?.bpmSource == .analyzed)
        #expect(reverted?.musicalKey == MusicalKey(parsing: "Dm") && reverted?.keySource == .analyzed)
        #expect(reverted?.rootNote == RootNote(midiNote: 36) && reverted?.rootNoteSource == .analyzed)
        #expect(await index.userMetadataOverride(forPath: entry.path) == nil)
    }

    @Test("Saving a correction from effective metadata does not erase embedded automatic evidence")
    func correctionSaveDoesNotEraseEmbeddedAutomaticEvidence() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()
        let entry = FileEntry(path: "/Lib/Loops/Embedded Loop.wav", displayParentPath: "Lib/Loops", libraryID: libID, libraryName: "Lib", fileSize: 200_000, modificationTime: 100)
        try await index.syncLibrary(libraryID: libID, entries: [entry])
        try await index.upsertMetadata([
            FileMetadataRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
                               duration: 4, bpm: 120, bpmSource: .embedded,
                               musicalKey: MusicalKey(parsing: "Am"), keySource: .embedded,
                               musicalAnalysisStatus: .done)
        ])

        let first = try await index.setUserMetadataOverride(
            UserMetadataOverride(key: .set(MusicalKey(parsing: "Cm")!)),
            for: entry
        )
        #expect(first?.keySource == .user)
        _ = try await index.setUserMetadataOverride(
            UserMetadataOverride(key: .set(MusicalKey(parsing: "Cm")!), rootNote: .set(RootNote(midiNote: 48)!)),
            for: entry,
            baseMetadata: first
        )

        let raw = await index.rawMetadata(forPath: entry.path)
        #expect(raw?.musicalKey == MusicalKey(parsing: "Am"))
        #expect(raw?.keySource == .embedded)
        #expect(raw?.bpm == 120 && raw?.bpmSource == .embedded)
    }

    @Test("Cleared user metadata is an explicit unknown for search and does not resurrect until reset")
    func clearedUserMetadataOverrideIsExplicitUnknown() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()
        let entry = FileEntry(path: "/Lib/Pads/Hallucinated Pad.wav", displayParentPath: "Lib/Pads", libraryID: libID, libraryName: "Lib", fileSize: 300_000, modificationTime: 100)
        try await index.syncLibrary(libraryID: libID, entries: [entry])
        try await index.upsertMetadata([
            FileMetadataRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
                               duration: 8, bpm: 88, bpmSource: .analyzed,
                               musicalKey: MusicalKey(parsing: "F#m"), keySource: .analyzed,
                               musicalAnalysisStatus: .done)
        ])

        let cleared = UserMetadataOverride(bpm: .cleared, key: .cleared)
        let effective = try await index.setUserMetadataOverride(cleared, for: entry)
        #expect(effective?.bpm == nil && effective?.bpmSource == .user)
        #expect(effective?.musicalKey == nil && effective?.keySource == .user)
        #expect(try await index.search(query: SearchQuery("pad bpm:88"), activeLibraryIDs: [libID]).isEmpty)
        #expect(try await index.search(query: SearchQuery("pad key:F#m"), activeLibraryIDs: [libID]).isEmpty)
        #expect(try await index.search(query: SearchQuery("pad -key:F#m"), activeLibraryIDs: [libID]).map(\.path) == [entry.path])

        let reverted = try await index.setUserMetadataOverride(nil, for: entry)
        #expect(reverted?.bpm == 88 && reverted?.musicalKey == MusicalKey(parsing: "F#m"))
    }

    @Test("User metadata corrections survive file-content edits at the same path")
    func userMetadataOverridesSurviveFileEditsAtSamePath() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()
        let original = FileEntry(path: "/Lib/Loops/Edited Loop.wav", displayParentPath: "Lib/Loops", libraryID: libID, libraryName: "Lib", fileSize: 200_000, modificationTime: 100)
        try await index.syncLibrary(libraryID: libID, entries: [original])
        try await index.upsertMetadata([
            FileMetadataRecord(path: original.path, fileSize: original.fileSize, mtime: original.modificationTime,
                               bpm: 100, bpmSource: .analyzed, musicalAnalysisStatus: .done)
        ])
        _ = try await index.setUserMetadataOverride(UserMetadataOverride(bpm: .set(126)), for: original)

        let edited = FileEntry(path: original.path, displayParentPath: original.displayParentPath, libraryID: libID, libraryName: "Lib", fileSize: 220_000, modificationTime: 200)
        try await index.syncLibrary(libraryID: libID, entries: [edited])
        try await index.upsertMetadata([
            FileMetadataRecord(path: edited.path, fileSize: edited.fileSize, mtime: edited.modificationTime,
                               bpm: 94, bpmSource: .analyzed, musicalAnalysisStatus: .done)
        ])

        let effective = await index.metadata(forPath: edited.path)
        #expect(effective?.bpm == 126 && effective?.bpmSource == .user)
        #expect(await index.rawMetadata(forPath: edited.path)?.bpm == 94)
    }

    @Test("Invalid user metadata corrections are rejected before persistence")
    func invalidUserMetadataCorrectionsAreRejected() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let entry = FileEntry(path: "/Lib/Kick.wav", libraryID: UUID(), libraryName: "Lib", fileSize: 100, modificationTime: 1)

        do {
            _ = try await index.setUserMetadataOverride(UserMetadataOverride(bpm: .set(.nan)), for: entry)
            Issue.record("NaN BPM correction was accepted")
        } catch { #expect(error is SearchIndexError) }
        do {
            _ = try await index.setUserMetadataOverride(UserMetadataOverride(bpm: .set(301)), for: entry)
            Issue.record("out-of-domain BPM correction was accepted")
        } catch { #expect(error is SearchIndexError) }
        do {
            _ = try await index.setUserMetadataOverride(
                UserMetadataOverride(rootNote: .set(RootNote(pitchClass: 0, octave: 1, midiNote: 48))),
                for: entry
            )
            Issue.record("inconsistent root correction was accepted")
        } catch { #expect(error is SearchIndexError) }
        do {
            _ = try await index.setUserMetadataOverride(
                UserMetadataOverride(rootNote: .set(RootNote(pitchClass: 0, octave: 9))),
                for: entry
            )
            Issue.record("out-of-range root octave correction was accepted")
        } catch { #expect(error is SearchIndexError) }
        #expect(try await index.metadata(forPath: entry.path) == nil)
    }

    @Test("Metadata-filter search remains responsive with user override overlay")
    func metadataFilterSearchScaleBenchmark() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()
        var entries: [FileEntry] = []
        entries.reserveCapacity(20_000)
        var metadata: [FileMetadataRecord] = []
        metadata.reserveCapacity(20_000)
        for i in 0..<20_000 {
            let folder = i / 500
            let path = "/Samples/Pack_\(folder)/Loop_\(String(format: "%05d", i)).wav"
            entries.append(FileEntry(path: path, displayParentPath: "Samples/Pack_\(folder)", libraryID: libID, libraryName: "Samples", fileSize: 1_000))
            metadata.append(FileMetadataRecord(
                path: path, fileSize: 1_000, mtime: 0,
                bpm: 118 + Double(i % 20), bpmSource: .analyzed,
                musicalKey: MusicalKey(parsing: i.isMultiple(of: 2) ? "Am" : "C"),
                keySource: .analyzed
            ))
        }
        try await index.syncLibrary(libraryID: libID, entries: entries)
        try await index.upsertMetadata(metadata)

        func measure(_ query: String, repetitions: Int = 10) async throws -> (milliseconds: Double, hits: Int) {
            var hits = 0
            let start = CFAbsoluteTimeGetCurrent()
            for _ in 0..<repetitions {
                hits = try await index.search(query: SearchQuery(query), activeLibraryIDs: [libID]).count
            }
            return ((CFAbsoluteTimeGetCurrent() - start) * 1000.0 / Double(repetitions), hits)
        }

        let beforeOverrides = try await measure("bpm:126 key:Am")
        for i in 0..<500 {
            let entry = entries[(i * 17) % entries.count]
            _ = try await index.setUserMetadataOverride(
                UserMetadataOverride(bpm: .set(126), key: .set(MusicalKey(parsing: "Cm")!)),
                for: entry
            )
        }
        let afterOverrides = try await measure("bpm:126 key:Am")
        print(String(format: "[BENCH] metadata-filter query empty-overlay=%.2f ms, with-500-overrides=%.2f ms (hits %d -> %d)", beforeOverrides.milliseconds, afterOverrides.milliseconds, beforeOverrides.hits, afterOverrides.hits))
        #expect(beforeOverrides.hits == 1_000)
        #expect(afterOverrides.hits == 975)
        #expect(afterOverrides.milliseconds < 250.0)
    }

    @Test("Analysis queues consume raw automatic metadata while user corrections stay an overlay")
    func analysisQueueUsesRawMetadataUnderUserOverrides() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()
        let entry = FileEntry(path: "/Lib/Loops/Raw Overlay Loop.wav", displayParentPath: "Lib/Loops", libraryID: libID, libraryName: "Lib", fileSize: 200_000, modificationTime: 100)
        try await index.syncLibrary(libraryID: libID, entries: [entry])
        try await index.upsertMetadata([
            FileMetadataRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
                               duration: 4, bpm: 100, bpmSource: .analyzed,
                               musicalKey: MusicalKey(parsing: "Am"), keySource: .analyzed,
                               musicalAnalysisStatus: .pending)
        ])
        let effective = try await index.setUserMetadataOverride(
            UserMetadataOverride(bpm: .set(126), key: .set(MusicalKey(parsing: "Cm")!)),
            for: entry
        )
        #expect(effective?.bpm == 126 && effective?.musicalKey == MusicalKey(parsing: "Cm"))
        let sanitized = try #require(effective?.removingUserMetadataOverrides())
        #expect(sanitized.bpm == nil && sanitized.bpmSource == .none)
        #expect(sanitized.musicalKey == nil && sanitized.keySource == .none)

        let jobs = try await index.audioJobs(activeLibraryIDs: [libID], after: 0, limit: 10, embeddings: false, musical: true)
        let queued = jobs.first { $0.entry.path == entry.path }
        #expect(queued?.entry.metadata?.bpm == 100 && queued?.entry.metadata?.bpmSource == .analyzed)
        #expect(queued?.entry.metadata?.musicalKey == MusicalKey(parsing: "Am") && queued?.entry.metadata?.keySource == .analyzed)
    }

    @Test("User corrections create effective metadata for unregistered files without requiring library indexing")
    func userMetadataOverrideSupportsUnregisteredFiles() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let entry = FileEntry(path: "/Downloads/Unknown Bass.wav", fileSize: 1234, modificationTime: 200)
        let base = FileMetadataRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
                                      duration: 1.2, formatLabel: "WAV", musicalAnalysisStatus: .pending)
        let result = try await index.setUserMetadataOverride(
            UserMetadataOverride(rootNote: .set(RootNote(pitchClass: 2, octave: 1, midiNote: 26))),
            for: entry,
            baseMetadata: base
        )
        #expect(result?.rootNote?.displayName == "D1")
        #expect(result?.rootNoteSource == .user)
        let map = await index.metadataByPaths([entry.path])
        #expect(map[entry.path]?.rootNote?.displayName == "D1")
        #expect(map[entry.path]?.duration == 1.2)
    }

    @Test("Analysis cache reset preserves unregistered override support metadata only")
    func analysisCacheResetPreservesUnregisteredOverrideSupportMetadata() async throws {
        let index = try SQLiteSearchIndex(inMemory: true)
        let libID = UUID()
        let registered = FileEntry(path: "/Lib/Loops/Registered Loop.wav", displayParentPath: "Lib/Loops", libraryID: libID, libraryName: "Lib", fileSize: 2000, modificationTime: 100)
        let unregistered = FileEntry(path: "/Downloads/Unregistered Loop.wav", fileSize: 1234, modificationTime: 200)
        try await index.syncLibrary(libraryID: libID, entries: [registered])

        for entry in [registered, unregistered] {
            let base = FileMetadataRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
                                          duration: 1.2, formatLabel: "WAV", musicalAnalysisStatus: .pending)
            _ = try await index.setUserMetadataOverride(
                UserMetadataOverride(rootNote: .set(RootNote(midiNote: 48)!)),
                for: entry,
                baseMetadata: base
            )
        }
        #expect(await index.metadata(forPath: registered.path)?.duration == 1.2)
        #expect(await index.metadata(forPath: unregistered.path)?.duration == 1.2)

        try await index.resetAnalysisCaches()

        // Registered rows are derived cache and are rebuilt by ordinary indexing.
        #expect(await index.rawMetadata(forPath: registered.path) == nil)
        #expect(await index.metadata(forPath: registered.path)?.duration == nil)
        // Unregistered rows cannot be recreated from the files table, so the support base remains with the user override.
        let preserved = await index.metadata(forPath: unregistered.path)
        #expect(preserved?.duration == 1.2)
        #expect(preserved?.rootNote == RootNote(midiNote: 48))
        #expect(preserved?.rootNoteSource == .user)
    }

    @Test("Directory hydration repairs an override-only cache shell without dropping the correction")
    func directoryHydrationRepairsOverrideOnlyCacheShell() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_override_hydration_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let wavData = buildWAVWithStudioChunks(
            sampleRate: 44100, channels: 2, bitDepth: 16, sampleFrames: 44100,
            acidBPM: 126, acidIsOneShot: false, smplUnityNote: 45,
            infoGenre: "House", infoTitle: "Repairable Loop"
        )
        try wavData.write(to: dir.appendingPathComponent("repairable_loop.wav"))

        let index = try SQLiteSearchIndex(inMemory: true)
        let settings = SettingsStore(storageURL: dir.appendingPathComponent("settings.json"))
        let manager = LibraryManager(settingsStore: settings, searchIndex: index)
        let scanned = manager.listDirectory(at: dir.path)
        let entry = try #require(scanned.files.first { $0.name == "repairable_loop.wav" })

        // No base row exists yet, so the override is only a shell until directory hydration repairs it.
        _ = try await index.setUserMetadataOverride(UserMetadataOverride(bpm: .set(128)), for: entry)
        #expect(await index.rawMetadata(forPath: entry.path) == nil)

        let listing = await manager.listDirectoryWithMetadata(at: dir.path)
        let repaired = try #require(listing.files.first { $0.path == entry.path }?.metadata)
        #expect(repaired.bpm == 128 && repaired.bpmSource == .user)
        #expect(repaired.duration != nil && repaired.formatLabel == "WAV")
        #expect(await index.rawMetadata(forPath: entry.path)?.duration != nil)
    }

    // MARK: - Embedded Metadata Extraction (WAV acid/smpl/LIST/ID3, FLAC Vorbis, MIDI 0x59)

    @Test("Extracts WAV acid/smpl/LIST/ID3 metadata and keeps single-note RootNote strictly separate from MusicalKey")
    func extractsEmbeddedWAVAndMIDIMetadata() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_meta_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Build a valid PCM WAV containing fmt, data, acid (126 BPM, root=60), smpl (MIDI unity note 45 = A2), and LIST/INFO!
        let wavURL = dir.appendingPathComponent("tagged_loop.wav")
        let wavData = buildWAVWithStudioChunks(
            sampleRate: 44100,
            channels: 2,
            bitDepth: 16,
            sampleFrames: 44100, // 1.0s
            acidBPM: 126.0,
            acidIsOneShot: false,
            smplUnityNote: 45, // A2
            infoGenre: "House",
            infoTitle: "Warm Bass Loop", paddingChunks: 70 // tags follow PCM and many odd-sized chunks
        )
        try wavData.write(to: wavURL)

        let wavEntry = FileEntry(path: wavURL.path, fileSize: Int64(wavData.count), modificationTime: 100)
        let meta = MetadataExtractor.extractFastMetadata(for: wavEntry)
        #expect(meta.formatLabel == "WAV")
        #expect(meta.sampleRate == 44100)
        #expect(meta.channels == 2)
        #expect(meta.bitDepth == 16)
        #expect(abs((meta.duration ?? 0) - 1.0) < 0.05)
        #expect(meta.bpm == 126.0)
        #expect(meta.bpmSource == .embedded)
        // smpl unity note 45 (A2) MUST populate rootNote and MUST NOT hallucinate musicalKey!
        #expect(meta.rootNote == RootNote(midiNote: 45))
        #expect(meta.rootNote?.displayName == "A2")
        #expect(meta.rootNoteSource == .embedded)
        #expect(meta.musicalKey == nil)
        #expect(meta.keySource == .none)
        #expect(meta.genre == "House")
        #expect(meta.title == "Warm Bass Loop")

        // MIDI with explicit tempo (140 BPM) + Key Signature meta event 0x59 (3 sharps, minor = F#m)
        let midiURL = dir.appendingPathComponent("chord_fshm.mid")
        let midiTrack: [UInt8] = [
            0x00, 0xFF, 0x51, 0x03, 0x06, 0x8A, 0x1B, // ~140 BPM (428571 us)
            0x00, 0xFF, 0x59, 0x02, 0x03, 0x01,       // +3 sharps, minor -> F#m
            0x00, 0x90, 66, 90,
            0x83, 0x60, 0x80, 66, 0,
            0x00, 0xFF, 0x2F, 0x00
        ]
        let midiBytes = buildMinimalSMF(track: midiTrack)
        try midiBytes.write(to: midiURL)
        let midiEntry = FileEntry(path: midiURL.path, fileSize: Int64(midiBytes.count), modificationTime: 100)
        let midiMeta = MetadataExtractor.extractFastMetadata(for: midiEntry)
        #expect(midiMeta.formatLabel == "MIDI")
        #expect(abs((midiMeta.bpm ?? 0) - 140.0) < 0.2)
        #expect(midiMeta.bpmSource == .midi)
        #expect(midiMeta.musicalKey == MusicalKey(parsing: "F#m"))
        #expect(midiMeta.keySource == .midi)
        #expect(midiMeta.musicalAnalysisStatus == .notApplicable)

        // MIDI WITHOUT explicit tempo meta event must NOT report misleading default 120 BPM as authoritative
        let noTempoURL = dir.appendingPathComponent("no_tempo.mid")
        let noTempoTrack: [UInt8] = [
            0x00, 0x90, 60, 100,
            0x83, 0x60, 0x80, 60, 0,
            0x00, 0xFF, 0x2F, 0x00
        ]
        let noTempoBytes = buildMinimalSMF(track: noTempoTrack)
        try noTempoBytes.write(to: noTempoURL)
        let noTempoMeta = MetadataExtractor.extractFastMetadata(for: FileEntry(path: noTempoURL.path, fileSize: Int64(noTempoBytes.count)))
        #expect(noTempoMeta.bpm == nil)
        #expect(noTempoMeta.bpmSource == .none)
    }

    // MARK: - Schema Upgrade Cache Rebuild & User Data Preservation

    @Test("Schema upgrade cleanly rebuilds regenerable caches while strictly preserving user usage history and settings")
    func schemaUpgradeRebuildsCachesWhilePreservingUsageHistory() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_schema_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dbURL = tmpDir.appendingPathComponent("search_index.sqlite")
        let libID = UUID()

        // Create an authentic pre-v4 (v3) database containing regenerable caches AND irreplaceable `file_usage` history.
        var rawDB: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK)
        let preV4SQL = """
        CREATE TABLE files (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            library_id TEXT NOT NULL,
            library_name TEXT NOT NULL,
            path TEXT NOT NULL UNIQUE,
            name TEXT NOT NULL,
            parent_path TEXT NOT NULL,
            display_parent_path TEXT NOT NULL,
            search_text TEXT NOT NULL,
            category TEXT NOT NULL,
            file_size INTEGER NOT NULL,
            mtime REAL NOT NULL
        );
        CREATE VIRTUAL TABLE files_fts USING fts5(search_text, content='files', content_rowid='id', tokenize='trigram');
        CREATE TRIGGER files_ai AFTER INSERT ON files BEGIN
            INSERT INTO files_fts(rowid, search_text) VALUES (new.id, new.search_text);
        END;
        CREATE TABLE file_metadata (
            path TEXT PRIMARY KEY,
            file_size INTEGER NOT NULL,
            mtime REAL NOT NULL,
            musical_key TEXT,
            bpm REAL
        );
        CREATE TABLE audio_embeddings (
            path TEXT PRIMARY KEY,
            file_size INTEGER NOT NULL,
            mtime REAL NOT NULL,
            model_version INTEGER NOT NULL,
            dimensions INTEGER NOT NULL,
            vector BLOB NOT NULL,
            status TEXT NOT NULL DEFAULT 'done',
            updated_at REAL NOT NULL DEFAULT 0
        );
        CREATE TABLE file_usage (
            path TEXT PRIMARY KEY,
            use_count INTEGER NOT NULL DEFAULT 0,
            last_used_at REAL NOT NULL,
            first_used_at REAL NOT NULL,
            file_name TEXT NOT NULL,
            display_parent_path TEXT NOT NULL,
            library_id TEXT,
            library_name TEXT,
            category TEXT NOT NULL,
            file_size INTEGER NOT NULL DEFAULT 0,
            mtime REAL NOT NULL DEFAULT 0
        );
        INSERT INTO files (library_id, library_name, path, name, parent_path, display_parent_path, search_text, category, file_size, mtime)
        VALUES ('\(libID.uuidString)', 'OldLib', '/OldLib/Classic Kick.wav', 'Classic Kick.wav', '/OldLib', 'OldLib', 'oldlib/classic kick.wav', 'audio', 12345, 500.0);
        INSERT INTO file_metadata (path, file_size, mtime, musical_key, bpm)
        VALUES ('/OldLib/Classic Kick.wav', 12345, 500.0, 'Am', 128.0);
        INSERT INTO audio_embeddings (path, file_size, mtime, model_version, dimensions, vector, status, updated_at)
        VALUES ('/OldLib/Classic Kick.wav', 12345, 500.0, 1, 512, zeroblob(1024), 'done', 500.0);
        INSERT INTO file_usage (path, use_count, last_used_at, first_used_at, file_name, display_parent_path, library_id, library_name, category, file_size, mtime)
        VALUES ('/OldLib/Classic Kick.wav', 7, 1700000000.0, 1690000000.0, 'Classic Kick.wav', 'OldLib', '\(libID.uuidString)', 'OldLib', 'audio', 12345, 500.0);
        PRAGMA user_version = 3;
        """
        #expect(sqlite3_exec(rawDB, preV4SQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(rawDB)

        // Current schema replaces the derived tables without migrating their rows.
        let index = try SQLiteSearchIndex(databaseURL: dbURL)
        #expect(await index.schemaVersion() == SQLiteSearchIndex.currentSchemaVersion)
        #expect(await index.fileCount() == 0)
        #expect(await index.metadata(forPath: "/OldLib/Classic Kick.wav") == nil)
        #expect(await index.embeddingVectorRecord(forPath: "/OldLib/Classic Kick.wav") == nil)

        // Irreplaceable usage history survived intact!
        let preservedUsage = await index.usageStats(forPath: "/OldLib/Classic Kick.wav")
        #expect(preservedUsage?.useCount == 7)
        #expect(preservedUsage?.firstUsedAt == 1690000000.0)
        #expect(preservedUsage?.lastUsedAt == 1700000000.0)
        #expect(await index.usageHistoryCount() == 1)

        // Re-populate via syncLibrary + current caches, then verify unchanged rescan preserves metadata, embedding & usage
        let kickEntry = FileEntry(path: "/OldLib/Classic Kick.wav", displayParentPath: "OldLib", libraryID: libID, libraryName: "OldLib", fileSize: 12345, modificationTime: 500.0)
        #expect(try await index.syncLibrary(libraryID: libID, entries: [kickEntry]) == true)
        let hits = try await index.search(query: SearchQuery("classic kick"), activeLibraryIDs: [libID])
        #expect(hits.count == 1)
        #expect(hits[0].usageStats?.useCount == 7)

        try await index.upsertMetadata([
            FileMetadataRecord(path: "/OldLib/Classic Kick.wav", fileSize: 12345, mtime: 500.0, duration: 0.4, bpm: 128, bpmSource: .analyzed, musicalKey: MusicalKey(parsing: "Am"), keySource: .analyzed, musicalAnalysisStatus: .done)
        ])
        let dummyVec = AudioFeatureExtractor.encodeFloat16Vector([Float](repeating: 0.05, count: 512))
        try await index.upsertEmbedding(
            path: "/OldLib/Classic Kick.wav",
            fileSize: 12345,
            mtime: 500.0,
            modelVersion: FileMetadataRecord.currentEmbeddingModelVersion,
            dimensions: 512,
            vectorFloat16Data: dummyVec,
            status: .done
        )
        try await index.recordDropUsage(entries: hits, at: 1700001000.0)

        // Unchanged rescan -> zero writes, all current caches + usage history survive!
        #expect(try await index.syncLibrary(libraryID: libID, entries: [kickEntry]) == false)
        let preservedMeta = await index.metadata(forPath: "/OldLib/Classic Kick.wav")
        #expect(preservedMeta?.bpm == 128)
        #expect(preservedMeta?.musicalKey == MusicalKey(parsing: "Am"))
        #expect(await index.embeddingVectorRecord(forPath: "/OldLib/Classic Kick.wav")?.modelVersion == FileMetadataRecord.currentEmbeddingModelVersion)
        #expect(await index.usageStats(forPath: "/OldLib/Classic Kick.wav")?.useCount == 8)

        // Protect registered folders and preferences independently of the disposable index projection.
        let settingsURL = tmpDir.appendingPathComponent("settings.json")
        let settingsData = Data("""
            {"activationMode":"allowlist","allowedApps":[],"libraries":[{"id":"\(libID.uuidString)","path":"/OldLib",
            "displayName":"OldLib","addedDate":0}],"launchAtLogin":true}
            """.utf8)
        try settingsData.write(to: settingsURL)
        let settings = SettingsStore(storageURL: settingsURL).settings
        #expect(settings.libraries.map(\.id) == [libID])
        #expect(settings.libraries.first?.path == "/OldLib" && settings.launchAtLogin && settings.backgroundAnalysisEnabled)
        #expect(try Data(contentsOf: settingsURL) == settingsData)
    }

    @Test("Cache schema rebuild preserves user metadata corrections as user data")
    func schemaRebuildPreservesUserMetadataOverrides() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_override_schema_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let dbURL = tmpDir.appendingPathComponent("search_index.sqlite")
        let entry = FileEntry(path: "/Lib/Bass Corrected.wav", fileSize: 1234, modificationTime: 100)
        let override = UserMetadataOverride(bpm: .set(126), key: .set(MusicalKey(parsing: "Cm")!))

        var index: SQLiteSearchIndex? = try SQLiteSearchIndex(databaseURL: dbURL)
        _ = try await index?.setUserMetadataOverride(override, for: entry)
        #expect(await index?.userMetadataOverride(forPath: entry.path) == override)
        index = nil

        var rawDB: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK)
        let staleVersion = SQLiteSearchIndex.currentSchemaVersion - 1
        #expect(sqlite3_exec(rawDB, "PRAGMA user_version = \(staleVersion);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(rawDB)

        let rebuilt = try SQLiteSearchIndex(databaseURL: dbURL)
        #expect(await rebuilt.schemaVersion() == SQLiteSearchIndex.currentSchemaVersion)
        #expect(await rebuilt.userMetadataOverride(forPath: entry.path) == override)
        let synthesized = await rebuilt.metadata(forPath: entry.path)
        #expect(synthesized?.bpm == 126 && synthesized?.bpmSource == .user)
        #expect(synthesized?.musicalKey == MusicalKey(parsing: "Cm") && synthesized?.keySource == .user)

        try await rebuilt.upsertMetadata([
            FileMetadataRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
                               duration: 2, bpm: 96, bpmSource: .analyzed, musicalAnalysisStatus: .done)
        ])
        let effective = await rebuilt.metadata(forPath: entry.path)
        #expect(effective?.duration == 2)
        #expect(effective?.bpm == 126 && effective?.bpmSource == .user)
    }

    // MARK: - Binary Fixture Builders

    private func buildWAVWithStudioChunks(
        sampleRate: UInt32,
        channels: UInt16,
        bitDepth: UInt16,
        sampleFrames: Int,
        acidBPM: Float,
        acidIsOneShot: Bool,
        smplUnityNote: UInt32,
        infoGenre: String,
        infoTitle: String,
        paddingChunks: Int = 0
    ) -> Data {
        func appendLE16(_ d: inout Data, _ v: UInt16) {
            d.append(UInt8(v & 0xFF)); d.append(UInt8((v >> 8) & 0xFF))
        }
        func appendLE32(_ d: inout Data, _ v: UInt32) {
            d.append(UInt8(v & 0xFF)); d.append(UInt8((v >> 8) & 0xFF))
            d.append(UInt8((v >> 16) & 0xFF)); d.append(UInt8((v >> 24) & 0xFF))
        }
        func makeChunk(_ id: String, body: Data) -> Data {
            var c = Data(id.utf8)
            appendLE32(&c, UInt32(body.count))
            c.append(body)
            if body.count % 2 == 1 { c.append(0) }
            return c
        }

        // fmt chunk
        var fmt = Data()
        let blockAlign = channels * (bitDepth / 8)
        appendLE16(&fmt, 1) // PCM
        appendLE16(&fmt, channels)
        appendLE32(&fmt, sampleRate)
        appendLE32(&fmt, sampleRate * UInt32(blockAlign))
        appendLE16(&fmt, blockAlign)
        appendLE16(&fmt, bitDepth)

        // data chunk (silence)
        let dataBody = Data(count: sampleFrames * Int(blockAlign))

        // acid chunk (24 bytes)
        var acid = Data()
        let flags: UInt32 = (acidIsOneShot ? 0x01 : 0x00) // bit 1 = 0 -> rootNote not set in acid, so smpl unity note is used
        appendLE32(&acid, flags)
        appendLE16(&acid, 60)
        appendLE16(&acid, 0x8000)
        appendLE32(&acid, 0)
        appendLE32(&acid, 4) // beats
        appendLE16(&acid, 4)
        appendLE16(&acid, 4)
        appendLE32(&acid, acidBPM.bitPattern)

        // smpl chunk (36 bytes header)
        var smpl = Data()
        appendLE32(&smpl, 0) // manufacturer
        appendLE32(&smpl, 0) // product
        appendLE32(&smpl, UInt32(1_000_000_000 / sampleRate)) // sample period
        appendLE32(&smpl, smplUnityNote)
        appendLE32(&smpl, 0) // pitch fraction
        appendLE32(&smpl, 0) // SMPTE format
        appendLE32(&smpl, 0) // SMPTE offset
        appendLE32(&smpl, 0) // num loops
        appendLE32(&smpl, 0) // sampler data

        // LIST/INFO chunk
        var infoBody = Data("INFO".utf8)
        infoBody.append(makeChunk("IGNR", body: Data((infoGenre + "\0").utf8)))
        infoBody.append(makeChunk("INAM", body: Data((infoTitle + "\0").utf8)))

        var body = Data("WAVE".utf8)
        body.append(makeChunk("fmt ", body: fmt))
        body.append(makeChunk("data", body: dataBody))
        for _ in 0..<paddingChunks { body.append(makeChunk("JUNK", body: Data([0x42]))) }
        body.append(makeChunk("acid", body: acid))
        body.append(makeChunk("smpl", body: smpl))
        body.append(makeChunk("LIST", body: infoBody))

        var riff = Data("RIFF".utf8)
        appendLE32(&riff, UInt32(body.count))
        riff.append(body)
        return riff
    }

    private func buildMinimalSMF(track: [UInt8]) -> Data {
        var bytes: [UInt8] = [
            0x4D, 0x54, 0x68, 0x64,
            0x00, 0x00, 0x00, 0x06,
            0x00, 0x00, 0x00, 0x01,
            0x01, 0xE0, // 480 PPQN
            0x4D, 0x54, 0x72, 0x6B
        ]
        let len = UInt32(track.count)
        bytes.append(contentsOf: [
            UInt8((len >> 24) & 0xFF),
            UInt8((len >> 16) & 0xFF),
            UInt8((len >> 8) & 0xFF),
            UInt8(len & 0xFF)
        ])
        bytes.append(contentsOf: track)
        return Data(bytes)
    }
}
