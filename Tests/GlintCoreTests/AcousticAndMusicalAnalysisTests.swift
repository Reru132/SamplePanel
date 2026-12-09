import Testing
import Foundation
import AVFAudio
import SQLite3
@testable import GlintCore

@Suite("Acoustic Similarity, Musical BPM/Key Gates & Background Pipeline Tests")
struct AcousticAndMusicalAnalysisTests {
    // MARK: - Synthetic Musical Audio Generators

    private func writeWAV(url: URL, sampleRate: Double = 44100, samples: [Float]) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ])
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buf.frameLength = AVAudioFrameCount(samples.count)
        let ptr = buf.floatChannelData![0]
        for i in 0..<samples.count { ptr[i] = max(-0.98, min(0.98, samples[i])) }
        try file.write(from: buf)
    }

    private func lcg(_ s: inout UInt64) -> Double {
        s = s &* 6364136223846793005 &+ 1442695040888963407
        return Double(Int64(bitPattern: s)) / Double(Int64.max)
    }

    private func makeKick(sr: Double = 44100, dur: Double = 0.25, f0: Double = 165, f1: Double = 52, decay: Double = 0.085, drive: Double = 1.0) -> [Float] {
        let n = Int(sr * dur); var out = [Float](repeating: 0, count: n); var ph = 0.0
        for i in 0..<n {
            let t = Double(i) / sr
            let f = f1 + (f0 - f1) * exp(-t / 0.022)
            ph += 2.0 * .pi * f / sr
            out[i] = Float(tanh(sin(ph) * exp(-t / decay) * drive) * 0.85)
        }
        return out
    }

    private func makeSnare(sr: Double = 44100, dur: Double = 0.24, bodyHz: Double = 200, decay: Double = 0.08, seed: UInt64 = 10) -> [Float] {
        let n = Int(sr * dur); var out = [Float](repeating: 0, count: n); var s = seed; var prev = 0.0
        for i in 0..<n {
            let t = Double(i) / sr
            let w = lcg(&s); let hp = w - 0.65 * prev; prev = w
            out[i] = Float((sin(2 * .pi * bodyHz * t) * exp(-t / 0.03) * 0.5 + hp * exp(-t / decay) * 0.6) * 0.8)
        }
        return out
    }

    private func makeHat(sr: Double = 44100, dur: Double = 0.08, decay: Double = 0.022, seed: UInt64 = 50) -> [Float] {
        let n = Int(sr * dur); var out = [Float](repeating: 0, count: n); var s = seed; var p1 = 0.0; var p2 = 0.0
        for i in 0..<n {
            let t = Double(i) / sr
            let w = lcg(&s); let hp = w - 1.5 * p1 + 0.6 * p2; p2 = p1; p1 = w
            out[i] = Float(hp * exp(-t / decay) * 0.6)
        }
        return out
    }

    private func makeBassNote(sr: Double = 44100, dur: Double = 4.0, freq: Double = 110.0) -> [Float] {
        let n = Int(sr * dur); var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sr
            let env = min(1.0, t / 0.01) * min(1.0, max(0.0, (dur - t) / 0.05))
            let val = sin(2 * .pi * freq * t) * 0.72 + sin(4 * .pi * freq * t) * 0.20 + sin(6 * .pi * freq * t) * 0.08
            out[i] = Float(val * env * 0.75)
        }
        return out
    }

    private func makeChordPad(sr: Double = 44100, dur: Double = 4.0, freqs: [Double]) -> [Float] {
        let n = Int(sr * dur); var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sr
            let env = min(1.0, t / 0.35) * min(1.0, max(0.0, (dur - t) / 0.4))
            var sum = 0.0
            for f in freqs {
                sum += sin(2 * .pi * f * t) * 0.65 + sin(4 * .pi * f * t) * 0.22
            }
            out[i] = Float((sum / Double(freqs.count)) * env * 0.7)
        }
        return out
    }

    private func makeDrumLoop(sr: Double = 44100, bpm: Double, bars: Int) -> [Float] {
        let beatDur = 60.0 / bpm
        let totalDur = beatDur * 4.0 * Double(bars)
        let n = Int(sr * totalDur)
        var out = [Float](repeating: 0, count: n)
        let k = makeKick(sr: sr, dur: 0.22)
        let sn = makeSnare(sr: sr, dur: 0.20)
        let h = makeHat(sr: sr, dur: 0.08)
        func mix(_ src: [Float], at beat: Double, gain: Float) {
            let start = Int(beat * beatDur * sr)
            for j in 0..<src.count where start + j < n { out[start + j] += src[j] * gain }
        }
        for bar in 0..<bars {
            let b = Double(bar * 4)
            mix(k, at: b + 0.0, gain: 0.9); mix(k, at: b + 2.0, gain: 0.85)
            mix(sn, at: b + 1.0, gain: 0.8); mix(sn, at: b + 3.0, gain: 0.8)
            for s in 0..<8 { mix(h, at: b + Double(s) * 0.5, gain: 0.4) }
        }
        return out
    }

    /// Two-bar loop whose kick pattern changes between bars and whose hats use swing and
    /// deterministic microtiming. The complete two-bar cycle is exact, but individual bars do
    /// not repeat, reproducing the weak-grid case that lag-domain stability gates often reject.
    private func makeWeakGridDrumLoop(sr: Double = 44100, bpm: Double) -> [Float] {
        let beatDur = 60.0 / bpm
        let n = Int(sr * beatDur * 8.0)
        var out = [Float](repeating: 0, count: n)
        let k = makeKick(sr: sr, dur: 0.18)
        let sn = makeSnare(sr: sr, dur: 0.18)
        let h = makeHat(sr: sr, dur: 0.05)
        func mix(_ src: [Float], at beat: Double, gain: Float) {
            let microtiming = 0.006 * sin(beat * 3.7)
            let start = Int((beat + microtiming) * beatDur * sr)
            guard start >= 0 else { return }
            for j in 0..<src.count where start + j < n { out[start + j] += src[j] * gain }
        }
        for bar in 0..<2 {
            let b = Double(bar * 4)
            mix(sn, at: b + 1.0, gain: 0.8)
            mix(sn, at: b + 3.0, gain: 0.8)
            for eighth in 0..<8 {
                mix(h, at: b + Double(eighth) * 0.5 + (eighth % 2 == 1 ? 0.035 : 0.0), gain: 0.35)
            }
            if bar == 0 {
                mix(k, at: b + 0.0, gain: 0.9)
                mix(k, at: b + 2.0, gain: 0.85)
                mix(k, at: b + 2.5, gain: 0.6)
            } else {
                mix(k, at: b + 0.0, gain: 0.9)
                mix(k, at: b + 1.75, gain: 0.75)
                mix(k, at: b + 2.75, gain: 0.65)
            }
        }
        return out
    }

    // MARK: - 1. Acoustic Similarity Quality (CreateMLComponents.AudioFeaturePrint)

    @Test("AudioFeaturePrint clusters kicks, 808s, snares, hats, pads, and drum loops cleanly and handles short & 45s long files")
    func acousticSimilarityQualityAndEdgeLengths() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_sim_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let corpus: [(String, [Float])] = [
            ("kick_tight_1.wav", makeKick(dur: 0.22, f0: 170, f1: 54, decay: 0.075)),
            ("kick_tight_2.wav", makeKick(dur: 0.25, f0: 160, f1: 52, decay: 0.085)),
            ("kick_808_1.wav",   makeKick(dur: 0.85, f0: 95,  f1: 40, decay: 0.38)),
            ("kick_808_2.wav",   makeKick(dur: 0.90, f0: 100, f1: 42, decay: 0.42)),
            ("snare_dry_1.wav",  makeSnare(dur: 0.22, bodyHz: 210, decay: 0.07, seed: 11)),
            ("snare_dry_2.wav",  makeSnare(dur: 0.24, bodyHz: 195, decay: 0.08, seed: 22)),
            ("hat_closed_1.wav", makeHat(dur: 0.07, decay: 0.018, seed: 33)),
            ("hat_closed_2.wav", makeHat(dur: 0.08, decay: 0.022, seed: 44)),
            ("pad_Am_1.wav",     makeChordPad(dur: 4.0, freqs: [220, 261.63, 329.63])),
            ("pad_Cmaj_2.wav",   makeChordPad(dur: 4.0, freqs: [261.63, 329.63, 392.0])),
            ("drumloop_128_1.wav", makeDrumLoop(bpm: 128, bars: 2)),
            ("drumloop_128_2.wav", makeDrumLoop(bpm: 128, bars: 4)),
            ("pad_long_45s.wav", makeChordPad(dur: 45.0, freqs: [220, 261.63, 329.63]))
        ]

        let libID = UUID()
        let index = try SQLiteSearchIndex(databaseURL: dir.appendingPathComponent("sim.sqlite"))
        var entries: [FileEntry] = []

        for (name, samples) in corpus {
            let url = dir.appendingPathComponent(name)
            try writeWAV(url: url, samples: samples)
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            entries.append(FileEntry(path: url.path, displayParentPath: "TestLib", libraryID: libID, libraryName: "TestLib", fileSize: size, modificationTime: mtime))
        }
        try await index.syncLibrary(libraryID: libID, entries: entries)

        let engine = SimilaritySearchEngine(searchIndex: index)
        let settings = SettingsStore(storageURL: dir.appendingPathComponent("settings.json"))
        let coordinator = BackgroundAnalysisCoordinator(
            searchIndex: index,
            settingsStore: settings,
            activeLibraryIDsProvider: { [libID] }
        )

        // Run Pass 1 (Metadata) & Pass 2 (Embeddings) synchronously
        let t0 = CFAbsoluteTimeGetCurrent()
        await coordinator.runFullPassSynchronously(includeEmbeddings: true, includeMusical: false)
        let extractTotalMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        // Verify incremental second pass skips all already-analyzed files!
        let tInc0 = CFAbsoluteTimeGetCurrent()
        await coordinator.runFullPassSynchronously(includeEmbeddings: true, includeMusical: false)
        let incMs = (CFAbsoluteTimeGetCurrent() - tInc0) * 1000.0
        print(String(format: "[BENCH] 13-sample initial Meta+AudioFeaturePrint=%.1f ms, incremental no-op=%.2f ms", extractTotalMs, incMs))
        #expect(incMs < 50.0)

        let summary = await index.analysisProgressSummary(activeLibraryIDs: [libID])
        #expect(summary.embeddingsReadyCount == corpus.count)

        // Evaluate Top-1 same-subtype accuracy for all pairs
        let expectedPairs: [(String, String)] = [
            ("kick_tight_1.wav", "kick_tight_2.wav"),
            ("kick_808_1.wav", "kick_808_2.wav"),
            ("snare_dry_1.wav", "snare_dry_2.wav"),
            ("hat_closed_1.wav", "hat_closed_2.wav"),
            ("drumloop_128_1.wav", "drumloop_128_2.wav")
        ]
        for (seedName, expectedTop) in expectedPairs {
            let seed = try #require(entries.first(where: { $0.name == seedName }))
            let res = try await engine.findSimilar(to: seed, activeLibraryIDs: [libID], limit: 5)
            #expect(res.matches.first?.entry.name == expectedTop)
            // Seed itself must never appear in results
            #expect(!res.matches.contains(where: { $0.entry.path == seed.path }))
        }

        // Pad 45s long file should match short pad_Am / pad_Cmaj at the top!
        let longPad = try #require(entries.first(where: { $0.name == "pad_long_45s.wav" }))
        let longRes = try await engine.findSimilar(to: longPad, activeLibraryIDs: [libID], limit: 3)
        #expect(longRes.matches.first?.entry.name.hasPrefix("pad_") == true)

        // On-the-fly unregistered seed (never indexed in SQLite!) returns immediate valid matches!
        let unregURL = dir.appendingPathComponent("unregistered_kick.wav")
        try writeWAV(url: unregURL, samples: makeKick(dur: 0.24, f0: 162, f1: 53, decay: 0.08))
        let unregSeed = FileEntry(path: unregURL.path, fileSize: 20_000, modificationTime: 100)
        let unregRes = try await engine.findSimilar(to: unregSeed, activeLibraryIDs: [libID], limit: 5)
        #expect(unregRes.matches.first?.entry.name.hasPrefix("kick_tight") == true)
    }

    // MARK: - 2. Scale Benchmark: 20,000 × 512 Exact Accelerate Cosine Similarity

    @Test("Benchmark: 20,000 x 512 Accelerate vDSP_mmul exact similarity search latency & Float16 storage footprint")
    func similarityScaleBenchmark() {
        let rowCount = 20_000
        let dims = 512
        var matrix = [Float](repeating: 0.01, count: rowCount * dims)
        // Plant an exact match at row 12,345
        var query = [Float](repeating: 0, count: dims)
        let invSqrt = 1.0 / sqrt(Float(dims))
        for d in 0..<dims {
            let v: Float = (d % 2 == 0) ? invSqrt : -invSqrt
            query[d] = v
            matrix[12_345 * dims + d] = v
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        let scores = SimilaritySearchEngine.computeCosineScores(matrix: matrix, rowCount: rowCount, dimensions: dims, query: query)
        let queryMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        let float16BytesPerFile = AudioFeatureExtractor.encodeFloat16Vector(query).count
        let totalStorageMB = Double(float16BytesPerFile * rowCount) / (1024.0 * 1024.0)
        print(String(format: "[BENCH] 20,000x512 exact vDSP_mmul cosine=%.2f ms, Float16 storage=%d B/file (%.1f MB for 20k)", queryMs, float16BytesPerFile, totalStorageMB))

        #expect(scores.count == rowCount)
        #expect(abs(scores[12_345] - 1.0) < 0.001)
        #expect(float16BytesPerFile == 1024)
        #expect(queryMs < 50.0)
    }

    // MARK: - 3. DSP Anti-Hallucination & Single-Note vs Tonality Separation Tests

    @Test("Production DSP musical analysis separates single-note pitch from key and rejects drum-key & pad-BPM hallucinations")
    func dspAndMusicalAcceptanceGates() {
        // A. Single static sustained bass note A2 (110 Hz, 4s) -> MUST reject major/minor Key, report RootNote A, reject BPM!
        let singleNoteOutcome = MusicalAnalyzer.analyze(
            monoSamples: makeBassNote(dur: 4.0, freq: 110.0),
            sampleRate: 44100,
            fileDuration: 4.0
        )
        #expect(singleNoteOutcome.status == .done)
        #expect(singleNoteOutcome.bpm == nil)
        #expect(singleNoteOutcome.musicalKey == nil)
        #expect(singleNoteOutcome.rootNote?.pitchClass == 9) // A!

        // B. Pure drum loop (128 BPM, 4 bars) -> MUST accept BPM ~128, MUST reject hallucinated Key!
        let drumSamples = makeDrumLoop(bpm: 128, bars: 4)
        let drumOutcome = MusicalAnalyzer.analyze(
            monoSamples: drumSamples,
            sampleRate: 44100,
            fileDuration: Double(drumSamples.count) / 44100.0
        )
        #expect(drumOutcome.status == .done)
        #expect(drumOutcome.bpm != nil && abs(drumOutcome.bpm! - 128.0) <= 1.0)
        #expect(drumOutcome.musicalKey == nil)

        // C. Arhythmic sustained chord pad (Am triad, 4s) -> MUST accept Key Am, MUST reject hallucinated BPM!
        let padOutcome = MusicalAnalyzer.analyze(
            monoSamples: makeChordPad(dur: 4.0, freqs: [220, 261.63, 329.63]),
            sampleRate: 44100,
            fileDuration: 4.0
        )
        #expect(padOutcome.status == .done)
        #expect(padOutcome.bpm == nil)
        #expect(padOutcome.musicalKey == MusicalKey(parsing: "Am"))
        #expect(padOutcome.rootNote == nil)
    }

    // MARK: - 4. Live End-to-End Pure DSP Musical Analysis Verification

    @Test("Live musical DSP end-to-end verification on drum loop, chord pad, single bass note, and short kick")
    func liveMusicalDSPVerification() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_dsp_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Short kick (0.25s) -> skipped cleanly (.notApplicable) in < 1ms!
        let kickURL = dir.appendingPathComponent("kick.wav")
        try writeWAV(url: kickURL, samples: makeKick(dur: 0.25))
        let kickFast = MetadataExtractor.extractFastMetadata(for: FileEntry(path: kickURL.path))
        #expect(kickFast.musicalAnalysisStatus == .notApplicable)
        let kickRes = await MusicalAnalyzer.analyze(url: kickURL, existingMetadata: kickFast)
        #expect(kickRes.status == .notApplicable)
        #expect(kickRes.bpm == nil && kickRes.musicalKey == nil)

        // 2. Pure 128 BPM drum loop (2 bars = 3.75s) -> accurate BPM (~128), NO hallucinated key!
        let loopURL = dir.appendingPathComponent("drumloop.wav")
        try writeWAV(url: loopURL, samples: makeDrumLoop(bpm: 128, bars: 2))
        let loopFast = MetadataExtractor.extractFastMetadata(for: FileEntry(path: loopURL.path))
        let loopRes = await MusicalAnalyzer.analyze(url: loopURL, existingMetadata: loopFast)
        #expect(loopRes.status == .done)
        #expect(loopRes.bpm != nil && abs(loopRes.bpm! - 128.0) <= 1.0)
        #expect(loopRes.musicalKey == nil)

        // 3. Sustained Am triad pad (4s) -> accurate Am key, NO hallucinated BPM!
        let padURL = dir.appendingPathComponent("pad_Am.wav")
        try writeWAV(url: padURL, samples: makeChordPad(dur: 4.0, freqs: [220, 261.63, 329.63]))
        let padFast = MetadataExtractor.extractFastMetadata(for: FileEntry(path: padURL.path))
        let padRes = await MusicalAnalyzer.analyze(url: padURL, existingMetadata: padFast)
        #expect(padRes.status == .done)
        #expect(padRes.bpm == nil)
        #expect(padRes.musicalKey == MusicalKey(parsing: "Am"))

        // 4. Single sustained bass note A2 (4s) -> NO BPM, NO major/minor Key, RootNote = A!
        let bassURL = dir.appendingPathComponent("bass_A2.wav")
        try writeWAV(url: bassURL, samples: makeBassNote(dur: 4.0, freq: 110.0))
        let bassFast = MetadataExtractor.extractFastMetadata(for: FileEntry(path: bassURL.path))
        let bassRes = await MusicalAnalyzer.analyze(url: bassURL, existingMetadata: bassFast)
        #expect(bassRes.status == .done)
        #expect(bassRes.bpm == nil)
        #expect(bassRes.musicalKey == nil)
        #expect(bassRes.rootNote?.pitchClass == 9)
    }

    // MARK: - 5. Pure DSP Multi-Genre Accuracy, 808 Root Pitch, Loudness Invariance & Fused Pipeline

    private func make808Kick(sr: Double = 44100, dur: Double = 0.65, sustainHz: Double) -> [Float] {
        let n = Int(sr * dur)
        var out = [Float](repeating: 0, count: n)
        var ph = 0.0
        for i in 0..<n {
            let t = Double(i) / sr
            let f = sustainHz + (sustainHz * 2.5) * exp(-t / 0.014)
            ph += 2.0 * .pi * f / sr
            out[i] = Float(tanh(sin(ph) * 1.4) * min(1.0, t / 0.002) * exp(-t / 0.32) * 0.85)
        }
        return out
    }

    private func makeNoiseRiser(sr: Double = 44100, dur: Double = 3.0) -> [Float] {
        let n = Int(sr * dur)
        var out = [Float](repeating: 0, count: n)
        var s: UInt64 = 12345
        for i in 0..<n {
            let w = lcg(&s)
            out[i] = Float(w * (Double(i) / Double(n)) * 0.6)
        }
        return out
    }

    private func makeChordProgression(sr: Double = 44100, bpm: Double, bars: Int, tonicMIDI: Int, isMinor: Bool) -> [Float] {
        let beatDur = 60.0 / bpm
        let totalDur = beatDur * 4.0 * Double(bars)
        let n = Int((sr * totalDur).rounded())
        var out = [Float](repeating: 0, count: n)
        let prog: [(Int, [Int])] = isMinor
            ? [(0, [0, 3, 7]), (8, [0, 4, 7]), (3, [0, 4, 7]), (10, [0, 4, 7])]
            : [(0, [0, 4, 7]), (7, [0, 4, 7]), (9, [0, 3, 7]), (5, [0, 4, 7])]
        for bar in 0..<bars {
            let (rootOff, ivs) = prog[bar % prog.count]
            let root = tonicMIDI + rootOff
            for beatInBar in 0..<4 {
                let start = Int(((Double(bar * 4 + beatInBar) * beatDur) * sr).rounded())
                let len = Int((beatDur * 0.85 * sr).rounded())
                let bassHz = 440.0 * pow(2.0, Double(root - 12 - 69) / 12.0)
                let chordHzs = ivs.map { 440.0 * pow(2.0, Double(root + $0 - 69) / 12.0) }
                for i in 0..<len where start + i < n {
                    let t = Double(i) / sr
                    let env = min(1.0, t / 0.008) * exp(-t / (beatDur * 0.65))
                    var sum = sin(2 * .pi * bassHz * t) * 0.50 + sin(4 * .pi * bassHz * t) * 0.18
                    for hz in chordHzs {
                        sum += (sin(2 * .pi * hz * t) * 0.35 + sin(4 * .pi * hz * t) * 0.12)
                    }
                    out[start + i] += Float(sum * env * 0.28)
                }
            }
        }
        return out
    }

    @Test("Pure DSP analyzer handles multi-genre neutral-named audio (BPM, relative keys, 808 YIN root, anti-hallucination)")
    func pureDSPMultiGenreAndNeutralFilenames() async throws {
        // 1. Multi-tempo drum loops with neutral filenames (NO filename hints!)
        for (targetBPM, bars) in [(92.0, 2), (128.0, 2), (138.0, 2), (174.0, 4)] {
            let samples = makeDrumLoop(bpm: targetBPM, bars: bars)
            let dur = Double(samples.count) / 44100.0
            let t0 = CFAbsoluteTimeGetCurrent()
            let res = MusicalAnalyzer.analyze(monoSamples: samples, sampleRate: 44100, fileDuration: dur)
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            #expect(res.status == .done)
            #expect(res.bpm != nil && abs(res.bpm! - targetBPM) <= 1.5, "Drum \(targetBPM) BPM got \(String(describing: res.bpm)) (\(ms) ms)")
            #expect(res.musicalKey == nil, "Pure drums at \(targetBPM) BPM hallucinated key \(String(describing: res.musicalKey))")
            #if !DEBUG // Same Release budget; unoptimized builds run the correctness assertions only.
            #expect(ms < 40.0)
            #endif
        }

        // 2. Quiet -18 dB drum loop still detects accurate BPM (peak-normalized spectral flux)
        let quietDrums = makeDrumLoop(bpm: 126, bars: 2).map { $0 * 0.125 }
        let quietRes = MusicalAnalyzer.analyze(monoSamples: quietDrums, sampleRate: 44100, fileDuration: Double(quietDrums.count) / 44100.0)
        #expect(quietRes.bpm != nil && abs(quietRes.bpm! - 126.0) <= 1.5)
        #expect(quietRes.musicalKey == nil)

        // 3. Relative major/minor disambiguation (Am vs C, Gm vs Bb, F#m vs A)
        let progCases: [(String, Double, Int, Bool)] = [
            ("Am", 120.0, 57, true),
            ("C",  124.0, 60, false),
            ("F#m", 132.0, 54, true),
            ("Eb", 128.0, 63, false)
        ]
        for (expectedKeyName, bpm, tonic, isMinor) in progCases {
            let samples = makeChordProgression(bpm: bpm, bars: 4, tonicMIDI: tonic, isMinor: isMinor)
            let res = MusicalAnalyzer.analyze(monoSamples: samples, sampleRate: 44100, fileDuration: Double(samples.count) / 44100.0)
            #expect(res.musicalKey == MusicalKey(parsing: expectedKeyName), "Expected key \(expectedKeyName), got \(String(describing: res.musicalKey))")
            #expect(res.bpm != nil && abs(res.bpm! - bpm) <= 1.5, "Expected BPM \(bpm), got \(String(describing: res.bpm))")
        }

        // 4. Tuned 808 one-shots (0.35s - 0.65s) -> exact YIN RootNote + octave, NO BPM, NO Key
        let c1 = make808Kick(dur: 0.65, sustainHz: 32.703)
        let rC1 = MusicalAnalyzer.analyzeShortOneShotRootPitch(monoSamples: c1, sampleRate: 44100)
        #expect(rC1.rootNote?.pitchClass == 0 && rC1.rootNote?.octave == 1)

        let fs1 = make808Kick(dur: 0.65, sustainHz: 46.249)
        let rFs1 = MusicalAnalyzer.analyzeShortOneShotRootPitch(monoSamples: fs1, sampleRate: 44100)
        #expect(rFs1.rootNote?.pitchClass == 6 && rFs1.rootNote?.octave == 1)

        let g1Short = make808Kick(dur: 0.35, sustainHz: 48.999)
        let rG1 = MusicalAnalyzer.analyzeShortOneShotRootPitch(monoSamples: g1Short, sampleRate: 44100)
        #expect(rG1.rootNote?.pitchClass == 7 && rG1.rootNote?.octave == 1)

        // 5. Unpitched noise riser (3s) -> NO BPM, NO Key, NO RootNote
        let noise = makeNoiseRiser(dur: 3.0)
        let noiseRes = MusicalAnalyzer.analyze(monoSamples: noise, sampleRate: 44100, fileDuration: 3.0)
        #expect(noiseRes.bpm == nil && noiseRes.musicalKey == nil && noiseRes.rootNote == nil)
    }

    @Test("Waveform recurrence separates one sustained note from repeated attacks")
    func notePeriodIsNotBeatPeriod() throws {
        let rate = 44_100.0
        func tone(_ t: Double) -> Double {
            let phase = 2 * Double.pi * 110 * t
            return 0.25 * (sin(phase) + 0.75 * sin(2 * phase) + 0.42 * sin(3 * phase))
        }
        let sustained = (0..<Int(3 * rate)).map { i -> Float in
            let t = Double(i) / rate
            return Float(tone(t) * min(1, t / 0.01) * exp(-t / 2.0) * (0.7 + 0.3 * cos(4 * .pi * t)))
        }
        let single = MusicalAnalyzer.analyze(monoSamples: sustained, sampleRate: rate, fileDuration: 3)
        #expect(single.rootNote?.midiNote == 45 && single.musicalKey == nil)
        #expect(single.bpm == nil && single.rejectsAnalyzedBPM)

        let wrongDuration = MusicalAnalyzer.analyze(monoSamples: sustained, sampleRate: rate, fileDuration: 24)
        #expect(!wrongDuration.rejectsAnalyzedBPM) // representative excerpts are not evidence of a single event
        let meta = FileMetadataRecord(path: "/fixture.wav", bpm: 120, bpmSource: .embedded)
        let tagged = MusicalAnalyzer.analyze(monoSamples: sustained, sampleRate: rate, fileDuration: 3, existingMetadata: meta)
        #expect(!tagged.rejectsAnalyzedBPM)

        let repeated = (0..<Int(4 * rate)).map { i -> Float in
            let t = (Double(i) / rate).truncatingRemainder(dividingBy: 0.5)
            return t < 0.32 ? Float(tone(t) * min(1, t / 0.01) * exp(-t / 0.09)) : 0
        }
        let loop = MusicalAnalyzer.analyze(monoSamples: repeated, sampleRate: rate, fileDuration: 4)
        #expect(!loop.rejectsAnalyzedBPM)
        let bpm = try #require(loop.bpm)
        #expect(abs(bpm - 120) <= 1)
        #expect(loop.musicalKey == nil)
    }

    private func currentPhysFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / (1024.0 * 1024.0) : -1.0
    }

    @Test("AudioFeaturePrint peak normalization achieves loudness invariance (-18 dB vs 0 dB) and fused background pass populates embeddings + musical metadata in one decode")
    func loudnessInvarianceAndFusedBackgroundPipeline() async throws {
        let ramStart = currentPhysFootprintMB()
        // 1. Loudness invariance (-18 dB vs 0 dB identical drum loop)
        let loud = makeDrumLoop(bpm: 128, bars: 2)
        let quiet = loud.map { $0 * 0.12589 } // -18 dB
        let session = AudioFeatureExtractor.BatchSession()
        let embLoud = try await AudioFeatureExtractor.extractEmbedding(fromMonoSamples: loud, sampleRate: 44100, session: session)
        let embQuiet = try await AudioFeatureExtractor.extractEmbedding(fromMonoSamples: quiet, sampleRate: 44100, session: session)
        var dot: Float = 0
        for i in 0..<embLoud.dimensions { dot += embLoud.vectorFloat32[i] * embQuiet.vectorFloat32[i] }
        print("[FEATURE] loud_windows=\(embLoud.windowCount) quiet_windows=\(embQuiet.windowCount) cosine=\(dot)")
        #expect(dot >= 0.995, "Expected loudness-invariant cosine >= 0.995, got \(dot)")

        // 2. End-to-end fused Pass 1 + Pass 2 background pipeline on neutral-named & filename-tagged samples
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_fused_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let files: [(String, [Float])] = [
            ("neutral_drums.wav", makeDrumLoop(bpm: 128, bars: 2)),
            ("neutral_chords.wav", makeChordProgression(bpm: 120, bars: 4, tonicMIDI: 57, isMinor: true)),
            ("neutral_808.wav", make808Kick(dur: 0.65, sustainHz: 32.703)),
            ("FB_Chords_150_F#m.wav", makeChordProgression(bpm: 150, bars: 2, tonicMIDI: 54, isMinor: true))
        ]
        let libID = UUID()
        let index = try SQLiteSearchIndex(databaseURL: dir.appendingPathComponent("fused.sqlite"))
        var entries: [FileEntry] = []
        for (name, samples) in files {
            let url = dir.appendingPathComponent(name)
            try writeWAV(url: url, samples: samples)
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            entries.append(FileEntry(
                path: url.path, displayParentPath: "FusedLib", libraryID: libID, libraryName: "FusedLib",
                fileSize: (attrs[.size] as? NSNumber)?.int64Value ?? 0,
                modificationTime: (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            ))
        }
        try await index.syncLibrary(libraryID: libID, entries: entries)

        let settings = SettingsStore(storageURL: dir.appendingPathComponent("settings.json"))
        let coordinator = BackgroundAnalysisCoordinator(
            searchIndex: index, settingsStore: settings,
            activeLibraryIDsProvider: { [libID] }
        )

        let t0 = CFAbsoluteTimeGetCurrent()
        await coordinator.runFullPassSynchronously(includeEmbeddings: true, includeMusical: true)
        let fusedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        let ramAfter = currentPhysFootprintMB()
        print(String(format: "[BENCH] Fused 4-file Meta+AudioFeaturePrint+DSP=%.1f ms | phys_footprint=%.1f->%.1f MB | -18dB cosine=%.5f", fusedMs, ramStart, ramAfter, dot))
        #expect(ramAfter < 250.0, "Memory footprint unexpectedly high: \(ramAfter) MB")

        let summary = await index.analysisProgressSummary(activeLibraryIDs: [libID])
        #expect(summary.embeddingsReadyCount == 4)
        #expect(summary.musicalPendingCount == 0)

        let mDrums = await index.metadata(forPath: dir.appendingPathComponent("neutral_drums.wav").path)
        #expect(mDrums?.bpm != nil && abs(mDrums!.bpm! - 128.0) <= 1.0 && mDrums?.bpmSource == .analyzed)
        #expect(mDrums?.musicalKey == nil)

        let mChords = await index.metadata(forPath: dir.appendingPathComponent("neutral_chords.wav").path)
        #expect(mChords?.musicalKey == MusicalKey(parsing: "Am") && mChords?.keySource == .analyzed)
        #expect(mChords?.bpm != nil && abs(mChords!.bpm! - 120.0) <= 1.5)

        let m808 = await index.metadata(forPath: dir.appendingPathComponent("neutral_808.wav").path)
        #expect(m808?.rootNote?.pitchClass == 0 && m808?.rootNote?.octave == 1 && m808?.rootNoteSource == .analyzed)
        #expect(m808?.bpm == nil && m808?.musicalKey == nil)

        let mTagged = await index.metadata(forPath: dir.appendingPathComponent("FB_Chords_150_F#m.wav").path)
        #expect(mTagged?.bpm == 150.0 && mTagged?.bpmSource == .filename)
        #expect(mTagged?.musicalKey == MusicalKey(parsing: "F#m") && mTagged?.keySource == .filename)
    }

    @Test("Stale embeddings are excluded, purged on reopen, and re-analyzed to unified current loudness-invariant spec")
    func staleEmbeddingInvalidationAndUnifiedReanalysis() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_emb_unify_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let kickLoud = makeKick(dur: 0.25, f0: 168, f1: 52, decay: 0.08)
        let kickQuiet = makeKick(dur: 0.25, f0: 162, f1: 50, decay: 0.085).map { $0 * 0.0631 } // -24 dB
        let hatLoud = makeHat(dur: 0.08, decay: 0.02, seed: 77)
        let snareLoud = makeSnare(dur: 0.24, bodyHz: 205, decay: 0.08, seed: 88)

        let files: [(String, [Float])] = [
            ("kick_loud.wav", kickLoud),
            ("kick_quiet_24dB.wav", kickQuiet),
            ("hat_loud.wav", hatLoud),
            ("snare_loud.wav", snareLoud)
        ]

        let libID = UUID()
        let dbURL = dir.appendingPathComponent("unified_emb.sqlite")
        var entries: [FileEntry] = []
        for (name, samples) in files {
            let url = dir.appendingPathComponent(name)
            try writeWAV(url: url, samples: samples)
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            entries.append(FileEntry(
                path: url.path,
                displayParentPath: "UnifiedLib",
                libraryID: libID,
                libraryName: "UnifiedLib",
                fileSize: (attrs[.size] as? NSNumber)?.int64Value ?? 0,
                modificationTime: (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            ))
        }

        // 1. Seed stale legacy (modelVersion = 1) embeddings into a schema-v4 DB
        let staleVec = AudioFeatureExtractor.encodeFloat16Vector([Float](repeating: 1.0 / sqrt(512.0), count: 512))
        do {
            let index = try SQLiteSearchIndex(databaseURL: dbURL)
            try await index.syncLibrary(libraryID: libID, entries: entries)
            let staleWrites = entries.map { entry in
                EmbeddingWriteRecord(
                    path: entry.path,
                    fileSize: entry.fileSize,
                    mtime: entry.modificationTime,
                    modelVersion: 1,
                    dimensions: 512,
                    vectorFloat16Data: staleVec,
                    status: .done
                )
            }
            try await index.upsertEmbeddings(staleWrites)

            // Legacy v1 embeddings must NEVER be read, counted as ready, or compared in similarity search
            let preSummary = await index.analysisProgressSummary(activeLibraryIDs: [libID])
            #expect(preSummary.embeddingsReadyCount == 0)
            #expect(await index.embeddingVectorRecord(forPath: entries[0].path) == nil)
            #expect(await index.embeddingStatus(forPath: entries[0].path) == .pending)
            #expect(await index.loadActiveEmbeddingMatrix(activeLibraryIDs: [libID], expectedDimensions: 512).rowCount == 0)
            #expect(await index.pendingEmbeddingEntries(activeLibraryIDs: [libID], limit: 16).count == 4)

            // On-demand search extracts current-spec seed without mixing stale v1 corpus rows
            let engine = SimilaritySearchEngine(searchIndex: index)
            let partialRes = try await engine.findSimilar(to: entries[0], activeLibraryIDs: [libID], limit: 3)
            #expect(partialRes.analyzedCandidateCount == 1) // Only the newly extracted current-spec seed itself
            #expect(partialRes.matches.isEmpty)
            #expect(await index.embeddingVectorRecord(forPath: entries[0].path)?.modelVersion == FileMetadataRecord.currentEmbeddingModelVersion)
        }

        // 2. Reopening the database automatically purges stale model_version != current rows while keeping valid current rows
        let reopenedIndex = try SQLiteSearchIndex(databaseURL: dbURL)
        #expect(await reopenedIndex.embeddingVectorRecord(forPath: entries[0].path)?.modelVersion == FileMetadataRecord.currentEmbeddingModelVersion)
        #expect(await reopenedIndex.embeddingStatus(forPath: entries[1].path) == .pending)
        let pendingAfterReopen = await reopenedIndex.pendingEmbeddingEntries(activeLibraryIDs: [libID], limit: 16)
        #expect(pendingAfterReopen.count == 3)

        // Verify stale rows were physically purged from SQLite, not merely hidden by a query filter
        var inspectDB: OpaquePointer?
        #expect(sqlite3_open_v2(dbURL.path, &inspectDB, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { if let inspectDB { sqlite3_close(inspectDB) } }
        var countStmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(inspectDB, "SELECT COUNT(*) FROM audio_embeddings WHERE model_version != \(FileMetadataRecord.currentEmbeddingModelVersion);", -1, &countStmt, nil) == SQLITE_OK)
        #expect(sqlite3_step(countStmt) == SQLITE_ROW)
        #expect(sqlite3_column_int(countStmt, 0) == 0)
        sqlite3_finalize(countStmt)

        // 3. Background re-analysis populates all remaining files with current peak-normalized spec
        let engine = SimilaritySearchEngine(searchIndex: reopenedIndex)
        let settings = SettingsStore(storageURL: dir.appendingPathComponent("settings.json"))
        let coordinator = BackgroundAnalysisCoordinator(
            searchIndex: reopenedIndex,
            settingsStore: settings,
            activeLibraryIDsProvider: { [libID] }
        )
        await coordinator.runFullPassSynchronously(includeEmbeddings: true, includeMusical: false)

        #expect(await reopenedIndex.pendingEmbeddingEntries(activeLibraryIDs: [libID], limit: 16).isEmpty)
        let postSummary = await reopenedIndex.analysisProgressSummary(activeLibraryIDs: [libID])
        #expect(postSummary.embeddingsReadyCount == 4)
        for entry in entries {
            let rec = await reopenedIndex.embeddingVectorRecord(forPath: entry.path)
            #expect(rec?.modelVersion == FileMetadataRecord.currentEmbeddingModelVersion)
        }

        // Loudness-invariant unified similarity: -24 dB kick matches 0 dB kick at Top-1!
        let postRes = try await engine.findSimilar(to: entries[0], activeLibraryIDs: [libID], limit: 3)
        #expect(postRes.analyzedCandidateCount == 4)
        #expect(postRes.matches.first?.entry.name == "kick_quiet_24dB.wav")
    }

    // MARK: - 6. Duration-Grid Integrated BPM Engine & Selective Cache Upgrade Regression Suite

    private func makeSlowPadProgression(
        sr: Double = 44100,
        bpm: Double,
        totalBeats: Double,
        beatsPerChord: Double,
        attackSec: Double = 0.14
    ) -> [Float] {
        let beatDur = 60.0 / bpm
        let totalDur = beatDur * totalBeats
        let n = Int((sr * totalDur).rounded())
        var out = [Float](repeating: 0, count: n)
        let chords: [[Int]] = [[57, 60, 64, 69], [53, 57, 60, 65], [48, 55, 60, 64], [55, 59, 62, 67]]
        let chordCount = max(1, Int((totalBeats / beatsPerChord).rounded()))
        for c in 0..<chordCount {
            let start = Int((Double(c) * beatsPerChord * beatDur * sr).rounded())
            let durSec = beatsPerChord * beatDur
            let len = Int((durSec * sr).rounded())
            let relSec = min(0.18, durSec * 0.25)
            for i in 0..<len where start + i < n {
                let t = Double(i) / sr
                let env = min(1.0, t / attackSec) * min(1.0, max(0.0, (durSec - t) / relSec))
                var sum = 0.0
                for midi in chords[c % chords.count] {
                    let f = 440.0 * pow(2.0, Double(midi - 69) / 12.0)
                    sum += sin(2.0 * .pi * f * t) * 0.50 + sin(4.0 * .pi * f * t) * 0.18
                }
                out[start + i] += Float(sum * env * 0.22)
            }
        }
        return out
    }

    private func makeSidechainPadLoop(sr: Double = 44100, bpm: Double, bars: Int) -> [Float] {
        let beatDur = 60.0 / bpm
        let totalDur = beatDur * 4.0 * Double(bars)
        let n = Int((sr * totalDur).rounded())
        var out = [Float](repeating: 0, count: n)
        let chords: [[Double]] = [
            [220.0, 261.63, 329.63],
            [174.61, 220.0, 261.63],
            [196.0, 246.94, 293.66],
            [164.81, 196.0, 246.94]
        ]
        for i in 0..<n {
            let t = Double(i) / sr
            let beatPos = t / beatDur
            let barIdx = Int(beatPos / 4.0) % chords.count
            let frac = beatPos - floor(beatPos)
            let pump = 0.25 + 0.75 * (1.0 - exp(-frac / 0.18))
            var sum = 0.0
            for f in chords[barIdx] {
                sum += sin(2.0 * .pi * f * t) * 0.55 + sin(4.0 * .pi * f * t) * 0.20
            }
            out[i] = Float(sum * pump * 0.28)
        }
        return out
    }

    private func makeSyncopatedLoop(sr: Double = 44100, bpm: Double, totalBeats: Double, mode: String, swing: Double = 0.5) -> [Float] {
        let beatDur = 60.0 / bpm
        let n = Int((sr * beatDur * totalBeats).rounded())
        var out = [Float](repeating: 0, count: n)
        let k = makeKick(sr: sr, dur: 0.22)
        let sn = makeSnare(sr: sr, dur: 0.20, seed: 31)
        let h = makeHat(sr: sr, dur: 0.075, seed: 71)
        func mix(_ src: [Float], at beat: Double, gain: Float) {
            let start = Int((beat * beatDur * sr).rounded())
            for j in 0..<src.count where start + j < n { out[start + j] += src[j] * gain }
        }
        if mode == "waltz34" {
            for bar in 0..<Int(ceil(totalBeats / 3.0)) {
                let b = Double(bar * 3)
                mix(k, at: b + 0.0, gain: 0.92); mix(sn, at: b + 1.0, gain: 0.65); mix(sn, at: b + 2.0, gain: 0.60)
                for s in 0..<6 { mix(h, at: b + Double(s) * 0.5, gain: 0.30) }
            }
        } else if mode == "dnb" {
            for bar in 0..<Int(ceil(totalBeats / 4.0)) {
                let b = Double(bar * 4)
                mix(k, at: b + 0.0, gain: 0.95); mix(sn, at: b + 1.0, gain: 0.92)
                mix(k, at: b + 2.5, gain: 0.88); mix(sn, at: b + 3.0, gain: 0.92)
                for s in 0..<8 { mix(h, at: b + Double(s) * 0.5, gain: 0.34) }
            }
        } else { // boom-bap / swung
            for bar in 0..<Int(ceil(totalBeats / 4.0)) {
                let b = Double(bar * 4)
                mix(k, at: b + 0.0, gain: 0.95); mix(sn, at: b + 1.0, gain: 0.86)
                mix(k, at: b + 1.75, gain: 0.65); mix(k, at: b + 2.5, gain: 0.85); mix(sn, at: b + 3.0, gain: 0.88)
                for s in 0..<4 {
                    mix(h, at: b + Double(s), gain: 0.35)
                    mix(h, at: b + Double(s) + swing, gain: 0.28)
                }
            }
        }
        return out
    }

    @Test("Duration-grid BPM engine improves integer/fractional accuracy, weak-transient loops, and octave disambiguation without false rounding")
    func durationGridBPMPrecisionWeakTransientsAndOctaves() {
        // 1. Tight grid integer loops including slow Boom-Bap, 1-bar loops, DnB, and 96 kHz studio audio
        for (bpm, bars, mode, sr) in [
            (85.0, 4, "boombap", 44100.0),
            (90.0, 2, "boombap", 44100.0),
            (128.0, 1, "house", 44100.0),
            (174.0, 4, "dnb", 48000.0),
            (128.0, 2, "house", 96000.0)
        ] {
            let s = mode == "house"
                ? makeDrumLoop(sr: sr, bpm: bpm, bars: bars)
                : makeSyncopatedLoop(sr: sr, bpm: bpm, totalBeats: Double(bars * 4), mode: mode)
            let res = MusicalAnalyzer.analyze(monoSamples: s, sampleRate: sr, fileDuration: Double(s.count) / sr)
            #expect(res.bpm != nil && abs(res.bpm! - bpm) <= 0.2, "Expected \(bpm) BPM (\(mode) @ \(sr)Hz), got \(String(describing: res.bpm))")
            #expect((res.bpmConfidence ?? 0) >= 0.50)
        }

        // 2. Weak-grid two-bar performances: bar-to-bar variation and swing must not force
        // tempo withholding when the complete cycle is periodic.
        for bpm in [76.0, 96.0, 128.0] {
            let s = makeWeakGridDrumLoop(bpm: bpm)
            let res = MusicalAnalyzer.analyze(monoSamples: s, sampleRate: 44100, fileDuration: Double(s.count) / 44100.0)
            #expect(res.bpm != nil && abs(res.bpm! - bpm) <= 0.5, "Weak-grid \(bpm) BPM got \(String(describing: res.bpm))")
            #expect((res.bpmConfidence ?? 0) >= 0.50)
        }

        // 3. Exact fractional BPM preservation (must NEVER round genuine fractional tempos to integers!)
        for (fracBPM, bars, mode) in [(124.5, 2, "house"), (123.4, 2, "house"), (174.5, 4, "dnb")] {
            let s = mode == "house"
                ? makeDrumLoop(bpm: fracBPM, bars: bars)
                : makeSyncopatedLoop(bpm: fracBPM, totalBeats: Double(bars * 4), mode: mode)
            let res = MusicalAnalyzer.analyze(monoSamples: s, sampleRate: 44100, fileDuration: Double(s.count) / 44100.0)
            #expect(res.bpm != nil && abs(res.bpm! - fracBPM) <= 0.15, "Fractional \(fracBPM) BPM got \(String(describing: res.bpm))")
            #expect(abs(res.bpm! - res.bpm!.rounded()) >= 0.2, "Fractional \(fracBPM) BPM was falsely rounded to integer \(String(describing: res.bpm))")
        }

        // 4. Long >20s stem analyzed via 18s representative excerpt: uses exact fileDuration (30.0s), NOT 18.0s excerpt!
        let full16Bar128 = makeDrumLoop(bpm: 128.0, bars: 16)
        let fullDur = Double(full16Bar128.count) / 44100.0 // 30.0s
        let excerpt18s = Array(full16Bar128.prefix(Int(44100.0 * 18.0)))
        let longRes = MusicalAnalyzer.analyze(monoSamples: excerpt18s, sampleRate: 44100, fileDuration: fullDur)
        #expect(longRes.bpm != nil && abs(longRes.bpm! - 128.0) <= 0.2)

        // 5. Weak-transient loops: slow-attack chord progression pad & sidechained pumping pad
        let slowPad120 = makeSlowPadProgression(bpm: 120.0, totalBeats: 16.0, beatsPerChord: 4.0, attackSec: 0.15)
        let slowPadRes = MusicalAnalyzer.analyze(monoSamples: slowPad120, sampleRate: 44100, fileDuration: Double(slowPad120.count) / 44100.0)
        #expect(slowPadRes.bpm != nil && abs(slowPadRes.bpm! - 120.0) <= 0.2, "Slow pad 120 BPM got \(String(describing: slowPadRes.bpm))")
        #expect((slowPadRes.bpmConfidence ?? 0) >= 0.50 && (slowPadRes.bpmConfidence ?? 1.0) <= 0.85)

        let scPad128 = makeSidechainPadLoop(bpm: 128.0, bars: 2)
        let scPadRes = MusicalAnalyzer.analyze(monoSamples: scPad128, sampleRate: 44100, fileDuration: Double(scPad128.count) / 44100.0)
        #expect(scPadRes.bpm != nil && abs(scPadRes.bpm! - 128.0) <= 0.2, "Sidechain pad 128 BPM got \(String(describing: scPadRes.bpm))")
        #expect((scPadRes.bpmConfidence ?? 0) >= 0.50)
    }

    @Test("BPM boundaries reject adversarial duration traps, drifting tempo, random hits, and non-periodic grid-length one-shots")
    func bpmBoundaryGuardsAndAntiHallucination() {
        let sr = 44100.0
        let tight128 = makeDrumLoop(sr: sr, bpm: 128.0, bars: 2) // exact 3.75s

        // 1. Adversarial trailing silence & leading silence (3.75s + 0.25s = 4.00s -> exact 120 BPM trap!): must stay ~128 BPM!
        let trailTrap = tight128 + [Float](repeating: 0, count: Int(sr * 0.25))
        let trailRes = MusicalAnalyzer.analyze(monoSamples: trailTrap, sampleRate: sr, fileDuration: Double(trailTrap.count) / sr)
        #expect(trailRes.bpm != nil && abs(trailRes.bpm! - 128.0) <= 0.5, "Trailing silence trap pulled 128 to \(String(describing: trailRes.bpm))")

        let leadTrap = [Float](repeating: 0, count: Int(sr * 0.25)) + tight128
        let leadRes = MusicalAnalyzer.analyze(monoSamples: leadTrap, sampleRate: sr, fileDuration: Double(leadTrap.count) / sr)
        #expect(leadRes.bpm != nil && abs(leadRes.bpm! - 128.0) <= 0.5, "Leading silence trap pulled 128 to \(String(describing: leadRes.bpm))")

        // Both margins can occur together after export. The resulting 4 s file length
        // still must not outweigh the periodic evidence at 128 BPM.
        let padded = [Float](repeating: 0, count: Int(sr * 0.11)) + tight128
            + [Float](repeating: 0, count: Int(sr * 0.14))
        let paddedResult = MusicalAnalyzer.analyze(monoSamples: padded, sampleRate: sr, fileDuration: Double(padded.count) / sr)
        #expect(paddedResult.bpm.map { abs($0 - 128) <= 0.5 } == true)

        // Weak-grid loops with arbitrary digital export padding must not be circularly wrapped
        // into a nearby wrong tempo. Leading/both-side padding still has enough finite evidence
        // for a correct low-confidence rescue; trailing-only padding may conservatively withhold.
        var paddedWeakGridCorrect = 0
        var paddedWeakGridCount = 0
        for bpm in [76.0, 96.0, 128.0] {
            let loop = makeWeakGridDrumLoop(sr: sr, bpm: bpm)
            for (pre, post) in [(0.117, 0.0), (0.0, 0.213), (0.117, 0.213)] {
                let paddedLoop = [Float](repeating: 0, count: Int(sr * pre)) + loop
                    + [Float](repeating: 0, count: Int(sr * post))
                let res = MusicalAnalyzer.analyze(monoSamples: paddedLoop, sampleRate: sr, fileDuration: Double(paddedLoop.count) / sr)
                if let paddedBPM = res.bpm {
                    #expect(abs(paddedBPM - bpm) <= 1.0, "Padded weak-grid \(bpm) BPM became \(paddedBPM)")
                    if abs(paddedBPM - bpm) <= 1.0 { paddedWeakGridCorrect += 1 }
                }
                paddedWeakGridCount += 1
            }
        }
        #expect(paddedWeakGridCorrect >= 6, "Only \(paddedWeakGridCorrect)/\(paddedWeakGridCount) padded weak-grid loops rescued")

        // 2. Acoustic vs fileDuration conflict: 124 BPM loop cropped to exact 128 BPM length (3.75s) -> trust acoustics (~124 BPM)!
        let conflict124 = Array(makeDrumLoop(sr: sr, bpm: 124.0, bars: 4).prefix(Int(sr * 3.75)))
        let conflictRes = MusicalAnalyzer.analyze(monoSamples: conflict124, sampleRate: sr, fileDuration: 3.75)
        #expect(conflictRes.bpm != nil && abs(conflictRes.bpm! - 124.0) <= 0.5, "Conflict crop pulled 124 to \(String(describing: conflictRes.bpm))")

        // 3. Swung groove & 3/4 waltz meter
        let swung90 = makeSyncopatedLoop(sr: sr, bpm: 90.0, totalBeats: 8.0, mode: "boombap", swing: 0.62)
        let swungRes = MusicalAnalyzer.analyze(monoSamples: swung90, sampleRate: sr, fileDuration: Double(swung90.count) / sr)
        #expect(swungRes.bpm != nil && abs(swungRes.bpm! - 90.0) <= 0.5)

        let waltz120 = makeSyncopatedLoop(sr: sr, bpm: 120.0, totalBeats: 12.0, mode: "waltz34")
        let waltzRes = MusicalAnalyzer.analyze(monoSamples: waltz120, sampleRate: sr, fileDuration: Double(waltz120.count) / sr)
        #expect(waltzRes.bpm != nil && abs(waltzRes.bpm! - 120.0) <= 0.5)

        // 4. Non-constant drifting & jumping tempo: must NEVER emit high-confidence (>=0.50) BPM!
        var drift = [Float](repeating: 0, count: Int(sr * 8.0))
        let k = makeKick(sr: sr, dur: 0.22)
        let sn = makeSnare(sr: sr, dur: 0.20)
        var t = 0.0, bi = 0
        while t < 8.0 {
            let curBPM = t < 4.0 ? 110.0 : 136.0
            let f = Int((t * sr).rounded())
            for j in 0..<k.count where f + j < drift.count { drift[f + j] += k[j] * 0.9 }
            if bi % 2 == 1 { for j in 0..<sn.count where f + j < drift.count { drift[f + j] += sn[j] * 0.8 } }
            t += 60.0 / curBPM
            bi += 1
        }
        let jumpRes = MusicalAnalyzer.analyze(monoSamples: drift, sampleRate: sr, fileDuration: 8.0)
        #expect(jumpRes.bpm == nil || (jumpRes.bpmConfidence ?? 0) < 0.50, "Tempo jump emitted high-conf BPM \(String(describing: jumpRes.bpm))")

        // 5. Non-periodic grid-length traps (3.75s static pad, 4.0s noise riser, 4.0s random irregular hits): MUST return nil!
        let static375 = makeChordPad(sr: sr, dur: 3.75, freqs: [220, 261.63, 329.63])
        #expect(MusicalAnalyzer.analyze(monoSamples: static375, sampleRate: sr, fileDuration: 3.75).bpm == nil)

        let riser400 = makeNoiseRiser(sr: sr, dur: 4.0)
        #expect(MusicalAnalyzer.analyze(monoSamples: riser400, sampleRate: sr, fileDuration: 4.0).bpm == nil)

        var randHits = [Float](repeating: 0, count: Int(sr * 4.0))
        var seed: UInt64 = 903
        for idx in 0..<10 {
            let u = 0.5 * (lcg(&seed) + 1.0)
            let start = Int((u * 3.75 * sr).rounded())
            let src = idx % 2 == 0 ? k : sn
            for j in 0..<src.count where start + j < randHits.count { randHits[start + j] += src[j] * 0.8 }
        }
        #expect(MusicalAnalyzer.analyze(monoSamples: randHits, sampleRate: sr, fileDuration: 4.0).bpm == nil)
    }

    @Test("Legacy v2 BPM maintenance remains separate from the tonal refresh and preserves embeddings")
    func selectiveBPMCacheInvalidationPreservesUnaffectedCaches() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_bpm_v3_cache_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let padURL = dir.appendingPathComponent("neutral_slow_pad.wav")
        let drumsURL = dir.appendingPathComponent("neutral_drum_loop.wav")
        let taggedURL = dir.appendingPathComponent("House_128BPM_Loop.wav")
        let sub808URL = dir.appendingPathComponent("neutral_sub_808.wav")

        try writeWAV(url: padURL, samples: makeSlowPadProgression(bpm: 120.0, totalBeats: 16.0, beatsPerChord: 4.0, attackSec: 0.15))
        try writeWAV(url: drumsURL, samples: makeDrumLoop(bpm: 128.0, bars: 2))
        try writeWAV(url: taggedURL, samples: makeDrumLoop(bpm: 128.0, bars: 2))
        try writeWAV(url: sub808URL, samples: make808Kick(dur: 0.65, sustainHz: 32.703))

        let libID = UUID()
        let dbURL = dir.appendingPathComponent("v2_upgrade.sqlite")
        func makeEntry(_ url: URL) throws -> FileEntry {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            return FileEntry(
                path: url.path,
                displayParentPath: "UpgradeLib",
                libraryID: libID,
                libraryName: "UpgradeLib",
                fileSize: (attrs[.size] as? NSNumber)?.int64Value ?? 0,
                modificationTime: (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            )
        }
        let padEntry = try makeEntry(padURL)
        let drumsEntry = try makeEntry(drumsURL)
        let taggedEntry = try makeEntry(taggedURL)
        let subEntry = try makeEntry(sub808URL)
        let allEntries = [padEntry, drumsEntry, taggedEntry, subEntry]

        // Sentinel embedding vector (v2 current spec) + sentinel Key (`Dm`) to prove ZERO destruction/re-generation!
        let sentinelVec = AudioFeatureExtractor.encodeFloat16Vector([Float](repeating: 1.0 / sqrt(512.0), count: 512))
        let sentinelKey = MusicalKey(parsing: "Dm")!
        let sentinelRoot = RootNote(pitchClass: 0, octave: 1, midiNote: 24)

        // 1. Seed a realistic pre-upgrade (musicalAnalysisVersion = 2) database
        do {
            let index = try SQLiteSearchIndex(databaseURL: dbURL)
            try await index.syncLibrary(libraryID: libID, entries: allEntries)
            try await index.recordDropUsage(entries: [drumsEntry], at: 1700005000.0)

            let v2Metas: [FileMetadataRecord] = [
                // Slow pad: v2 missed BPM (`nil`), already analyzed Key `Dm`
                FileMetadataRecord(
                    path: padEntry.path, fileSize: padEntry.fileSize, mtime: padEntry.modificationTime,
                    duration: 8.0, sampleRate: 44100, channels: 1, formatLabel: "WAV",
                    bpm: nil, bpmSource: .none, bpmConfidence: nil,
                    musicalKey: sentinelKey, keySource: .analyzed, keyConfidence: 0.88,
                    musicalAnalysisStatus: .done, musicalAnalysisVersion: 2
                ),
                // Neutral drum loop: v2 had stale analyzed BPM `127.6`
                FileMetadataRecord(
                    path: drumsEntry.path, fileSize: drumsEntry.fileSize, mtime: drumsEntry.modificationTime,
                    duration: 3.75, sampleRate: 44100, channels: 1, formatLabel: "WAV",
                    bpm: 127.6, bpmSource: .analyzed, bpmConfidence: 0.70,
                    musicalAnalysisStatus: .done, musicalAnalysisVersion: 2
                ),
                // Authoritative BPM fast-forwards to v3, but the v2 inferred key still needs v5.
                FileMetadataRecord(
                    path: taggedEntry.path, fileSize: taggedEntry.fileSize, mtime: taggedEntry.modificationTime,
                    duration: 3.75, sampleRate: 44100, channels: 1, formatLabel: "WAV",
                    bpm: 128.0, bpmSource: .filename, bpmConfidence: 0.96,
                    musicalKey: sentinelKey, keySource: .analyzed, keyConfidence: 0.81,
                    musicalAnalysisStatus: .done, musicalAnalysisVersion: 2
                ),
                // Short 808 one-shot: keep its cached root visible until tonal reanalysis.
                FileMetadataRecord(
                    path: subEntry.path, fileSize: subEntry.fileSize, mtime: subEntry.modificationTime,
                    duration: 0.65, sampleRate: 44100, channels: 1, formatLabel: "WAV",
                    rootNote: sentinelRoot, rootNoteSource: .analyzed, rootNoteConfidence: 0.95,
                    musicalAnalysisStatus: .notApplicable, musicalAnalysisVersion: 2
                )
            ]
            try await index.upsertMetadata(v2Metas)

            let v2Embeds = allEntries.map { e in
                EmbeddingWriteRecord(
                    path: e.path, fileSize: e.fileSize, mtime: e.modificationTime,
                    modelVersion: FileMetadataRecord.currentEmbeddingModelVersion,
                    dimensions: 512, vectorFloat16Data: sentinelVec, status: .done
                )
            }
            try await index.upsertEmbeddings(v2Embeds)
        }

        // Reopen under v5: run the historical BPM migration and queue tonal work.
        let reopened = try SQLiteSearchIndex(databaseURL: dbURL)

        // Embeddings & usage history MUST remain 100% untouched (zero purge, zero pending re-extraction!)
        #expect(await reopened.pendingEmbeddingEntries(activeLibraryIDs: [libID], limit: 16).isEmpty)
        for e in allEntries {
            #expect(await reopened.embeddingVectorRecord(forPath: e.path)?.data == sentinelVec)
        }
        #expect(await reopened.usageStats(forPath: drumsEntry.path)?.useCount == 1)

        // The BPM migration must not stamp the inferred key as current or discard it.
        let taggedPre = await reopened.metadata(forPath: taggedEntry.path)
        #expect(taggedPre?.musicalAnalysisVersion == 3)
        #expect(taggedPre?.bpm == 128.0 && taggedPre?.bpmSource == .filename)
        #expect(taggedPre?.musicalKey == sentinelKey && taggedPre?.keySource == .analyzed)

        // Stale v2 analyzed BPM cleared immediately (no old-spec leak!), while v2 Key & RootNote survive intact!
        let drumsPre = await reopened.metadata(forPath: drumsEntry.path)
        #expect(drumsPre?.bpm == nil && drumsPre?.bpmSource == MetadataSource.none)
        #expect(drumsPre?.musicalAnalysisVersion == 2)

        let padPre = await reopened.metadata(forPath: padEntry.path)
        #expect(padPre?.musicalKey == sentinelKey && padPre?.keyConfidence == 0.88)
        #expect(padPre?.musicalAnalysisVersion == 2)

        let subPre = await reopened.metadata(forPath: subEntry.path)
        #expect(subPre?.rootNote == sentinelRoot && subPre?.rootNoteSource == .analyzed)

        // The three long clips need a key attempt, and the sub one-shot needs only a root attempt.
        let pendingPre = await reopened.pendingMusicalAnalysisEntries(activeLibraryIDs: [libID], limit: 16)
        #expect(Set(pendingPre.map(\.path)) == Set(allEntries.map(\.path)))
        let summaryPre = await reopened.analysisProgressSummary(activeLibraryIDs: [libID])
        #expect(summaryPre.embeddingsReadyCount == 4)
        #expect(summaryPre.musicalPendingCount == 4)
        #expect(summaryPre.musicalAnalyzedCount == 0)

        // BPM v2 results are upgraded where needed; old key attempts are replaced in the same pass.
        let settings = SettingsStore(storageURL: dir.appendingPathComponent("settings.json"))
        let coordinator = BackgroundAnalysisCoordinator(
            searchIndex: reopened,
            settingsStore: settings,
            activeLibraryIDsProvider: { [libID] }
        )
        await coordinator.runFullPassSynchronously(includeEmbeddings: true, includeMusical: true)

        let padPost = await reopened.metadata(forPath: padEntry.path)
        #expect(padPost?.bpm != nil && abs(padPost!.bpm! - 120.0) <= 0.2)
        #expect(padPost?.bpmSource == .analyzed)
        let freshPad = await MusicalAnalyzer.analyze(url: padURL)
        #expect(padPost?.musicalKey == freshPad.musicalKey && padPost?.keyConfidence == freshPad.keyConfidence)
        let taggedPost = await reopened.metadata(forPath: taggedEntry.path)
        #expect(taggedPost?.bpm == 128.0 && taggedPost?.bpmSource == .filename)
        #expect(taggedPost?.musicalKey == nil && taggedPost?.keySource == MetadataSource.none)
        #expect(padPost?.musicalAnalysisVersion == FileMetadataRecord.currentMusicalAnalysisVersion)

        let drumsPost = await reopened.metadata(forPath: drumsEntry.path)
        #expect(drumsPost?.bpm == 128.0 && drumsPost?.bpmSource == .analyzed)
        #expect(drumsPost?.musicalAnalysisVersion == FileMetadataRecord.currentMusicalAnalysisVersion)
        let subPost = await reopened.metadata(forPath: subEntry.path)
        #expect(subPost?.rootNote?.midiNote == 24 && subPost?.rootNoteSource == .analyzed)
        #expect(subPost?.musicalAnalysisStatus == .notApplicable)
        #expect(subPost?.musicalAnalysisVersion == FileMetadataRecord.currentMusicalAnalysisVersion)

        // Embeddings still contain exact sentinel bytes (never regenerated!) and zero pending musical items remain
        for e in allEntries {
            #expect(await reopened.embeddingVectorRecord(forPath: e.path)?.data == sentinelVec)
        }
        let summaryPost = await reopened.analysisProgressSummary(activeLibraryIDs: [libID])
        #expect(summaryPost.musicalPendingCount == 0)
        #expect(summaryPost.musicalAnalyzedCount == 3)
        #expect(summaryPost.musicalNotApplicableCount == 1)
        #expect(summaryPost.embeddingsReadyCount == 4)
    }
}
