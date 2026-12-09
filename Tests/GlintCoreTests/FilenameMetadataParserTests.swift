import Testing
import Foundation
import AVFAudio
import AudioToolbox
@testable import GlintCore

@Suite("Filename Metadata Parsing, Precedence, Conflict Resolution & Root Search Tests")
struct FilenameMetadataParserTests {
    // MARK: - 1. Prompt Specification Examples & Commercial Sample Pack Naming

    @Test("Extracts BPM, MusicalKey, and RootNote candidates from all specification examples and commercial sample packs")
    func promptAndCommercialSamplePackExamples() {
        // Prompt Table Examples
        let ex1 = FilenameMetadataParser.parse(fileName: "House_Drum_Loop_128BPM.wav")
        #expect(ex1.bpm == 128.0)
        #expect(ex1.bpmIsExplicit)
        #expect(ex1.bpmConfidence >= 0.90)
        #expect(ex1.musicalKey == nil)
        #expect(ex1.rootNote == nil)

        let ex2 = FilenameMetadataParser.parse(fileName: "FB_Chords_150_F#m.wav")
        #expect(ex2.bpm == 150.0)
        #expect(ex2.musicalKey == MusicalKey(parsing: "F#m"))
        #expect(ex2.keyConfidence >= 0.90)
        #expect(ex2.rootNote == nil)

        let ex3 = FilenameMetadataParser.parse(fileName: "Bass_Loop_132_Am.wav")
        #expect(ex3.bpm == 132.0)
        #expect(ex3.musicalKey == MusicalKey(parsing: "Am"))
        #expect(ex3.rootNote == nil)

        let ex4 = FilenameMetadataParser.parse(fileName: "808_Kick_01_C.wav")
        #expect(ex4.bpm == nil)
        #expect(ex4.musicalKey == nil)
        #expect(ex4.rootNote?.pitchClass == 0) // C
        #expect(ex4.rootNote?.octave == nil)
        #expect(ex4.rootNoteIsCandidate)

        let ex5 = FilenameMetadataParser.parse(fileName: "TR-808_Kick_01.wav")
        #expect(ex5.bpm == nil)
        #expect(ex5.musicalKey == nil)
        #expect(ex5.rootNote == nil)

        // Commercial pack conventions (Splice / Loopmasters / Cymatics / KSHMR / Ableton)
        let c1 = FilenameMetadataParser.parse(fileName: "124bpm_Tech_House_Top_Loop.wav")
        #expect(c1.bpm == 124.0)
        #expect(c1.bpmIsExplicit)

        let c2 = FilenameMetadataParser.parse(fileName: "BPM140_Trap_Hihat_Loop.wav")
        #expect(c2.bpm == 140.0)
        #expect(c2.bpmIsExplicit)

        let c3 = FilenameMetadataParser.parse(fileName: "Cymatics - Odyssey Melody Loop 126 BPM - D# Min.wav")
        #expect(c3.bpm == 126.0)
        #expect(c3.musicalKey == MusicalKey(parsing: "D#m"))

        let c4 = FilenameMetadataParser.parse(fileName: "KSHMR_Synth_Loop_128_Fmaj.wav")
        #expect(c4.bpm == 128.0)
        #expect(c4.musicalKey == MusicalKey(parsing: "F"))

        let c5 = FilenameMetadataParser.parse(fileName: "VEE_Piano_120_C_Minor.wav")
        #expect(c5.bpm == 120.0)
        #expect(c5.musicalKey == MusicalKey(parsing: "Cm"))

        let c6 = FilenameMetadataParser.parse(fileName: "DnB_Break_174.5BPM_Gm.wav")
        #expect(c6.bpm == 174.5)
        #expect(c6.musicalKey == MusicalKey(parsing: "Gm"))

        let c7 = FilenameMetadataParser.parse(fileName: "Sub_Bass_F#1.wav")
        #expect(c7.bpm == nil)
        #expect(c7.musicalKey == nil)
        #expect(c7.rootNote?.pitchClass == 6)
        #expect(c7.rootNote?.octave == 1)
        #expect(c7.rootNote?.midiNote == 30)

        let c8 = FilenameMetadataParser.parse(fileName: "808_Slide_G#2_OneShot.wav")
        #expect(c8.bpm == nil)
        #expect(c8.musicalKey == nil)
        #expect(c8.rootNote?.pitchClass == 8)
        #expect(c8.rootNote?.octave == 2)
        #expect(c8.isLikelyOneShotName)

        let c9 = FilenameMetadataParser.parse(fileName: "[128] [F#m] Deep_Pad_Loop.wav")
        #expect(c9.bpm == 128.0)
        #expect(c9.musicalKey == MusicalKey(parsing: "F#m"))

        let c10 = FilenameMetadataParser.parse(fileName: "Chords_EbMaj_118.wav")
        #expect(c10.bpm == 118.0)
        #expect(c10.musicalKey == MusicalKey(parsing: "Eb"))

        let c11 = FilenameMetadataParser.parse(fileName: "Loop_130-Bm.wav")
        #expect(c11.bpm == 130.0)
        #expect(c11.musicalKey == MusicalKey(parsing: "Bm"))
    }

