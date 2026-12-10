import Testing
import Foundation
import AVFAudio
import Accelerate
@testable import GlintCore

@Suite("BPM Adaptation Policy, Time-Stretch DSP Quality, and Preview Race Safety")
struct TempoAdaptationAndStretchTests {
    // MARK: - Helpers

    private func writeStereoWAV(url: URL, sampleRate: Double = 44100, left: [Float], right: [Float]) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ])
        let n = min(left.count, right.count)
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
        buf.frameLength = AVAudioFrameCount(n)
        left.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: n) }
        right.withUnsafeBufferPointer { buf.floatChannelData![1].update(from: $0.baseAddress!, count: n) }
        try file.write(from: buf)
    }

    private func makeStereoDrumLoop(sr: Double = 44100, bpm: Double, bars: Int) -> ([Float], [Float]) {
        let beatDur = 60.0 / bpm
        let totalDur = beatDur * 4.0 * Double(bars)
        let n = Int((sr * totalDur).rounded())
        var L = [Float](repeating: 0, count: n)
        var R = [Float](repeating: 0, count: n)
        var s: UInt64 = 99911

        func rand() -> Double {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Double(Int64(bitPattern: s)) / Double(Int64.max)
        }
        func addKick(at beat: Double) {
            let start = Int((beat * beatDur * sr).rounded())
            let len = Int(sr * 0.22)
            var ph = 0.0
            for i in 0..<len where start + i < n {
                let t = Double(i) / sr
                let f = 50.0 + 115.0 * exp(-t / 0.020)
                ph += 2.0 * .pi * f / sr
                let v = Float(tanh(sin(ph) * 1.4) * exp(-t / 0.085) * 0.78)
                L[start + i] += v
                R[start + i] += v
            }
        }
        func addSnare(at beat: Double) {
            let start = Int((beat * beatDur * sr).rounded())
            let len = Int(sr * 0.18)
            var prev = 0.0
            for i in 0..<len where start + i < n {
                let t = Double(i) / sr
                let w = rand(); let hp = w - 0.65 * prev; prev = w
                let vL = Float((sin(2 * .pi * 195 * t) * exp(-t / 0.03) * 0.45 + hp * exp(-t / 0.075) * 0.55) * 0.72)
                let vR = Float((sin(2 * .pi * 195 * t) * exp(-t / 0.03) * 0.45 + hp * exp(-t / 0.075) * 0.48) * 0.72)
                L[start + i] += vL
                R[start + i] += vR
            }
        }
        func addHat(at beat: Double, pan: Float) {
            let start = Int((beat * beatDur * sr).rounded())
            let len = Int(sr * 0.07)
            var p1 = 0.0, p2 = 0.0
            for i in 0..<len where start + i < n {
                let t = Double(i) / sr
                let w = rand(); let hp = w - 1.5 * p1 + 0.6 * p2; p2 = p1; p1 = w
                let v = Float(hp * exp(-t / 0.020) * 0.35)
                L[start + i] += v * (1.0 - pan * 0.35)
                R[start + i] += v * (1.0 + pan * 0.35)
            }
        }

        for bar in 0..<bars {
            let b = Double(bar * 4)
            addKick(at: b + 0.0); addKick(at: b + 1.0); addKick(at: b + 2.0); addKick(at: b + 3.0)
            addSnare(at: b + 1.0); addSnare(at: b + 3.0)
            for h in 0..<8 { addHat(at: b + Double(h) * 0.5, pan: h % 2 == 0 ? -0.4 : 0.4) }
        }
        return (L, R)
    }

    private func makeHarmonicTone(sr: Double = 44100, dur: Double = 2.0, freq: Double = 440.0) -> ([Float], [Float]) {
        let n = Int((sr * dur).rounded())
        var L = [Float](repeating: 0, count: n)
        var R = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sr
            let env = min(1.0, t / 0.02) * min(1.0, max(0.0, (dur - t) / 0.04))
            let val = sin(2.0 * .pi * freq * t) * 0.65 + sin(4.0 * .pi * freq * t) * 0.20 + sin(6.0 * .pi * freq * t) * 0.10
            L[i] = Float(val * env * 0.7)
            R[i] = Float(val * env * 0.65)
        }
        return (L, R)
    }

    private func measureDominantHz(_ samples: [Float], sr: Double) -> Double {
        let fftSize = 16384
        let start = min(max(0, samples.count / 4), max(0, samples.count - fftSize))
        guard start + fftSize <= samples.count else { return 0 }
        let log2n = vDSP_Length(14)
        let half = fftSize / 2
        let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        defer { vDSP_destroy_fftsetup(setup) }
        var win = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&win, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        var windowed = [Float](repeating: 0, count: fftSize)
        samples.withUnsafeBufferPointer { buf in
            vDSP_vmul(buf.baseAddress!.advanced(by: start), 1, win, 1, &windowed, 1, vDSP_Length(fftSize))
        }
        var re = [Float](repeating: 0, count: half)
        var im = [Float](repeating: 0, count: half)
        var mags = [Float](repeating: 0, count: half)
        re.withUnsafeMutableBufferPointer { rP in
            im.withUnsafeMutableBufferPointer { iP in
                var sc = DSPSplitComplex(realp: rP.baseAddress!, imagp: iP.baseAddress!)
                windowed.withUnsafeBytes { vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &sc, 1, vDSP_Length(half)) }
                vDSP_fft_zrip(setup, &sc, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&sc, 1, &mags, 1, vDSP_Length(half))
            }
        }
        let binHz = sr / Double(fftSize)
        let lo = max(2, Int(100.0 / binHz))
        let hi = min(half - 2, Int(1200.0 / binHz))
        var bestBin = lo
        var bestVal: Float = -1
        for b in lo...hi where mags[b] > bestVal {
            bestVal = mags[b]
            bestBin = b
        }
        let y0 = log(max(1e-12, Double(mags[bestBin - 1])))
        let y1 = log(max(1e-12, Double(mags[bestBin])))
        let y2 = log(max(1e-12, Double(mags[bestBin + 1])))
        let denom = y0 - 2.0 * y1 + y2
        let delta = abs(denom) > 1e-12 ? 0.5 * (y0 - y2) / denom : 0.0
        return (Double(bestBin) + delta) * binHz
    }

    private func stereoCorrelation(_ L: [Float], _ R: [Float]) -> Double {
        let n = min(L.count, R.count)
        guard n > 0 else { return 0 }
        var dot: Float = 0, eL: Float = 0, eR: Float = 0
        vDSP_dotpr(L, 1, R, 1, &dot, vDSP_Length(n))
        vDSP_dotpr(L, 1, L, 1, &eL, vDSP_Length(n))
        vDSP_dotpr(R, 1, R, 1, &eR, vDSP_Length(n))
        let d = sqrt(Double(eL) * Double(eR))
        return d > 1e-9 ? Double(dot) / d : 0
    }

    // MARK: - 1. TempoAdaptationPolicy Eligibility Matrix

    @Test("TempoAdaptationPolicy enforces eligibility, confidence, one-shot protection, bypass, and safe stretch bounds")
    func tempoPolicyEligibilityMatrix() {
        let off = TempoAdaptationConfig(isEnabled: false, targetBPM: 140)
        let on140 = TempoAdaptationConfig(isEnabled: true, targetBPM: 140)
        let on128 = TempoAdaptationConfig(isEnabled: true, targetBPM: 128)

        let loopEntry = FileEntry(path: "/tmp/House_Drum_Loop_128BPM.wav", fileSize: 500_000, modificationTime: 1)
        let loopMeta = FileMetadataRecord(
            path: loopEntry.path, fileSize: 500_000, mtime: 1,
            duration: 3.75, bpm: 128.0, bpmSource: .filename, bpmConfidence: 0.95
        )

        #expect(TempoAdaptationPolicy.evaluate(entry: loopEntry, metadata: loopMeta, config: off) == .disabled)
        #expect(TempoAdaptationPolicy.evaluate(entry: loopEntry, metadata: loopMeta, config: on128) == .bypassAlreadyAtTarget(sourceBPM: 128.0, targetBPM: 128.0))

        if case .stretch(let src, let tgt, let rate) = TempoAdaptationPolicy.evaluate(entry: loopEntry, metadata: loopMeta, config: on140) {
            #expect(src == 128.0 && tgt == 140.0 && abs(rate - (140.0 / 128.0)) < 0.0001)
        } else {
            Issue.record("Expected .stretch for eligible 128 BPM loop -> 140 BPM")
        }

        // A tempo tag alone does not make a sub-bar hit a phrase.
        let oneShotEntry = FileEntry(path: "/tmp/Kick_Hit_128BPM.wav", fileSize: 100_000, modificationTime: 1)
        let oneShotMeta = FileMetadataRecord(path: oneShotEntry.path, fileSize: 100_000, mtime: 1, duration: 1.5, bpm: 128.0, bpmSource: .filename, bpmConfidence: 0.95)
        #expect(TempoAdaptationPolicy.evaluate(entry: oneShotEntry, metadata: oneShotMeta, config: on140) == .ineligible(.oneShotSample))

        // Short non-oneshot sample (< 1.2s) rejected as .tooShort
        let shortEntry = FileEntry(path: "/tmp/Phrase_128BPM.wav", fileSize: 50_000, modificationTime: 1)
        let shortMeta = FileMetadataRecord(path: shortEntry.path, fileSize: 50_000, mtime: 1, duration: 0.55, bpm: 128.0, bpmSource: .analyzed, bpmConfidence: 0.9)
        #expect(TempoAdaptationPolicy.evaluate(entry: shortEntry, metadata: shortMeta, config: on140) == .ineligible(.tooShort))

        // Missing BPM rejected
        let noBPMEntry = FileEntry(path: "/tmp/Ambient_Pad.wav", fileSize: 500_000, modificationTime: 1)
        let noBPMMeta = FileMetadataRecord(path: noBPMEntry.path, fileSize: 500_000, mtime: 1, duration: 4.0)
        #expect(TempoAdaptationPolicy.evaluate(entry: noBPMEntry, metadata: noBPMMeta, config: on140) == .ineligible(.missingBPM))

        // Low-confidence analyzed BPM rejected
        let lowConfMeta = FileMetadataRecord(path: noBPMEntry.path, fileSize: 500_000, mtime: 1, duration: 4.0, bpm: 118.0, bpmSource: .analyzed, bpmConfidence: 0.38)
        #expect(TempoAdaptationPolicy.evaluate(entry: noBPMEntry, metadata: lowConfMeta, config: on140) == .ineligible(.lowConfidenceBPM))

        // Non-audio (MIDI) rejected
        let midiEntry = FileEntry(path: "/tmp/Chords_128BPM.mid", fileSize: 4000, modificationTime: 1)
        #expect(TempoAdaptationPolicy.evaluate(entry: midiEntry, metadata: nil, config: on140) == .ineligible(.notAudio))

        // Out-of-range stretch ratio (60 -> 180 = 3.0x > 2.0x) rejected
        let slowMeta = FileMetadataRecord(path: loopEntry.path, fileSize: 500_000, mtime: 1, duration: 4.0, bpm: 60.0, bpmSource: .embedded, bpmConfidence: 1.0)
        if case .ineligible(.outOfSafeRateRange) = TempoAdaptationPolicy.evaluate(entry: loopEntry, metadata: slowMeta, config: TempoAdaptationConfig(isEnabled: true, targetBPM: 180)) {
            // Expected
        } else {
            Issue.record("Expected outOfSafeRateRange for 3.0x stretch")
        }
    }

    @Test("Tempo-labeled hits adapt only with reliable tempo evidence and enough material")
    func tempoLabeledHitEligibility() {
        let sync = TempoAdaptationConfig(isEnabled: true, targetBPM: 120)
        func decision(_ name: String, duration: Double?, bpm: Double?, source: MetadataSource = .filename,
                      confidence: Double = 0.92, config: TempoAdaptationConfig? = nil) -> TempoAdaptationDecision {
            let entry = FileEntry(path: "/tmp/\(name).wav", fileSize: 1, modificationTime: 1)
            let meta = FileMetadataRecord(path: entry.path, fileSize: 1, mtime: 1, duration: duration,
                                          bpm: bpm, bpmSource: source, bpmConfidence: confidence)
            return TempoAdaptationPolicy.evaluate(entry: entry, metadata: meta, config: config ?? sync)
        }

        // Contextual sample-pack tag, with the existing parser's key context and exact 32-beat length.
        let hit = "RH_HIT IT_Fmin+50_150"
        let parsed = FilenameMetadataParser.parse(fileName: "\(hit).wav", duration: 12.8)
        #expect(parsed.isLikelyOneShotName && !parsed.isLikelyLoopName && !parsed.bpmIsExplicit)
        #expect(parsed.bpm == 150 && parsed.bpmConfidence == 0.92)
        #expect(decision(hit, duration: 12.8, bpm: 150) == .stretch(sourceBPM: 150, targetBPM: 120, rate: 0.8))
        #expect(decision(hit, duration: 12.8, bpm: nil).willStretch) // filename fallback
        #expect(decision(hit, duration: 12.8, bpm: 150, config: .init(isEnabled: true, targetBPM: 150)) ==
                .bypassAlreadyAtTarget(sourceBPM: 150, targetBPM: 150))
        #expect(decision(hit, duration: 12.8, bpm: 150, config: .init(isEnabled: true, targetBPM: 65)) ==
                .ineligible(.outOfSafeRateRange(rate: 65.0 / 150.0)))
        #expect(decision(hit, duration: 12.1, bpm: 150) == .ineligible(.oneShotSample))
        #expect(decision(hit, duration: 12.8, bpm: 145) == .ineligible(.oneShotSample))
        #expect(decision(hit, duration: 12.8, bpm: 150, confidence: 0.49) == .ineligible(.lowConfidenceBPM))
        #expect(decision(hit, duration: 12.8, bpm: 150, source: .analyzed) == .ineligible(.oneShotSample))

        #expect(decision("OneShot_Riser_128BPM", duration: 3.43, bpm: 128).willStretch)
        #expect(decision("OneShot_Riser_128BPM", duration: nil, bpm: 128) == .ineligible(.oneShotSample))
        #expect(decision("OneShot_Riser_128BPM", duration: 0.2, bpm: 128) == .ineligible(.oneShotSample))
        #expect(decision("Hit_128", duration: 3.75, bpm: nil) == .ineligible(.missingBPM))
        #expect(decision("Hit_128", duration: 3.75, bpm: 128) == .ineligible(.oneShotSample))
        #expect(decision("Hit_128", duration: 3.75, bpm: 128, source: .embedded).willStretch)
        #expect(decision("Hit_128", duration: 0.2, bpm: 128, source: .embedded) == .ineligible(.tooShort))
        #expect(decision("Hit_128", duration: 3.75, bpm: 128, source: .user, confidence: 1.0).willStretch)
        #expect(decision("Hit_128", duration: 0.2, bpm: 128, source: .user, confidence: 1.0) == .ineligible(.tooShort))
        #expect(decision("Hit_128", duration: 3.75, bpm: nil, source: .user, confidence: 1.0) == .ineligible(.missingBPM))
    }

    // MARK: - 2. AudioTimeStretcher Accuracy: Duration, Pitch Preservation, Stereo Image & Speed

    @Test("AudioTimeStretcher preserves pitch within 5 cents, stereo correlation, exact stretched duration, and low streaming latency")
    func stretcherQualityDurationPitchAndSpeed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_stretch_q_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // A. Pitch preservation on 440 Hz harmonic tone at 0.85x and 1.15x
        let toneURL = dir.appendingPathComponent("tone_440.wav")
        let (tL, tR) = makeHarmonicTone(sr: 44100, dur: 2.0, freq: 440.0)
        try writeStereoWAV(url: toneURL, sampleRate: 44100, left: tL, right: tR)

        let sampleRate = 44_100.0
        for rate in [0.85, 1.15] {
            let decoder = try StereoFileDecoder(url: toneURL, sampleRate: sampleRate)
            var output: [Float] = []
            try AudioTimeStretcher.streamStretchedStereo(decoder: decoder, rate: rate) { left, _, _ in
                output.append(contentsOf: left)
            }
            let expectedFrames = Int((Double(tL.count) / rate).rounded())
            #expect(output.count == expectedFrames)
            let measuredHz = measureDominantHz(output, sr: sampleRate)
            let centsErr = abs(1200.0 * log2(measuredHz / 440.0))
            #expect(centsErr < 5.0, "Pitch error \(centsErr) cents at rate \(rate) exceeded 5 cents")
            var peak: Float = 0
            vDSP_maxmgv(output, 1, &peak, vDSP_Length(output.count))
            #expect(peak <= 1.0)
        }

        // B. Drum loop stretched 128 -> 144 BPM (1.125x): verify exact length, stereo correlation, & DSP-detected tempo!
        let loopURL = dir.appendingPathComponent("drums_128_src.wav")
        let (dL, dR) = makeStereoDrumLoop(sr: 44100, bpm: 128, bars: 2)
        try writeStereoWAV(url: loopURL, sampleRate: 44100, left: dL, right: dR)
        let origCorr = stereoCorrelation(dL, dR)

        let rate = 144.0 / 128.0
        let previewSampleRate = 48_000.0
        let expectedFrames = Int((Double(dL.count) / 44_100 * previewSampleRate / rate).rounded())
        let start = CFAbsoluteTimeGetCurrent()
        let decoder = try StereoFileDecoder(url: loopURL, sampleRate: previewSampleRate, maxReadFrames: Int(previewSampleRate))
        var left: [Float] = [], right: [Float] = []
        var firstChunkMs: Double?
        var finalChunks = 0
        try AudioTimeStretcher.streamStretchedStereo(decoder: decoder, rate: rate) { l, r, isFinal in
            if firstChunkMs == nil { firstChunkMs = (CFAbsoluteTimeGetCurrent() - start) * 1000 }
            if isFinal { finalChunks += 1 }
            left.append(contentsOf: l)
            right.append(contentsOf: r)
        }
        try #require(left.count == expectedFrames && right.count == expectedFrames)
        #expect(finalChunks == 1)
        let stretchedCorr = stereoCorrelation(left, right)
        #expect(abs(stretchedCorr - origCorr) < 0.06, "Stereo correlation drifted: orig=\(origCorr) stretched=\(stretchedCorr)")

        let duration = Double(expectedFrames) / previewSampleRate
        let mono = zip(left, right).map { 0.5 * ($0 + $1) }
        let outMusical = MusicalAnalyzer.analyze(monoSamples: mono, sampleRate: previewSampleRate, fileDuration: duration)
        #expect(outMusical.bpm != nil && abs(outMusical.bpm! - 144.0) <= 1.5, "Expected ~144 BPM, got \(String(describing: outMusical.bpm))")
        let latency = try #require(firstChunkMs)
        print(String(format: "[BENCH] AUNewTimePitch preview (128->144 BPM 2-bar stereo): firstChunk(0.5s)=%.2f ms, stereoCorr=%.4f->%.4f", latency, origCorr, stretchedCorr))
        #expect(latency >= 0 && latency < 150.0)

        // Cancellation aborts cleanly
        var cancelFlag = false
        var chunksBeforeCancel = 0
        do {
            try AudioTimeStretcher.streamStretchedStereo(
                decoder: StereoFileDecoder(url: loopURL, sampleRate: previewSampleRate),
                rate: 0.75,
                isCancelled: { cancelFlag },
                onChunk: { _, _, _ in
                    chunksBeforeCancel += 1
                    cancelFlag = true
                }
            )
            Issue.record("Expected cancellation error")
        } catch AudioTimeStretchError.cancelled {
            #expect(chunksBeforeCancel == 1)
        }
    }

    // MARK: - 3. AudioPreviewEngine BPM Adaptation Race Safety & BrowserState Persistence

    @Test("AudioPreviewEngine handles rapid 25-file hover burst under BPM adaptation without stale audio and persists BPM state")
    func previewEngineBPMAdaptRaceAndStatePersistence() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_prev_bpm_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var entries: [FileEntry] = []
        let (dL, dR) = makeStereoDrumLoop(sr: 44100, bpm: 128, bars: 2)
        for i in 0..<25 {
            let url = dir.appendingPathComponent("Loop_\(String(format: "%02d", i))_128BPM.wav")
            try writeStereoWAV(url: url, sampleRate: 44100, left: dL, right: dR)
            var e = FileEntry(path: url.path, fileSize: 500_000, modificationTime: Double(i + 1))
            e.metadata = FileMetadataRecord(path: url.path, fileSize: 500_000, mtime: Double(i + 1), duration: 3.75, bpm: 128.0, bpmSource: .filename, bpmConfidence: 0.95)
            entries.append(e)
        }

        let engine = AudioPreviewEngine()
        engine.tempoConfig = TempoAdaptationConfig(isEnabled: true, targetBPM: 140.0)
        for e in entries {
            engine.preview(entry: e, autoPlay: false, metadata: e.metadata)
        }
        try await Task.sleep(nanoseconds: 250_000_000)

        let snap = engine.snapshot
        #expect(snap.activeFilePath == entries.last!.path)
        if case .adapted(let src, let tgt, _) = snap.tempoState {
            #expect(src == 128.0 && tgt == 140.0)
        } else {
            Issue.record("Expected .adapted tempoState, got \(snap.tempoState)")
        }
        let expectedDur = 3.75 * (128.0 / 140.0)
        #expect(abs(snap.duration - expectedDur) < 0.05)

        // BrowserState backward compatibility & BPM persistence
        let legacyJSON = #"{"previewMode":"hover","isLoopEnabled":true,"volume":0.7,"sidebarWidth":220,"searchScope":"allLibraries","searchQuery":""}"#
        let decodedLegacy = try JSONDecoder().decode(BrowserState.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.isBPMAdaptEnabled == false)
        #expect(decodedLegacy.targetBPM == 120.0)

        let stateURL = dir.appendingPathComponent("browser_state.json")
        let store1 = BrowserStateStore(storageURL: stateURL)
        store1.update { s in
            s.isBPMAdaptEnabled = true
            s.targetBPM = 136.5
        }
        let store2 = BrowserStateStore(storageURL: stateURL)
        #expect(store2.state.isBPMAdaptEnabled == true)
        #expect(store2.state.targetBPM == 136.5)
    }
}
