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
    private let cache: LRUCache<FileCacheKey, WaveformData>

    public init(maxCachedWaveforms: Int = 512) {
        self.cache = LRUCache(maxTotalCost: maxCachedWaveforms * 2048, maxCount: maxCachedWaveforms)
    }

    public func cachedWaveform(for key: FileCacheKey) -> WaveformData? {
        cache.value(forKey: key)
    }

    @inline(__always)
    private static func accumulateBins(
        peaks: inout [Float],
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>?,
        chunkLen: Int,
        globalFrame: Int64,
        totalFrames: Int64,
        framesPerBin: Double
    ) {
        let bins = peaks.count
        let startBin = min(bins - 1, Int(Double(globalFrame) / framesPerBin))
        let endBin = min(bins - 1, Int(Double(globalFrame + Int64(chunkLen)) / framesPerBin))
        for b in startBin...endBin {
            let binStart = Int64(Double(b) * framesPerBin)
            let binEnd = min(totalFrames, max(binStart + 1, Int64(Double(b + 1) * framesPerBin)))
            let localStart = max(0, Int(binStart - globalFrame))
            let localEnd = min(chunkLen, Int(binEnd - globalFrame))
            let len = localEnd - localStart
            if len <= 0 { continue }
            var maxL: Float = 0
            vDSP_maxmgv(left.advanced(by: localStart), 1, &maxL, vDSP_Length(len))
            var binPeak = max(peaks[b], maxL)
            if let right {
                var maxR: Float = 0
                vDSP_maxmgv(right.advanced(by: localStart), 1, &maxR, vDSP_Length(len))
                if maxR > binPeak { binPeak = maxR }
            }
            peaks[b] = min(1.0, binPeak)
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
        let framesPerBin = Double(totalFrames) / Double(bins)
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
                    Self.accumulateBins(
                        peaks: &peaks, left: lPtr, right: rPtr, chunkLen: chunkLen,
                        globalFrame: globalFrame, totalFrames: totalFrames, framesPerBin: framesPerBin
                    )
                }
            }
            globalFrame += Int64(chunkLen)
        }

        let result = WaveformData(peaks: peaks, duration: duration)
        if let cacheKey {
            cache.setValue(result, forKey: cacheKey, cost: peaks.count * MemoryLayout<Float>.stride)
        }
        return result
    }

    /// Generates a fast overview waveform directly from an audio file without loading huge files into RAM.
    public func generateWaveform(
        for url: URL,
        cacheKey: FileCacheKey,
        binCount: Int = 240,
        isCancelled: () -> Bool = { false }
    ) -> WaveformData? {
        if let cached = cache.value(forKey: cacheKey) { return cached }
        guard let audioFile = try? AVAudioFile(forReading: url) else { return nil }

        let format = audioFile.processingFormat
        let sampleRate = format.sampleRate
        let totalFrames = audioFile.length
        guard sampleRate > 0, totalFrames > 0 else {
            return WaveformData(peaks: Array(repeating: 0, count: binCount), duration: 0)
        }

        let duration = Double(totalFrames) / sampleRate
        let bins = max(16, binCount)
        var peaks = [Float](repeating: 0, count: bins)
        let channels = Int(format.channelCount)
        let sequentialThreshold = AVAudioFramePosition(sampleRate * 20.0)

        if totalFrames <= sequentialThreshold {
            let chunkCapacity: AVAudioFrameCount = 16384
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkCapacity) else { return nil }
            var framesRead: AVAudioFramePosition = 0
            let framesPerBin = Double(totalFrames) / Double(bins)

            while framesRead < totalFrames {
                if isCancelled() { return nil }
                let toRead = AVAudioFrameCount(min(AVAudioFramePosition(chunkCapacity), totalFrames - framesRead))
                buffer.frameLength = 0
                do { try audioFile.read(into: buffer, frameCount: toRead) } catch { break }
                let actual = Int(buffer.frameLength)
                if actual == 0 { break }
                if let chData = buffer.floatChannelData, channels > 0 {
                    Self.accumulateBins(
                        peaks: &peaks, left: chData[0], right: channels >= 2 ? chData[1] : nil,
                        chunkLen: actual, globalFrame: framesRead, totalFrames: totalFrames, framesPerBin: framesPerBin
                    )
                }
                framesRead += AVAudioFramePosition(actual)
            }
        } else {
            let sampleSlice: AVAudioFrameCount = 2048
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: sampleSlice) else { return nil }
            let stride = Double(totalFrames) / Double(bins)

            for b in 0..<bins {
                if isCancelled() { return nil }
                let pos = min(totalFrames - 1, AVAudioFramePosition(Double(b) * stride))
                let toRead = AVAudioFrameCount(min(AVAudioFramePosition(sampleSlice), totalFrames - pos))
                audioFile.framePosition = pos
                buffer.frameLength = 0
                do { try audioFile.read(into: buffer, frameCount: toRead) } catch { continue }
                let actual = Int(buffer.frameLength)
                guard actual > 0, let chData = buffer.floatChannelData, channels > 0 else { continue }
                var maxL: Float = 0
                vDSP_maxmgv(chData[0], 1, &maxL, vDSP_Length(actual))
                var binPeak = maxL
                if channels >= 2 {
                    var maxR: Float = 0
                    vDSP_maxmgv(chData[1], 1, &maxR, vDSP_Length(actual))
                    if maxR > binPeak { binPeak = maxR }
                }
                peaks[b] = min(1.0, binPeak)
            }
        }

        let result = WaveformData(peaks: peaks, duration: duration)
        cache.setValue(result, forKey: cacheKey, cost: peaks.count * MemoryLayout<Float>.stride)
        return result
    }
}