    // MARK: - 2. False-Positive Rejection Matrix

    @Test("Rejects hardware model numbers, zero-padded indices, technical units, acronyms, and variant letters")
    func rejectsFalsePositivesCleanly() {
        let shouldHaveNoBPM: [String] = [
            "TR-808_Kick_01.wav",
            "TR-909_Snare_02.wav",
            "TB-303_Acid_Hit.wav",
            "SH-101_Bass_Shot.wav",
            "Juno-106_Pad.wav",
            "MPC-2000_Kit.wav",
            "LA-2A_Vocal_Test.wav",
            "1176_Drum_Bus.wav",
            "Kick_080.wav",
            "Snare_095.wav",
            "Hat_120_OneShot.wav",
            "Synth_Take_102.wav",
            "Loop_v120.wav",
            "Sine_120Hz.wav",
            "Kick_48k_24bit.wav",
            "Reverb_100ms.wav",
            "EQ_150Hz_Boost.wav",
            "Pack_Vol_108.wav"
        ]
        for name in shouldHaveNoBPM {
            let parsed = FilenameMetadataParser.parse(fileName: name)
            #expect(parsed.bpm == nil, "Unexpected BPM \(String(describing: parsed.bpm)) extracted from '\(name)'")
        }

        let shouldHaveNoKey: [String] = [
            "FM_Bass_01.wav",
            "AM_Radio_FX.wav",
            "GM_Drum_Kit.wav",
            "DM_Loop_01.wav",
            "CM_Pack_Kick.wav",
            "Bass_Part_A.wav",
            "Drum_Var_B.wav",
            "HH_C.wav",
            "FX_Rise_01.wav",
            "808_Kick_01_C.wav",
            "Sub_Bass_F#1.wav"
        ]
        for name in shouldHaveNoKey {
            let parsed = FilenameMetadataParser.parse(fileName: name)
            #expect(parsed.musicalKey == nil, "Unexpected Key \(String(describing: parsed.musicalKey)) extracted from '\(name)'")
        }

        // Unpitched / non-root variant letters must not be mistaken for RootNote
        for name in ["Bass_Part_A.wav", "Drum_Var_B.wav", "HH_C.wav", "Snare_Take_D.wav", "FX_Rise_E.wav"] {
            let parsed = FilenameMetadataParser.parse(fileName: name)
            #expect(parsed.rootNote == nil, "Unexpected RootNote \(String(describing: parsed.rootNote)) extracted from '\(name)'")
        }
    }

    // MARK: - 3. Source Precedence, Conflict Notes, Phase-1 Skip & Root Search Integration

