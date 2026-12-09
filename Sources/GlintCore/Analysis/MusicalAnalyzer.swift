import Foundation
import AVFAudio
import Accelerate

public struct MusicalAnalysisOutcome: Equatable, Sendable {
    public let bpm: Double?
    public let bpmConfidence: Double?
    public let bpmConflictNote: String?
    public let musicalKey: MusicalKey?
    public let keyConfidence: Double?
    public let rootNote: RootNote?
    public let rootNoteConfidence: Double?
    public let status: AnalysisStatus

    public init(
        bpm: Double? = nil,
        bpmConfidence: Double? = nil,
        bpmConflictNote: String? = nil,
        musicalKey: MusicalKey? = nil,
        keyConfidence: Double? = nil,
        rootNote: RootNote? = nil,
        rootNoteConfidence: Double? = nil,
        status: AnalysisStatus
    ) {
        self.bpm = bpm
        self.bpmConfidence = bpmConfidence
        self.bpmConflictNote = bpmConflictNote
        self.musicalKey = musicalKey
        self.keyConfidence = keyConfidence
        self.rootNote = rootNote
        self.rootNoteConfidence = rootNoteConfidence
        self.status = status
    }
}

/// Fast Pure Swift + Accelerate (`vDSP`/`vForce`) BPM, Musical Key, and Root Pitch analyzer
/// (~0.7–2.5 ms/file, 0 MB retained RAM, macOS 27+).
///
/// 1. **BPM**: Circular spectral-flux onset analysis on the exact decoded loop span; integer
///    cycles-per-loop are scored by an exact circular DFT and octave/metrical level is resolved by a
///    tiny offline-calibrated posterior. Concatenated excerpts are treated as non-circular and BPM is
///    withheld rather than inferred from an invalid loop-closure model.
/// 2. **RootNote**: Exact SIMD `vDSP_conv` YIN CMNDF on rate-normalized audio (down to 27 Hz / A0).
/// 3. **MusicalKey**: Rate-normalized 4096-pt parabolic-interpolated tuning-corrected 36-bin HPCP,
///    classified by a tiny offline-calibrated 24-key posterior with no external model runtime.
public enum MusicalAnalyzer {
    public static let minDurationForRootPitch: TimeInterval = AnalysisAuthority.minRootNoteDuration
    public static let minDurationForBPM: TimeInterval = AnalysisAuthority.minMusicalAnalysisDuration
    public static let minDurationForKey: TimeInterval = AnalysisAuthority.minMusicalAnalysisDuration

    private static func preservedOutcome(
        from meta: FileMetadataRecord?,
        status: AnalysisStatus,
        preserveKey: Bool = true, defaultKeyConfidence: Double? = nil,
        rootOverride: (RootNote, Double?)? = nil
    ) -> MusicalAnalysisOutcome {
        let key = preserveKey ? meta?.musicalKey : nil
        return MusicalAnalysisOutcome(
            musicalKey: key,
            keyConfidence: key == nil ? nil : (meta?.keyConfidence ?? defaultKeyConfidence),
            rootNote: rootOverride?.0 ?? meta?.rootNote,
            rootNoteConfidence: rootOverride?.1 ?? meta?.rootNoteConfidence,
            status: status
        )
    }

    /// Analyzes an audio file for BPM, Musical Key, and Root Pitch in a single decode pass.
    public static func analyze(
        url: URL,
        existingMetadata: FileMetadataRecord? = nil
    ) async -> MusicalAnalysisOutcome {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return MusicalAnalysisOutcome(status: .failed)
        }

        if let dur = existingMetadata?.duration {
            if dur < minDurationForRootPitch {
                return MusicalAnalysisOutcome(status: .notApplicable)
            }
            if dur < minDurationForBPM && existingMetadata?.rootNote?.octave != nil {
                return preservedOutcome(from: existingMetadata, status: .notApplicable)
            }
        }

        let skipBPM = AnalysisAuthority.hasCompletedBPM(existingMetadata)
        let skipKey = AnalysisAuthority.hasCompletedKey(existingMetadata)
        if skipBPM && skipKey, (existingMetadata?.duration ?? 0) >= minDurationForBPM {
            return preservedOutcome(from: existingMetadata, status: .done, defaultKeyConfidence: 1.0)
        }

