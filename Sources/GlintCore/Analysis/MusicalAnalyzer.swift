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
/// 1. **BPM**: Decimated 1024-pt STFT extracting synchronized transient spectral flux, low+mid accent flux,
///    deferred/vectorized 36-band harmonic change novelty, and smoothed log-RMS pumping envelope ->
///    regularized extended-lag SIMD autocorrelation -> bar-aware harmonic comb -> Grid vs Non-Grid
///    mixture fusion -> 2:1 octave disambiguation -> phase coherence & half-span stability checks.
/// 2. **RootNote**: Exact SIMD `vDSP_conv` YIN CMNDF on rate-normalized audio (down to 27 Hz / A0).
/// 3. **MusicalKey**: Rate-normalized 4096-pt parabolic-interpolated dual-register HPCP chroma matched
///    against pre-normalized 24-key profiles, protected by percussive/noise anti-hallucination gates.
public enum MusicalAnalyzer {
    public static let minDurationForRootPitch: TimeInterval = AnalysisAuthority.minRootNoteDuration
    public static let minDurationForBPM: TimeInterval = AnalysisAuthority.minMusicalAnalysisDuration
    public static let minDurationForKey: TimeInterval = AnalysisAuthority.minMusicalAnalysisDuration

    private static let majorProfileNorm = keyProfile(minor: false)
    private static let minorProfileNorm = keyProfile(minor: true)

    /// SamplePanel interval-count rule, not an imported or fitted pitch-class table.
    /// Start with a diatonic scale, add the tonic triad, and count one extra tonic
    /// for its bass doubling. In minor, share degree 7 between the natural and
    /// harmonic forms. See docs/copyright-provenance.md for the evaluation.
    private static func keyProfile(minor: Bool) -> [Double] {
        var votes = [Double](repeating: 0, count: 12)
        for pitch in minor ? [0, 2, 3, 5, 7, 8] : [0, 2, 4, 5, 7, 9, 11] {
            votes[pitch] = 1
        }
        if minor {
            votes[10] = 0.5
            votes[11] = 0.5
        }
        for pitch in [0, minor ? 3 : 4, 7] { votes[pitch] += 1 }
        votes[0] += 1
        return normalizeZeroMeanUnitL2(votes)
    }

    private static func normalizeZeroMeanUnitL2(_ v: [Double]) -> [Double] {
        let mean = v.reduce(0, +) / Double(v.count)
        let centered = v.map { $0 - mean }
        let norm = sqrt(centered.reduce(0) { $0 + $1 * $1 })
        return norm > 1e-12 ? centered.map { $0 / norm } : centered
    }

    /// Immutable, thread-safe read-only FFT setups and Hann windows created once on first DSP analysis.
    private final class CachedDSPResources: @unchecked Sendable {
        static let shared = CachedDSPResources()

        let fft1024: FFTSetup?
        let hann1024: [Float]
        let fft4096: FFTSetup?
        let hann4096: [Float]

        private init() {
            fft1024 = vDSP_create_fftsetup(vDSP_Length(10), FFTRadix(kFFTRadix2))
            var w1024 = [Float](repeating: 0, count: 1024)
            vDSP_hann_window(&w1024, vDSP_Length(1024), Int32(vDSP_HANN_NORM))
            hann1024 = w1024

            fft4096 = vDSP_create_fftsetup(vDSP_Length(12), FFTRadix(kFFTRadix2))
            var w4096 = [Float](repeating: 0, count: 4096)
            vDSP_hann_window(&w4096, vDSP_Length(4096), Int32(vDSP_HANN_NORM))
            hann4096 = w4096
        }

        deinit {
            if let fft1024 { vDSP_destroy_fftsetup(fft1024) }
            if let fft4096 { vDSP_destroy_fftsetup(fft4096) }
        }
    }

    /// Reusable real-to-power-spectrum STFT workspace backed by a single Swift `[Float]` slab
    /// (preserves Swift Array heap placement/alignment for peak `vDSP`/`vForce` throughput with zero pointer pyramids).
    private struct RealMagnitudeFFT {
        let size: Int
        let half: Int
        let log2n: vDSP_Length
        let setup: FFTSetup
        let window: [Float]
        private var slab: [Float]

        private static let pad = 32

        init?(log2n: vDSP_Length) {
            let res = CachedDSPResources.shared
            let chosen: (FFTSetup?, [Float]) = log2n == 10
                ? (res.fft1024, res.hann1024)
                : (res.fft4096, res.hann4096)
            guard let setup = chosen.0 else { return nil }
            let size = 1 << Int(log2n)
            let half = size >> 1
            let total = size + 3 * half + 3 * Self.pad
            self.size = size
            self.half = half
            self.log2n = log2n
            self.setup = setup
            self.window = chosen.1
            self.slab = [Float](unsafeUninitializedCapacity: total) { _, c in c = total }
        }

        struct Runner {
            let size: Int
            let half: Int
            let log2n: vDSP_Length
            let setup: FFTSetup
            let window: UnsafePointer<Float>
            let tmp: UnsafeMutablePointer<Float>
            let re: UnsafeMutablePointer<Float>
            let im: UnsafeMutablePointer<Float>
            let mags: UnsafeMutablePointer<Float>

            @inline(__always)
            func computePowerSpectrum(of frame: UnsafePointer<Float>) -> UnsafeMutablePointer<Float> {
                vDSP_vmul(frame, 1, window, 1, tmp, 1, vDSP_Length(size))
                var sc = DSPSplitComplex(realp: re, imagp: im)
                let tmpComplex = UnsafeRawPointer(tmp).assumingMemoryBound(to: DSPComplex.self)
                vDSP_ctoz(tmpComplex, 2, &sc, 1, vDSP_Length(half))
                vDSP_fft_zrip(setup, &sc, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&sc, 1, mags, 1, vDSP_Length(half))
                return mags
            }
        }

