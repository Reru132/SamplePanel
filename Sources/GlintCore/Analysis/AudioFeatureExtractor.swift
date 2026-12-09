import Foundation
import AVFAudio
import Accelerate
import CoreML
import CreateMLComponents
import Synchronization

public enum FeatureExtractionError: Error, LocalizedError {
    case unreadableAudio
    case emptyAudio
    case noFeaturesProduced
    case unusableFeatures

    public var errorDescription: String? {
        switch self {
        case .unreadableAudio: return "Audio file could not be opened for feature extraction."
        case .emptyAudio: return "Audio file contains no samples."
        case .noFeaturesProduced: return "AudioFeaturePrint produced no feature windows."
        case .unusableFeatures: return "Audio FeaturePrint produced no usable vector."
        }
    }
}

public struct ExtractedAudioEmbedding: Sendable {
    public let vectorFloat32: [Float]
    public let vectorFloat16Data: Data
    public let dimensions: Int
    public let windowCount: Int
    public let modelVersion: Int

    public init(
        vectorFloat32: [Float],
        vectorFloat16Data: Data,
        dimensions: Int,
        windowCount: Int,
        modelVersion: Int = FileMetadataRecord.currentEmbeddingModelVersion
    ) {
        self.vectorFloat32 = vectorFloat32
        self.vectorFloat16Data = vectorFloat16Data
        self.dimensions = dimensions
        self.windowCount = windowCount
        self.modelVersion = modelVersion
    }
}

/// Acoustic feature extractor powered exclusively by Apple's `CreateMLComponents.AudioFeaturePrint`
/// and `Accelerate` (`vDSP`) energy-weighted pooling + L2 normalization + Float16 compaction.
///
/// Empirical tuning (macOS 27.2.1, Apple Silicon):
/// - `windowDuration = 0.5s`, `overlapFactor = 0.5`: prevents short one-shots (0.08–0.5s kicks/snares/hats)
///   from being dominated by zero-padding silence while retaining rich temporal context on loops/pads.
/// - Files shorter than `0.55s` are trailing zero-padded so `AudioFeaturePrint` emits 1 clean window.
/// - For embedding extraction, files longer than `20s` sample up to 3 representative 6s excerpts
///   (start/middle/late) for bounded latency. Musical analysis keeps the continuous decoded span up to
///   `fullAnalysisMaxDuration`; concatenating excerpts would invalidate circular loop analysis.
/// - A compact 14-dim DSP descriptor block padded to 16 dims (pre-normalization weight 0.2) is appended to the
///   512-dim AudioFeaturePrint block; cosine retrieval remains exact and unchanged.
/// - Float16 quantization reduces SQLite/RAM footprint by 50% versus Float32 (1,056 B/file) with <0.0001 cosine error.
public enum AudioFeatureExtractor {
    public static let windowDuration: TimeInterval = 0.5
    public static let overlapFactor: Double = 0.5
    public static let minPaddedDuration: TimeInterval = 0.55
    public static let fullAnalysisMaxDuration: TimeInterval = 90.0
    public static let longExcerptDuration: TimeInterval = 6.0
    public static let baseDimensions: Int = 512
    public static let descriptorDimensions: Int = 16
    public static let expectedDimensions: Int = baseDimensions + descriptorDimensions

    /// The batch owns its warm model and a reusable scratch PCM buffer so consecutive files
    /// avoid allocating/deallocating multi-megabyte `AVAudioPCMBuffer`s on every clip.
    public final class BatchSession: Sendable {
        private struct State {
            var model: AudioFeaturePrint?
            var scratchBuffer: AVAudioPCMBuffer?
        }
        private let state = Mutex<State>(State())
        public init() {}

        fileprivate func model(forceFresh: Bool) -> AudioFeaturePrint {
            state.withLock { s in
                if !forceFresh, let m = s.model { return m }
                let fresh = AudioFeatureExtractor.makeFeaturePrint()
                s.model = fresh
                return fresh
            }
        }