        do {
            try Task.checkCancellation()
            let loaded = try AudioFeatureExtractor.loadRepresentativeMonoPCMWithDuration(from: url)
            try Task.checkCancellation()
            return analyze(
                monoSamples: loaded.samples,
                sampleRate: loaded.sampleRate,
                fileDuration: loaded.fileDuration,
                existingMetadata: existingMetadata
            )
        } catch is CancellationError {
            return MusicalAnalysisOutcome(status: .pending)
        } catch {
            return MusicalAnalysisOutcome(status: .failed)
        }
    }

    /// Synchronous, zero-I/O DSP analysis directly on pre-decoded mono PCM samples
    /// (shared with `AudioFeatureExtractor` during fused Pass 2 indexing).
    public static func analyze(
        monoSamples: [Float],
        sampleRate: Double,
        fileDuration: TimeInterval,
        existingMetadata: FileMetadataRecord? = nil
    ) -> MusicalAnalysisOutcome {
        let sampleDuration = Double(monoSamples.count) / max(1.0, sampleRate)
        let exactFileDuration = fileDuration > 0 ? fileDuration : sampleDuration
        let effectiveDuration = max(exactFileDuration, sampleDuration)
        let isFullFileBuffer = abs(exactFileDuration - sampleDuration) <= 0.05

        // Short one-shots (< 1.5s): never emit BPM or Key; optionally detect tuned 808/sub root pitch for 0.30..1.5s.
        if effectiveDuration < minDurationForBPM {
            if effectiveDuration >= minDurationForRootPitch,
               existingMetadata?.rootNoteSource != .embedded,
               existingMetadata?.rootNoteSource != .midi,
               existingMetadata?.rootNote?.octave == nil {
                let (root, conf) = analyzeShortOneShotRootPitch(monoSamples: monoSamples, sampleRate: sampleRate)
                if let root {
                    return preservedOutcome(from: existingMetadata, status: .notApplicable, rootOverride: (root, conf))
                }
            }
            return preservedOutcome(from: existingMetadata, status: .notApplicable)
        }

        let skipBPM = AnalysisAuthority.hasCompletedBPM(existingMetadata)
        let skipKey = AnalysisAuthority.hasCompletedKey(existingMetadata)
        let skipRoot = AnalysisAuthority.hasCompletedRoot(existingMetadata)

        if skipBPM && skipKey {
            return preservedOutcome(from: existingMetadata, status: .done, defaultKeyConfidence: 1.0)
        }
        guard monoSamples.count >= 2048, sampleRate > 0 else {
            return preservedOutcome(from: existingMetadata, status: .done, preserveKey: skipKey)
        }

        var globalRMS: Float = 0
        vDSP_rmsqv(monoSamples, 1, &globalRMS, vDSP_Length(monoSamples.count))
        guard globalRMS > 1e-4 else {
            return preservedOutcome(from: existingMetadata, status: .done, preserveKey: skipKey)
        }

        // --- 1. BPM Estimation ---
        var outBPM: Double?
        var outBPMConf: Double?
        var outConflictNote: String?

        if !skipBPM {
            let est = estimateBPM(
                mono: monoSamples,
                sampleRate: sampleRate,
                fileDuration: exactFileDuration,
                isFullFileBuffer: isFullFileBuffer
            )
            if let detectedBPM = est.bpm {
                if existingMetadata?.bpmSource == .filename, let fnBPM = existingMetadata?.bpm {
                    if abs(detectedBPM * 2.0 - fnBPM) <= 2.5 || abs(detectedBPM * 0.5 - fnBPM) <= 2.5 {
                        outBPM = fnBPM
                        outBPMConf = max(existingMetadata?.bpmConfidence ?? 0.72, est.confidence)
                    } else if abs(detectedBPM - fnBPM) > 3.0 && est.confidence >= 0.55 {
                        outBPM = detectedBPM
                        outBPMConf = est.confidence
                        outConflictNote = "Filename indicates \(AnalysisAuthority.formatBPM(fnBPM)) BPM"
                    } else {
                        outBPM = detectedBPM
                        outBPMConf = est.confidence
                    }
                } else {
                    outBPM = detectedBPM
                    outBPMConf = est.confidence
                }
            }
        }

        // --- 2. Musical Key & Single-Note Root Pitch ---
        var outKey: MusicalKey? = skipKey ? existingMetadata?.musicalKey : nil
        var outKeyConf: Double? = skipKey ? existingMetadata?.keyConfidence : nil
        var outRoot: RootNote? = existingMetadata?.rootNote
        var outRootConf: Double? = existingMetadata?.rootNoteConfidence

        if !skipKey || (!skipRoot && outKey == nil) {
            let chroma = extractDualChroma(mono: monoSamples, sampleRate: sampleRate, knownGlobalRMS: globalRMS)

            let isPercussiveOrNoise = chroma.spectralFlatness > 0.30
                || chroma.midTonality < 0.20
                || chroma.harmonicSustain < 0.34
                || (chroma.hiNoiseRatio > 0.35 && chroma.coreHarmonicEnergyRatio < 0.35)

            let chromaSingleNote = chroma.rootPlusFifth >= 0.76
                && chroma.topShare >= 0.45
                && chroma.thirdRatio < 0.16
                && chroma.distinctFramePCs <= 2
                && chroma.activePCs <= 2
                && chroma.spectralFlatness < 0.25

            let needsYIN = chroma.distinctFramePCs <= 2 && (
                (!skipRoot && outKey == nil)
                    || (!skipKey && effectiveDuration >= minDurationForKey && !isPercussiveOrNoise && !chromaSingleNote
                        && (chroma.activePCs >= 3 || chroma.thirdRatio >= 0.16))
            )
            let yin: YINResult = needsYIN
                ? detectPitchYIN(mono: monoSamples, sampleRate: sampleRate)
                : YINResult(midi: nil, clarity: 0, validFrames: 0, dominantShare: 0)

            let isStaticYIN = yin.clarity >= 0.90
                && yin.validFrames >= 2
                && yin.dominantShare >= 0.65
                && chroma.distinctFramePCs <= 2

            let isSingleNote = chromaSingleNote
                || (isStaticYIN && (effectiveDuration < 1.5 || chroma.thirdRatio < 0.22))

            let isHarmonic = !isPercussiveOrNoise
                && !isSingleNote
                && (chroma.activePCs >= 3 || chroma.distinctFramePCs >= 3 || chroma.thirdRatio >= 0.16)

            if !skipKey && effectiveDuration >= minDurationForKey && isHarmonic {
                if let (bestKey, conf) = matchKeyPosterior(hpcp36: chroma.hpcp36), conf >= 0.30 {
                    outKey = bestKey
                    outKeyConf = conf
                }
            }

            if !skipRoot && outKey == nil {
                if let midi = yin.midi {
                    let isLowSub = (midi <= 45)
                    let validRoot = isSingleNote
                        && yin.validFrames >= 2
                        && yin.dominantShare >= 0.65
                        && (yin.clarity >= 0.88 || (isLowSub && yin.clarity >= 0.82))
                        && (isLowSub || chroma.midTonality >= 0.25)
                    if validRoot {
                        outRoot = RootNote(pitchClass: midi % 12, octave: midi / 12 - 1, midiNote: midi)
                        outRootConf = yin.clarity
                    }
                } else if isSingleNote && chroma.topShare >= 0.55 {
                    outRoot = RootNote(pitchClass: chroma.dominantPC, octave: nil, midiNote: nil)
                    outRootConf = min(0.85, chroma.topShare)
                }
            }
        }

        return MusicalAnalysisOutcome(
            bpm: outBPM, bpmConfidence: outBPMConf, bpmConflictNote: outConflictNote,
            musicalKey: outKey, keyConfidence: outKeyConf,
            rootNote: outRoot, rootNoteConfidence: outRootConf,
            status: .done
        )
    }

    /// Ultra-fast (~0.06–0.4 ms) tuned one-shot root pitch detector for 0.30s–1.5s 808 kicks, sub hits, and synth stabs.
    public static func analyzeShortOneShotRootPitch(
        monoSamples: [Float],
        sampleRate: Double
    ) -> (rootNote: RootNote?, confidence: Double?) {
        guard monoSamples.count >= 2048, sampleRate > 0 else { return (nil, nil) }
        let dur = Double(monoSamples.count) / sampleRate
        guard dur >= minDurationForRootPitch && dur < minDurationForBPM else { return (nil, nil) }

        let yin = detectPitchYIN(mono: monoSamples, sampleRate: sampleRate)
        guard let midi = yin.midi, yin.validFrames >= 2, yin.dominantShare >= 0.68 else {
            return (nil, nil)
        }

        let isLowSub = (midi <= 45)
        guard yin.clarity >= (isLowSub ? 0.84 : 0.90) else { return (nil, nil) }

        if !isLowSub && monoSamples.count >= 4096 {
            let chroma = extractDualChroma(mono: monoSamples, sampleRate: sampleRate)
            guard chroma.spectralFlatness < 0.24, chroma.midTonality >= 0.28, chroma.thirdRatio < 0.24 else {
                return (nil, nil)
            }
        }
        return (RootNote(pitchClass: midi % 12, octave: midi / 12 - 1, midiNote: midi), yin.clarity)
    }

    // MARK: - Shared Vectorized DSP Helpers

    @inline(__always)
    private static func parabolicPeakDelta(_ y0: Double, _ y1: Double, _ y2: Double) -> Double {
        let denom = y0 - 2.0 * y1 + y2
        return abs(denom) > 1e-12 ? max(-0.5, min(0.5, 0.5 * (y0 - y2) / denom)) : 0.0
    }

    private static func medianValue(_ arr: [Double]) -> Double {
        var s = arr
        s.sort()
        return s[s.count / 2]
    }

    private static func decimateBoxcar(_ mono: [Float], factor decim: Int) -> [Float] {
        guard decim > 1 else { return mono }
        let dsCount = mono.count / decim
        guard dsCount > 0 else { return [] }
        return [Float](unsafeUninitializedCapacity: dsCount) { outBuf, initializedCount in
            guard let dst = outBuf.baseAddress else { initializedCount = 0; return }
            mono.withUnsafeBufferPointer { srcBuf in
                guard let src = srcBuf.baseAddress else { return }
                if decim == 2 {
                    var half: Float = 0.5
                    vDSP_vasm(src, 2, src.advanced(by: 1), 2, &half, dst, 1, vDSP_Length(dsCount))
                } else if decim == 4 {
                    for i in 0..<dsCount {
                        let b = i << 2
                        dst[i] = 0.25 * (src[b] + src[b + 1] + src[b + 2] + src[b + 3])
                    }
                } else {
                    let filter = [Float](repeating: 1.0 / Float(decim), count: decim)
                    vDSP_desamp(src, vDSP_Stride(decim), filter, dst, vDSP_Length(dsCount), vDSP_Length(decim))
                }
            }
            initializedCount = dsCount
        }
    }

    private static func cosineSimilarity(_ a: [Double], _ b: [Double], range: Range<Int>) -> Double {
        var dot = 0.0, e1 = 0.0, e2 = 0.0
        for i in range {
            let x = a[i], y = b[i]
            dot += x * y
            e1 += x * x
            e2 += y * y
        }
        return (e1 > 1e-9 && e2 > 1e-9) ? (dot / sqrt(e1 * e2)) : 0.0
    }


    // MARK: - 1. Circular Loop-Aware BPM Estimation

    /// Loop-aware tempo estimator. For a well-cut loop the file duration is not merely
    /// a weak prior: it constrains the number of beats to an integer. We therefore
    /// evaluate integer cycles-per-file on a circular onset-strength DFT and choose the
    /// metrical level with a small calibrated logistic model fitted offline on FSL10K.
    /// The model adds no runtime dependency; its 11 standardized coefficients are below.
    private static func estimateBPM(
        mono: [Float],
        sampleRate: Double,
        fileDuration: TimeInterval,
        isFullFileBuffer: Bool
    ) -> (bpm: Double?, confidence: Double) {
        if isFullFileBuffer {
            let circular = estimateCircularBPM(
                mono: mono,
                sampleRate: sampleRate,
                fileDuration: fileDuration,
                isFullFileBuffer: isFullFileBuffer
            )
            if circular.bpm != nil { return circular }
        }
        return estimateFreeTempoBPM(mono: mono, sampleRate: sampleRate)
    }

    private static func estimateCircularBPM(
        mono: [Float],
        sampleRate: Double,
        fileDuration: TimeInterval,
        isFullFileBuffer: Bool
    ) -> (bpm: Double?, confidence: Double) {
        let decim = sampleRate >= 80_000 ? 4 : (sampleRate >= 40_000 ? 2 : 1)
        let dsSR = sampleRate / Double(decim)
        let dsCount = mono.count / decim
        let fluxFFT = 1024
        guard dsCount >= fluxFFT * 2, var fft = RealMagnitudeFFT(log2n: 10) else { return (nil, 0) }

        let ds = decimateBoxcar(mono, factor: decim)
        // Use the decoded span itself. Export padding cannot be distinguished from a musical
        // silent beat from one loop cycle, so trimming it would change the beat-count denominator.
        let duration = Double(dsCount) / dsSR
        guard duration >= 1.5 else { return (nil, 0) }

        let nominalFPS = dsSR / 256.0
        // Choose the nearest Accelerate-supported composite lattice (2^a or 3·2^a). This changes
        // only the onset sampling lattice; cycle frequencies remain exact, while the transform
        // becomes an optimized mixed-radix DFT instead of a quadratic hand-written evaluation.
        let targetFrameCount = max(40, Int((duration * nominalFPS).rounded()))
        var frameCount = 64
        var bestFrameDistance = Int.max
        var radix = 64
        while radix <= max(64, targetFrameCount * 2) {
            for multiple in [radix, 3 * radix] {
                let distance = abs(multiple - targetFrameCount)
                if distance < bestFrameDistance {
                    bestFrameDistance = distance
                    frameCount = multiple
                }
            }
            radix *= 2
        }
        guard frameCount >= 40 else { return (nil, 0) }
        let half = fft.half
        let binHz = dsSR / Double(fluxFFT)
        let maxBin = min(half - 1, Int(floor(6000.0 / binHz)))
        guard maxBin > 8 else { return (nil, 0) }

        var binBand = [Int](repeating: -1, count: half)
        let bandEdges = [(25.0, 120.0), (120.0, 400.0), (400.0, 1600.0), (1600.0, 6000.0)]
        for b in 1...maxBin {
            let hz = Double(b) * binHz
            for (bi, edge) in bandEdges.enumerated() where hz >= edge.0 && hz < edge.1 {
                binBand[b] = bi
                break
            }
        }

        var odfs = [[Double]](repeating: [Double](repeating: 0, count: frameCount), count: 4)
        var frameEnergy = [Double](repeating: 0, count: frameCount)
        var frame = [Float](unsafeUninitializedCapacity: fluxFFT) { _, c in c = fluxFFT }
        var prevLog = [Float](repeating: 0, count: half)
        var logMag = [Float](repeating: 0, count: half)

        @inline(__always)
        func fillCircularFrame(_ frameIndex: Int, into dst: UnsafeMutablePointer<Float>, source: UnsafePointer<Float>) {
            let start = Int((Double(frameIndex) * Double(dsCount) / Double(frameCount)).rounded(.down)) % dsCount
            let first = min(fluxFFT, dsCount - start)
            dst.update(from: source.advanced(by: start), count: first)
            if first < fluxFFT {
                dst.advanced(by: first).update(from: source, count: fluxFFT - first)
            }
        }

        ds.withUnsafeBufferPointer { srcBuf in
            frame.withUnsafeMutableBufferPointer { frameBuf in
                logMag.withUnsafeMutableBufferPointer { lmBuf in
                    prevLog.withUnsafeMutableBufferPointer { prevBuf in
                        guard let src = srcBuf.baseAddress, let framePtr = frameBuf.baseAddress,
                              let lm = lmBuf.baseAddress, let prev = prevBuf.baseAddress else { return }
                        fft.withRunner { runner in
                            // Seed frame 0 with the final frame, making the onset at the loop seam visible.
                            fillCircularFrame(frameCount - 1, into: framePtr, source: src)
                            // Match the reference formulation: log1p(1000 * power). The scale is not
                            // cosmetic under log1p; it controls transient/noise contrast in spectral flux.
                            var logPowerScale: Float = 1000
                            let seedMag = runner.computePowerSpectrum(of: framePtr)
                            vDSP_vsmul(seedMag, 1, &logPowerScale, prev, 1, vDSP_Length(half))
                            var seedCount = Int32(half)
                            vvlog1pf(prev, prev, &seedCount)

                            for fi in 0..<frameCount {
                                fillCircularFrame(fi, into: framePtr, source: src)
                                let mag = runner.computePowerSpectrum(of: framePtr)
                                vDSP_vsmul(mag, 1, &logPowerScale, lm, 1, vDSP_Length(half))
                                var count32 = Int32(half)
                                vvlog1pf(lm, lm, &count32)
                                var sums = (0.0, 0.0, 0.0, 0.0)
                                var energy = 0.0
                                for b in 1...maxBin {
                                    energy += Double(mag[b])
                                    let diff = Double(lm[b] - prev[b])
                                    if diff > 0 {
                                        switch binBand[b] {
                                        case 0: sums.0 += diff
                                        case 1: sums.1 += diff
                                        case 2: sums.2 += diff
                                        case 3: sums.3 += diff
                                        default: break
                                        }
                                    }
                                    prev[b] = lm[b]
                                }
                                frameEnergy[fi] = energy
                                odfs[0][fi] = sums.0
                                odfs[1][fi] = sums.1
                                odfs[2][fi] = sums.2
                                odfs[3][fi] = sums.3
                            }
                        }
                    }
                }
            }
        }

        // Tempo evidence requires temporal energy modulation. Circularly wrapping a sustained
        // sinusoid can create a large but meaningless spectral-flux comb from window-phase
        // leakage even though no musical onset exists. Broadband frame-energy variation is
        // scale invariant and is orders of magnitude larger in real loops than in stationary tones.
        var energyMean = 0.0
        var energySquareMean = 0.0
        for e in frameEnergy {
            energyMean += e
            energySquareMean += e * e
        }
        energyMean /= Double(frameCount)
        energySquareMean /= Double(frameCount)
        let energyCV = energyMean > 1e-12 ? sqrt(max(0.0, energySquareMean - energyMean * energyMean)) / energyMean : 0
        guard energyCV >= 0.02 else { return (nil, 0) }

        // Per-band adaptive normalization prevents broadband noise or a loud cymbal band
        // from dominating the periodicity evidence.
        let bandWeights = [1.4, 1.0, 0.8, 0.5]
        var onset = [Double](repeating: 0, count: frameCount)
        for bi in 0..<4 {
            let med = medianValue(odfs[bi])
            let mean = odfs[bi].reduce(0, +) / Double(frameCount)
            let scale = med > 1e-8 ? med : mean
            guard scale > 1e-8 else { continue }
            let inv = 1.0 / scale
            let floor = 0.15 * med
            for i in 0..<frameCount {
                let v = max(0.0, odfs[bi][i] - floor) * inv
                onset[i] += bandWeights[bi] * v
            }
        }
        let meanOnset = onset.reduce(0, +) / Double(frameCount)
        for i in 0..<frameCount { onset[i] -= meanOnset }
        guard onset.contains(where: { abs($0) > 1e-7 }) else { return (nil, 0) }

        // Exact circular DFT. `vDSP.DiscreteFourierTransform` supports composite lengths, so
        // there is no power-of-two padding artifact and no quadratic hand-written transform.
        // Exactness matters because the candidate frequency is an integer number of cycles in
        // the actual loop duration, not merely the nearest padded FFT bin.
        let maxCycle = frameCount / 2
        var cycleMag = [Double](repeating: 0, count: maxCycle + 1)
        guard let circularDFT = try? vDSP.DiscreteFourierTransform(
            count: frameCount,
            direction: .forward,
            transformType: .complexComplex,
            ofType: Double.self
        ) else { return (nil, 0) }
        let zeroImaginary = [Double](repeating: 0, count: frameCount)
        let (dftReal, dftImaginary) = circularDFT.transform(real: onset, imaginary: zeroImaginary)
        for q in 1...maxCycle {
            cycleMag[q] = (dftReal[q] * dftReal[q] + dftImaginary[q] * dftImaginary[q]).squareRoot()
        }
        struct Candidate {
            let k: Int
            let bpm: Double
            let comb: Double
            let m1: Double
            let m2: Double
            let m4: Double
            let mh: Double
        }

        let kMin = max(1, Int((58.0 * duration / 60.0).rounded(.down)))
        let kMax = Int((196.0 * duration / 60.0).rounded(.up))
        var candidates: [Candidate] = []
        candidates.reserveCapacity(max(0, kMax - kMin + 1))
        for k in kMin...kMax where k <= maxCycle {
            let bpm = 60.0 * Double(k) / duration
            let m1 = k <= maxCycle ? cycleMag[k] : 0.0
            let m2 = 2 * k <= maxCycle ? cycleMag[2 * k] : 0.0
            let m3 = 3 * k <= maxCycle ? cycleMag[3 * k] : 0.0
            let m4 = 4 * k <= maxCycle ? cycleMag[4 * k] : 0.0
            let m8 = 8 * k <= maxCycle ? cycleMag[8 * k] : 0.0
            let comb = 1.0 * m1 + 0.55 * m2 + 0.18 * m3 + 0.35 * m4 + 0.12 * m8
            candidates.append(Candidate(
                k: k, bpm: bpm, comb: comb, m1: m1, m2: m2, m4: m4, mh: k % 2 == 0 ? cycleMag[k / 2] : 0.0
            ))
        }
        guard !candidates.isEmpty else { return (nil, 0) }
        let maxComb = max(1e-9, candidates.map(\.comb).max() ?? 0)
        let maxM1 = max(1e-9, candidates.map(\.m1).max() ?? 0)

        // Core metrical-level logistic model. Training provenance: FSL10K development split,
        // uploader-disjoint from the held-out test split; coefficients fitted offline with
        // scikit-learn logistic regression on interpretable circular-periodicity features.
        // License-compatible refit: CC0/CC-BY FSL10K development rows only. The former
        // duration-dependent comb/total-magnitude feature is replaced by a noise-floor ratio,
        // making the metrical posterior invariant to loop replication length.
        let means = [0.007503311968258224, 0.30905867947461696, 0.24780787489528064, 0.1226752303825747, 0.057330354649539235, 0.2818976710554443, 0.5787876151078194, 0.2532040067171984, -0.25226829069569234, -0.4722052224457792, 0.12672869555581842]
        let scales = [0.5558798249479217, 0.36824022940083256, 0.4317396577049977, 0.3280640459317498, 0.2324727620288534, 0.26620493054814776, 1.0861770507246398, 0.2664515910730296, 1.089031793658011, 1.2375605218140824, 0.7792709733923242]
        let coefs = [-1.373992326496535, -1.8197781781894529, 0.7133435191777999, 0.0786469402268074, 0.2673459225904819, 2.6491953189303477, 0.10679262481643356, -0.39303740447492225, 0.24063358976111465, -0.7758972316283328, -0.2466561403245752]
        let intercept = -4.825261993347198
        let sortedCycleMag = cycleMag[1...maxCycle].sorted()
        let medianCycleMag = sortedCycleMag.isEmpty ? 1e-9 : sortedCycleMag[sortedCycleMag.count / 2]
        let noiseFloor = max(1e-9, 2.2 * medianCycleMag)

        func logit(for c: Candidate) -> Double {
            let logBPM = log2(c.bpm / 122.0)
            let features = [
                logBPM,
                logBPM * logBPM,
                c.k % 4 == 0 ? 1.0 : 0.0,
                c.k % 8 == 0 ? 1.0 : 0.0,
                c.k % 16 == 0 ? 1.0 : 0.0,
                c.comb / maxComb,
                log(max(1e-9, c.comb / noiseFloor)),
                c.m1 / maxM1,
                max(-5.0, min(5.0, log((c.m1 + 1e-6) / (c.m2 + 1e-6)))),
                max(-5.0, min(5.0, log((c.m1 + 1e-6) / (c.m4 + 1e-6)))),
                c.mh > 0 ? max(-5.0, min(5.0, log((c.m1 + 1e-6) / (c.mh + 1e-6)))) : 0.0
            ]
            var z = intercept
            for i in 0..<features.count {
                z += coefs[i] * ((features[i] - means[i]) / scales[i])
            }
            return z
        }

        var bestIndex = 0
        var logits = [Double](repeating: 0, count: candidates.count)
        var maxLogit = -Double.infinity
        for (i, c) in candidates.enumerated() {
            let z = logit(for: c)
            logits[i] = z
            if z > maxLogit { maxLogit = z; bestIndex = i }
        }
        var partition = 0.0
        for z in logits { partition += exp(z - maxLogit) }
        let confidence = partition > 0 ? 1.0 / partition : 0.0

        // Circularity alone is not evidence of musical tempo: wrapping a single one-shot creates
        // an artificial periodic impulse at the loop seam. Validate the winning period with
        // ordinary (non-wrapping) autocorrelation after excluding that seam frame. A real loop
        // has repeated internal onsets at the beat lag; a single hit does not. The spectral
        // concentration gate rejects the flat Fourier magnitude of one isolated pulse, whose
        // metrical level is otherwise unidentifiable.
        let best = candidates[bestIndex]
        let internalCount = frameCount - 1
        var internalMean = 0.0
        for i in 1..<frameCount { internalMean += onset[i] }
        internalMean /= Double(internalCount)
        var zeroLag = 0.0
        for i in 1..<frameCount {
            let v = onset[i] - internalMean
            zeroLag += v * v
        }
        var linearSupport = 0.0
        if zeroLag > 1e-12 {
            let nominalLag = max(1.0, Double(frameCount) / Double(best.k))
            var weighted = 0.0
            var weightSum = 0.0
            let centered = [Double](unsafeUninitializedCapacity: internalCount) { ptr, count in
                for i in 0..<internalCount { ptr[i] = onset[i + 1] - internalMean }
                count = internalCount
            }
            centered.withUnsafeBufferPointer { cbuf in
                guard let cbase = cbuf.baseAddress else { return }
                for (multiple, weight) in [(1, 1.0), (2, 0.55), (3, 0.18), (4, 0.35)] {
                    let lag = Int((nominalLag * Double(multiple)).rounded())
                    guard lag > 0 && lag < internalCount else { continue }
                    var dot = 0.0
                    vDSP_dotprD(cbase, 1, cbase.advanced(by: lag), 1, &dot, vDSP_Length(internalCount - lag))
                    weighted += weight * (dot / zeroLag)
                    weightSum += weight
                }
            }
            linearSupport = weightSum > 0 ? weighted / weightSum : 0
        }
        // Integrate the independent loopness evidence with a tiny CC0-trained posterior.
        // A single circularized hit can have a strong beat comb but weak internal repetition;
        // a true loop has both internal autocorrelation support and a spectrum peaked above
        // the noise floor. This replaces duration-dependent spectral concentration, which
        // incorrectly suppressed long repeated loops.
        let noiseRatio = best.comb / noiseFloor
        let loopMeans = [0.27395785853284105, 1.7002870140209239, 0.7825161537448811]
        let loopScales = [0.2378405428877143, 1.3813145022178306, 0.23198484597508517]
        let loopCoefs = [0.9004396406942008, 2.1275167407155573, 1.0960344565024336]
        let loopFeatures = [linearSupport, log(max(1e-9, noiseRatio)), confidence]
        var loopZ = 1.771511072694938
        for i in 0..<3 {
            loopZ += loopCoefs[i] * ((loopFeatures[i] - loopMeans[i]) / loopScales[i])
        }
        let loopProbability = 1.0 / (1.0 + exp(-loopZ))
        guard loopProbability >= 0.60 else { return (nil, confidence) }
        return ((best.bpm * 10.0).rounded() / 10.0, confidence)
    }

    /// Fixed-hop linear spectral-flux onset function. Unlike the circular loop estimator,
    /// this finite-observation representation does not assume that the end joins the beginning;
    /// it is used only when loop closure fails or the decoded buffer is a concatenated excerpt.
    private static func computeLinearOnset(ds: [Float], sampleRate: Double) -> (onset: [Double], energyCV: Double) {
        let fftSize = 1024
        let hop = 256
        guard ds.count >= fftSize + hop, var fft = RealMagnitudeFFT(log2n: 10) else { return ([], 0) }
        let frameCount = (ds.count - fftSize) / hop + 1
        guard frameCount >= 2 else { return ([], 0) }
        let onsetCount = frameCount - 1
        let half = fft.half
        let binHz = sampleRate / Double(fftSize)
        let maxBin = min(half - 1, Int(floor(6000.0 / binHz)))
        guard maxBin > 8 else { return ([], 0) }
        var binBand = [Int](repeating: -1, count: half)
        let bandEdges = [(25.0, 120.0), (120.0, 400.0), (400.0, 1600.0), (1600.0, 6000.0)]
        for b in 1...maxBin {
            let hz = Double(b) * binHz
            for (bi, edge) in bandEdges.enumerated() where hz >= edge.0 && hz < edge.1 {
                binBand[b] = bi
                break
            }
        }

        var raw = [[Double]](repeating: [Double](repeating: 0, count: onsetCount), count: 4)
        var frameEnergy = [Double](repeating: 0, count: frameCount)
        var frame = [Float](unsafeUninitializedCapacity: fftSize) { _, c in c = fftSize }
        var prevLog = [Float](repeating: 0, count: half)
        var logMag = [Float](repeating: 0, count: half)
        ds.withUnsafeBufferPointer { srcBuf in
            frame.withUnsafeMutableBufferPointer { frameBuf in
                logMag.withUnsafeMutableBufferPointer { lmBuf in
                    prevLog.withUnsafeMutableBufferPointer { prevBuf in
                        guard let src = srcBuf.baseAddress, let framePtr = frameBuf.baseAddress,
                              let lm = lmBuf.baseAddress, let prev = prevBuf.baseAddress else { return }
                        fft.withRunner { runner in
                            var scale: Float = 1000
                            framePtr.update(from: src, count: fftSize)
                            let seedMag = runner.computePowerSpectrum(of: framePtr)
                            for b in 1...maxBin { frameEnergy[0] += Double(seedMag[b]) }
                            vDSP_vsmul(seedMag, 1, &scale, prev, 1, vDSP_Length(half))
                            var count32 = Int32(half)
                            vvlog1pf(prev, prev, &count32)
                            for fi in 1..<frameCount {
                                framePtr.update(from: src.advanced(by: fi * hop), count: fftSize)
                                let mag = runner.computePowerSpectrum(of: framePtr)
                                vDSP_vsmul(mag, 1, &scale, lm, 1, vDSP_Length(half))
                                vvlog1pf(lm, lm, &count32)
                                var sums = (0.0, 0.0, 0.0, 0.0)
                                for b in 1...maxBin {
                                    frameEnergy[fi] += Double(mag[b])
                                    let diff = Double(lm[b] - prev[b])
                                    if diff > 0 {
                                        switch binBand[b] {
                                        case 0: sums.0 += diff
                                        case 1: sums.1 += diff
                                        case 2: sums.2 += diff
                                        case 3: sums.3 += diff
                                        default: break
                                        }
                                    }
                                    prev[b] = lm[b]
                                }
                                raw[0][fi - 1] = sums.0
                                raw[1][fi - 1] = sums.1
                                raw[2][fi - 1] = sums.2
                                raw[3][fi - 1] = sums.3
                            }
                        }
                    }
                }
            }
        }

        let weights = [1.4, 1.0, 0.8, 0.5]
        var onset = [Double](repeating: 0, count: onsetCount)
        for bi in 0..<4 {
            let med = medianValue(raw[bi])
            let mean = raw[bi].reduce(0, +) / Double(max(1, onsetCount))
            let scale = med > 1e-8 ? med : mean
            guard scale > 1e-8 else { continue }
            let inv = 1.0 / scale
            let floor = 0.15 * med
            for i in 0..<onsetCount {
                onset[i] += weights[bi] * max(0, raw[bi][i] - floor) * inv
            }
        }
        var energyMean = 0.0
        var energySquareMean = 0.0
        for e in frameEnergy {
            energyMean += e
            energySquareMean += e * e
        }
        energyMean /= Double(frameCount)
        energySquareMean /= Double(frameCount)
        let energyCV = energyMean > 1e-12 ? sqrt(max(0.0, energySquareMean - energyMean * energyMean)) / energyMean : 0
        return (onset, energyCV)
    }

    @inline(__always)
    private static func interpolatedMagnitude(_ magnitude: [Double], _ position: Double) -> Double {
        guard position >= 0, position < Double(magnitude.count - 1) else { return 0 }
        let lo = Int(position.rounded(.down))
        let frac = position - Double(lo)
        return (1 - frac) * magnitude[lo] + frac * magnitude[lo + 1]
    }

    /// Finite-observation tempo estimator used as a fallback when the exact loop-closure
    /// model is invalid. Zero-padding interpolates the linear Fourier transform of the onset
    /// sequence; unlike the grid-assisted model, it deliberately discards file-duration beat-count
    /// evidence because circular rejection means that evidence is no longer trustworthy. Parameters
    /// are tiny offline logistic fits on license-compatible FSL10K development rows; loop/one-shot
    /// validation uses CC0 CueHarbor negatives.
    private static func estimateFreeTempoBPM(
        mono: [Float],
        sampleRate: Double
    ) -> (bpm: Double?, confidence: Double) {
        let decim = sampleRate >= 80_000 ? 4 : (sampleRate >= 40_000 ? 2 : 1)
        let dsSR = sampleRate / Double(decim)
        let dsCount = mono.count / decim
        guard dsCount >= 1280 else { return (nil, 0) }
        let ds = decimateBoxcar(mono, factor: decim)
        let duration = Double(dsCount) / dsSR
        guard duration >= 1.5 else { return (nil, 0) }
        let linearOnset = computeLinearOnset(ds: ds, sampleRate: dsSR)
        guard linearOnset.energyCV >= 0.02 else { return (nil, 0) }
        var onset = linearOnset.onset
        let count = onset.count
        guard count >= 40 else { return (nil, 0) }
        let observationDuration = Double(count) * 256.0 / dsSR
        let mean = onset.reduce(0, +) / Double(count)
        for i in 0..<count { onset[i] -= mean }
        guard onset.contains(where: { abs($0) > 1e-7 }) else { return (nil, 0) }

        var paddedCount = 256
        while paddedCount < count * 4 && paddedCount < 32_768 { paddedCount <<= 1 }
        guard paddedCount >= count * 4 else { return (nil, 0) }
        let log2n = vDSP_Length(Int(log2(Double(paddedCount)).rounded()))
        guard var fft = RealMagnitudeFFT(log2n: log2n, applyWindow: false) else { return (nil, 0) }
        var padded = [Float](repeating: 0, count: paddedCount)
        for i in 0..<count { padded[i] = Float(onset[i]) }
        let half = fft.half
        var magnitude = [Double](repeating: 0, count: half)
        padded.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            fft.withRunner { runner in
                let power = runner.computePowerSpectrum(of: base)
                for b in 0..<half { magnitude[b] = sqrt(Double(power[b])) }
            }
        }

        let qLo = 58.0 * observationDuration / 60.0
        let qHi = 205.0 * observationDuration / 60.0
        let noiseLo = max(1, Int((qLo * Double(paddedCount) / Double(count)).rounded(.down)))
        let noiseHi = min(half - 1, max(noiseLo + 1, Int((qHi * Double(paddedCount) / Double(count)).rounded(.up))))
        let noiseMedian = medianValue(Array(magnitude[noiseLo..<noiseHi]))
        let noiseFloor = max(1e-9, 2.2 * noiseMedian)
        let scale = Double(paddedCount) / Double(count)

        struct FreeCandidate {
            let bpm: Double
            let comb: Double
            let m1: Double
            let m2: Double
            let m4: Double
            let mh: Double
            let gridClose: Double
            let gm4: Double
            let gm8: Double
            let gm16: Double
        }
        var candidates: [FreeCandidate] = []
        candidates.reserveCapacity(589)
        for step in 0...588 {
            let bpm = 58.0 + 0.25 * Double(step)
            let q = bpm * observationDuration / 60.0
            func mag(_ multiple: Double) -> Double {
                interpolatedMagnitude(magnitude, q * multiple * scale)
            }
            let m1 = mag(1), m2 = mag(2), m3 = mag(3), m4 = mag(4), m8 = mag(8), mh = mag(0.5)
            let comb = m1 + 0.55 * m2 + 0.18 * m3 + 0.35 * m4 + 0.12 * m8
            let roundedQ = Double(q.rounded())
            let gridError = abs(q - roundedQ)
            let gridClose = exp(-0.5 * (gridError / 0.12) * (gridError / 0.12))
            let integerQ = Int(roundedQ)
            candidates.append(FreeCandidate(
                bpm: bpm, comb: comb, m1: m1, m2: m2, m4: m4, mh: mh,
                gridClose: gridClose,
                gm4: gridClose * (integerQ % 4 == 0 ? 1 : 0),
                gm8: gridClose * (integerQ % 8 == 0 ? 1 : 0),
                gm16: gridClose * (integerQ % 16 == 0 ? 1 : 0)
            ))
        }
        let maxComb = max(1e-9, candidates.map(\.comb).max() ?? 0)
        let maxM1 = max(1e-9, candidates.map(\.m1).max() ?? 0)
        let means = [0.02441676368618905, 0.25740274579805306, 0.32974986454360833, 0.1786355856138966, 0.33366783425062113, -0.06752431086098151, -0.05471498378614014, 0.06980512379801765]
        let scales = [0.5067608582449822, 0.25537677331828096, 0.22861469731711687, 0.48077858728449313, 0.2588350803590502, 0.9831494761474945, 1.0378717871031653, 0.9670943522929187]
        let coefs = [-0.8179378787140219, -0.8676277927961119, 1.7008983480542268, 0.6909285899073385, -0.5119968347967988, 0.3422587508822795, -0.43259742173856475, -0.37637456924967927]
        let intercept = -2.8291990514785716

        var logits = [Double](repeating: 0, count: candidates.count)
        var bestIndex = 0
        var maxLogit = -Double.infinity
        for (i, c) in candidates.enumerated() {
            let logBPM = log2(c.bpm / 122.0)
            let eps = 1e-6
            let features = [
                logBPM,
                logBPM * logBPM,
                c.comb / maxComb,
                log(max(1e-9, c.comb / noiseFloor)),
                c.m1 / maxM1,
                max(-5.0, min(5.0, log((c.m1 + eps) / (c.m2 + eps)))),
                max(-5.0, min(5.0, log((c.m1 + eps) / (c.m4 + eps)))),
                c.mh > 0 ? max(-5.0, min(5.0, log((c.m1 + eps) / (c.mh + eps)))) : 0.0
            ]
            var z = intercept
            for j in 0..<features.count { z += coefs[j] * ((features[j] - means[j]) / scales[j]) }
            logits[i] = z
            if z > maxLogit { maxLogit = z; bestIndex = i }
        }
        var partition = 0.0
        for z in logits { partition += exp(z - maxLogit) }
        let confidence = partition > 0 ? 1 / partition : 0
        let best = candidates[bestIndex]

        let noiseLog = log(max(1e-9, best.comb / noiseFloor))
        // The autocorrelation support feature was evaluated but was redundant once the
        // finite Fourier comb prominence and metrical confidence were available; dropping it
        // avoids a second O(n) pass with no measured discrimination benefit.
        let loopMeans = [1.0207993132056112, 0.11471746934163128]
        let loopScales = [0.8783369600110549, 0.17697611179273837]
        let loopCoefs = [2.7220578998133753, 2.870134369614434]
        let loopFeatures = [noiseLog, confidence]
        var loopZ = 2.119443289100147
        for i in 0..<2 { loopZ += loopCoefs[i] * ((loopFeatures[i] - loopMeans[i]) / loopScales[i]) }
        let loopProbability = 1 / (1 + exp(-loopZ))
        // Precision-oriented operating point. It approximately doubles circular-only one-shot
        // false emission on CueHarbor (1.7% -> 3.2% union) while increasing independent-loop
        // exact BPM coverage; lower thresholds traded too many long roll/crescendo false positives.
        guard loopProbability >= 0.90 else { return (nil, confidence) }
        return ((best.bpm * 10).rounded() / 10, confidence)
    }

    // MARK: - 2. Exact SIMD YIN Fundamental Pitch Detection

    private struct YINResult {
        let midi: Int?
        let clarity: Double
        let validFrames: Int
        let dominantShare: Double
    }

    /// Corrects the most common YIN octave failure: selection of a subharmonic whose true
    /// fundamental is absent. If the candidate is an octave too low, its odd-order harmonics
    /// (especially the third) are absent because all true harmonics land on even multiples.
    /// A correct pitch with a merely weak fundamental still retains odd-harmonic energy.
    private static func correctSubharmonicOctave(mono: [Float], sampleRate: Double, midi: Int) -> Int {
        guard midi + 12 <= 108, mono.count >= 2048 else { return midi }
        let log2n: vDSP_Length = sampleRate <= 24_000 ? 12 : 14
        guard var fft = RealMagnitudeFFT(log2n: log2n) else { return midi }
        let size = fft.size
        let half = fft.half
        guard mono.count >= size else { return midi }
        let frequency = 440.0 * pow(2.0, Double(midi - 69) / 12.0)
        guard frequency * 3.0 < sampleRate * 0.48 else { return midi }
        let start = max(0, (mono.count - size) / 2)
        var energies = (0.0, 0.0, 0.0)
        mono.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            fft.withRunner { runner in
                let mag = runner.computePowerSpectrum(of: base.advanced(by: start))
                let binHz = sampleRate / Double(size)
                func bandEnergy(_ harmonic: Int) -> Double {
                    let center = frequency * Double(harmonic)
                    let halfWidth = max(binHz * 1.25, center * 0.015)
                    let lo = max(1, Int((center - halfWidth) / binHz))
                    let hi = min(half - 1, Int((center + halfWidth) / binHz) + 1)
                    guard hi >= lo else { return 0 }
                    var sum = 0.0
                    for b in lo...hi { sum += Double(mag[b]) }
                    return sum
                }
                energies = (bandEnergy(1), bandEnergy(2), bandEnergy(3))
            }
        }
        let fundamentalShare = energies.0 / max(1e-12, energies.0 + energies.1)
        let oddEvenRatio = energies.2 / max(1e-12, energies.1)
        return (fundamentalShare < 0.05 && oddEvenRatio < 0.05) ? midi + 12 : midi
    }

    private static func detectPitchYIN(mono: [Float], sampleRate: Double) -> YINResult {
        let empty = YINResult(midi: nil, clarity: 0, validFrames: 0, dominantShare: 0)
        let halfW = 512
        guard sampleRate.isFinite, sampleRate > 0 else { return empty }
        var decim = 1
        while sampleRate / Double(decim) > 27 * Double(halfW - 2), decim <= mono.count / 2 { decim *= 2 }
        let sr = sampleRate / Double(decim)
        let dsN = mono.count / decim
        let winSize = halfW * 2
        guard dsN >= winSize else { return empty }

        let ds = decimateBoxcar(mono, factor: decim)
        let skipStart = dsN > winSize + Int(sr * 0.14) ? Int(sr * 0.075)
            : (dsN > winSize + Int(sr * 0.05) ? Int(sr * 0.03) : 0)
        let maxFrames = min(10, max(2, (dsN - skipStart - winSize) / (halfW / 3) + 1))
        let stride = maxFrames > 1 ? max(1, (dsN - skipStart - winSize) / (maxFrames - 1)) : 0
        let minTau = max(2, Int(sr / 1200.0))
        let maxTau = min(halfW - 2, Int(sr / 27.0))
        guard maxTau > minTau else { return empty }

        var globalRMS: Float = 0
        vDSP_rmsqv(ds, 1, &globalRMS, vDSP_Length(dsN))
        guard globalRMS > 1e-4 else { return empty }

        var midiVotes = [Double](repeating: 0, count: 109)
        var pcVotes = [Double](repeating: 0, count: 12)
        var claritySum = 0.0, validCount = 0, totalWeight = 0.0
        var prefixSq = [Double](repeating: 0, count: winSize + 1)
        var dots = [Float](repeating: 0, count: maxTau)
        var cmndf = [Double](repeating: 1.0, count: maxTau + 2)

        ds.withUnsafeBufferPointer { buf in
            dots.withUnsafeMutableBufferPointer { dotsBuf in
                guard let base = buf.baseAddress, let dotsPtr = dotsBuf.baseAddress else { return }
                for f in 0..<maxFrames {
                    let ptr = base.advanced(by: min(dsN - winSize, skipStart + f * stride))
                    var rms: Float = 0
                    vDSP_rmsqv(ptr, 1, &rms, vDSP_Length(winSize))
                    guard rms > globalRMS * 0.12 else { continue }

                    prefixSq[0] = 0
                    for i in 0..<winSize {
                        let v = Double(ptr[i])
                        prefixSq[i + 1] = prefixSq[i] + v * v
                    }
                    let e0 = prefixSq[halfW]
                    guard e0 > 1e-9 else { continue }

                    vDSP_conv(ptr.advanced(by: 1), 1, ptr, 1, dotsPtr, 1, vDSP_Length(maxTau), vDSP_Length(halfW))
                    var runningSum = 0.0
                    cmndf[0] = 1.0
                    for tau in 1...maxTau {
                        let d = max(0.0, e0 + (prefixSq[tau + halfW] - prefixSq[tau]) - 2.0 * Double(dotsPtr[tau - 1]))
                        runningSum += d
                        cmndf[tau] = runningSum > 1e-12 ? (d * Double(tau) / runningSum) : 1.0
                    }

                    var chosenTau = -1
                    var tau = minTau
                    while tau < maxTau {
                        if cmndf[tau] < 0.15 {
                            while tau + 1 < maxTau && cmndf[tau + 1] < cmndf[tau] { tau += 1 }
                            chosenTau = tau; break
                        }
                        tau += 1
                    }
                    if chosenTau < 0 {
                        var bestV = 1.0
                        for t in minTau..<maxTau where cmndf[t] < bestV { bestV = cmndf[t]; chosenTau = t }
                        if bestV > 0.22 { continue }
                    }

                    let y0 = cmndf[max(1, chosenTau - 1)], y1 = cmndf[chosenTau], y2 = cmndf[min(maxTau, chosenTau + 1)]
                    let freq = sr / (Double(chosenTau) + parabolicPeakDelta(y0, y1, y2))
                    guard freq >= 27.0 && freq <= 1400.0 else { continue }
                    let clarity = max(0.0, min(1.0, 1.0 - y1))
                    let midi = Int((69.0 + 12.0 * log2(freq / 440.0)).rounded())
                    guard (20...108).contains(midi) else { continue }

                    let w = Double(rms) * clarity
                    midiVotes[midi] += w
                    pcVotes[midi % 12] += w
                    totalWeight += w
                    claritySum += clarity
                    validCount += 1
                }
            }
        }

        guard validCount > 0, totalWeight > 0 else { return empty }
        var bestMidi = -1, bestVote = 0.0
        for m in 20...108 where midiVotes[m] > bestVote { bestVote = midiVotes[m]; bestMidi = m }
        guard bestMidi >= 0 else { return empty }
        let correctedMidi = correctSubharmonicOctave(mono: mono, sampleRate: sampleRate, midi: bestMidi)
        return YINResult(midi: correctedMidi, clarity: claritySum / Double(validCount), validFrames: validCount, dominantShare: pcVotes[bestMidi % 12] / totalWeight)
    }

    // MARK: - 3. Dual-Register HPCP Chroma & 24-Key Profile Matching

    private struct ChromaStats {
        let full: [Double]
        let bass: [Double]
        let opening: [Double]
        let openingBass: [Double]
        let dominantPC: Int
        let activePCs: Int
        let distinctFramePCs: Int
        let topShare: Double
        let rootPlusFifth: Double
        let thirdRatio: Double
        let spectralFlatness: Double
        let midTonality: Double
        let harmonicSustain: Double
        let coreHarmonicEnergyRatio: Double
        let hiNoiseRatio: Double
        let hpcp36: [Double]
    }

    private static func extractDualChroma(mono: [Float], sampleRate: Double, knownGlobalRMS: Float? = nil) -> ChromaStats {
        let z12 = [Double](repeating: 0, count: 12)
        // Rate-normalize hi-res (>=80 kHz) audio so 4096-pt FFT preserves ~11 Hz bass semitone resolution
        // while keeping Nyquist >= 22 kHz (above the 12 kHz hi-noise gate). Zero change at 44.1/48 kHz.
        let decim = sampleRate >= 160_000 ? 4 : (sampleRate >= 80_000 ? 2 : 1)
        let signal = decim > 1 ? decimateBoxcar(mono, factor: decim) : mono
        let effSR = sampleRate / Double(decim)
        let count = signal.count
        let fftSize = 4096
        guard count >= fftSize, var fft = RealMagnitudeFFT(log2n: 12) else {
            return ChromaStats(full: z12, bass: z12, opening: z12, openingBass: z12,
                               dominantPC: 0, activePCs: 0, distinctFramePCs: 0, topShare: 0,
                               rootPlusFifth: 0, thirdRatio: 0, spectralFlatness: 1,
                               midTonality: 0, harmonicSustain: 0, coreHarmonicEnergyRatio: 0, hiNoiseRatio: 0,
                               hpcp36: [Double](repeating: 0, count: 36))
        }

        let half = fft.half
        var maxRMS: Float = (decim == 1 ? knownGlobalRMS : nil) ?? 0
        if maxRMS == 0 { vDSP_rmsqv(signal, 1, &maxRMS, vDSP_Length(count)) }

        let numFrames = min(48, max(1, (count - fftSize) / (fftSize / 2) + 1))
        let stride = numFrames > 1 ? (count - fftSize) / (numFrames - 1) : 0
        let binHz = effSR / Double(fftSize)
        let minBin = max(2, Int(ceil(45.0 / binHz)))
        let coreLoBin = max(minBin, Int(ceil(130.0 / binHz)))
        let coreHiBin = min(half - 2, Int(floor(1600.0 / binHz)))
        let maxBin = min(half - 2, Int(floor(3200.0 / binHz)))
        let hiNoiseLo = min(half - 2, Int(ceil(3500.0 / binHz)))
        let hiNoiseHi = min(half - 1, Int(floor(12000.0 / binHz)))
        let fLo = max(1, Int(100.0 / binHz))
        let fHi = min(half - 1, Int(6000.0 / binHz))
        let flatCount = max(0, fHi - fLo)
        let prefixEnd = min(half, max(hiNoiseHi, maxBin + 7))
        let dblTotal = 2 * flatCount + prefixEnd + 1
        var dblScratch = [Double](unsafeUninitializedCapacity: dblTotal) { _, c in c = dblTotal }

        var totalChroma = z12, bassChroma = z12, openChroma = z12, openBass = z12
        var frameChroma = z12, frameBass = z12, normFrameScratch = z12, prevFrameChroma = z12
        var hasPrevFrame = false
        var flatnessSum = 0.0, midTonalitySum = 0.0, coreRatioSum = 0.0, hiNoiseSum = 0.0
        var activeCount = 0, sustainSimSum = 0.0, sustainPairs = 0
        var frameDomPCs = [Int](repeating: 0, count: 12)
        var peakFrames: [[(frequency: Double, amplitude: Double)]] = []
        peakFrames.reserveCapacity(numFrames)
        let openLimit = max(2, numFrames / 4)

        fft.withRunner { fftRunner in
            signal.withUnsafeBufferPointer { srcBuf in
                dblScratch.withUnsafeMutableBufferPointer { dBuf in
                    guard let srcBase = srcBuf.baseAddress, let dBase = dBuf.baseAddress else { return }
                    let flatPowerPtr = dBase
                    let flatLogPtr = dBase.advanced(by: flatCount)
                    let magPrefixPtr = dBase.advanced(by: 2 * flatCount)

                    for f in 0..<numFrames {
                        let p = srcBase.advanced(by: min(count - fftSize, f * stride))
                        var rms: Float = 0
                        vDSP_rmsqv(p, 1, &rms, vDSP_Length(fftSize))
                        guard rms > max(1e-4, maxRMS * 0.08) else { hasPrevFrame = false; continue }

                        let magPtr = fftRunner.computePowerSpectrum(of: p)

                        if flatCount > 0 {
                            var linS = 0.0
                            for idx in 0..<flatCount {
                                let pv = max(1e-12, Double(magPtr[fLo + idx]))
                                flatPowerPtr[idx] = pv
                                linS += pv
                            }
                            var nLog = Int32(flatCount)
                            vvlog(flatLogPtr, flatPowerPtr, &nLog)
                            var logS = 0.0
                            vDSP_sveD(flatLogPtr, 1, &logS, vDSP_Length(flatCount))
                            let am = linS / Double(flatCount)
                            if am > 1e-12 { flatnessSum += min(1.0, exp(logS / Double(flatCount)) / am) }
                        }

                        magPrefixPtr[0] = 0.0
                        for b in 0..<prefixEnd { magPrefixPtr[b + 1] = magPrefixPtr[b] + Double(magPtr[b]) }
                        let totalSpecPower = hiNoiseHi > minBin ? (magPrefixPtr[hiNoiseHi] - magPrefixPtr[minBin]) : 0.0
                        let midTotalPower = maxBin >= coreLoBin ? (magPrefixPtr[maxBin + 1] - magPrefixPtr[coreLoBin]) : 0.0
                        let hiPower = hiNoiseHi > hiNoiseLo ? (magPrefixPtr[hiNoiseHi] - magPrefixPtr[hiNoiseLo]) : 0.0
                        var midTonalPower = 0.0, coreTonalPower = 0.0
                        var framePeaks: [(frequency: Double, amplitude: Double)] = []
                        framePeaks.reserveCapacity(64)

                        for pc in 0..<12 { frameChroma[pc] = 0; frameBass[pc] = 0 }
                        for b in minBin...maxBin {
                            let m = Double(magPtr[b]), mP = Double(magPtr[b - 1]), mN = Double(magPtr[b + 1])
                            guard m > mP && m >= mN && m > 1e-10 else { continue }
                            let bgLo = max(1, b - 6), bgHi = min(half - 1, b + 6)
                            let bgSum = (magPrefixPtr[bgHi + 1] - magPrefixPtr[bgLo]) - (mP + m + mN)
                            let bgCnt = (bgHi - bgLo + 1) - 3
                            guard m / max(1e-12, bgCnt > 0 ? bgSum / Double(bgCnt) : 0) >= 5.0 else { continue }
                            if b >= coreLoBin { midTonalPower += m + mP + mN }
                            if b >= coreLoBin && b <= coreHiBin { coreTonalPower += m + mP + mN }

                            let delta = parabolicPeakDelta(log(max(1e-12, mP)), log(max(1e-12, m)), log(max(1e-12, mN)))
                            let freq = (Double(b) + delta) * binHz
                            guard freq >= 42.0 else { continue }
                            let pc = ((Int((69.0 + 12.0 * log2(freq / 440.0)).rounded()) % 12) + 12) % 12
                            let amp = sqrt(m)
                            framePeaks.append((frequency: freq, amplitude: amp))
                            frameChroma[pc] += amp
                            if freq >= 75.0 && freq <= 260.0 { frameBass[pc] += amp }
                        }

                        peakFrames.append(framePeaks)
                        activeCount += 1
                        if midTotalPower > 1e-12 { midTonalitySum += min(1.0, midTonalPower / midTotalPower) }
                        if totalSpecPower > 1e-12 {
                            coreRatioSum += min(1.0, coreTonalPower / totalSpecPower)
                            hiNoiseSum += min(1.0, hiPower / totalSpecPower)
                        }

                        let sum = frameChroma.reduce(0, +)
                        if sum > 1e-12 {
                            let invSum = 1.0 / sum
                            var bestPC = 0, bestV = -1.0
                            for pc in 0..<12 {
                                let nv = frameChroma[pc] * invSum
                                normFrameScratch[pc] = nv
                                totalChroma[pc] += nv
                                if f < openLimit { openChroma[pc] += nv }
                                if nv > bestV { bestV = nv; bestPC = pc }
                            }
                            if bestV >= 0.22 { frameDomPCs[bestPC] += 1 }
                            if hasPrevFrame {
                                let sim = cosineSimilarity(prevFrameChroma, normFrameScratch, range: 0..<12)
                                if sim > 0 || (prevFrameChroma.contains(where: { $0 != 0 }) && normFrameScratch.contains(where: { $0 != 0 })) {
                                    sustainSimSum += sim; sustainPairs += 1
                                }
                            }
                            for pc in 0..<12 { prevFrameChroma[pc] = normFrameScratch[pc] }
                            hasPrevFrame = true
                        } else {
                            hasPrevFrame = false
                        }

                        let bSum = frameBass.reduce(0, +)
                        if bSum > 1e-12 {
                            let invBSum = 1.0 / bSum
                            for pc in 0..<12 {
                                let nb = frameBass[pc] * invBSum
                                bassChroma[pc] += nb
                                if f < openLimit { openBass[pc] += nb }
                            }
                        }
                    }
                }
            }
        }

        func norm12(_ v: [Double]) -> [Double] {
            let s = v.reduce(0, +)
            return s > 1e-12 ? v.map { $0 / s } : z12
        }
        let normC = norm12(totalChroma)
        var domPC = 0, topShare = 0.0
        for pc in 0..<12 where normC[pc] > topShare { topShare = normC[pc]; domPC = pc }
        let minDomFrames = max(1, activeCount / 8)
        let ac = Double(max(1, activeCount))

        return ChromaStats(
            full: normC,
            bass: norm12(bassChroma),
            opening: norm12(openChroma),
            openingBass: norm12(openBass),
            dominantPC: domPC,
            activePCs: normC.filter { $0 >= 0.08 }.count,
            distinctFramePCs: frameDomPCs.filter { $0 >= minDomFrames }.count,
            topShare: topShare,
            rootPlusFifth: normC[domPC] + normC[(domPC + 7) % 12],
            thirdRatio: topShare > 1e-9 ? (normC[(domPC + 3) % 12] + normC[(domPC + 4) % 12]) / topShare : 0.0,
            spectralFlatness: flatnessSum / ac,
            midTonality: midTonalitySum / ac,
            harmonicSustain: sustainPairs > 0 ? sustainSimSum / Double(sustainPairs) : 0.0,
            coreHarmonicEnergyRatio: coreRatioSum / ac,
            hiNoiseRatio: hiNoiseSum / ac,
            hpcp36: tuningCorrectedHPCP36(peakFrames: peakFrames)
        )
    }

    /// Tuning-corrected 36-bin harmonic pitch-class profile from parabolic spectral peaks.
    /// Three bins per semitone preserve detuning information; peak contributions use a
    /// squared-cosine one-semitone window. This compact representation is the input to the
    /// offline-fitted key posterior and replaces nearest-semitone chroma quantization.
    private static func tuningCorrectedHPCP36(peakFrames: [[(frequency: Double, amplitude: Double)]]) -> [Double] {
        var zRe = 0.0, zIm = 0.0
        for peaks in peakFrames {
            for peak in peaks {
                let semitone = 69.0 + 12.0 * log2(peak.frequency / 440.0)
                let frac = semitone - semitone.rounded(.down)
                let angle = 2.0 * Double.pi * frac
                zRe += peak.amplitude * cos(angle)
                zIm += peak.amplitude * sin(angle)
            }
        }
        var detune = atan2(zIm, zRe) / (2.0 * Double.pi)
        if !detune.isFinite || abs(detune) < 0.035 { detune = 0 }

        let size = 36
        var total = [Double](repeating: 0, count: size)
        for peaks in peakFrames {
            var frame = [Double](repeating: 0, count: size)
            for peak in peaks {
                let semitone = 69.0 + 12.0 * log2(peak.frequency / 440.0) - detune
                var pos = (semitone * 3.0).truncatingRemainder(dividingBy: Double(size))
                if pos < 0 { pos += Double(size) }
                let radius = 1.5 // half a semitone on either side, in 1/3-semitone bins
                let lo = Int((pos - radius).rounded(.down)) - 1
                let hi = Int((pos + radius).rounded(.up)) + 1
                for q in lo...hi {
                    let d = abs(Double(q) - pos)
                    guard d <= radius else { continue }
                    let w = cos(0.5 * Double.pi * d / radius)
                    let weight = peak.amplitude * w * w
                    let idx = ((q % size) + size) % size
                    frame[idx] += weight
                }
            }
            let sum = frame.reduce(0, +)
            if sum > 1e-12 {
                for i in 0..<size { total[i] += frame[i] / sum }
            }
        }
        let sum = total.reduce(0, +)
        return sum > 1e-12 ? total.map { $0 / sum } : total
    }

    /// Calibrated 24-key multinomial posterior. The coefficients are tiny enough to audit and
    /// inference is a single 24 × 36 dot-product pass; no model runtime or external dependency.
    private static func matchKeyPosterior(hpcp36: [Double]) -> (MusicalKey, Double)? {
        guard hpcp36.count == 36, hpcp36.reduce(0, +) > 1e-12 else { return nil }
        let standardized = [Double](unsafeUninitializedCapacity: 36) { ptr, count in
            for i in 0..<36 {
                ptr[i] = (hpcp36[i] - KeyPosteriorModel.meanBin[i % 3]) / KeyPosteriorModel.scaleBin[i % 3]
            }
            count = 36
        }
        var logits = [Double](repeating: 0, count: 24)
        var maxLogit = -Double.infinity
        for tonic in 0..<12 {
            let rotation = tonic * 3
            var major = KeyPosteriorModel.majorIntercept
            var minor = KeyPosteriorModel.minorIntercept
            for i in 0..<36 {
                let x = standardized[(i + rotation) % 36]
                major += KeyPosteriorModel.majorCoefficients[i] * x
                minor += KeyPosteriorModel.minorCoefficients[i] * x
            }
            let majorIndex = tonic * 2
            logits[majorIndex] = major
            logits[majorIndex + 1] = minor
            if major > maxLogit { maxLogit = major }
            if minor > maxLogit { maxLogit = minor }
        }
        var partition = 0.0
        for z in logits { partition += exp(z - maxLogit) }
        guard partition.isFinite, partition > 0 else { return nil }
        var bestIndex = 0
        for i in 1..<24 where logits[i] > logits[bestIndex] { bestIndex = i }
        let confidence = exp(logits[bestIndex] - maxLogit) / partition
        let key = MusicalKey(tonic: bestIndex / 2, mode: bestIndex % 2 == 0 ? .major : .minor)
        return (key, confidence)
    }

}
