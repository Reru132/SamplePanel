import Foundation
import AVFAudio
import Accelerate

public struct MusicalAnalysisOutcome: Equatable, Sendable {
    public let bpm: Double?
    public let bpmConfidence: Double?
    public let bpmConflictNote: String?
    /// A positive single-event finding may supersede a previous DSP tempo; nil BPM alone does not.
    let rejectsAnalyzedBPM: Bool
    public let musicalKey: MusicalKey?
    public let keyConfidence: Double?
    public let rootNote: RootNote?
    public let rootNoteConfidence: Double?
    public let status: AnalysisStatus

    public init(
        bpm: Double? = nil,
        bpmConfidence: Double? = nil,
        bpmConflictNote: String? = nil,
        rejectsAnalyzedBPM: Bool = false,
        musicalKey: MusicalKey? = nil,
        keyConfidence: Double? = nil,
        rootNote: RootNote? = nil,
        rootNoteConfidence: Double? = nil,
        status: AnalysisStatus
    ) {
        self.bpm = bpm
        self.bpmConfidence = bpmConfidence
        self.bpmConflictNote = bpmConflictNote
        self.rejectsAnalyzedBPM = rejectsAnalyzedBPM
        self.musicalKey = musicalKey
        self.keyConfidence = keyConfidence
        self.rootNote = rootNote
        self.rootNoteConfidence = rootNoteConfidence
        self.status = status
    }
}