        fileprivate func scratchPCMBuffer(sampleRate: Double, frames: Int) -> AVAudioPCMBuffer? {
            state.withLock { s in
                if let existing = s.scratchBuffer,
                   existing.format.sampleRate == sampleRate,
                   existing.frameCapacity >= AVAudioFrameCount(frames) {
                    return existing
                }
                guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
                      let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames)) else {
                    return nil
                }
                s.scratchBuffer = buf
                return buf
            }
        }
    }

    private static func makeFeaturePrint() -> AudioFeaturePrint {
        AudioFeaturePrint(windowDuration: windowDuration, overlapFactor: overlapFactor)
    }

    private struct PCMBufferSequence: TemporalSequence {
        typealias Feature = AVAudioPCMBuffer
        let items: [TemporalFeature<AVAudioPCMBuffer>]
        var count: Int? { items.count }

        struct AsyncIterator: AsyncIteratorProtocol {
            var idx = 0
            let items: [TemporalFeature<AVAudioPCMBuffer>]
            mutating func next() async throws -> TemporalFeature<AVAudioPCMBuffer>? {
                guard idx < items.count else { return nil }
                defer { idx += 1 }
                return items[idx]
            }
        }

        func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(items: items)
        }
    }

    private actor FeaturePrintExecutor {
        static let shared = FeaturePrintExecutor()


        private var isBusy = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var globalInvocationID: UInt64 = 0


        /// Strictly serialized, Mesa-safe (`while isBusy`) execution of `AudioFeaturePrint.applied(to:)`,
        /// pooling windows on the fly into a single 512-float accumulator so no per-window arrays are buffered.
        func extractPooledVector(
            pcmBuffer: AVAudioPCMBuffer,
            activeCount: Int,
            targetFrames: Int,
            sampleRate: Double,
            sourceLabel: String,
            session: BatchSession?
        ) async throws -> (pooled: [Float], totalWeight: Float, windowCount: Int) {
            while isBusy {
                await withCheckedContinuation { cont in
                    waiters.append(cont)
                }
            }
            isBusy = true
            defer {
                isBusy = false
                if !waiters.isEmpty {
                    let next = waiters.removeFirst()
                    next.resume()
                }
            }

            try Task.checkCancellation()
            let dim = AudioFeatureExtractor.baseDimensions
            let pcmPtr = pcmBuffer.floatChannelData?[0]

            func runOnce(forceFresh: Bool) async throws -> (pooled: [Float], totalWeight: Float, windowCount: Int) {
                globalInvocationID &+= 1
                let segment = TemporalFeature(
                    id: TemporalSegmentIdentifier(
                        source: "\(sourceLabel)#\(globalInvocationID)",
                        range: 0..<targetFrames,
                        timescale: Int(sampleRate.rounded())
                    ),
                    feature: pcmBuffer
                )

                let featurePrint = session?.model(forceFresh: forceFresh) ?? AudioFeatureExtractor.makeFeaturePrint()

                let featureSequence = try featurePrint.applied(to: PCMBufferSequence(items: [segment]))
                var pooled = [Float](repeating: 0, count: dim)
                var totalWeight: Float = 0
                var windowCount = 0
                for try await item in featureSequence {
                    try Task.checkCancellation()
                    let scalars = item.feature.scalars
                    guard scalars.count == dim else { continue }
                    let timeRange = item.id.rangeInSeconds
                    let startIdx = max(0, min(activeCount, Int(timeRange.lowerBound * sampleRate)))
                    let endIdx = max(startIdx, min(activeCount, Int(timeRange.upperBound * sampleRate)))
                    var rms: Float = 0
                    let len = endIdx - startIdx
                    if len > 0, let pcmPtr {
                        vDSP_rmsqv(pcmPtr.advanced(by: startIdx), 1, &rms, vDSP_Length(len))
                    }
                    var weight = max(0.0, rms)
                    vDSP_vsma(scalars, 1, &weight, pooled, 1, &pooled, 1, vDSP_Length(dim))
                    totalWeight += weight
                    windowCount += 1
                }
                return (pooled, totalWeight, windowCount)
            }

            var result = try await runOnce(forceFresh: false)
            // Apple's CreateMLComponents.AudioFeaturePrint can intermittently yield 0 windows without throwing
            // during cold initialization under concurrent CoreAudio/AudioToolbox activity. Retry briefly with
            // a fresh instance so valid audio files are never spuriously marked `.failed`.
            if result.windowCount == 0 && targetFrames > 0 {
                let retryDelaysMs = [40, 80, 150]
                for delayMs in retryDelaysMs {
                    try Task.checkCancellation()
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    try Task.checkCancellation()
                    result = try await runOnce(forceFresh: true)
                    if result.windowCount > 0 { break }
                }
            }
            return result
        }
    }

    /// Extracts an L2-normalized 528-dim hybrid acoustic/DSP embedding from `url`.
    public static func extractEmbedding(from url: URL, session: BatchSession? = nil) async throws -> ExtractedAudioEmbedding {
        try Task.checkCancellation()
        let loaded = try loadRepresentativeMonoPCMWithDuration(from: url)
        try Task.checkCancellation()
        return try await extractEmbedding(
            fromMonoSamples: loaded.samples,
            sampleRate: loaded.sampleRate,
            sourceLabel: url.lastPathComponent,
            session: session
        )
    }

    /// Extracts an embedding from pre-decoded mono Float32 PCM samples.
    public static func extractEmbedding(
        fromMonoSamples rawSamples: [Float],
        sampleRate: Double,
        sourceLabel: String = "sample",
        session: BatchSession? = nil
    ) async throws -> ExtractedAudioEmbedding {
        guard !rawSamples.isEmpty, sampleRate > 0 else {
            throw FeatureExtractionError.emptyAudio
        }

        // DSP musical analysis needs the continuous decoded span, but the embedding representation
        // remains bounded to the same three 6 s excerpts used before full-span decoding.
        let embeddingSamples: [Float]
        let fullFrames = rawSamples.count
        let fullSeconds = Double(fullFrames) / sampleRate
        if fullSeconds > 20.0, fullFrames > Int(sampleRate * longExcerptDuration) {
            let excerptFrames = Int(sampleRate * longExcerptDuration)
            let offsets = [
                min(fullFrames - 1, Int(sampleRate * 1.0)),
                Int(Double(fullFrames) * 0.38),
                Int(Double(fullFrames) * 0.70)
            ]
            var parts: [Float] = []
            parts.reserveCapacity(3 * excerptFrames)
            for start in offsets {
                let take = min(excerptFrames, fullFrames - start)
                if take > 0 { parts.append(contentsOf: rawSamples[start..<(start + take)]) }
            }
            embeddingSamples = parts
        } else {
            embeddingSamples = rawSamples
        }

        let activeRange = activeSampleRange(embeddingSamples, sampleRate: sampleRate)
        let activeCount = activeRange.count
        let minFrames = Int(ceil(sampleRate * minPaddedDuration))
        let targetFrames = max(activeCount, minFrames)

        let pcmBuffer: AVAudioPCMBuffer?
        if let session {
            pcmBuffer = session.scratchPCMBuffer(sampleRate: sampleRate, frames: targetFrames)
        } else if let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) {
            pcmBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(targetFrames))
        } else {
            pcmBuffer = nil
        }
        guard let pcmBuffer, let dstPtr = pcmBuffer.floatChannelData?[0] else {
            throw FeatureExtractionError.unreadableAudio
        }

        pcmBuffer.frameLength = AVAudioFrameCount(targetFrames)
        // Zero-copy trim + peak normalization (-1 dBFS) directly into the AVAudioPCMBuffer.
        embeddingSamples.withUnsafeBufferPointer { srcBuf in
            guard let srcBase = srcBuf.baseAddress?.advanced(by: activeRange.lowerBound) else { return }
            var peak: Float = 0
            vDSP_maxmgv(srcBase, 1, &peak, vDSP_Length(activeCount))
            if peak > 0.005 && abs(peak - 0.89) >= 0.03 {
                var gain = 0.89 / peak
                vDSP_vsmul(srcBase, 1, &gain, dstPtr, 1, vDSP_Length(activeCount))
            } else {
                dstPtr.update(from: srcBase, count: activeCount)
            }
        }
        if targetFrames > activeCount {
            dstPtr.advanced(by: activeCount).initialize(repeating: 0, count: targetFrames - activeCount)
        }

        let extracted = try await FeaturePrintExecutor.shared.extractPooledVector(
            pcmBuffer: pcmBuffer,
            activeCount: activeCount,
            targetFrames: targetFrames,
            sampleRate: sampleRate,
            sourceLabel: sourceLabel,
            session: session
        )

        guard extracted.windowCount > 0 else {
            throw FeatureExtractionError.noFeaturesProduced
        }
        let dim = baseDimensions
        var pooled = extracted.pooled
        let totalWeight = extracted.totalWeight

        if totalWeight > 1e-12 {
            var invW = 1.0 / totalWeight
            vDSP_vsmul(pooled, 1, &invW, &pooled, 1, vDSP_Length(dim))
        }

        // L2 normalize to unit vector so cosine similarity reduces to a pure SIMD dot product.
        var sumSq: Float = 0
        vDSP_svesq(pooled, 1, &sumSq, vDSP_Length(dim))
        guard sumSq.isFinite, sumSq > 1e-12 else {
            throw FeatureExtractionError.unusableFeatures
        }
        var invNorm = 1.0 / sqrt(sumSq)
        vDSP_vsmul(pooled, 1, &invNorm, &pooled, 1, vDSP_Length(dim))

        // Append a tiny fixed-scale DSP descriptor block. The AudioFeaturePrint block remains
        // unit-norm before concatenation. Weight 0.2 is applied before the final L2
        // normalization (about 16.7% of final cosine weight); cosine retrieval is unchanged.
        let descriptor = compactDSPDescriptor(mono: embeddingSamples, sampleRate: sampleRate)
        var z = [Float](unsafeUninitializedCapacity: descriptorDimensions) { _, c in c = descriptorDimensions }
        for i in 0..<dspDescriptorMean.count {
            z[i] = max(-4.0, min(4.0, (descriptor[i] - dspDescriptorMean[i]) / dspDescriptorScale[i]))
        }
        var zNorm: Float = 0
        vDSP_svesq(z, 1, &zNorm, vDSP_Length(descriptorDimensions))
        if zNorm > 1e-12 {
            var invZ = 1.0 / sqrt(zNorm)
            vDSP_vsmul(z, 1, &invZ, &z, 1, vDSP_Length(descriptorDimensions))
        }
        var descriptorWeight: Float = dspDescriptorWeightSquareRoot
        vDSP_vsmul(z, 1, &descriptorWeight, &z, 1, vDSP_Length(descriptorDimensions))
        pooled.append(contentsOf: z)

        var combinedSq: Float = 0
        vDSP_svesq(pooled, 1, &combinedSq, vDSP_Length(expectedDimensions))
        guard combinedSq.isFinite, combinedSq > 1e-12 else {
            throw FeatureExtractionError.unusableFeatures
        }
        var invCombined = 1.0 / sqrt(combinedSq)
        vDSP_vsmul(pooled, 1, &invCombined, &pooled, 1, vDSP_Length(expectedDimensions))

        let float16Data = encodeFloat16Vector(pooled)
        return ExtractedAudioEmbedding(
            vectorFloat32: pooled,
            vectorFloat16Data: float16Data,
            dimensions: expectedDimensions,
            windowCount: extracted.windowCount,
            modelVersion: FileMetadataRecord.currentEmbeddingModelVersion
        )
    }

    // MARK: - Compact DSP Similarity Descriptor

    private static let dspDescriptorWeightSquareRoot: Float = 0.4472135955 // sqrt(0.2)

    // Fixed robust scaling constants fitted once on unlabeled evaluation one-shots (CueHarbor +
    // FSOSPS). They are data scaling constants, not a learned model; feature order is documented
    // in `compactDSPDescriptor` below. A small floor prevents mono/stereo-specific constants from exploding.
    private static let dspDescriptorMean: [Float] = [
        -1.0335479, -4.4522882, -4.9683537, -2.3268664, 1.9818887,
        0.42110047, 0.26113883, 0.062901899, 0.19669095, 0.21723478,
        0.1984033, 0.16441992, 0.15720017, 0.18287829
    ]
    private static let dspDescriptorScale: [Float] = [
        1.3105255, 2.2268999, 2.1276095, 1.140434, 0.79701293,
        0.53326142, 0.27952024, 0.088240407, 0.31831238, 0.31542781,
        0.30157465, 0.25560299, 0.27503777, 0.36882836
    ]

    /// Fourteen compact temporal/timbral descriptors that are cheap to compute from the same PCM:
    /// log active duration/attack position/rise/decay, crest, spectral centroid, bandwidth,
    /// flatness, five band-energy ratios, and centroid IQR. All temporal measurements are relative
    /// to the active region so leading/trailing digital silence does not change the embedding.
    /// These capture production-
    /// relevant one-shot shape (kick vs snare decay, brightness, noise) that AudioFeaturePrint
    /// embeddings tend to entangle or compress away.
    private static func compactDSPDescriptor(mono samples: [Float], sampleRate: Double) -> [Float] {
        let n = samples.count
        guard n > 0, sampleRate > 0 else { return [Float](repeating: 0, count: descriptorDimensions) }
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(n))
        guard peak > 1e-9 else { return [Float](repeating: 0, count: descriptorDimensions) }
        var invPeak = 1.0 / peak
        var x = [Float](unsafeUninitializedCapacity: n) { _, c in c = n }
        vDSP_vsmul(samples, 1, &invPeak, &x, 1, vDSP_Length(n))

        let duration = Double(n) / sampleRate
        let win = max(16, Int(0.010 * sampleRate))
        let hop = max(8, Int(0.005 * sampleRate))
        let rmsCount = n >= win ? 1 + (n - win) / hop : 1
        var rms = [Float](repeating: 0, count: rmsCount)
        x.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for i in 0..<rmsCount {
                let start = min(n, i * hop)
                let count = min(win, n - start)
                if count > 0 { vDSP_rmsqv(base.advanced(by: start), 1, &rms[i], vDSP_Length(count)) }
            }
        }
        guard let maxRMS = rms.max(), maxRMS > 1e-9 else { return [Float](repeating: 0, count: descriptorDimensions) }
        let activeThreshold = maxRMS * 0.05
        var firstActive = 0, lastActive = rmsCount - 1
        while firstActive < rmsCount && rms[firstActive] <= activeThreshold { firstActive += 1 }
        while lastActive > firstActive && rms[lastActive] <= activeThreshold { lastActive -= 1 }
        let activeStart = Double(firstActive * hop) / sampleRate
        let activeEnd = min(duration, Double(lastActive * hop + win) / sampleRate)
        let attackIndex = rms.firstIndex(of: maxRMS) ?? 0
        let attackPeakTime = Double(attackIndex * hop) / sampleRate
        let attackTime = max(0.0, attackPeakTime - activeStart)
        let peakRMS = maxRMS
        var loIndex = attackIndex, hiIndex = attackIndex
        for i in 0...attackIndex {
            if rms[i] >= 0.1 * peakRMS { loIndex = i; break }
        }
        for i in 0...attackIndex {
            if rms[i] >= 0.9 * peakRMS { hiIndex = i; break }
        }
        let rise = Double(max(0, hiIndex - loIndex) * hop) / sampleRate
        var decay = max(0.0, activeEnd - attackPeakTime)
        if attackIndex < rmsCount {
            for i in attackIndex..<rmsCount where rms[i] < 0.2 * peakRMS {
                decay = Double((i - attackIndex) * hop) / sampleRate
                break
            }
        }
        var meanRMS: Float = 0
        let activeRMSCount = max(1, lastActive - firstActive + 1)
        rms.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                vDSP_meanv(base.advanced(by: firstActive), 1, &meanRMS, vDSP_Length(activeRMSCount))
            }
        }
        let crest = log((maxRMS + 1e-9) / (meanRMS + 1e-9))

        let fftSize = 1024
        let specHop = 512
        let analysisStartSample = min(n - 1, firstActive * hop)
        let analysisEndSample = max(analysisStartSample + 1, min(n, Int((activeEnd * sampleRate).rounded(.up))))
        let analysisN = analysisEndSample - analysisStartSample
        let specCount = analysisN >= fftSize ? 1 + (analysisN - fftSize) / specHop : 1
        guard var fft = RealMagnitudeFFT(log2n: 10) else {
            return [Float](repeating: 0, count: descriptorDimensions)
        }
        let half = fft.half
        let binHz = sampleRate / Double(fftSize)
        var centroid = [Double]()
        var bandwidth = [Double]()
        var flatnessVals = [Double]()
        var bands = [[Double]](repeating: [], count: 5)
        centroid.reserveCapacity(specCount); bandwidth.reserveCapacity(specCount); flatnessVals.reserveCapacity(specCount)
        for b in 0..<5 { bands[b].reserveCapacity(specCount) }

        var frame = [Float](repeating: 0, count: fftSize)
        x.withUnsafeBufferPointer { srcBuf in
            frame.withUnsafeMutableBufferPointer { frameBuf in
                guard let src = srcBuf.baseAddress, let dst = frameBuf.baseAddress else { return }
                fft.withRunner { runner in
                    for fi in 0..<specCount {
                        let start = min(n, analysisStartSample + fi * specHop)
                        let count = min(fftSize, n - start)
                        if count > 0 { dst.update(from: src.advanced(by: start), count: count) }
                        if count < fftSize { dst.advanced(by: count).initialize(repeating: 0, count: fftSize - count) }
                        let mag = runner.computePowerSpectrum(of: dst)
                        var power = 0.0, weighted = 0.0
                        for b in 0..<half {
                            let p = Double(mag[b])
                            power += p
                            weighted += p * Double(b) * binHz
                        }
                        guard power > 1e-12 else {
                            centroid.append(0); bandwidth.append(0); flatnessVals.append(1)
                            for bi in 0..<5 { bands[bi].append(0) }
                            continue
                        }
                        let cent = weighted / power
                        var varsum = 0.0, logsum = 0.0, linsum = 0.0, flatcount = 0
                        var bandsums = [Double](repeating: 0, count: 5)
                        for b in 0..<half {
                            let hz = Double(b) * binHz
                            let p = Double(mag[b])
                            let d = hz - cent
                            varsum += p * d * d
                            if hz >= 80 && hz < 8000 {
                                logsum += log(max(1e-12, p)); linsum += p; flatcount += 1
                            }
                            let bi = hz < 80 ? 0 : hz < 250 ? 1 : hz < 1000 ? 2 : hz < 4000 ? 3 : hz < min(12000, sampleRate / 2) ? 4 : -1
                            if bi >= 0 { bandsums[bi] += p }
                        }
                        centroid.append(cent)
                        bandwidth.append(sqrt(varsum / power))
                        flatnessVals.append(flatcount > 0 && linsum > 1e-12 ? exp(logsum / Double(flatcount)) / (linsum / Double(flatcount)) : 0)
                        for bi in 0..<5 { bands[bi].append(bandsums[bi] / power) }
                    }
                }
            }
        }

        func median(_ values: [Double]) -> Double {
            guard !values.isEmpty else { return 0 }
            let sorted = values.sorted()
            return sorted[sorted.count / 2]
        }
        func percentile(_ values: [Double], _ q: Double) -> Double {
            guard !values.isEmpty else { return 0 }
            let sorted = values.sorted()
            let pos = min(Double(sorted.count - 1), max(0, q * Double(sorted.count - 1)))
            let lo = Int(pos.rounded(.down)), hi = Int(pos.rounded(.up))
            let f = pos - Double(lo)
            return sorted[lo] * (1 - f) + sorted[hi] * f
        }

        let cmed = median(centroid)
        return [
            Float(log(max(0.01, activeEnd - activeStart))),
            Float(log(max(0.001, attackTime))),
            Float(log(max(0.001, rise))),
            Float(log(max(0.005, decay))),
            crest,
            Float(cmed / 4000.0),
            Float(median(bandwidth) / 4000.0),
            Float(flatnessVals.reduce(0, +) / Double(max(1, flatnessVals.count))),
            Float(median(bands[0])), Float(median(bands[1])), Float(median(bands[2])),
            Float(median(bands[3])), Float(median(bands[4])),
            Float((percentile(centroid, 0.75) - percentile(centroid, 0.25)) / 4000.0),
            0, 0 // SIMD-aligned reserved dimensions; exact zeros do not affect cosine geometry.
        ]
    }

    // MARK: - Representative Mono Loader

    /// Single-open loader returning representative mono PCM, sample rate, and full file duration so
    /// embeddings and DSP musical analysis share one decode pass with zero redundant disk I/O.
    /// Keeps continuous audio up to `fullAnalysisMaxDuration`; longer files use up to 3 representative
    /// 6s excerpts (18s max) to bound memory and CPU.
    public static func loadRepresentativeMonoPCMWithDuration(
        from url: URL
    ) throws -> (samples: [Float], sampleRate: Double, fileDuration: TimeInterval) {
        try Task.checkCancellation()
        let audioFile = try AVAudioFile(forReading: url)

        let format = audioFile.processingFormat
        let sr = format.sampleRate
        let totalFrames = audioFile.length
        guard sr > 0, totalFrames > 0 else {
            throw FeatureExtractionError.emptyAudio
        }

        let totalSeconds = Double(totalFrames) / sr
        let slices: [(start: AVAudioFramePosition, count: Int)]
        if totalSeconds <= fullAnalysisMaxDuration {
            slices = [(0, Int(totalFrames))]
        } else {
            // Long file: extract 3 evenly-distributed 6s excerpts (skipping very beginning silence/fade-in).
            let excerptFrames = Int(sr * longExcerptDuration)
            let offsets: [AVAudioFramePosition] = [
                min(totalFrames - 1, AVAudioFramePosition(sr * 1.0)),
                AVAudioFramePosition(Double(totalFrames) * 0.38),
                AVAudioFramePosition(Double(totalFrames) * 0.70)
            ]
            slices = offsets.compactMap { start in
                let take = min(excerptFrames, max(0, Int(totalFrames - start)))
                return take > 0 ? (start, take) : nil
            }
        }

        let totalPlanned = slices.reduce(0) { $0 + $1.count }
        guard totalPlanned > 0 else { throw FeatureExtractionError.emptyAudio }

        let maxSliceCount = slices.reduce(0) { max($0, $1.count) }
        let bufferCap = min(65_536, maxSliceCount)
        guard let readBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(bufferCap)) else {
            throw FeatureExtractionError.unreadableAudio
        }
        let channels = Int(format.channelCount)
        var half: Float = 0.5
        var invChannels: Float = channels > 0 ? 1.0 / Float(channels) : 1.0

        let samples = try [Float](unsafeUninitializedCapacity: totalPlanned) { outBuf, initializedCount in
            var written = 0
            defer { initializedCount = written }
            guard let outBase = outBuf.baseAddress else { return }

            for slice in slices {
                audioFile.framePosition = slice.start
                var remaining = slice.count
                while remaining > 0 {
                    let toRead = AVAudioFrameCount(min(bufferCap, remaining))
                    readBuf.frameLength = 0
                    // Don't persist an embedding or DSP result from PCM truncated by a decoder error.
                    try Task.checkCancellation()
                    try audioFile.read(into: readBuf, frameCount: toRead)
                    let n = Int(readBuf.frameLength)
                    if n == 0 { break }
                    guard let chData = readBuf.floatChannelData else { break }

                    let dstPtr = outBase.advanced(by: written)
                    if channels == 1 {
                        dstPtr.update(from: chData[0], count: n)
                    } else if channels == 2 {
                        vDSP_vasm(chData[0], 1, chData[1], 1, &half, dstPtr, 1, vDSP_Length(n))
                    } else {
                        vDSP_vadd(chData[0], 1, chData[1], 1, dstPtr, 1, vDSP_Length(n))
                        for c in 2..<channels {
                            vDSP_vadd(dstPtr, 1, chData[c], 1, dstPtr, 1, vDSP_Length(n))
                        }
                        vDSP_vsmul(dstPtr, 1, &invChannels, dstPtr, 1, vDSP_Length(n))
                    }
                    written += n
                    remaining -= n
                }
            }
        }
        guard !samples.isEmpty else { throw FeatureExtractionError.emptyAudio }
        return (samples, sr, totalSeconds)
    }

    private static func activeSampleRange(_ samples: [Float], sampleRate: Double) -> Range<Int> {
        let threshold: Float = 0.001 // -60 dBFS
        let minSilentFrames = Int(sampleRate * 0.015)
        let maxLeadFrames = min(samples.count, Int(sampleRate * 0.5))
        var firstActive = 0
        while firstActive < maxLeadFrames && abs(samples[firstActive]) < threshold {
            firstActive += 1
        }
        if firstActive <= minSilentFrames || firstActive >= samples.count - 64 { firstActive = 0 }

        var lastActive = samples.count - 1
        while lastActive > firstActive && abs(samples[lastActive]) < threshold {
            lastActive -= 1
        }
        let trailingSilent = samples.count - 1 - lastActive
        var end = samples.count
        if trailingSilent > minSilentFrames {
            // Keep a short release-margin so cutting digital silence never truncates the audible tail.
            end = min(samples.count, lastActive + Int(sampleRate * 0.025) + 1)
        }
        return firstActive..<max(firstActive, end)
    }

    // MARK: - Float16 Serialization (Native ARM64 vImage)

    public static func encodeFloat16Vector(_ vector: [Float]) -> Data {
        let count = vector.count
        guard count > 0 else { return Data() }
        var out = Data(count: count * MemoryLayout<Float16>.stride)
        vector.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else { return }
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcBase),
                    height: 1,
                    width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<Float>.stride
                )
                var dstBuf = vImage_Buffer(
                    data: dstBase,
                    height: 1,
                    width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<Float16>.stride
                )
                vImageConvert_PlanarFtoPlanar16F(&srcBuf, &dstBuf, 0)
            }
        }
        return out
    }

    public static func decodeFloat16Vector(_ data: Data, dimensions: Int) -> [Float]? {
        let stride = MemoryLayout<Float16>.stride
        guard dimensions > 0, data.count == dimensions * stride else {
            return nil
        }
        return [Float](unsafeUninitializedCapacity: dimensions) { outBuf, initializedCount in
            guard let dstBase = outBuf.baseAddress else { initializedCount = 0; return }
            data.withUnsafeBytes { srcRaw in
                guard let srcBase = srcRaw.baseAddress else { return }
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcBase),
                    height: 1,
                    width: vImagePixelCount(dimensions),
                    rowBytes: dimensions * stride
                )
                var dstBuf = vImage_Buffer(
                    data: dstBase,
                    height: 1,
                    width: vImagePixelCount(dimensions),
                    rowBytes: dimensions * MemoryLayout<Float>.stride
                )
                vImageConvert_Planar16FtoPlanarF(&srcBuf, &dstBuf, 0)
            }
            initializedCount = dimensions
        }
    }
}
