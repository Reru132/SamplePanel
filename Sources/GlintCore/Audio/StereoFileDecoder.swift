import AVFAudio
import AudioToolbox
import Foundation

/// A single sequential Core Audio decode/resample/downmix session backed by `ExtAudioFile`.
/// Decodes stereo preview PCM into a reusable buffer or directly into the time-pitch unit.
final class StereoFileDecoder {
    enum DecodeError: Error { case invalidFormat, io(OSStatus) }

    let metadata: AudioMetadata
    let sampleRate: Double
    private let file: ExtAudioFileRef
    private let buffer: AVAudioPCMBuffer

    init(url: URL, sampleRate: Double, maxReadFrames: Int = 8192) throws {
        var handle: ExtAudioFileRef?
        try Self.check(ExtAudioFileOpenURL(url as CFURL, &handle))
        guard let handle else { throw DecodeError.invalidFormat }
        do {
            var source = AudioStreamBasicDescription()
            var bytes = UInt32(MemoryLayout.size(ofValue: source))
            try Self.check(ExtAudioFileGetProperty(handle, kExtAudioFileProperty_FileDataFormat, &bytes, &source))
            var length: Int64 = 0
            bytes = UInt32(MemoryLayout.size(ofValue: length))
            try Self.check(ExtAudioFileGetProperty(handle, kExtAudioFileProperty_FileLengthFrames, &bytes, &length))
            guard source.mSampleRate.isFinite, source.mSampleRate > 0, source.mChannelsPerFrame > 0, length > 0 else {
                throw DecodeError.invalidFormat
            }
            guard sampleRate.isFinite, sampleRate > 0 else { throw DecodeError.invalidFormat }

            let duration = Double(length) / source.mSampleRate
            let estimatedOutFrames = duration * sampleRate
            guard estimatedOutFrames < Double(Int.max) else { throw DecodeError.invalidFormat }

            guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
                throw DecodeError.invalidFormat
            }
            let clampedCapacity = max(1, min(maxReadFrames, Int(ceil(estimatedOutFrames)) + 16))
            guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(clampedCapacity)) else {
                throw DecodeError.invalidFormat
            }

            var client = format.streamDescription.pointee
            try Self.check(ExtAudioFileSetProperty(handle, kExtAudioFileProperty_ClientDataFormat,
                                                   UInt32(MemoryLayout.size(ofValue: client)), &client))

            self.file = handle
            self.buffer = pcmBuffer
            self.sampleRate = sampleRate
            self.metadata = AudioMetadata(
                duration: duration,
                sampleRate: source.mSampleRate,
                channelCount: Int(source.mChannelsPerFrame),
                bitDepth: source.mBitsPerChannel > 0 ? Int(source.mBitsPerChannel) : nil,
                formatLabel: url.pathExtension.uppercased()
            )
        } catch {
            ExtAudioFileDispose(handle)
            throw error
        }
    }

    deinit { ExtAudioFileDispose(file) }

    /// Returns a temporary buffer valid until the next read. Zero frames means actual EOF, not a short read.
    func read(upTo frames: Int) throws -> AVAudioPCMBuffer {
        var count = min(AVAudioFrameCount(frames), buffer.frameCapacity)
        buffer.frameLength = count
        try Self.check(ExtAudioFileRead(file, &count, buffer.mutableAudioBufferList))
        buffer.frameLength = count
        return buffer
    }

    /// Zero-copy pull directly into an AudioUnit's non-interleaved Float32 `AudioBufferList` at `offset` frames.
    func readDirect(frames: Int, atFrameOffset offset: Int, into dstABL: UnsafeMutableAudioBufferListPointer, scratchABL: UnsafeMutableAudioBufferListPointer) throws -> Int {
        guard frames > 0 else { return 0 }
        let byteOffset = offset * MemoryLayout<Float>.size
        let bytes = UInt32(frames * MemoryLayout<Float>.size)
        for c in 0..<2 {
            guard let base = dstABL[c].mData else { throw DecodeError.invalidFormat }
            scratchABL[c] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: base.advanced(by: byteOffset))
        }
        var count = UInt32(frames)
        try Self.check(ExtAudioFileRead(file, &count, scratchABL.unsafeMutablePointer))
        return Int(count)
    }

    /// The native-rate path can seek exactly without decoding the skipped prefix. At other rates,
    /// sequential skipping preserves converter phase (including reproducible loop boundaries).
    func seekNative(to frame: Int) throws {
        precondition(metadata.sampleRate == sampleRate)
        try Self.check(ExtAudioFileSeek(file, Int64(frame)))
    }

    private static func check(_ status: OSStatus) throws {
        if status != noErr { throw DecodeError.io(status) }
    }
}