/// On-device BPM, musical key and root pitch analysis using Accelerate.
/// Rhythm uses novelty autocorrelation and a loop-length prior. A shared low-rate
/// signal resolves the fundamental by pooled waveform recurrence and musical key
/// by chroma of spectral peaks after attenuation of explained overtones.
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
        let fft2048: FFTSetup?
        let hann2048: [Float]
        let fft4096: FFTSetup?
        let hann4096: [Float]
        let fft8192: FFTSetup?
        let hann8192: [Float]

        private init() {
            fft1024 = vDSP_create_fftsetup(vDSP_Length(10), FFTRadix(kFFTRadix2))
            var w1024 = [Float](repeating: 0, count: 1024)
            vDSP_hann_window(&w1024, vDSP_Length(1024), Int32(vDSP_HANN_NORM))
            hann1024 = w1024

            fft2048 = vDSP_create_fftsetup(vDSP_Length(11), FFTRadix(kFFTRadix2))
            var w2048 = [Float](repeating: 0, count: 2048)
            vDSP_hann_window(&w2048, vDSP_Length(2048), Int32(vDSP_HANN_NORM))
            hann2048 = w2048

            fft4096 = vDSP_create_fftsetup(vDSP_Length(12), FFTRadix(kFFTRadix2))
            var w4096 = [Float](repeating: 0, count: 4096)
            vDSP_hann_window(&w4096, vDSP_Length(4096), Int32(vDSP_HANN_NORM))
            hann4096 = w4096

            fft8192 = vDSP_create_fftsetup(vDSP_Length(13), FFTRadix(kFFTRadix2))
            var w8192 = [Float](repeating: 0, count: 8192)
            vDSP_hann_window(&w8192, vDSP_Length(8192), Int32(vDSP_HANN_NORM))
            hann8192 = w8192
        }

        deinit {
            if let fft1024 { vDSP_destroy_fftsetup(fft1024) }
            if let fft2048 { vDSP_destroy_fftsetup(fft2048) }
            if let fft4096 { vDSP_destroy_fftsetup(fft4096) }
            if let fft8192 { vDSP_destroy_fftsetup(fft8192) }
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
            let chosen: (FFTSetup?, [Float])
            switch log2n {
            case 10: chosen = (res.fft1024, res.hann1024)
            case 11: chosen = (res.fft2048, res.hann2048)
            case 12: chosen = (res.fft4096, res.hann4096)
            case 13: chosen = (res.fft8192, res.hann8192)
            default: return nil
            }
            guard let setup = chosen.0 else { return nil }
            let size = 1 << Int(log2n)
            let half = size >> 1
            let total = size + 3 * half + 3 * Self.pad
            self.size = size
            self.half = half
            self.log2n = log2n
            self.setup = setup
            self.window = chosen.1
            self.slab = [Float](repeating: 0, count: total)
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
            func computePowerSpectrum(of frame: UnsafePointer<Float>, windowed: Bool = true) -> UnsafeMutablePointer<Float> {
                if windowed { vDSP_vmul(frame, 1, window, 1, tmp, 1, vDSP_Length(size)) }
                var sc = DSPSplitComplex(realp: re, imagp: im)
                let data = windowed ? UnsafePointer(tmp) : frame
                let tmpComplex = UnsafeRawPointer(data).assumingMemoryBound(to: DSPComplex.self)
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
        preserveRoot: Bool = true
    ) -> MusicalAnalysisOutcome {
        let key = preserveKey ? meta?.musicalKey : nil
        return MusicalAnalysisOutcome(
            musicalKey: key,
            keyConfidence: key == nil ? nil : (meta?.keyConfidence ?? defaultKeyConfidence),
            rootNote: preserveRoot ? meta?.rootNote : nil,
            rootNoteConfidence: preserveRoot ? meta?.rootNoteConfidence : nil,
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
            if dur < minDurationForBPM,
               AnalysisAuthority.hasCompletedRoot(existingMetadata) || existingMetadata?.musicalKey != nil {
                return preservedOutcome(from: existingMetadata, status: .notApplicable)
            }
        }

        let skipBPM = AnalysisAuthority.hasCompletedBPM(existingMetadata)
        let skipKey = AnalysisAuthority.hasCompletedKey(existingMetadata)
        if skipBPM && skipKey, (existingMetadata?.duration ?? 0) >= minDurationForBPM,
           AnalysisAuthority.hasCompletedRoot(existingMetadata) || existingMetadata?.musicalKey != nil {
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
        guard sampleRate.isFinite, sampleRate > 0 else { return MusicalAnalysisOutcome(status: .failed) }
        let sampleDuration = Double(monoSamples.count) / sampleRate
        let exactFileDuration = fileDuration.isFinite && fileDuration > 0 ? fileDuration : sampleDuration
        let effectiveDuration = max(exactFileDuration, sampleDuration)
        let isFullFileBuffer = abs(exactFileDuration - sampleDuration) <= 0.05
        let skipRoot = AnalysisAuthority.hasCompletedRoot(existingMetadata)
        let keepRoot = skipRoot || existingMetadata?.rootNoteSource == .filename

        // A short one-shot can have a root without having a BPM or a major/minor key.
        if effectiveDuration < minDurationForBPM {
            guard effectiveDuration >= minDurationForRootPitch, !skipRoot, existingMetadata?.musicalKey == nil else {
                return preservedOutcome(from: existingMetadata, status: .notApplicable)
            }
            let (root, confidence) = analyzeShortOneShotRootPitch(monoSamples: monoSamples, sampleRate: sampleRate)
            return MusicalAnalysisOutcome(rootNote: root ?? (keepRoot ? existingMetadata?.rootNote : nil),
                                          rootNoteConfidence: confidence ?? (keepRoot ? existingMetadata?.rootNoteConfidence : nil),
                                          status: .notApplicable)
        }

        let skipBPM = AnalysisAuthority.hasCompletedBPM(existingMetadata)
        let skipKey = AnalysisAuthority.hasCompletedKey(existingMetadata)
        if skipBPM && skipKey, skipRoot || existingMetadata?.musicalKey != nil {
            return preservedOutcome(from: existingMetadata, status: .done, defaultKeyConfidence: 1.0)
        }
        guard monoSamples.count >= 2048 else {
            return preservedOutcome(from: existingMetadata, status: .done, preserveKey: skipKey, preserveRoot: keepRoot)
        }
        var globalRMS: Float = 0
        vDSP_rmsqv(monoSamples, 1, &globalRMS, vDSP_Length(monoSamples.count))
        guard globalRMS.isFinite && globalRMS > 1e-4 else {
            return preservedOutcome(from: existingMetadata, status: .done, preserveKey: skipKey, preserveRoot: keepRoot)
        }

        var outKey = skipKey ? existingMetadata?.musicalKey : nil
        var outKeyConf = skipKey ? existingMetadata?.keyConfidence : nil
        var outRoot = keepRoot ? existingMetadata?.rootNote : nil
        var outRootConf = keepRoot ? existingMetadata?.rootNoteConfidence : nil

        let needsTone = !skipKey || (!skipRoot && outKey == nil)
        let factor = needsTone ? tonalDecimation(at: sampleRate) : 1
        let signal = decimateBoxcar(monoSamples, factor: factor)
        let toneRate = sampleRate / Double(factor)
        var toneRMS = globalRMS
        if factor > 1 {
            toneRMS = 0
            if !signal.isEmpty { vDSP_rmsqv(signal, 1, &toneRMS, vDSP_Length(signal.count)) }
        }
        let pitch = needsTone ? estimateStationaryPitch(signal, sampleRate: toneRate, rms: toneRMS) : nil
        let stationaryNote = (pitch?.clarity ?? 0) >= 0.92

        if stationaryNote, !skipRoot, outKey == nil, let pitch {
            outRoot = RootNote(midiNote: pitch.midi)
            outRootConf = pitch.clarity
        } else if needsTone && !stationaryNote {
            let chroma = extractDualChroma(signal: signal, sampleRate: toneRate, rms: toneRMS)
            let isSingleNote = chroma.distinctFramePCs <= 2 && (
                (chroma.rootPlusFifth >= 0.76 && chroma.topShare >= 0.45 && chroma.thirdRatio < 0.16
                    && chroma.activePCs <= 2 && chroma.spectralFlatness < 0.25)
                    || ((pitch?.clarity ?? 0) >= 0.90 && chroma.thirdRatio < 0.22))
            let isHarmonic = !isSingleNote && chroma.spectralFlatness <= 0.30
                && chroma.midTonality >= 0.20 && chroma.harmonicSustain >= 0.34
                // Narrow peaks in the pitched core must outweigh the high-frequency noise floor.
                // A cymbal/noisy loop can have local peaks without supporting a musical key.
                && chroma.coreHarmonicEnergyRatio >= 1.5 * chroma.hiNoiseRatio
                && (chroma.activePCs >= 3 || chroma.distinctFramePCs >= 3 || chroma.thirdRatio >= 0.16)
            if !skipKey && isHarmonic {
                let (key, confidence) = matchKeyProfiles(fullChroma: chroma.full, bassChroma: chroma.bass,
                                                        openingChroma: chroma.opening, openingBass: chroma.openingBass)
                if confidence >= 0.48 { outKey = key; outKeyConf = confidence }
            }
            if !skipRoot && outKey == nil && isSingleNote {
                if let pitch, pitch.clarity >= (pitch.midi <= 45 ? 0.82 : 0.88) {
                    outRoot = RootNote(midiNote: pitch.midi)
                    outRootConf = pitch.clarity
                } else if pitch == nil && chroma.topShare >= 0.55 {
                    outRoot = RootNote(pitchClass: chroma.dominantPC)
                    outRootConf = min(0.85, chroma.topShare)
                }
            }
        }

        // Periodic carrier/modulation is not by itself evidence of beat timing. For a
        // near-stationary note (≤5% normalized mismatch), look for separate attacks;
        // do not apply this single-event model to stitched excerpts or tagged tempi.
        let singleEvent = !AnalysisAuthority.hasAuthoritativeBPM(existingMetadata)
            && isFullFileBuffer && outKey == nil && (pitch?.clarity ?? 0) >= 0.95
            && !hasRepeatedNoteAttacks(monoSamples, sampleRate: sampleRate)
        var bpm: Double?, bpmConfidence: Double?, conflict: String?
        if !skipBPM && !singleEvent {
            // Reuse the same decimation when it is identical to the rhythm front end.
            let rhythmFactor = sampleRate >= 80_000 ? 4 : (sampleRate >= 40_000 ? 2 : 1)
            let rhythm = factor == rhythmFactor ? signal : decimateBoxcar(monoSamples, factor: rhythmFactor)
            let estimate = estimateBPM(signal: rhythm, sampleRate: sampleRate / Double(rhythmFactor),
                                       fileDuration: exactFileDuration, isFullFileBuffer: isFullFileBuffer)
            bpm = estimate.bpm
            if let detected = bpm {
                bpmConfidence = estimate.confidence
                if existingMetadata?.bpmSource == .filename, let hint = existingMetadata?.bpm {
                    if abs(detected * 2 - hint) <= 2.5 || abs(detected * 0.5 - hint) <= 2.5 {
                        bpm = hint
                        bpmConfidence = max(existingMetadata?.bpmConfidence ?? 0.72, estimate.confidence)
                    } else if abs(detected - hint) > 3 && estimate.confidence >= 0.55 {
                        conflict = "Filename indicates \(AnalysisAuthority.formatBPM(hint)) BPM"
                    }
                }
            }
        }
        return MusicalAnalysisOutcome(bpm: bpm, bpmConfidence: bpmConfidence, bpmConflictNote: conflict,
                                      rejectsAnalyzedBPM: singleEvent, musicalKey: outKey, keyConfidence: outKeyConf,
                                      rootNote: outRoot, rootNoteConfidence: outRootConf, status: .done)
    }

    public static func analyzeShortOneShotRootPitch(
        monoSamples: [Float], sampleRate: Double
    ) -> (rootNote: RootNote?, confidence: Double?) {
        guard sampleRate.isFinite, sampleRate > 0 else { return (nil, nil) }
        let duration = Double(monoSamples.count) / sampleRate
        guard duration >= minDurationForRootPitch && duration < minDurationForBPM else { return (nil, nil) }
        let factor = tonalDecimation(at: sampleRate)
        let signal = decimateBoxcar(monoSamples, factor: factor)
        guard !signal.isEmpty else { return (nil, nil) }
        var rms: Float = 0
        vDSP_rmsqv(signal, 1, &rms, vDSP_Length(signal.count))
        guard let pitch = estimateStationaryPitch(signal, sampleRate: sampleRate / Double(factor), rms: rms),
              pitch.clarity >= 0.87 else { return (nil, nil) }
        return (RootNote(midiNote: pitch.midi), pitch.clarity)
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

    /// At 44.1/48 kHz this doubles the observation time of the same 4096-point tonal FFT.
    private static func tonalDecimation(at sampleRate: Double) -> Int {
        var factor = 1
        while sampleRate / Double(factor) > 24_000, factor <= Int.max / 2 { factor *= 2 }
        return factor
    }

    private static func hasRepeatedNoteAttacks(_ mono: [Float], sampleRate: Double) -> Bool {
        let width = max(1, Int(sampleRate * 0.020))
        return mono.withUnsafeBufferPointer { pcm in
            guard let base = pcm.baseAddress, pcm.count >= width else { return false }
            var envelope = [Float](repeating: 0, count: pcm.count / width)
            for i in envelope.indices {
                vDSP_rmsqv(base.advanced(by: width * i), 1, &envelope[i], vDSP_Length(width))
            }
            let quiet = (envelope.max() ?? 0) * 0.08
            var wasQuiet = true, starts = 0
            for rms in envelope {
                if rms < quiet { wasQuiet = true }
                else if wasQuiet {
                    starts += 1
                    if starts == 3 { return true } // at least two inter-attack intervals
                    wasQuiet = false
                }
            }
            return false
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
        // A modest log-tempo prior disfavors counting bar accents as quarter notes.
        // It ranks octave alternatives but cannot substitute for periodicity evidence.
        return pow(0.78 + 0.22 * exp(-0.5 * (oct / 0.54) * (oct / 0.54)), 2.5)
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

    private static func spectralBinBands(half: Int, binHz: Double) -> (binBand: [Int], maxBin: Int) {
        let maxBin = min(half - 1, Int(floor(6000.0 / binHz)))
        var binBand = [Int](repeating: -1, count: half)
        let bandEdges = [(25.0, 120.0), (120.0, 400.0), (400.0, 1600.0), (1600.0, 6000.0)]
        guard maxBin > 8 else { return (binBand, maxBin) }
        for b in 1...maxBin {
            let hz = Double(b) * binHz
            for (bi, edge) in bandEdges.enumerated() where hz >= edge.0 && hz < edge.1 {
                binBand[b] = bi
                break
            }
        }
        return (binBand, maxBin)
    }

    private static func normalizedWeightedOnset(_ bands: [[Double]], weights: [Double]) -> [Double] {
        guard let count = bands.first?.count else { return [] }
        var onset = [Double](repeating: 0, count: count)
        for bi in 0..<min(bands.count, weights.count) {
            let med = medianValue(bands[bi])
            let mean = bands[bi].reduce(0, +) / Double(max(1, count))
            let scale = med > 1e-8 ? med : mean
            guard scale > 1e-8 else { continue }
            let inv = 1.0 / scale
            let floor = 0.15 * med
            for i in 0..<count {
                onset[i] += weights[bi] * max(0.0, bands[bi][i] - floor) * inv
            }
        }
        return onset
    }

    private static func energyCoefficientOfVariation(_ energy: [Double]) -> Double {
        guard !energy.isEmpty else { return 0 }
        var mean = 0.0
        var squareMean = 0.0
        for e in energy {
            mean += e
            squareMean += e * e
        }
        mean /= Double(energy.count)
        squareMean /= Double(energy.count)
        return mean > 1e-12 ? sqrt(max(0.0, squareMean - mean * mean)) / mean : 0
    }

    /// Exact circular periodicity estimator for tightly cut full-file loops. Unlike the
    /// lag-domain primary path, phase wraps at the file boundary; it is therefore used only
    /// as a rescue when the buffer is known to be the complete file.
    private static func estimateCircularSpectralBPM(
        signal ds: [Float],
        sampleRate dsSR: Double
    ) -> (bpm: Double?, confidence: Double) {
        let dsCount = ds.count
        let fluxFFT = 1024
        guard dsCount >= fluxFFT * 2, var fft = RealMagnitudeFFT(log2n: 10) else { return (nil, 0) }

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

        let (binBand, _) = spectralBinBands(half: half, binHz: binHz)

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
        let energyCV = energyCoefficientOfVariation(frameEnergy)
        guard energyCV >= 0.02 else { return (nil, 0) }

        // Per-band adaptive normalization prevents broadband noise or a loud cymbal band
        // from dominating the periodicity evidence.
        var onset = normalizedWeightedOnset(odfs, weights: [1.4, 1.0, 0.8, 0.5])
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

    /// Fixed-hop four-band spectral-flux onset function for finite observations. Unlike the
    /// circular loop model, this representation never joins the end of the file to its beginning.
    private static func computeFiniteSpectralOnset(ds: [Float], sampleRate: Double) -> (onset: [Double], energyCV: Double) {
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
        let (binBand, _) = spectralBinBands(half: half, binHz: binHz)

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

        let onset = normalizedWeightedOnset(raw, weights: [1.4, 1.0, 0.8, 0.5])
        return (onset, energyCoefficientOfVariation(frameEnergy))
    }

    @inline(__always)
    private static func interpolatedMagnitude(_ magnitude: [Double], _ position: Double) -> Double {
        guard position >= 0, position < Double(magnitude.count - 1) else { return 0 }
        let lo = Int(position.rounded(.down))
        let frac = position - Double(lo)
        return (1 - frac) * magnitude[lo] + frac * magnitude[lo + 1]
    }

    /// Independent finite-observation tempo estimate used only to rescue a rhythmically periodic
    /// file after the primary lag-domain evidence is too unstable or weak to publish. The small
    /// metrical posterior was fitted offline on license-compatible FSL10K development rows; the
    /// loop gate uses CC0 CueHarbor negatives. It deliberately has no file-duration grid input.
    private static func estimateFiniteSpectralBPM(
        signal ds: [Float],
        sampleRate dsSR: Double
    ) -> (bpm: Double?, confidence: Double) {
        let dsCount = ds.count
        guard dsCount >= 1280 else { return (nil, 0) }
        let duration = Double(dsCount) / dsSR
        guard duration >= 1.5 else { return (nil, 0) }
        let linearOnset = computeFiniteSpectralOnset(ds: ds, sampleRate: dsSR)
        guard linearOnset.energyCV >= 0.02 else { return (nil, 0) }
        var onset = linearOnset.onset
        let count = onset.count
        guard count >= 40 else { return (nil, 0) }
        let observationDuration = Double(count) * 256.0 / dsSR
        let mean = onset.reduce(0, +) / Double(count)
        for i in 0..<count { onset[i] -= mean }
        guard onset.contains(where: { abs($0) > 1e-7 }) else { return (nil, 0) }

        // Use the same minimum 4x zero padding as the fitted estimator. The packed real-FFT
        // representation is length-dependent in vDSP, so this is part of the feature definition,
        // not merely interpolation density. Production analysis is capped at an 18 s
        // representative excerpt, whose onset count never requires more than 8192 bins.
        var paddedCount = 1024
        while paddedCount < count * 4 && paddedCount < 8_192 { paddedCount <<= 1 }
        guard paddedCount >= count * 4 else { return (nil, 0) }
        let log2n = vDSP_Length(Int(log2(Double(paddedCount)).rounded()))
        guard var fft = RealMagnitudeFFT(log2n: log2n) else { return (nil, 0) }
        var padded = [Float](repeating: 0, count: paddedCount)
        for i in 0..<count { padded[i] = Float(onset[i]) }
        let half = fft.half
        var magnitude = [Double](repeating: 0, count: half)
        padded.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            fft.withRunner { runner in
                let power = runner.computePowerSpectrum(of: base, windowed: false)
                for b in 0..<half { magnitude[b] = sqrt(Double(power[b])) }
            }
        }

        let qLo = 58.0 * observationDuration / 60.0
        let qHi = 205.0 * observationDuration / 60.0
        let noiseLo = max(1, Int((qLo * Double(paddedCount) / Double(count)).rounded(.down)))
        let noiseHi = min(half - 1, max(noiseLo + 1, Int((qHi * Double(paddedCount) / Double(count)).rounded(.up))))
        guard noiseHi > noiseLo else { return (nil, 0) }
        let noiseMedian = medianValue(Array(magnitude[noiseLo..<noiseHi]))
        let noiseFloor = max(1e-9, 2.2 * noiseMedian)
        let scale = Double(paddedCount) / Double(count)

        struct SpectralCandidate {
            let bpm: Double
            let comb: Double
            let m1: Double
            let m2: Double
            let m4: Double
            let mh: Double
        }
        var candidates: [SpectralCandidate] = []
        candidates.reserveCapacity(589)
        for step in 0...588 {
            let bpm = 58.0 + 0.25 * Double(step)
            let q = bpm * observationDuration / 60.0
            func mag(_ multiple: Double) -> Double {
                interpolatedMagnitude(magnitude, q * multiple * scale)
            }
            let m1 = mag(1), m2 = mag(2), m3 = mag(3), m4 = mag(4), m8 = mag(8), mh = mag(0.5)
            candidates.append(SpectralCandidate(
                bpm: bpm,
                comb: m1 + 0.55 * m2 + 0.18 * m3 + 0.35 * m4 + 0.12 * m8,
                m1: m1, m2: m2, m4: m4, mh: mh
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
        let loopMeans = [1.0207993132056112, 0.11471746934163128]
        let loopScales = [0.8783369600110549, 0.17697611179273837]
        let loopCoefs = [2.7220578998133753, 2.870134369614434]
        let loopFeatures = [noiseLog, confidence]
        var loopZ = 2.119443289100147
        for i in 0..<2 { loopZ += loopCoefs[i] * ((loopFeatures[i] - loopMeans[i]) / loopScales[i]) }
        let loopProbability = 1 / (1 + exp(-loopZ))
        guard loopProbability >= 0.90 else { return (nil, confidence) }
        return ((best.bpm * 10).rounded() / 10, confidence)
    }

    /// Fourier comb on the same onset observations as the lag-domain score. Zero padding
    /// interpolates the spectrum; it does not assume the file boundary is a beat or a seam.
    private struct TempoSpectrum {
        let magnitude: [Float]
        let binsPerBPM: Double

        init?(flux: [Double], lowMid: [Double], framesPerSecond: Double) {
            guard var fft = RealMagnitudeFFT(log2n: 12) else { return nil }
            let step = max(1, (flux.count + fft.half - 1) / fft.half)
            var input = [Float](repeating: 0, count: fft.size)
            for i in flux.indices { input[i / step] += Float(flux[i] + lowMid[i]) }
            binsPerBPM = Double(fft.size) / (60 * framesPerSecond * Double(step))
            magnitude = fft.withRunner { runner in
                input.withUnsafeBufferPointer { signal in
                    let power = runner.computePowerSpectrum(of: signal.baseAddress!, windowed: false)
                    power[0] = 0 // DC and Nyquist share this slot in the packed real FFT.
                    var count = Int32(runner.half)
                    vvsqrtf(power, power, &count)
                    return Array(UnsafeBufferPointer(start: power, count: Int(count)))
                }
            }
        }

        func comb(at bpm: Double) -> Double {
            func amplitude(_ multiplier: Double) -> Double {
                let bin = bpm * multiplier * binsPerBPM
                let i = Int(bin)
                guard i >= 1, i + 1 < magnitude.count else { return 0 }
                let a = Double(magnitude[i]), b = Double(magnitude[i + 1])
                return a + (bin - Double(i)) * (b - a)
            }
            return amplitude(1) + 0.50 * amplitude(2) + 0.15 * amplitude(3)
                + 0.26 * amplitude(4) + 0.16 * amplitude(0.5)
        }
    }

    private static func estimateBPM(
        signal ds: [Float],
        sampleRate dsSR: Double,
        fileDuration: TimeInterval,
        isFullFileBuffer: Bool
    ) -> (bpm: Double?, confidence: Double) {
        let dsCount = ds.count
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

        let spectrum = fluxValid ? TempoSpectrum(flux: cleanFlux, lowMid: cleanLowMid, framesPerSecond: fps) : nil
        let modulationPeak = spectrum.map { s in
            stride(from: 58.0, through: 196.0, by: 1.0).reduce(0.0) { max($0, s.comb(at: $1)) }
        } ?? 0
        func spectralSupport(_ bpm: Double) -> Double {
            guard let spectrum, modulationPeak > 0 else { return 0 }
            return min(1, spectrum.comb(at: bpm) / modulationPeak)
        }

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

        let minAcousticFloor = fluxValid ? (modulationPeak > 0 ? 0.17 : 0.20) : 0.24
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
            // Rank the same lag candidates by agreement with the modulation comb. A spectral
            // peak cannot create a candidate without internal time-domain recurrence.
            let joint = ev.comb * tPrior * gridMult * (1.0 + 0.80 * spectralSupport(bpm))
            return ScoredCandidate(bpm: bpm, eval: ev, grid: grid, jointScore: max(minJointScore, joint))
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

                    let isBarCollapse = s4High >= 0.58 && s4High >= s1Low * 1.55 && s4High >= s4Low * 0.80 && peaksPerBeatHigh >= 0.85
                    let isFastBeatGroove = s1High >= 0.55 && lm1High >= 0.50 && s4High >= 0.65 && peaksPerBeatHigh >= 0.95
                    if isBarCollapse || isFastBeatGroove {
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
        // Weak-grid performances can vary their drum pattern between bars while keeping a stable
        // tempo. Keep the conservative primary gate, but let an independent finite-onset spectrum
        // arbitrate below instead of treating pattern non-repetition as absence of tempo.
        let primaryStable = stabilityFactor >= 0.32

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

        let corroborated = isFullFileBuffer && gridPlausibility > 0.30 && spectralSupport(finalBPM) >= 0.90
        let primaryConfident = conf >= (corroborated ? 0.26 : 0.35)
        if primaryStable && primaryConfident {
            return ((finalBPM * 10.0).rounded() / 10.0, conf)
        }

        // Conservative rescue path. The primary output remains unchanged whenever it survives
        // both existing gates. Otherwise an independent onset Fourier spectrum may publish only
        // when its loop/one-shot gate and sharply peaked metrical posterior agree. Full-file
        // buffers use exact circular periodicity; representative excerpts use finite observations.
        // Neither uses the file-duration beat-count grid. Circular and finite evidence answer
        // different boundary conditions. Finite evidence must not override a circular rejection
        // merely because a clean full file failed to wrap: that would manufacture periodicity
        // for a non-loop. It is used only for representative excerpts or uncertain zero padding.
        // Circular periodicity is defined on the complete loop cycle. Even short digital-silent
        // export padding changes that denominator and can manufacture a nearby integer-cycle
        // tempo. Padding and a musical rest cannot be distinguished from silence alone. When
        // short exact boundary zeros make the seam uncertain, independently compute the finite
        // spectrum: agreement validates the circular estimate, while disagreement prefers the
        // finite estimate because it does not wrap a possibly padded span. Long silent spans are
        // much more likely to be musical time inside the cycle and use circular evidence directly.
        var verifyPaddedCircular = false
        if isFullFileBuffer {
            let zeroThreshold: Float = 1e-7
            var leadingZeros = 0
            while leadingZeros < dsCount && abs(ds[leadingZeros]) <= zeroThreshold { leadingZeros += 1 }
            var trailingZeros = 0
            while trailingZeros < dsCount && abs(ds[dsCount - 1 - trailingZeros]) <= zeroThreshold { trailingZeros += 1 }
            let exactPaddingFloor = 0.025 * dsSR
            let musicalSilenceFloor = 0.300 * dsSR
            let leadingIsPadding = Double(leadingZeros) > exactPaddingFloor
                && Double(leadingZeros) <= musicalSilenceFloor
            let trailingIsPadding = Double(trailingZeros) > exactPaddingFloor
                && Double(trailingZeros) <= musicalSilenceFloor
            verifyPaddedCircular = leadingIsPadding || trailingIsPadding
        }

        let spectral: (bpm: Double?, confidence: Double)
        if !isFullFileBuffer {
            spectral = estimateFiniteSpectralBPM(signal: ds, sampleRate: dsSR)
        } else {
            let circular = estimateCircularSpectralBPM(signal: ds, sampleRate: dsSR)
            if verifyPaddedCircular {
                let finite = estimateFiniteSpectralBPM(signal: ds, sampleRate: dsSR)
                if let circularBPM = circular.bpm, let finiteBPM = finite.bpm {
                    let tolerance = max(1.5, 0.02 * circularBPM)
                    let agrees = abs(circularBPM - finiteBPM) <= tolerance
                        || abs(circularBPM - 2.0 * finiteBPM) <= tolerance
                        || abs(2.0 * circularBPM - finiteBPM) <= tolerance
                    spectral = agrees ? circular : finite
                } else {
                    spectral = circular.bpm != nil ? circular : finite
                }
            } else {
                spectral = circular
            }
        }
        guard let spectralBPM = spectral.bpm else { return (nil, 0) }
        // A rescue is an arbitration of the primary rhythm evidence, not permission to invent an
        // unrelated tempo. This corroboration requirement is also the one-shot guard: evolving
        // cymbals, crescendos, and scrapes can look periodic when circularly wrapped, but their
        // spectral period does not agree with the independent lag-domain candidate.
        let corroborationTolerance = max(2.0, 0.04 * spectralBPM)
        let corroboratesPrimary = abs(spectralBPM - finalBPM) <= corroborationTolerance
            || abs(spectralBPM - 2.0 * finalBPM) <= corroborationTolerance
            || abs(2.0 * spectralBPM - finalBPM) <= corroborationTolerance
        guard corroboratesPrimary else { return (nil, 0) }

        var rescueBPM = spectralBPM
        // Human performances at low tempi often have strong eighth-note motion but sparse or
        // variable full-beat accents, so the metrical posterior can select the double. A high
        // tempo is implausible as the notated beat when even its strongest onset evidence is
        // sparse and the half period has consistently stronger lag-domain support. The density
        // condition protects genuinely fast grooves, whose half period also correlates strongly.
        if fluxValid, spectralBPM >= 116.0 {
            let lagHigh = 60.0 * fps / spectralBPM
            let lagHalf = lagHigh * 2.0
            if lagHalf <= maxLagD {
                let s1High = interpLag(acfFlux, lagF: lagHigh, maxValidLag: maxLag)
                let lm1High = interpLag(acfLowMid, lagF: lagHigh, maxValidLag: maxLag)
                let s1Half = interpLag(acfFlux, lagF: lagHalf, maxValidLag: maxLag)
                let lm1Half = interpLag(acfLowMid, lagF: lagHalf, maxValidLag: maxLag)
                let highBeatOnsetRate = activeFluxPeakRate / max(0.2, spectralBPM / 60.0)
                let halfBeatDominance = min((s1Half + 0.02) / (s1High + 0.02), (lm1Half + 0.02) / (lm1High + 0.02))
                if highBeatOnsetRate < 1.12, halfBeatDominance >= 1.15, s1Half >= 0.16, lm1Half >= 0.14 {
                    rescueBPM = spectralBPM * 0.5
                }
            }
        }

        // The opposite failure also occurs in fast sparse grooves: circular evidence chooses the
        // half tempo, while the lag-domain winner is its double and has both sufficient onset
        // density and clearly stronger full-period support. Only then override the circular level.
        if fluxValid, spectralBPM < 116.0,
           abs(finalBPM - 2.0 * spectralBPM) <= max(2.0, 0.04 * finalBPM) {
            let lagLow = 60.0 * fps / spectralBPM
            let lagHigh = 60.0 * fps / finalBPM
            if lagLow <= maxLagD {
                let s1Low = interpLag(acfFlux, lagF: lagLow, maxValidLag: maxLag)
                let lm1Low = interpLag(acfLowMid, lagF: lagLow, maxValidLag: maxLag)
                let s1High = interpLag(acfFlux, lagF: lagHigh, maxValidLag: maxLag)
                let lm1High = interpLag(acfLowMid, lagF: lagHigh, maxValidLag: maxLag)
                let highBeatOnsetRate = activeFluxPeakRate / max(0.2, finalBPM / 60.0)
                let highBeatDominance = min((s1High + 0.02) / (s1Low + 0.02), (lm1High + 0.02) / (lm1Low + 0.02))
                if highBeatOnsetRate >= 1.20, highBeatDominance >= 5.0, s1High >= 0.20, lm1High >= 0.18 {
                    rescueBPM = finalBPM
                }
            }
        }

        let agreementTolerance = max(1.5, 0.015 * rescueBPM)
        let agreesWithPrimary = abs(rescueBPM - finalBPM) <= agreementTolerance
        let octaveRelated = abs(rescueBPM - 2.0 * finalBPM) <= agreementTolerance
            || abs(2.0 * rescueBPM - finalBPM) <= agreementTolerance
        let rescueConfidence: Double
        if agreesWithPrimary {
            rescueConfidence = min(0.90, spectral.confidence)
        } else if octaveRelated {
            rescueConfidence = min(0.62, spectral.confidence * 0.72)
        } else {
            rescueConfidence = min(0.76, spectral.confidence * 0.84)
        }
        return ((rescueBPM * 10.0).rounded() / 10.0, rescueConfidence)
    }

    // MARK: - Pooled normalized waveform recurrence

    /// Fit one period across energetic frames, instead of rounding and voting frame pitches.
    /// At lag k, 2·<x,y>/(||x||²+||y||²) is 1 minus the normalized squared prediction
    /// error between overlapping segments (NSDF). Silence is not evidence for any period.
    private static func estimateStationaryPitch(
        _ signal: [Float], sampleRate: Double, rms: Float
    ) -> (midi: Int, clarity: Double)? {
        let n = 1024, fftSize = 2048
        guard (8_000...24_000).contains(sampleRate), rms.isFinite, rms > 1e-4, signal.count > n,
              let setup = CachedDSPResources.shared.fft4096 else { return nil }
        let maxLag = Int(ceil(sampleRate / 26.3))
        let minLag = max(2, Int(sampleRate / min(4_400, sampleRate * 0.26)))
        let skip = min(Int(sampleRate * 0.035), (signal.count - n) / 4)
        let room = signal.count - n - skip
        let frames = min(10, max(2, room / (n / 4) + 1))
        var curve = [Double](repeating: 0, count: maxLag + 2)
        var energy = [Double](repeating: 0, count: n + 1)
        var spectrum = [Float](repeating: 0, count: n)
        var padded = [Float](repeating: 0, count: fftSize)
        var re = [Float](repeating: 0, count: n), im = re, power = re
        var count = 0, totalWeight = 0.0
        signal.withUnsafeBufferPointer { pcm in
            re.withUnsafeMutableBufferPointer { re in
                im.withUnsafeMutableBufferPointer { im in
                    var fft = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                    for frame in 0..<frames {
                        let src = pcm.baseAddress!.advanced(by: skip + room * frame / (frames - 1))
                        var frameRMS: Float = 0, mean: Float = 0
                        vDSP_rmsqv(src, 1, &frameRMS, vDSP_Length(n))
                        guard frameRMS > rms * 0.12 else { continue }
                        vDSP_meanv(src, 1, &mean, vDSP_Length(n))
                        mean = -mean
                        vDSP_vsadd(src, 1, &mean, &padded, 1, vDSP_Length(n))
                        for i in 0..<n {
                            let value = Double(padded[i])
                            energy[i + 1] = energy[i] + value * value
                        }
                        let e = energy[n]
                        guard e > 1e-9 else { continue }
                        let weight = sqrt(e)
                        totalWeight += weight
                        count += 1

                        padded.withUnsafeBufferPointer {
                            vDSP_ctoz(UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: DSPComplex.self), 2, &fft, 1, vDSP_Length(n))
                        }
                        vDSP_fft_zrip(setup, &fft, 1, 11, FFTDirection(FFT_FORWARD))
                        vDSP_zvmags(&fft, 1, &power, 1, vDSP_Length(n))
                        // DC and Nyquist share slot zero in a packed real FFT. Zero padding
                        // to ≥2n keeps the inverse power spectrum a linear correlation.
                        power[0] = re[0] * re[0]
                        let nyquist = im[0] * im[0]
                        var invWeight = Float(1 / weight)
                        vDSP_vsma(power, 1, &invWeight, spectrum, 1, &spectrum, 1, vDSP_Length(n))
                        power.withUnsafeBufferPointer { re.baseAddress!.update(from: $0.baseAddress!, count: n) }
                        vDSP_vclr(im.baseAddress!, 1, vDSP_Length(n))
                        im[0] = nyquist
                        vDSP_fft_zrip(setup, &fft, 1, 11, FFTDirection(FFT_INVERSE))
                        let scale = weight / Double(2 * fftSize) // includes 2 in the NSDF numerator and vDSP FFT scaling
                        for lag in (minLag - 1)...(maxLag + 1) {
                            let dot = Double(lag.isMultiple(of: 2) ? re[lag / 2] : im[lag / 2])
                            let overlapEnergy = energy[n - lag] + (e - energy[lag])
                            curve[lag] += dot * scale / max(1e-9, overlapEnergy)
                        }
                    }
                }
            }
        }
        guard count >= 2, totalWeight > 0 else { return nil }
        func peak(_ lag: Int) -> (lag: Double, clarity: Double) {
            let a = curve[lag - 1], b = curve[lag], c = curve[lag + 1]
            let delta = parabolicPeakDelta(a, b, c)
            // Interpolate peak strength as well as position, especially for short lags.
            return (Double(lag) + delta, (b + 0.25 * (c - a) * delta) / totalWeight)
        }
        let lags = minLag...maxLag
        func isPeak(_ i: Int) -> Bool { curve[i] > curve[i - 1] && curve[i] >= curve[i + 1] }
        var best = 0.0
        for lag in lags where isPeak(lag) { best = max(best, peak(lag).clarity) }
        // A multiple of the period can fit almost as well. Prefer the first comparable maximum.
        let floor = max(0.82, 0.91 * best)
        guard let lag = lags.first(where: { isPeak($0) && peak($0).clarity >= floor }) else { return nil }
        let fit = peak(lag)
        let frequency = sampleRate / fit.lag
        let midi = Int((69 + 12 * log2(frequency / 440)).rounded())
        guard (21...108).contains(midi) else { return nil }
        func powerNear(_ frequency: Double) -> Float {
            let bin = Int((frequency * Double(fftSize) / sampleRate).rounded())
            guard bin > 0, bin < n - 1 else { return 0 }
            return max(spectrum[bin - 1], spectrum[bin], spectrum[bin + 1])
        }
        // A chord can be approximately periodic at a virtual subharmonic. Require
        // support for the fundamental or its second partial (missing fundamentals).
        guard max(powerNear(frequency), powerNear(2 * frequency)) >= (spectrum.max() ?? 0) * 0.02 else { return nil }
        return (midi, min(1, fit.clarity))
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

    private static func extractDualChroma(signal: [Float], sampleRate: Double, rms: Float) -> ChromaStats {
        let z12 = [Double](repeating: 0, count: 12)
        let count = signal.count
        let fftSize = 4096
        guard count >= fftSize, var fft = RealMagnitudeFFT(log2n: 12) else {
            return ChromaStats(full: z12, bass: z12, opening: z12, openingBass: z12,
                               dominantPC: 0, activePCs: 0, distinctFramePCs: 0, topShare: 0,
                               rootPlusFifth: 0, thirdRatio: 0, spectralFlatness: 1,
                               midTonality: 0, harmonicSustain: 0, coreHarmonicEnergyRatio: 0, hiNoiseRatio: 0)
        }

        let half = fft.half
        let activeFloor = max(1e-4, rms * 0.08)

        let numFrames = min(48, max(1, (count - fftSize) / (fftSize / 2) + 1))
        let stride = numFrames > 1 ? (count - fftSize) / (numFrames - 1) : 0
        let binHz = sampleRate / Double(fftSize)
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
                    var peakFrequency = [Double](repeating: 0, count: maxBin + 1)
                    var peakAmplitude = peakFrequency

                    for f in 0..<numFrames {
                        let p = srcBase.advanced(by: min(count - fftSize, f * stride))
                        var rms: Float = 0
                        vDSP_rmsqv(p, 1, &rms, vDSP_Length(fftSize))
                        guard rms > activeFloor else { hasPrevFrame = false; continue }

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
                            peakFrequency[b] = 0 // only earlier bins of this frame can explain a partial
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
                            // A lower, coincident sinusoid can explain an overtone. Subtract only
                            // its predicted amplitude (1/h spectral envelope), leaving excess
                            // energy as note evidence instead of voting every partial as a note.
                            let amplitude = sqrt(m)
                            peakFrequency[b] = freq
                            peakAmplitude[b] = amplitude
                            let tolerance = max(binHz * 0.55, freq * 0.004)
                            var explained = 0.0
                            for harmonic in 2...8 {
                                let h = Double(harmonic)
                                let parent = Int((freq / (h * binHz)).rounded())
                                if parent < minBin { break }
                                let lower = max(minBin, parent - 1), upper = min(b - 1, parent + 1)
                                guard lower <= upper else { continue }
                                for k in lower...upper where peakFrequency[k] > 0 {
                                    if abs(peakFrequency[k] * h - freq) < tolerance {
                                        explained = max(explained, peakAmplitude[k] * 1.3 / h)
                                    }
                                }
                            }
                            let residual = max(0, amplitude - explained)
                            frameChroma[pc] += residual
                            if freq <= 260.0 { frameBass[pc] += residual }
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
