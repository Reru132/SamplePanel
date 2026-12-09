import Foundation
import AVFAudio
import Accelerate

public struct WaveformData: Equatable, Sendable {
    public let peaks: [Float]
    public let duration: TimeInterval

    public init(peaks: [Float], duration: TimeInterval) {
        self.peaks = peaks
        self.duration = duration
    }
}

public struct FileCacheKey: Hashable, Sendable {
    public let path: String
    public let fileSize: Int64
    public let mtime: TimeInterval

    public init(path: String, fileSize: Int64, mtime: TimeInterval) {
        self.path = path
        self.fileSize = fileSize
        self.mtime = mtime
    }
}

/// Fast Accelerate (`vDSP`) waveform peak generator with bounded LRU caching.
public final class WaveformGenerator: @unchecked Sendable {
    private struct CacheKey: Hashable {
        let file: FileCacheKey
        let bins: Int
    }
    private let cache: LRUCache<CacheKey, WaveformData>

    public init(maxCachedWaveforms: Int = 512) {
        self.cache = LRUCache(maxTotalCost: maxCachedWaveforms * 2048, maxCount: maxCachedWaveforms)
    }

    public func cachedWaveform(for key: FileCacheKey, binCount: Int = 240) -> WaveformData? {
        cache.value(forKey: CacheKey(file: key, bins: max(16, binCount)))
    }

    @inline(__always)
    private static func magnitude(_ samples: UnsafePointer<Float>, _ count: Int) -> Float {
        var result: Float = 0
        vDSP_maxmgv(samples, 1, &result, vDSP_Length(count))
        return result
    }

    @inline(__always)
    private static func accumulateBins(
        peaks: inout [Float], chunkLen: Int, globalFrame: Int64, totalFrames: Int64,
        magnitude: (_ offset: Int, _ count: Int) -> Float
    ) {
        let bins = peaks.count
        let startBin = min(bins - 1, Int(Double(globalFrame) * Double(bins) / Double(totalFrames)))
        let endBin = min(bins - 1, Int(Double(globalFrame + Int64(chunkLen)) * Double(bins) / Double(totalFrames)))
        let (width, remainder) = totalFrames.quotientAndRemainder(dividingBy: Int64(bins))
        func edge(_ index: Int) -> Int64 {
            Int64(index) * width + Int64(index) * remainder / Int64(bins)
        }
        for b in startBin...endBin {
            let binStart = edge(b)
            let binEnd = min(totalFrames, max(binStart + 1, edge(b + 1)))
            let localStart = max(0, Int(binStart - globalFrame))
            let localEnd = min(chunkLen, Int(binEnd - globalFrame))
            let len = localEnd - localStart
            if len > 0 {
                peaks[b] = min(1, max(peaks[b], magnitude(localStart, len)))
            }
        }
    }

    /// Computes waveform peaks directly across `StreamableStereoAudio` chunks without flattening/copying sample buffers.
    public func compute(
        from streamAudio: StreamableStereoAudio,
        duration: TimeInterval,
        binCount: Int = 240,
        cacheKey: FileCacheKey? = nil
    ) -> WaveformData {
        let snap = streamAudio.chunkSnapshot()
        let totalFrames = Int64(snap.totalFrames)
        let bins = max(16, binCount)
        guard totalFrames > 0 else {
            return WaveformData(peaks: Array(repeating: 0, count: bins), duration: duration)
        }

        var peaks = [Float](repeating: 0, count: bins)
        var globalFrame: Int64 = 0
        let chunkCount = min(snap.leftChunks.count, snap.rightChunks.count)

        for idx in 0..<chunkCount {
            let lChunk = snap.leftChunks[idx]
            let rChunk = snap.rightChunks[idx]
            let chunkLen = min(lChunk.count, rChunk.count)
            guard chunkLen > 0 else { continue }
            lChunk.withUnsafeBufferPointer { lBuf in
                rChunk.withUnsafeBufferPointer { rBuf in
                    guard let lPtr = lBuf.baseAddress, let rPtr = rBuf.baseAddress else { return }
                    Self.accumulateBins(peaks: &peaks, chunkLen: chunkLen, globalFrame: globalFrame, totalFrames: totalFrames) { offset, count in
                        max(Self.magnitude(lPtr + offset, count), Self.magnitude(rPtr + offset, count))
                    }
                }
            }
            globalFrame += Int64(chunkLen)
        }

        let result = WaveformData(peaks: peaks, duration: duration)
        if let cacheKey {
            store(result, for: cacheKey)
        }
        return result
    }

    func store(_ waveform: WaveformData, for key: FileCacheKey) {
        cache.setValue(waveform, forKey: CacheKey(file: key, bins: waveform.peaks.count),
                       cost: waveform.peaks.count * MemoryLayout<Float>.stride)
    }

    /// Exact source overview. A single forward decode visits each frame, including peaks between
    /// former sparse samples, without seeking compressed streams or storing the decoded file.
    public func generateWaveform(
        for url: URL,
        cacheKey: FileCacheKey,
        binCount: Int = 240,
        isCancelled: () -> Bool = { false }
    ) -> WaveformData? {
        guard !isCancelled() else { return nil }
        let bins = max(16, binCount)
        if let cached = cachedWaveform(for: cacheKey, binCount: bins) { return cached }
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false) else { return nil }
        let format = file.processingFormat
        let totalFrames = file.length
        let channels = Int(format.channelCount)
        guard format.sampleRate > 0, totalFrames > 0, channels > 0 else { return nil }

        let capacity = AVAudioFrameCount(min(totalFrames, 16_384))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var peaks = [Float](repeating: 0, count: bins)
        var framesRead: Int64 = 0
        while framesRead < totalFrames {
            if isCancelled() { return nil }
            let toRead = AVAudioFrameCount(min(Int64(capacity), totalFrames - framesRead))
            do { try file.read(into: buffer, frameCount: toRead) } catch { return nil }
            let count = Int(buffer.frameLength)
            guard count > 0, let samples = buffer.floatChannelData else { return nil }
            Self.accumulateBins(peaks: &peaks, chunkLen: count, globalFrame: framesRead, totalFrames: totalFrames) { offset, length in
                var peak: Float = 0
                for channel in 0..<channels { peak = max(peak, Self.magnitude(samples[channel] + offset, length)) }
                return peak
            }
            framesRead += Int64(count)
        }
        guard !isCancelled() else { return nil }
        let result = WaveformData(peaks: peaks, duration: Double(totalFrames) / format.sampleRate)
        store(result, for: cacheKey)
        return result
    }
}
