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
/// - Files longer than `20s` sample up to 3 representative 6s excerpts (start/middle/late) for bounded latency.
/// - Float16 quantization reduces SQLite/RAM footprint by 50% (1,024 B/file) with <0.0001 cosine error.
public enum AudioFeatureExtractor {
    public static let windowDuration: TimeInterval = 0.5
    public static let overlapFactor: Double = 0.5
    public static let minPaddedDuration: TimeInterval = 0.55
    public static let fullAnalysisMaxDuration: TimeInterval = 20.0
    public static let longExcerptDuration: TimeInterval = 6.0
    public static let expectedDimensions: Int = 512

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
            let dim = AudioFeatureExtractor.expectedDimensions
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
                    var weight = max(0.02, rms)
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

    /// Extracts an L2-normalized 512-dim acoustic feature embedding from `url`.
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

        let trimStart = leadingSilenceOffset(rawSamples, sampleRate: sampleRate)
        let activeCount = rawSamples.count - trimStart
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
        rawSamples.withUnsafeBufferPointer { srcBuf in
            guard let srcBase = srcBuf.baseAddress?.advanced(by: trimStart) else { return }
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
        let dim = expectedDimensions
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

        let float16Data = encodeFloat16Vector(pooled)
        return ExtractedAudioEmbedding(
            vectorFloat32: pooled,
            vectorFloat16Data: float16Data,
            dimensions: dim,
            windowCount: extracted.windowCount,
            modelVersion: FileMetadataRecord.currentEmbeddingModelVersion
        )
    }

    // MARK: - Representative Mono Loader

    /// Single-open loader returning representative mono PCM, sample rate, and full file duration so
    /// embeddings and DSP musical analysis share one decode pass with zero redundant disk I/O.
    /// Caps long audio files (> 20s) to up to 3 representative 6s excerpts (18s max) to bound memory & CPU.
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
            // Long file (> 20s): extract 3 evenly-distributed 6s excerpts (skipping very beginning silence/fade-in).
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

    private static func leadingSilenceOffset(_ samples: [Float], sampleRate: Double) -> Int {
        let threshold: Float = 0.001 // -60 dBFS
        let minSkipFrames = Int(sampleRate * 0.015) // only trim if > 15ms of pure silence
        let maxSkipFrames = min(samples.count, Int(sampleRate * 0.5))
        var firstActive = 0
        while firstActive < maxSkipFrames && abs(samples[firstActive]) < threshold {
            firstActive += 1
        }
        if firstActive > minSkipFrames && firstActive < samples.count - 64 {
            return firstActive
        }
        return 0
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

    /// Embeddings admitted to the similarity cache are unit vectors before binary16 quantization.
    /// The 1% tolerance is deliberately far above the observed/quantization error while rejecting
    /// unscaled vectors for which the screening error bound would not apply.
    static func isQuantizedUnitNormVector(_ data: Data, dimensions: Int) -> Bool {
        guard dimensions == expectedDimensions, let vector = decodeFloat16Vector(data, dimensions: dimensions) else { return false }
        var sumSq: Float = 0
        vDSP_svesq(vector, 1, &sumSq, vDSP_Length(vector.count))
        guard sumSq.isFinite else { return false }
        let norm = sqrt(sumSq)
        return norm >= 0.99 && norm <= 1.01
    }
}