    @Test("Preserves embedded metadata over filename, records BPM conflicts, skips redundant analysis, and supports root: queries")
    func precedenceConflictsSkipAndRootSearch() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_fn_meta_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Helper to write a 2.0s WAV with optional embedded ACID BPM
        func writeWAV(name: String, duration: Double = 2.0, embeddedBPM: Double? = nil) throws -> URL {
            let sr = 44100.0
            let frames = Int(sr * duration)
            let url = dir.appendingPathComponent(name)
            let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
            buffer.frameLength = AVAudioFrameCount(frames)
            for i in 0..<frames {
                buffer.floatChannelData![0][i] = Float(sin(2.0 * .pi * 65.406 * Double(i) / sr) * 0.6) // C2
            }
            do {
                let file = try AVAudioFile(forWriting: url, settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: sr,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false
                ])
                try file.write(from: buffer)
            }
            if let bpm = embeddedBPM {
                var handle: AudioFileID?
                let openStatus = AudioFileOpenURL(url as CFURL, .readWritePermission, kAudioFileWAVEType, &handle)
                try #require(openStatus == noErr)
                let file = try #require(handle)
                defer { AudioFileClose(file) }
                // A test-only ACID payload: loop flag clear, tempo at offset 20.
                var acid = Data(count: 20)
                var bits = Float(bpm).bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { acid.append(contentsOf: $0) }
                let status = acid.withUnsafeBytes {
                    AudioFileSetUserData(file, 0x61636964 /* acid */, 0, UInt32($0.count), $0.baseAddress!)
                }
                try #require(status == noErr)
            }
            return url
        }

        // Case A: Embedded 128 BPM vs Filename 140 BPM -> embedded wins, conflict note recorded!
        let conflictURL = try writeWAV(name: "Drum_Loop_140BPM_Am.wav", duration: 2.0, embeddedBPM: 128.0)
        let conflictEntry = FileEntry(path: conflictURL.path, fileSize: 1000, modificationTime: 10)
        let conflictMeta = MetadataExtractor.extractFastMetadata(for: conflictEntry)
        #expect(conflictMeta.bpm == 128.0)
        #expect(conflictMeta.bpmSource == .embedded)
        #expect(conflictMeta.bpmConflictNote?.contains("140") == true)
        #expect(conflictMeta.musicalKey == MusicalKey(parsing: "Am"))
        #expect(conflictMeta.keySource == .filename)
        // Both BPM (embedded) and Key (high-conf filename) are known -> Phase 1 marks musicalAnalysisStatus == .done!
        #expect(conflictMeta.musicalAnalysisStatus == .done)

        // Case B: Filename has both BPM & Key (`FB_Chords_150_F#m.wav`) -> Phase 1 skips audio musical analysis!
        let bothURL = try writeWAV(name: "FB_Chords_150_F#m.wav", duration: 2.0)
        let bothEntry = FileEntry(path: bothURL.path, fileSize: 1000, modificationTime: 10)
        let bothMeta = MetadataExtractor.extractFastMetadata(for: bothEntry)
        #expect(bothMeta.bpm == 150.0)
        #expect(bothMeta.bpmSource == .filename)
        #expect(bothMeta.musicalKey == MusicalKey(parsing: "F#m"))
        #expect(bothMeta.keySource == .filename)
        #expect(bothMeta.musicalAnalysisStatus == .done)

        // Case C: Bare root filename (`808_Kick_01_C.wav`) refined with octave via commitMusicalAnalysis!
        let rootURL = try writeWAV(name: "808_Kick_01_C.wav", duration: 0.65)
        let libID = UUID()
        let rootAttrs = try FileManager.default.attributesOfItem(atPath: rootURL.path)
        let rootEntry = FileEntry(
            path: rootURL.path,
            displayParentPath: "Pack",
            libraryID: libID,
            libraryName: "Pack",
            fileSize: (rootAttrs[.size] as? NSNumber)?.int64Value ?? 100,
            modificationTime: (rootAttrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 10
        )
        let rootMeta = MetadataExtractor.extractFastMetadata(for: rootEntry)
        #expect(rootMeta.rootNote?.pitchClass == 0)
        #expect(rootMeta.rootNote?.octave == nil)
        #expect(rootMeta.rootNoteSource == .filename)

        // Persist in SQLite and verify octave refinement + `root:` search filter!
        let index = try SQLiteSearchIndex(databaseURL: dir.appendingPathComponent("fn.sqlite"))
        try await index.syncLibrary(libraryID: libID, entries: [rootEntry])
        try await index.upsertMetadata([rootMeta])

        // Commit analyzed root C2 -> refines bare filename C into C2 while keeping source = .filename
        try await index.commitMusicalAnalysis(
            path: rootEntry.path,
            bpm: nil,
            bpmConfidence: nil,
            musicalKey: nil,
            rootNote: RootNote(pitchClass: 0, octave: 2, midiNote: 36),
            rootNoteConfidence: 0.96,
            status: .notApplicable,
            version: FileMetadataRecord.currentMusicalAnalysisVersion
        )
        let refreshed = await index.metadata(forPath: rootEntry.path)
        #expect(refreshed?.rootNote?.pitchClass == 0)
        #expect(refreshed?.rootNote?.octave == 2)
        #expect(refreshed?.rootNoteSource == .filename)

        // Query via `root:C`, `note:C2`, and `-root:A`
        let hitC = try await index.search(query: SearchQuery("root:C"), activeLibraryIDs: [libID])
        #expect(hitC.count == 1 && hitC[0].path == rootEntry.path)

        let hitC2 = try await index.search(query: SearchQuery("note:C2"), activeLibraryIDs: [libID])
        #expect(hitC2.count == 1 && hitC2[0].path == rootEntry.path)

        let missC1 = try await index.search(query: SearchQuery("root:C1"), activeLibraryIDs: [libID])
        #expect(missC1.isEmpty)

        let missNeg = try await index.search(query: SearchQuery("-root:C"), activeLibraryIDs: [libID])
        #expect(missNeg.isEmpty)
    }
}