        mutating func withRunner<R>(_ body: (Runner) -> R) -> R {
            let size = self.size, half = self.half, log2n = self.log2n, setup = self.setup
            let pad = Self.pad
            return window.withUnsafeBufferPointer { winBuf in
                slab.withUnsafeMutableBufferPointer { slabBuf in
                    let p = slabBuf.baseAddress!
                    let runner = Runner(
                        size: size, half: half, log2n: log2n, setup: setup,
                        window: winBuf.baseAddress!,
                        tmp: p,
                        re: p.advanced(by: size + pad),
                        im: p.advanced(by: size + half + 2 * pad),
                        mags: p.advanced(by: size + 2 * half + 3 * pad)
                    )
                    return body(runner)
                }
            }
        }
    }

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
                let (bestKey, conf) = matchKeyProfiles(
                    fullChroma: chroma.full,
                    bassChroma: chroma.bass,
                    openingChroma: chroma.opening,
                    openingBass: chroma.openingBass
                )
                if conf >= 0.48 {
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

    private static func signalStats(_ values: [Double]) -> (mean: Double, std: Double, max: Double) {
        let n = values.count
        guard n > 0 else { return (0, 0, 0) }
        var mean = 0.0, peak = 0.0, sumSq = 0.0
        vDSP_meanvD(values, 1, &mean, vDSP_Length(n))
        vDSP_maxvD(values, 1, &peak, vDSP_Length(n))
        vDSP_svesqD(values, 1, &sumSq, vDSP_Length(n))
        let variance = max(0.0, sumSq / Double(n) - mean * mean)
        return (mean, sqrt(variance), peak)
    }

    private static func medianValue(_ arr: [Double]) -> Double {
        var s = arr
        s.sort()
        return s[s.count / 2]
    }

    private static func detectLocalPeaks(
        _ values: [Double],
        in range: Range<Int>,
        threshold: Double,
        minGap: Int
    ) -> [Int] {
        let n = values.count
        var peaks: [Int] = []
        var lastP = range.lowerBound - minGap
        for i in range {
            let v = values[i]
            let prev = i > 0 ? values[i - 1] : 0.0
            let next = i + 1 < n ? values[i + 1] : 0.0
            if v > threshold && v >= prev && v >= next && (i - lastP) >= minGap {
                peaks.append(i)
                lastP = i
            }
        }
        return peaks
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

    // MARK: - 1. Multi-Cue Spectral/Harmonic/Envelope + Duration-Grid Mixture BPM Engine

    private static let gridBeatPriors: [(beats: Double, weight: Double)] = [
        (4.0, 0.92), (8.0, 1.00), (16.0, 1.00), (32.0, 0.96), (64.0, 0.90),
        (6.0, 0.68), (12.0, 0.72), (24.0, 0.70), (48.0, 0.64),
        (2.0, 0.45), (10.0, 0.52), (20.0, 0.55), (40.0, 0.50),
        (9.0, 0.42), (18.0, 0.42)
    ]

    private struct GridMatch {
        let beats: Double
        let exactBPM: Double
        let priorWeight: Double
        let closeness: Double
        let weightedSupport: Double
    }

    private static func bestGridMatch(forBPM bpm: Double, fileDuration: TimeInterval, sigmaRel: Double = 0.0045) -> GridMatch {
        var best = GridMatch(beats: 0, exactBPM: bpm, priorWeight: 0, closeness: 0, weightedSupport: 0)
        guard fileDuration >= minDurationForBPM && fileDuration <= 64.0 && bpm > 0 else { return best }
        for (beats, w) in gridBeatPriors {
            let exactB = beats * 60.0 / fileDuration
            let relErr = abs(bpm - exactB) / max(1.0, exactB)
            if relErr > 0.035 { continue }
            let close = exp(-0.5 * (relErr / sigmaRel) * (relErr / sigmaRel))
            let support = w * close
            if support > best.weightedSupport {
                best = GridMatch(beats: beats, exactBPM: exactB, priorWeight: w, closeness: close, weightedSupport: support)
            }
        }
        return best
    }

    private static func tempoPriorMultiplier(_ bpm: Double) -> Double {
        let oct = log2(bpm / 122.0)
        return 0.78 + 0.22 * exp(-0.5 * (oct / 0.54) * (oct / 0.54))
    }

    private static func adaptiveLocalMeanSubtract(_ raw: [Double], halfWindow: Int, scale: Double) -> [Double] {
        let n = raw.count
        guard n > 0 else { return [] }
        var prefix = [Double](repeating: 0, count: n + 1)
        for i in 0..<n { prefix[i + 1] = prefix[i] + raw[i] }
        return [Double](unsafeUninitializedCapacity: n) { out, count in
            for i in 0..<n {
                let lo = max(0, i - halfWindow)
                let hi = min(n - 1, i + halfWindow)
                let mean = (prefix[hi + 1] - prefix[lo]) / Double(hi - lo + 1)
                out[i] = max(0.0, raw[i] - mean * scale)
            }
            count = n
        }
    }

    private static func computeRegularizedACF(_ signal: ArraySlice<Double>, minLag: Int, maxLag: Int) -> [Double] {
        let nFrames = signal.count
        var acf = [Double](repeating: 0, count: nFrames)
        guard maxLag >= minLag && maxLag < nFrames else { return acf }

        var prefixE = [Double](repeating: 0, count: nFrames + 1)
        let baseIdx = signal.startIndex
        for i in 0..<nFrames {
            let v = signal[baseIdx + i]
            prefixE[i + 1] = prefixE[i] + v * v
        }
        let totalE = prefixE[nFrames]
        guard totalE > 1e-12 else { return acf }

        let regE = totalE * 0.015
        let halfFrames = Double(max(1, nFrames / 2))
        let minOverlapFrames = max(12, nFrames / 6)

        signal.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            for lag in minLag...maxLag {
                let n = nFrames - lag
                guard n >= 8 else { continue }
                var sum = 0.0
                vDSP_dotprD(ptr, 1, ptr.advanced(by: lag), 1, &sum, vDSP_Length(n))
                let denom = sqrt(max(1e-12, (prefixE[n] + regE) * (totalE - prefixE[lag] + regE)))
                let overlapW = min(1.0, Double(n) / halfFrames)
                let shortFade = n < minOverlapFrames ? (Double(n) / Double(minOverlapFrames)) : 1.0
                acf[lag] = (sum / denom) * (0.68 + 0.32 * overlapW) * shortFade
            }
        }
        return acf
    }

    @inline(__always)
    private static func interpLag(_ acf: [Double], lagF: Double, maxValidLag: Int) -> Double {
        guard lagF >= 1.0 && lagF <= Double(maxValidLag) else { return 0.0 }
        let i = Int(lagF.rounded())
        guard i >= 2 && i + 1 <= maxValidLag && i + 1 < acf.count else {
            let i0 = Int(floor(lagF))
            guard i0 >= 1 && i0 + 1 <= maxValidLag && i0 + 1 < acf.count else { return 0.0 }
            let frac = lagF - Double(i0)
            return acf[i0] * (1.0 - frac) + acf[i0 + 1] * frac
        }
        let d = lagF - Double(i)
        let q = acf[i - 1] * 0.5 * d * (d - 1.0) + acf[i] * (1.0 - d * d) + acf[i + 1] * 0.5 * d * (d + 1.0)
        return max(0.0, min(1.12, q))
    }

    /// Evaluates a 4-harmonic ACF comb (1x, 2x, 3x, 4x) with optional bar-max (`max(s4, 0.85*s3)`) and 0.5x sub-beat terms.
    @inline(__always)
    private static func harmonicComb(
        _ acf: [Double],
        lag: Double,
        minLag: Double,
        maxLag: Int,
        w1: Double,
        w2: Double,
        w3: Double,
        w4: Double,
        w3No4: Double = 0,
        wHalf: Double = 0,
        blendBarWith3: Bool = false
    ) -> (comb: Double, s1: Double, s2: Double, s3: Double, s4: Double, sHalf: Double) {
        let maxLagD = Double(maxLag)
        let s1 = interpLag(acf, lagF: lag, maxValidLag: maxLag)
        let has2 = lag * 2.0 <= maxLagD
        let has3 = lag * 3.0 <= maxLagD
        let has4 = lag * 4.0 <= maxLagD
        let hasHalf = wHalf > 0 && lag * 0.5 >= minLag
        let s2 = has2 ? interpLag(acf, lagF: lag * 2.0, maxValidLag: maxLag) : 0.0
        let s3 = has3 ? interpLag(acf, lagF: lag * 3.0, maxValidLag: maxLag) : 0.0
        let s4 = has4 ? interpLag(acf, lagF: lag * 4.0, maxValidLag: maxLag) : 0.0
        let sHalf = hasHalf ? interpLag(acf, lagF: lag * 0.5, maxValidLag: maxLag) : 0.0

        var num = w1 * s1
        var den = w1
        if has2 { num += w2 * s2; den += w2 }
        if has4 {
            let barS = (blendBarWith3 && has3) ? max(s4, 0.85 * s3) : s4
            num += w4 * barS; den += w4
        } else if w3No4 > 0 && has3 {
            num += w3No4 * s3; den += w3No4
        }
        if w3 > 0 && has3 { num += w3 * s3; den += w3 }
        if hasHalf { num += wHalf * sHalf; den += wHalf }
        return (num / den, s1, s2, s3, s4, sHalf)
    }

    private static func estimateBPM(
        mono: [Float],
        sampleRate: Double,
        fileDuration: TimeInterval,
        isFullFileBuffer: Bool
    ) -> (bpm: Double?, confidence: Double) {
        let decim = sampleRate >= 80_000 ? 4 : (sampleRate >= 40_000 ? 2 : 1)
        let dsSR = sampleRate / Double(decim)
        let dsCount = mono.count / decim
        guard dsCount >= 2048 else { return (nil, 0) }

        let ds = decimateBoxcar(mono, factor: decim)
        let fluxFFT = 1024
        let fluxHop = 256
        let fluxFrames = max(0, (dsCount - fluxFFT) / fluxHop + 1)
        guard fluxFrames >= 40, var fft = RealMagnitudeFFT(log2n: 10) else { return (nil, 0) }

        let half = fft.half
        let fps = dsSR / Double(fluxHop)
        let numBands = 36
        let binHz = dsSR / Double(fluxFFT)
        let lowEnd = min(half - 1, max(2, Int(220.0 / binHz)))
        let midEnd = min(half - 1, max(lowEnd + 1, Int(2400.0 / binHz)))
        let hiEnd = min(half - 1, max(midEnd + 1, Int(8500.0 / binHz)))
        let harmLoBin = max(1, Int(floor(55.0 / binHz)))
        let harmHiBin = min(hiEnd, min(half - 1, Int(ceil(3600.0 / binHz))))
        var binToBand = [Int](repeating: -1, count: half)
        let logMinF = log2(55.0), logSpanF = log2(3600.0 / 55.0)
        if harmLoBin < harmHiBin {
            for b in harmLoBin..<harmHiBin {
                let fHz = Double(b) * binHz
                if fHz >= 55.0 && fHz <= 3600.0 {
                    binToBand[b] = min(numBands - 1, max(0, Int(floor(((log2(fHz) - logMinF) / logSpanF) * Double(numBands)))))
                }
            }
        }

        var peakAmp: Float = 0
        vDSP_maxmgv(ds, 1, &peakAmp, vDSP_Length(dsCount))
        guard peakAmp > 1e-4 else { return (nil, 0) }
        let invFFT = 1.0 / (Double(fluxFFT) * max(0.02, Double(peakAmp)))
        var scale40 = Float(40.0 * invFFT)
        let nFluxBins = hiEnd - 1
        var nFluxBinsI32 = Int32(nFluxBins)
        let lowDen = Double(max(1, lowEnd - 1))
        let midDen = Double(max(1, midEnd - lowEnd))
        let hiDen = Double(max(1, hiEnd - midEnd))

        // Single Swift `[Float]` scratch slab for prevLogMag + sqrtScratch + logMagScratch.
        let scratchPad = 32
        var scratchSlab = [Float](repeating: 0, count: 3 * half + 2 * scratchPad)
        var fluxODF = [Double](repeating: 0, count: fluxFrames)
        var lowMidODF = [Double](repeating: 0, count: fluxFrames)
        var frameRMS = [Double](repeating: 0, count: fluxFrames)
        // Store raw accumulated power per band; defer & batch-vectorize sqrt/log1p ONLY if not strongly percussive.
        var bandPower = [Double](repeating: 0, count: fluxFrames * numBands)

        var peakFrameRMS = 0.0
        var totalHiFluxSum = 0.0
        var totalAllFluxSum = 0.0

        fft.withRunner { fftRunner in
            ds.withUnsafeBufferPointer { srcBuf in
                binToBand.withUnsafeBufferPointer { b2bBuf in
                    scratchSlab.withUnsafeMutableBufferPointer { scBuf in
                        bandPower.withUnsafeMutableBufferPointer { bpBuf in
                            guard let base = srcBuf.baseAddress, let b2bPtr = b2bBuf.baseAddress,
                                  let scBase = scBuf.baseAddress, let bpPtr = bpBuf.baseAddress else { return }
                            let prevPtr = scBase
                            let sqPtr = scBase.advanced(by: half + scratchPad)
                            let lmPtr = scBase.advanced(by: 2 * half + 2 * scratchPad)

                            for f in 0..<fluxFrames {
                                let framePtr = base.advanced(by: f * fluxHop)
                                var fRMS: Float = 0
                                vDSP_rmsqv(framePtr, 1, &fRMS, vDSP_Length(fluxFFT))
                                let rmsD = Double(fRMS)
                                frameRMS[f] = rmsD
                                if rmsD > peakFrameRMS { peakFrameRMS = rmsD }

                                let magPtr = fftRunner.computePowerSpectrum(of: framePtr)
                                if nFluxBins > 0 {
                                    vvsqrtf(sqPtr.advanced(by: 1), magPtr.advanced(by: 1), &nFluxBinsI32)
                                    vDSP_vsmul(sqPtr.advanced(by: 1), 1, &scale40, sqPtr.advanced(by: 1), 1, vDSP_Length(nFluxBins))
                                    vvlog1pf(lmPtr.advanced(by: 1), sqPtr.advanced(by: 1), &nFluxBinsI32)
                                }

                                let frameScale = (f == 0) ? 0.55 : 1.0
                                var lowF = 0.0, midF = 0.0, hiF = 0.0
                                for b in 1..<lowEnd {
                                    let lm = lmPtr[b]; let diff = Double(lm - prevPtr[b])
                                    if diff > 0 { lowF += diff }; prevPtr[b] = lm
                                }
                                for b in lowEnd..<midEnd {
                                    let lm = lmPtr[b]; let diff = Double(lm - prevPtr[b])
                                    if diff > 0 { midF += diff }; prevPtr[b] = lm
                                }
                                for b in midEnd..<hiEnd {
                                    let lm = lmPtr[b]; let diff = Double(lm - prevPtr[b])
                                    if diff > 0 { hiF += diff }; prevPtr[b] = lm
                                }
                                lowF *= frameScale; midF *= frameScale; hiF *= frameScale

                                let rowPtr = bpPtr.advanced(by: f * numBands)
                                if harmLoBin < harmHiBin {
                                    for b in harmLoBin..<harmHiBin {
                                        let bandIdx = b2bPtr[b]
                                        if bandIdx >= 0 {
                                            rowPtr[bandIdx] += Double(magPtr[b])
                                        }
                                    }
                                }

                                let lowNorm = lowF / lowDen, midNorm = midF / midDen, hiNorm = hiF / hiDen
                                fluxODF[f] = lowNorm * 2.2 + midNorm * 1.8 + hiNorm * 1.0
                                lowMidODF[f] = lowNorm * 2.4 + midNorm * 1.4
                                totalHiFluxSum += hiF
                                totalAllFluxSum += (lowF + midF + hiF)
                            }
                        }
                    }
                }
            }
        }

        guard peakFrameRMS > 1e-4 else { return (nil, 0) }
        if frameRMS[0] < peakFrameRMS * 0.22 {
            fluxODF[0] = 0.0
            lowMidODF[0] = 0.0
        }

        // --- Boundary & Loop-Tightness Analysis ---
        let hardSilenceThresh = max(1e-5, peakFrameRMS * 0.005)
        let activeBodyThresh = max(1e-4, peakFrameRMS * 0.12)
        var firstNonSilent = 0
        while firstNonSilent < fluxFrames && frameRMS[firstNonSilent] < hardSilenceThresh { firstNonSilent += 1 }
        var lastNonSilent = fluxFrames - 1
        while lastNonSilent > firstNonSilent && frameRMS[lastNonSilent] < hardSilenceThresh { lastNonSilent -= 1 }
        var activeStartFrame = 0
        while activeStartFrame < fluxFrames && frameRMS[activeStartFrame] < activeBodyThresh { activeStartFrame += 1 }
        var activeEndFrame = fluxFrames - 1
        while activeEndFrame > activeStartFrame && frameRMS[activeEndFrame] < activeBodyThresh { activeEndFrame -= 1 }

        let activeRMSVals = frameRMS.filter { $0 >= activeBodyThresh }
        let medianBodyRMS = activeRMSVals.isEmpty ? peakFrameRMS : medianValue(activeRMSVals)

        // --- Cue 1: Clean Transient Spectral Flux & Low+Mid Accent Flux ---
        let cleanFlux = adaptiveLocalMeanSubtract(fluxODF, halfWindow: 8, scale: 1.12)
        let cleanLowMid = adaptiveLocalMeanSubtract(lowMidODF, halfWindow: 8, scale: 1.12)

        let fluxStats = signalStats(cleanFlux)
        let fluxPeakIndices = detectLocalPeaks(
            cleanFlux, in: 0..<fluxFrames,
            threshold: max(0.080, fluxStats.mean + 1.25 * fluxStats.std),
            minGap: max(1, Int(0.095 * fps))
        )
        let sigFluxPeaks = fluxPeakIndices.filter { cleanFlux[$0] >= fluxStats.max * 0.25 }
        let fluxSpanSec = sigFluxPeaks.count >= 2 ? Double(sigFluxPeaks.last! - sigFluxPeaks.first!) / fps : 0.0
        let fluxValid = fluxPeakIndices.count >= 3 && fluxStats.std > 0.020 && sigFluxPeaks.count >= 2 && fluxSpanSec >= 0.22

        // Quantized-production onset cue: inter-onset intervals are scored against a
        // 16th-note lattice. This phase-invariant pulse evidence complements the
        // autocorrelation's periodic-repetition evidence during octave disambiguation.
        let quantPeakThreshold = max(0.024, fluxStats.mean + 0.45 * fluxStats.std)
        let quantPeakIndices = detectLocalPeaks(
            cleanFlux, in: 0..<fluxFrames,
            threshold: quantPeakThreshold,
            minGap: max(1, Int(0.065 * fps))
        )
        var onsetObservations: [(time: Double, weight: Double)] = []
        onsetObservations.reserveCapacity(min(64, quantPeakIndices.count))
        for idx in quantPeakIndices {
            let v = cleanFlux[idx]
            guard v > 0 else { continue }
            let y0 = idx > 0 ? cleanFlux[idx - 1] : v
            let y2 = idx + 1 < fluxFrames ? cleanFlux[idx + 1] : v
            onsetObservations.append((Double(idx) + parabolicPeakDelta(y0, v, y2), v))
        }
        onsetObservations.sort { $0.weight > $1.weight }
        if onsetObservations.count > 64 { onsetObservations = Array(onsetObservations.prefix(64)) }
        onsetObservations.sort { $0.time < $1.time }
        if let maxOnsetW = onsetObservations.map(\.weight).max(), maxOnsetW > 1e-9 {
            for i in onsetObservations.indices {
                onsetObservations[i].weight = sqrt(onsetObservations[i].weight / maxOnsetW)
            }
        }
        var onsetIntervals: [(length: Double, weight: Double)] = []
        onsetIntervals.reserveCapacity((onsetObservations.count * (onsetObservations.count - 1)) / 2)
        for i in onsetObservations.indices {
            for j in (i + 1)..<onsetObservations.count {
                onsetIntervals.append((
                    onsetObservations[j].time - onsetObservations[i].time,
                    sqrt(onsetObservations[i].weight * onsetObservations[j].weight)
                ))
            }
        }
        let onsetSpanSec = onsetObservations.count >= 2 ? (onsetObservations.last!.time - onsetObservations.first!.time) / fps : 0.0
        let quantReliability = min(1.0, Double(onsetObservations.count) / 14.0) * min(1.0, onsetSpanSec / 1.6)
        let quantValid = fluxValid && onsetObservations.count >= 5 && quantReliability > 0.20

        let sustainedThresh = max(1e-4, peakFrameRMS * 0.16)
        let sustainedCount = frameRMS.reduce(0) { $0 + ($1 >= sustainedThresh ? 1 : 0) }
        let sustainedFraction = Double(sustainedCount) / Double(max(1, fluxFrames))
        let hiFluxShare = totalAllFluxSum > 1e-9 ? (totalHiFluxSum / totalAllFluxSum) : 0.0
        let isStronglyPercussive = fluxValid
            && ((hiFluxShare >= 0.48 && fluxStats.std >= 0.020)
                || (hiFluxShare >= 0.28 && fluxStats.std >= 0.048 && sustainedFraction < 0.68))

        let activeSpanFrames = max(1, activeEndFrame - activeStartFrame + 1)
        let activeSpanSec = max(0.5, Double(activeSpanFrames) / fps)
        let activeFluxPeakRate = Double(fluxPeakIndices.count) / activeSpanSec
        let activeLowMidPeakRate: Double = {
            guard fluxValid else { return 0.0 }
            let lmStats = signalStats(cleanLowMid)
            let lmThresh = max(0.065, max(lmStats.max * 0.22, lmStats.mean + 1.15 * lmStats.std))
            return Double(detectLocalPeaks(cleanLowMid, in: 0..<fluxFrames, threshold: lmThresh, minGap: max(1, Int(0.11 * fps))).count) / activeSpanSec
        }()

        // Compute boundary tightness (gridPlausibility in 0...1)
        let gridPlausibility: Double
        if fileDuration > 64.0 {
            gridPlausibility = 0.0
        } else if isFullFileBuffer {
            let leadSilSec = Double(firstNonSilent) / fps
            let trailSilSec = Double(max(0, fluxFrames - 1 - lastNonSilent)) / fps
            let startTight = leadSilSec <= 0.025 ? 1.0 : max(0.0, 1.0 - (leadSilSec - 0.025) / 0.11)
            let allowedTrailSil = min(0.48, max(0.26, fileDuration * 0.075))
            let silEndTight = trailSilSec <= allowedTrailSil ? 1.0 : max(0.0, 1.0 - (trailSilSec - allowedTrailSil) / 0.24)
            let tailWinFrames = max(6, min(fluxFrames / 5, Int(0.24 * fps)))
            let tailStart = max(0, fluxFrames - tailWinFrames)
            let endWindowRMS = frameRMS[tailStart..<fluxFrames].reduce(0, +) / Double(max(1, tailWinFrames))
            var revEndTight = 1.0
            if fluxValid, let lastOnsetIdx = sigFluxPeaks.last {
                let tailAfterOnsetSec = max(0.0, fileDuration - Double(lastOnsetIdx) / fps)
                if tailAfterOnsetSec > max(0.85, fileDuration * 0.22) && endWindowRMS < medianBodyRMS * 0.28 {
                    revEndTight = max(0.10, endWindowRMS / max(1e-6, medianBodyRMS * 0.28))
                }
            }
            let durFade = fileDuration <= 48.0 ? 1.0 : max(0.0, (64.0 - fileDuration) / 16.0)
            gridPlausibility = startTight * min(silEndTight, revEndTight) * durFade
        } else {
            let durFade = fileDuration <= 48.0 ? 1.0 : max(0.0, (64.0 - fileDuration) / 16.0)
            gridPlausibility = 0.65 * durFade
        }

        // --- Cue 2: Harmonic / Spectral-Change Novelty (deferred & batch-vectorized in-place; skipped on drums!) ---
        var cleanHarm: [Double] = []
        var harmValid = false
        if !isStronglyPercussive {
            let totalBands = fluxFrames * numBands
            var nBandsI32 = Int32(totalBands)
            var scale25 = 25.0 * invFFT
            let rmsGate = Double(peakAmp) * 0.04
            var tonalityRatioSum = 0.0
            var tonalFrameCount = 0

            bandPower.withUnsafeMutableBufferPointer { bpBuf in
                let bp = bpBuf.baseAddress!
                vvsqrt(bp, bp, &nBandsI32)
                vDSP_vsmulD(bp, 1, &scale25, bp, 1, vDSP_Length(totalBands))
                vvlog1p(bp, bp, &nBandsI32)

                for f in 0..<fluxFrames where frameRMS[f] > rmsGate {
                    let row = bp.advanced(by: f * numBands)
                    var bandSum = 0.0, bandMax = 0.0
                    for k in 0..<numBands {
                        let v = row[k]
                        bandSum += v
                        if v > bandMax { bandMax = v }
                    }
                    if bandSum > 1e-4 {
                        tonalityRatioSum += bandMax / max(1e-6, bandSum / Double(numBands))
                        tonalFrameCount += 1
                    }
                }
            }
            let avgTonality = tonalFrameCount > 0 ? (tonalityRatioSum / Double(tonalFrameCount)) : 0.0

            if avgTonality >= 2.1 {
                var normBands = [Double](unsafeUninitializedCapacity: totalBands) { _, c in c = totalBands }
                let smHalf = 2
                let activeHarmThresh = max(1e-4, peakFrameRMS * 0.05)
                var frameHarmActive = [Bool](repeating: false, count: fluxFrames)
                let harmStepFast = max(4, min(8, Int((0.070 * fps).rounded())))
                let harmStepSlow = max(harmStepFast + 4, min(20, Int((0.175 * fps).rounded())))
                var harmRaw = [Double](repeating: 0, count: fluxFrames)

                bandPower.withUnsafeBufferPointer { blBuf in
                    normBands.withUnsafeMutableBufferPointer { nbBuf in
                        let bl = blBuf.baseAddress!, nb = nbBuf.baseAddress!
                        var bandPrefix = [Double](repeating: 0, count: fluxFrames + 1)
                        bandPrefix.withUnsafeMutableBufferPointer { prefBuf in
                            let pref = prefBuf.baseAddress!
                            for k in 0..<numBands {
                                pref[0] = 0.0
                                for f in 0..<fluxFrames { pref[f + 1] = pref[f] + bl[f * numBands + k] }
                                for f in 0..<fluxFrames {
                                    let lo = max(0, f - smHalf), hi = min(fluxFrames - 1, f + smHalf)
                                    nb[f * numBands + k] = (pref[hi + 1] - pref[lo]) / Double(hi - lo + 1)
                                }
                            }
                        }
                        for f in 0..<fluxFrames where frameRMS[f] >= activeHarmThresh {
                            let rowPtr = nb.advanced(by: f * numBands)
                            var sq = 0.0
                            vDSP_svesqD(rowPtr, 1, &sq, vDSP_Length(numBands))
                            if sq > 1e-8 {
                                var invN = 1.0 / sqrt(sq)
                                vDSP_vsmulD(rowPtr, 1, &invN, rowPtr, 1, vDSP_Length(numBands))
                                frameHarmActive[f] = true
                            }
                        }
                        for f in harmStepFast..<fluxFrames where frameHarmActive[f] {
                            let rowA = nb.advanced(by: f * numBands)
                            var dFast = 0.0
                            if frameHarmActive[f - harmStepFast] {
                                vDSP_distancesqD(rowA, 1, nb.advanced(by: (f - harmStepFast) * numBands), 1, &dFast, vDSP_Length(numBands))
                                dFast = sqrt(dFast)
                            }
                            var dSlow = 0.0
                            if f >= harmStepSlow && frameHarmActive[f - harmStepSlow] {
                                vDSP_distancesqD(rowA, 1, nb.advanced(by: (f - harmStepSlow) * numBands), 1, &dSlow, vDSP_Length(numBands))
                                dSlow = sqrt(dSlow) * 0.85
                            }
                            harmRaw[f] = max(dFast, dSlow)
                        }
                    }
                }

                cleanHarm = adaptiveLocalMeanSubtract(harmRaw, halfWindow: 18, scale: 1.06)
                let hStats = signalStats(cleanHarm)
                let hPeaks = detectLocalPeaks(cleanHarm, in: 1..<(fluxFrames - 1),
                                              threshold: max(0.050, hStats.mean + 1.20 * hStats.std),
                                              minGap: max(2, Int(0.20 * fps)))
                let sigHPeaks = hPeaks.filter { cleanHarm[$0] >= hStats.max * 0.28 }
                let hSpanSec = sigHPeaks.count >= 2 ? Double(sigHPeaks.last! - sigHPeaks.first!) / fps : 0.0
                harmValid = sigHPeaks.count >= 2 && hStats.std > 0.018 && hStats.max > 0.12 && hSpanSec >= 0.45
            }
        }

        // --- Cue 3: Smoothed Log-RMS Envelope Pumping Novelty ---
        var cleanEnv: [Double] = []
        var envValid = false
        if !isStronglyPercussive {
            var logEnv = [Double](unsafeUninitializedCapacity: fluxFrames) { _, c in c = fluxFrames }
            var scale30 = 30.0 / max(1e-6, peakFrameRMS)
            var nFramesI32 = Int32(fluxFrames)
            frameRMS.withUnsafeBufferPointer { rmsB in
                logEnv.withUnsafeMutableBufferPointer { leB in
                    let p = leB.baseAddress!
                    vDSP_vsmulD(rmsB.baseAddress!, 1, &scale30, p, 1, vDSP_Length(fluxFrames))
                    vvlog1p(p, p, &nFramesI32)
                }
            }

            var smoothEnv = [Double](repeating: 0, count: fluxFrames)
            for f in 0..<fluxFrames {
                let lo = max(0, f - 1), hi = min(fluxFrames - 1, f + 1)
                var s = 0.0
                for k in lo...hi { s += logEnv[k] }
                smoothEnv[f] = s / Double(hi - lo + 1)
            }
            let envStep = max(3, Int((0.046 * fps).rounded()))
            let skipInitFrames = min(fluxFrames / 4, Int((0.18 * fps).rounded()))
            var envRaw = [Double](repeating: 0, count: fluxFrames)
            for f in max(envStep, skipInitFrames)..<fluxFrames {
                let diff = smoothEnv[f] - smoothEnv[f - envStep]
                if diff > 0 { envRaw[f] = diff }
            }
            cleanEnv = adaptiveLocalMeanSubtract(envRaw, halfWindow: 14, scale: 1.12)
            let eStats = signalStats(cleanEnv)
            let ePeaks = detectLocalPeaks(cleanEnv, in: max(1, skipInitFrames)..<(fluxFrames - 1),
                                          threshold: max(0.045, eStats.mean + 1.20 * eStats.std),
                                          minGap: max(2, Int(0.18 * fps)))
            let sigEPeaks = ePeaks.filter { cleanEnv[$0] >= eStats.max * 0.30 }
            let eSpanSec = sigEPeaks.count >= 3 ? Double(sigEPeaks.last! - sigEPeaks.first!) / fps : 0.0
            envValid = sigEPeaks.count >= 3 && eStats.std > 0.025 && eStats.max > 0.12 && eSpanSec >= 0.70
        }

        guard fluxValid || harmValid || envValid else { return (nil, 0) }

        // --- Extended-Lag Regularized SIMD Autocorrelation ---
        let minLag = max(2, Int(floor(60.0 * fps / 225.0)))
        let maxLag = min(fluxFrames - 8, Int(ceil((isFullFileBuffer ? 4.5 : 3.0) * fps)))
        guard maxLag > minLag else { return (nil, 0) }

        let acfFlux = fluxValid ? computeRegularizedACF(cleanFlux[...], minLag: minLag, maxLag: maxLag) : []
        let acfLowMid = fluxValid ? computeRegularizedACF(cleanLowMid[...], minLag: minLag, maxLag: maxLag) : []
        let acfHarm = harmValid ? computeRegularizedACF(cleanHarm[...], minLag: minLag, maxLag: maxLag) : []
        let acfEnv = envValid ? computeRegularizedACF(cleanEnv[...], minLag: minLag, maxLag: maxLag) : []

        // --- Multi-Cue Bar-Aware Harmonic Comb Evaluator ---
        struct AcousticEval {
            let comb: Double
            let fluxScore: Double
            let harmScore: Double
            let envScore: Double
            let isBarOnlyHarmonic: Bool
        }

        let minLagD = Double(minLag), maxLagD = Double(maxLag)

        func quantizedLatticeAlignment(forBPM bpm: Double) -> Double {
            guard quantValid else { return 0.0 }
            let subLag = max(1.0, (60.0 * fps / bpm) * 0.25)
            var weighted = 0.0, totalW = 0.0
            for interval in onsetIntervals {
                let pos = interval.length / subLag
                let err = abs(pos - pos.rounded())
                weighted += interval.weight * cos(2.0 * .pi * err)
                totalW += interval.weight
            }
            return totalW > 1e-9 ? max(0.0, weighted / totalW) : 0.0
        }

        func evalAcoustic(_ bpm: Double) -> AcousticEval {
            let lag = 60.0 * fps / bpm
            var fluxScore = 0.0
            if fluxValid {
                let full = harmonicComb(acfFlux, lag: lag, minLag: minLagD, maxLag: maxLag,
                                        w1: 0.34, w2: 0.28, w3: 0.06, w4: 0.25, w3No4: 0.20, wHalf: 0.07, blendBarWith3: true)
                let lm = harmonicComb(acfLowMid, lag: lag, minLag: minLagD, maxLag: maxLag,
                                      w1: 0.38, w2: 0.32, w3: 0, w4: 0.30, w3No4: 0.22, blendBarWith3: true)

                let bps = bpm / 60.0
                let peaksPerBeat = activeFluxPeakRate / max(0.2, bps)
                let lmPerBeat = activeLowMidPeakRate / max(0.2, bps)
                var pulseFactor = 1.0
                if peaksPerBeat > 3.1 {
                    pulseFactor = 1.0 - 0.18 * (min(1.5, peaksPerBeat - 3.1) / 1.5)
                } else if lmPerBeat < 0.72 && peaksPerBeat < 1.35 && bpm > 130.0 {
                    pulseFactor = 1.0 - 0.16 * min(1.0, (0.72 - lmPerBeat) / 0.35)
                }
                let hasHalf = lag * 0.5 >= minLagD
                let has4 = lag * 4.0 <= maxLagD
                let subBeatLift = (bpm >= 130.0 && hasHalf && full.sHalf >= 0.32 && has4 && full.s4 >= 0.50)
                    ? min(0.08, (full.sHalf - 0.28) * 0.18) : 0.0
                fluxScore = ((0.65 * full.comb + 0.35 * lm.comb) + subBeatLift) * pulseFactor
            }

            var harmScore = 0.0
            var isBarOnly = false
            if harmValid {
                let h = harmonicComb(acfHarm, lag: lag, minLag: minLagD, maxLag: maxLag,
                                     w1: 0.42, w2: 0.30, w3: 0.08, w4: 0.20)
                let has2 = lag * 2.0 <= maxLagD, has4 = lag * 4.0 <= maxLagD, has8 = lag * 8.0 <= maxLagD
                let h8 = has8 ? interpLag(acfHarm, lagF: lag * 8.0, maxValidLag: maxLag) : 0.0
                let halfBarComb = (has2 && h.s2 >= 0.28) ? (has4 ? (0.58 * h.s2 + 0.42 * h.s4) : h.s2) * 0.96 : 0.0
                let barComb = (has4 && h.s4 >= 0.32) ? (has8 ? (0.65 * h.s4 + 0.35 * h8) : h.s4) * 0.96 : 0.0
                if h.comb >= halfBarComb && h.comb >= barComb {
                    harmScore = h.comb
                } else if halfBarComb >= barComb {
                    harmScore = halfBarComb; isBarOnly = (h.s1 < 0.24)
                } else {
                    harmScore = barComb; isBarOnly = (h.s1 < 0.24 && h.s2 < 0.26)
                }
            }

            let envScore = envValid
                ? harmonicComb(acfEnv, lag: lag, minLag: minLagD, maxLag: maxLag, w1: 0.44, w2: 0.32, w3: 0.08, w4: 0.16).comb
                : 0.0

            let scaledEnv = envScore * 0.94
            let scaledHarm = harmScore * 0.90
            let primary = max(fluxScore, max(scaledEnv, scaledHarm))
            let secondary = fluxScore == primary ? max(scaledEnv, scaledHarm)
                : (scaledEnv == primary ? max(fluxScore, scaledHarm) : max(fluxScore, scaledEnv))
            let multiCueBonus = secondary >= 0.42 ? min(0.06, (secondary - 0.38) * 0.14) : 0.0
            return AcousticEval(
                comb: primary + multiCueBonus,
                fluxScore: fluxScore,
                harmScore: harmScore,
                envScore: envScore,
                isBarOnlyHarmonic: isBarOnly && scaledHarm >= fluxScore && scaledHarm >= scaledEnv
            )
        }

        // --- Stage 1: Coarse Pure Acoustic Scan (58.0 ... 196.0 BPM at 0.5 BPM step) ---
        let scanMin = 58.0, scanMax = 196.0, scanStep = 0.5
        let scanCount = Int(((scanMax - scanMin) / scanStep).rounded()) + 1
        var coarseComb = [Double](repeating: 0, count: scanCount)
        var coarseFlux = [Double](repeating: 0, count: scanCount)
        var coarseHarm = [Double](repeating: 0, count: scanCount)
        var coarseEnv = [Double](repeating: 0, count: scanCount)
        var maxCoarseComb = 0.0
        for idx in 0..<scanCount {
            let ev = evalAcoustic(scanMin + Double(idx) * scanStep)
            coarseComb[idx] = ev.comb
            coarseFlux[idx] = ev.fluxScore
            coarseHarm[idx] = ev.harmScore
            coarseEnv[idx] = ev.envScore
            if ev.comb > maxCoarseComb { maxCoarseComb = ev.comb }
        }

        let medCoarse = medianValue(coarseComb)
        let medFlux = fluxValid ? medianValue(coarseFlux) : 0.0
        let medHarm = harmValid ? medianValue(coarseHarm) : 0.0
        let medEnv = envValid ? medianValue(coarseEnv) : 0.0
        let cueSharpness = max(
            fluxValid ? ((coarseFlux.max() ?? 0.0) / max(0.045, medFlux)) : 0.0,
            max(
                harmValid ? ((coarseHarm.max() ?? 0.0) / max(0.040, medHarm)) : 0.0,
                envValid ? ((coarseEnv.max() ?? 0.0) / max(0.040, medEnv)) : 0.0
            )
        )
        let globalSharpness = max(maxCoarseComb / max(0.045, medCoarse), cueSharpness)

        let minAcousticFloor = fluxValid ? 0.20 : 0.24
        guard maxCoarseComb >= minAcousticFloor && globalSharpness >= (fluxValid ? 1.55 : 1.75) else {
            return (nil, 0)
        }

        // --- Stage 2: Candidate Generation (Retaining `AcousticEval` to Avoid Redundant Re-Evals) ---
        func refinePeakAround(_ center: Double) -> (bpm: Double, eval: AcousticEval) {
            var bestB = center
            var bestEv = evalAcoustic(center)
            var b = max(56.0, center - 1.2)
            let hi = min(198.0, center + 1.2)
            while b <= hi {
                let ev = evalAcoustic(b)
                if ev.comb > bestEv.comb { bestEv = ev; bestB = b }
                b += 0.05
            }
            return (bestB, bestEv)
        }

        var candidates: [(bpm: Double, eval: AcousticEval)] = []
        candidates.reserveCapacity(32)

        func addUniqueCandidate(_ bpm: Double, eval: AcousticEval? = nil, mergeTol: Double = 0.04) {
            guard bpm >= 56.0 && bpm <= 198.0 else { return }
            for existing in candidates where abs(existing.bpm - bpm) < mergeTol { return }
            candidates.append((bpm, eval ?? evalAcoustic(bpm)))
        }

        let peakMinVal = max(minAcousticFloor * 0.85, maxCoarseComb * 0.42)
        var peakIndices: [Int] = []
        for i in 1..<(scanCount - 1) where coarseComb[i] >= peakMinVal && coarseComb[i] >= coarseComb[i - 1] && coarseComb[i] >= coarseComb[i + 1] {
            peakIndices.append(i)
        }
        if coarseComb[0] >= peakMinVal && coarseComb[0] > coarseComb[1] { peakIndices.append(0) }
        if coarseComb[scanCount - 1] >= peakMinVal && coarseComb[scanCount - 1] > coarseComb[scanCount - 2] { peakIndices.append(scanCount - 1) }

        peakIndices.sort { coarseComb[$0] > coarseComb[$1] }
        for idx in peakIndices.prefix(12) {
            let refined = refinePeakAround(scanMin + Double(idx) * scanStep)
            addUniqueCandidate(refined.bpm, eval: refined.eval, mergeTol: 0.25)
            let halfB = refined.bpm * 0.5
            if halfB >= 58.0 && evalAcoustic(halfB).comb >= maxCoarseComb * 0.42 {
                let r = refinePeakAround(halfB)
                addUniqueCandidate(r.bpm, eval: r.eval, mergeTol: 0.25)
            }
            let dblB = refined.bpm * 2.0
            if dblB <= 196.0 && evalAcoustic(dblB).comb >= maxCoarseComb * 0.42 {
                let r = refinePeakAround(dblB)
                addUniqueCandidate(r.bpm, eval: r.eval, mergeTol: 0.25)
            }
        }

        if gridPlausibility > 0.08 && fileDuration >= minDurationForBPM && fileDuration <= 64.0 {
            let minGridSupportAcoustic = max(minAcousticFloor * 0.90, maxCoarseComb * 0.45)
            for (beats, _) in gridBeatPriors {
                let bExact = beats * 60.0 / fileDuration
                guard bExact >= 58.0 && bExact <= 196.0 else { continue }
                let ev = evalAcoustic(bExact)
                if ev.comb >= minGridSupportAcoustic {
                    addUniqueCandidate(bExact, eval: ev, mergeTol: 0.02)
                    let nearestInt = bExact.rounded()
                    if abs(bExact - nearestInt) <= 0.06 && nearestInt >= 58.0 && nearestInt <= 196.0 {
                        addUniqueCandidate(nearestInt, mergeTol: 0.02)
                    }
                }
            }
        }
        guard !candidates.isEmpty else { return (nil, 0) }

        // --- Stage 3: Joint Probabilistic Scoring ---
        struct ScoredCandidate {
            let bpm: Double
            let eval: AcousticEval
            let grid: GridMatch
            let jointScore: Double
        }

        func scoreCandidate(
            _ bpm: Double,
            eval cachedEval: AcousticEval? = nil,
            includeIntTieBonus: Bool = false,
            minJointScore: Double = 0
        ) -> ScoredCandidate {
            let ev = cachedEval ?? evalAcoustic(bpm)
            let tPrior = tempoPriorMultiplier(bpm)
            let grid = bestGridMatch(forBPM: bpm, fileDuration: fileDuration)
            var intTieBonus = 0.0
            if includeIntTieBonus && gridPlausibility > 0.25 && grid.closeness >= 0.92 {
                if abs(bpm - bpm.rounded()) <= 0.04 { intTieBonus = 0.015 }
                else if abs(bpm * 2.0 - (bpm * 2.0).rounded()) <= 0.04 { intTieBonus = 0.006 }
            }
            let gridMult = 1.0 + 0.38 * gridPlausibility * min(1.0, grid.weightedSupport + intTieBonus)
            return ScoredCandidate(bpm: bpm, eval: ev, grid: grid, jointScore: max(minJointScore, ev.comb * tPrior * gridMult))
        }

        var scored = candidates.map { scoreCandidate($0.bpm, eval: $0.eval, includeIntTieBonus: true) }
        scored.sort { $0.jointScore > $1.jointScore }
        var winner = scored[0]

        func refinedGridSnappedBPM(_ rawBPM: Double) -> (bpm: Double, eval: AcousticEval?) {
            let ref = refinePeakAround(rawBPM)
            let g = bestGridMatch(forBPM: ref.bpm, fileDuration: fileDuration)
            if gridPlausibility >= 0.50 && g.closeness >= 0.90 && abs(ref.bpm - g.exactBPM) <= 1.2 {
                return (g.exactBPM, nil)
            }
            return (ref.bpm, ref.eval)
        }

        // --- Stage 3.5: First-Principles 2:1 Octave Disambiguation ---
        if fluxValid && winner.bpm >= 58.0 && winner.bpm <= 98.0 {
            let bHigh = winner.bpm * 2.0
            if bHigh <= 196.0 {
                let lagHigh = 60.0 * fps / bHigh
                let lagLow = lagHigh * 2.0
                if lagHigh * 4.0 <= maxLagD {
                    let s1High = interpLag(acfFlux, lagF: lagHigh, maxValidLag: maxLag)
                    let lm1High = interpLag(acfLowMid, lagF: lagHigh, maxValidLag: maxLag)
                    let s4High = interpLag(acfFlux, lagF: lagHigh * 4.0, maxValidLag: maxLag)
                    let s1Low = interpLag(acfFlux, lagF: lagLow, maxValidLag: maxLag)
                    let s4Low = (lagLow * 4.0 <= maxLagD) ? interpLag(acfFlux, lagF: lagLow * 4.0, maxValidLag: maxLag) : 0.0
                    let peaksPerBeatHigh = activeFluxPeakRate / (bHigh / 60.0)

                    let latticeHigh = quantizedLatticeAlignment(forBPM: bHigh)
                    let latticeLow = quantizedLatticeAlignment(forBPM: winner.bpm)
                    let latticeOctaveSupport = latticeHigh >= 0.30
                        && latticeHigh >= latticeLow * 1.45
                        && latticeHigh - latticeLow >= 0.06
                        && s1High >= 0.18
                        && peaksPerBeatHigh >= 0.95

                    let isBarCollapse = s4High >= 0.58 && s4High >= s1Low * 1.55 && s4High >= s4Low * 0.80 && peaksPerBeatHigh >= 0.85
                    let isFastBeatGroove = s1High >= 0.55 && lm1High >= 0.50 && s4High >= 0.65 && peaksPerBeatHigh >= 0.95
                    if isBarCollapse || isFastBeatGroove || latticeOctaveSupport {
                        let chosen = refinedGridSnappedBPM(bHigh)
                        winner = scoreCandidate(chosen.bpm, eval: chosen.eval, minJointScore: winner.jointScore)
                    }
                }
            }
        }

        if !isStronglyPercussive && harmValid && winner.bpm >= 58.0 && winner.bpm <= 76.0 {
            let bHigh = winner.bpm * 2.0
            if bHigh <= 160.0 {
                let chosen = refinedGridSnappedBPM(bHigh)
                let cand = scoreCandidate(chosen.bpm, eval: chosen.eval, minJointScore: winner.jointScore)
                let hasEquivalentHarm = cand.eval.harmScore >= max(0.32, winner.eval.harmScore * 0.78)
                let gridOK = gridPlausibility < 0.45 || cand.grid.weightedSupport >= winner.grid.weightedSupport * 0.85
                if hasEquivalentHarm && gridOK { winner = cand }
            }
        }

        // Guard against subtle grid over-pull
        let localAcousticRef = refinePeakAround(winner.bpm)
        let distToLocalPeak = abs(winner.bpm - localAcousticRef.bpm)
        if winner.grid.closeness >= 0.85 && distToLocalPeak > 0.02 {
            let maxSnapDist = max(1.2, 0.015 * localAcousticRef.bpm)
            if distToLocalPeak > maxSnapDist || winner.eval.comb < localAcousticRef.eval.comb * 0.82 {
                winner = scoreCandidate(localAcousticRef.bpm, eval: localAcousticRef.eval)
            }
        }

        var finalBPM = winner.bpm
        if gridPlausibility >= 0.50 && winner.grid.weightedSupport >= 0.60 && winner.grid.closeness >= 0.90 {
            let exactB = winner.grid.exactBPM
            let nearestInt = exactB.rounded()
            if abs(exactB - nearestInt) <= 0.06 && abs(finalBPM - nearestInt) <= 0.65 {
                finalBPM = nearestInt
            } else if abs(finalBPM - exactB) <= 0.65 {
                finalBPM = exactB
            }
        }

        if winner.eval.isBarOnlyHarmonic {
            let cycles = fileDuration / max(0.2, (60.0 / finalBPM) * 4.0)
            let hasGridSupport = (gridPlausibility >= 0.45 && winner.grid.weightedSupport >= 0.65)
            guard (cycles >= 2.4 || hasGridSupport) && winner.eval.comb >= 0.26 && globalSharpness >= 1.75 else {
                return (nil, 0)
            }
        }

        // --- Stage 4: Phase Coherence & Active-Span Tempo Stability Check (full-file buffers only) ---
        var stabilityFactor = 1.0
        let usesFluxPrimary = isStronglyPercussive
            || (fluxValid && winner.eval.fluxScore >= winner.eval.envScore * 0.94 && winner.eval.fluxScore >= winner.eval.harmScore * 0.90)
        let usesEnvPrimary = !usesFluxPrimary && envValid && winner.eval.envScore * 0.94 >= winner.eval.harmScore * 0.90
        let primaryODF = usesFluxPrimary ? cleanFlux : (usesEnvPrimary ? cleanEnv : cleanHarm)
        let primaryACF = usesFluxPrimary ? acfFlux : (usesEnvPrimary ? acfEnv : acfHarm)

        let winLag = 60.0 * fps / finalBPM
        let activeBeats = Double(activeSpanFrames) / max(1.0, winLag)
        let fullBarRepeat = (winLag * 4.0 <= maxLagD) ? interpLag(primaryACF, lagF: winLag * 4.0, maxValidLag: maxLag) : 0.0

        if isFullFileBuffer && !winner.eval.isBarOnlyHarmonic && (usesFluxPrimary || usesEnvPrimary) {
            if activeSpanFrames >= 40 && activeBeats >= 4.5 {
                let foldPeriod = (activeBeats >= 6.8 && fullBarRepeat >= 0.55) ? (winLag * 4.0)
                    : (activeBeats >= 5.5 ? (winLag * 2.0) : winLag)
                let numPhaseBins = 24
                var p1 = [Double](repeating: 0, count: numPhaseBins)
                var p2 = [Double](repeating: 0, count: numPhaseBins)
                var pBeat = [Double](repeating: 0, count: numPhaseBins)
                let midIdx = activeStartFrame + activeSpanFrames / 2
                for f in activeStartFrame...activeEndFrame {
                    let rel = Double(f - activeStartFrame)
                    let v = primaryODF[f]
                    let binFold = min(numPhaseBins - 1, max(0, Int(floor((rel.truncatingRemainder(dividingBy: foldPeriod) / foldPeriod) * Double(numPhaseBins)))))
                    if f < midIdx { p1[binFold] += v } else { p2[binFold] += v }
                    let binBeat = min(numPhaseBins - 1, max(0, Int(floor((rel.truncatingRemainder(dividingBy: winLag) / winLag) * Double(numPhaseBins)))))
                    pBeat[binBeat] += v
                }
                func smoothCircular(_ v: [Double]) -> [Double] {
                    let m = v.count
                    return (0..<m).map { i in 0.25 * v[(i + m - 1) % m] + 0.50 * v[i] + 0.25 * v[(i + 1) % m] }
                }
                let phaseCosine = cosineSimilarity(smoothCircular(p1), smoothCircular(p2), range: 0..<numPhaseBins)
                let spBeat = smoothCircular(pBeat)
                let pMean = spBeat.reduce(0, +) / Double(numPhaseBins)
                let phasePeakiness = pMean > 1e-9 ? ((spBeat.max() ?? 0.0) / pMean) : 0.0

                if phaseCosine < 0.34 {
                    stabilityFactor = min(stabilityFactor, max(0.10, phaseCosine * 0.75))
                } else if phaseCosine < 0.50 {
                    stabilityFactor = min(stabilityFactor, 0.45 + (phaseCosine - 0.34) * 2.8)
                }
                if phasePeakiness < 1.50 {
                    stabilityFactor = min(stabilityFactor, 0.35)
                }
            }

            if activeSpanSec >= 2.0 && (activeBeats >= 10.0 || (activeSpanSec >= 2.1 && fullBarRepeat < 0.78)) {
                let midFrame = activeStartFrame + activeSpanFrames / 2
                let h1 = primaryODF[activeStartFrame..<midFrame]
                let h2 = primaryODF[midFrame...activeEndFrame]
                let subMinLag = max(2, Int(floor(60.0 * fps / 210.0)))
                let subMaxLag = min(min(h1.count, h2.count) - 8, Int(ceil(2.2 * fps)))
                if subMaxLag > subMinLag + 8 {
                    let acf1 = computeRegularizedACF(h1, minLag: subMinLag, maxLag: subMaxLag)
                    let acf2 = computeRegularizedACF(h2, minLag: subMinLag, maxLag: subMaxLag)
                    let acfCosine = cosineSimilarity(acf1, acf2, range: subMinLag..<(subMaxLag + 1))
                    if acfCosine < 0.36 {
                        stabilityFactor = min(stabilityFactor, max(0.12, acfCosine * 0.70))
                    } else if acfCosine < 0.54 {
                        stabilityFactor = min(stabilityFactor, 0.42 + (acfCosine - 0.36) * 2.5)
                    }
                }
            }
        }
        guard stabilityFactor >= 0.32 else { return (nil, 0) }

        // --- Stage 5: Calibrated Confidence Calculation ---
        let (cueMed, cuePeak): (Double, Double) = usesFluxPrimary
            ? (max(0.045, medFlux), winner.eval.fluxScore)
            : (usesEnvPrimary ? (max(0.040, medEnv), winner.eval.envScore) : (max(0.040, medHarm), winner.eval.harmScore))
        let winSharpness = max(winner.eval.comb / max(0.045, medCoarse), cuePeak / cueMed)
        let effectiveStrength = (usesFluxPrimary && fullBarRepeat >= 0.75 && stabilityFactor >= 0.85)
            ? max(winner.eval.comb, 0.76 * fullBarRepeat) : winner.eval.comb
        let baseAcousticConf = min(0.92, max(0.0, (effectiveStrength - 0.14) * 1.42)) * min(1.0, winSharpness / 2.30)

        var secondScore = 0.0
        for c in scored where abs(c.bpm - finalBPM) > 3.0 {
            if abs(c.bpm * 2.0 - finalBPM) <= 2.5 && fluxValid && finalBPM >= 135.0 { continue }
            secondScore = c.jointScore
            break
        }
        let rivalRatio = secondScore / max(1e-6, winner.jointScore)
        let ambiguityFactor = rivalRatio <= 0.72 ? 1.0 : max(0.72, 1.0 - (rivalRatio - 0.72))

        let isGridCorroborated = gridPlausibility >= 0.45
            && winner.grid.weightedSupport >= 0.65
            && distToLocalPeak <= max(1.2, 0.015 * finalBPM)
        let gridConfBoost = isGridCorroborated ? (0.14 * gridPlausibility * winner.grid.weightedSupport) : 0.0

        var conf = (baseAcousticConf * ambiguityFactor + gridConfBoost) * stabilityFactor
        if winner.eval.isBarOnlyHarmonic { conf = min(conf, 0.74) }
        else if !usesFluxPrimary { conf = min(conf, isGridCorroborated ? 0.84 : 0.72) }
        else if !isGridCorroborated { conf = min(conf, 0.88) }
        conf = min(0.98, max(0.0, conf))
        if stabilityFactor < 0.65 { conf = min(conf, 0.44) }

        guard conf >= 0.35 else { return (nil, 0) }
        return ((finalBPM * 10.0).rounded() / 10.0, conf)
    }

    // MARK: - 2. Exact SIMD YIN Fundamental Pitch Detection

    private struct YINResult {
        let midi: Int?
        let clarity: Double
        let validFrames: Int
        let dominantShare: Double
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
        return YINResult(midi: bestMidi, clarity: claritySum / Double(validCount), validFrames: validCount, dominantShare: pcVotes[bestMidi % 12] / totalWeight)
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
                               midTonality: 0, harmonicSustain: 0, coreHarmonicEnergyRatio: 0, hiNoiseRatio: 0)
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
                            frameChroma[pc] += amp
                            if freq >= 75.0 && freq <= 260.0 { frameBass[pc] += amp }
                        }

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
            hiNoiseRatio: hiNoiseSum / ac
        )
    }

    private static func matchKeyProfiles(
        fullChroma: [Double],
        bassChroma: [Double],
        openingChroma: [Double],
        openingBass: [Double]
    ) -> (MusicalKey, Double) {
        let hasBass = bassChroma.reduce(0, +) > 0.5
        let hasOpenBass = openingBass.reduce(0, +) > 0.5
        let rawCombined = (0..<12).map { i in hasBass ? (0.82 * fullChroma[i] + 0.18 * bassChroma[i]) : fullChroma[i] }
        let combined = normalizeZeroMeanUnitL2(rawCombined)
        let hasEnergy = combined.contains { abs($0) > 1e-12 }

        var bestKey = MusicalKey(tonic: 0, mode: .major)
        var bestBaseR = 0.0
        var bestScore = -Double.infinity
        var secondScore = -Double.infinity

        func consider(_ key: MusicalKey, baseR: Double, score: Double) {
            if score > bestScore {
                secondScore = bestScore; bestScore = score; bestBaseR = baseR; bestKey = key
            } else if score > secondScore {
                secondScore = score
            }
        }

        for tonic in 0..<12 {
            var majR = 0.0, minR = 0.0
            if hasEnergy {
                for i in 0..<12 {
                    let v = combined[(i + tonic) % 12]
                    majR += v * majorProfileNorm[i]
                    minR += v * minorProfileNorm[i]
                }
            }
            let openRoot = hasOpenBass ? openingBass[tonic] : openingChroma[tonic]
            let open5 = openingChroma[(tonic + 7) % 12]
            let baseAnchor = 0.16 * openRoot + 0.04 * open5 + (hasBass ? 0.06 * bassChroma[tonic] : 0.0)
            consider(MusicalKey(tonic: tonic, mode: .major), baseR: majR, score: majR + baseAnchor + 0.06 * openingChroma[(tonic + 4) % 12])
            consider(MusicalKey(tonic: tonic, mode: .minor), baseR: minR, score: minR + baseAnchor + 0.06 * openingChroma[(tonic + 3) % 12])
        }
        let margin = max(0, bestScore - secondScore)
        return (bestKey, min(1.0, max(0.0, bestBaseR * 0.85 + min(0.15, margin * 1.5))))
    }
}
