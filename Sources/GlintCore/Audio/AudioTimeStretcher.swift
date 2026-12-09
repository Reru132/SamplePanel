import Foundation
import AudioToolbox
import Accelerate
import Synchronization

enum AudioTimeStretchError: Error, LocalizedError {
    case componentUnavailable
    case audioUnitSetupFailed(OSStatus)
    case invalidParameters
    case cancelled

    var errorDescription: String? {
        switch self {
        case .componentUnavailable:
            return "Apple AUNewTimePitch audio unit is unavailable."
        case .audioUnitSetupFailed(let status):
            return "Time-stretch engine initialization failed (OSStatus \(status))."
        case .invalidParameters:
            return "Invalid time-stretch rate or audio format."
        case .cancelled:
            return "Time-stretch operation was cancelled."
        }
    }
}

/// Pitch-preserving stereo audition via Apple's `AUNewTimePitch` in offline render mode.
/// Streams from cached PCM chunks or directly from `StereoFileDecoder`, with per-slice peak protection.
enum AudioTimeStretcher {
    private static let smoothness: Float32 = 8.0
    private static let renderSliceFrames: Int = 1024

    private static let didWarmUpComponent = Atomic<Bool>(false)
    private static nonisolated(unsafe) let cachedTimePitchComponent: AudioComponent? = {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_FormatConverter,
            componentSubType: kAudioUnitSubType_NewTimePitch,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        return AudioComponentFindNext(nil, &desc)
    }()

    /// One-time lightweight async pre-warm of `AUNewTimePitch` avoiding the ~30 ms cold AudioComponent lookup.
    static func warmUp() {
        guard !didWarmUpComponent.exchange(true, ordering: .acquiringAndReleasing) else { return }
        DispatchQueue.global(qos: .utility).async {
            if let unit = try? makeConfiguredUnit(sampleRate: 48_000, rate: 1.0) {
                AudioUnitUninitialize(unit)
                AudioComponentInstanceDispose(unit)
            }
        }
    }

    /// Streams pitch-preserving stretched stereo audio directly from `StreamableStereoAudio` chunks without flattening.
    static func streamStretchedStereo(
        from streamAudio: StreamableStereoAudio,
        rate: Double,
        firstChunkSeconds: Double = 0.5,
        streamChunkSeconds: Double = 1.0,
        isCancelled: () -> Bool = { false },
        onChunk: ([Float], [Float], Bool) throws -> Void
    ) throws {
        let snap = streamAudio.chunkSnapshot()
        let srcFrames = snap.totalFrames
        let sampleRate = streamAudio.sampleRate
        guard srcFrames > 0, sampleRate > 0, rate.isFinite, (0.25...4.0).contains(rate) else {
            throw AudioTimeStretchError.invalidParameters
        }
        let source = StretchSource.chunks(left: snap.leftChunks, right: snap.rightChunks, totalFrames: srcFrames)
        try runStereoStreamingSession(
            source: source, sampleRate: sampleRate, rate: rate,
            targetOutFrames: max(1, Int((Double(srcFrames) / rate).rounded())),
            firstChunkSeconds: firstChunkSeconds, streamChunkSeconds: streamChunkSeconds,
            isCancelled: isCancelled, onChunk: onChunk
        )
    }

    /// Streams from one continuous Core Audio decode session, directly into the time-pitch unit.
    static func streamStretchedStereo(
        decoder: StereoFileDecoder,
        rate: Double,
        firstChunkSeconds: Double = 0.5,
        streamChunkSeconds: Double = 1.0,
        isCancelled: () -> Bool = { false },
        onChunk: ([Float], [Float], Bool) throws -> Void
    ) throws {
        guard rate.isFinite, (0.25...4.0).contains(rate) else { throw AudioTimeStretchError.invalidParameters }
        if isCancelled() { throw AudioTimeStretchError.cancelled }
        let source = StretchSource.file(decoder)
        try runStereoStreamingSession(
            source: source, sampleRate: decoder.sampleRate, rate: rate,
            targetOutFrames: max(1, Int((decoder.metadata.duration * decoder.sampleRate / rate).rounded())),
            firstChunkSeconds: firstChunkSeconds, streamChunkSeconds: streamChunkSeconds,
            isCancelled: isCancelled, onChunk: onChunk
        )
    }

    // MARK: - AU Setup & Render Kernel

    private static func makeConfiguredUnit(sampleRate: Double, rate: Double) throws -> AudioUnit {
        guard let comp = cachedTimePitchComponent else { throw AudioTimeStretchError.componentUnavailable }
        var unitOpt: AudioUnit?
        let openStatus = AudioComponentInstanceNew(comp, &unitOpt)
        guard openStatus == noErr, let unit = unitOpt else {
            throw AudioTimeStretchError.audioUnitSetupFailed(openStatus)
        }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let s1 = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &asbd, asbdSize)
        let s2 = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &asbd, asbdSize)
        var maxFrames: UInt32 = 4096
        let s3 = AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, UInt32(MemoryLayout<UInt32>.size))
        var offline: UInt32 = 1
        let s4 = AudioUnitSetProperty(unit, kAudioUnitProperty_OfflineRender, kAudioUnitScope_Global, 0, &offline, UInt32(MemoryLayout<UInt32>.size))

        guard s1 == noErr && s2 == noErr && s3 == noErr && s4 == noErr else {
            AudioComponentInstanceDispose(unit)
            throw AudioTimeStretchError.audioUnitSetupFailed(s1 != noErr ? s1 : (s2 != noErr ? s2 : (s3 != noErr ? s3 : s4)))
        }

        AudioUnitSetParameter(unit, kNewTimePitchParam_Rate, kAudioUnitScope_Global, 0, Float32(rate), 0)
        AudioUnitSetParameter(unit, kNewTimePitchParam_Pitch, kAudioUnitScope_Global, 0, 0.0, 0)
        AudioUnitSetParameter(unit, kNewTimePitchParam_Smoothness, kAudioUnitScope_Global, 0, smoothness, 0)
        AudioUnitSetParameter(unit, kNewTimePitchParam_EnableSpectralCoherence, kAudioUnitScope_Global, 0, 1.0, 0)
        AudioUnitSetParameter(unit, kNewTimePitchParam_EnableTransientPreservation, kAudioUnitScope_Global, 0, 1.0, 0)
        return unit
    }

    private static func initialize(_ unit: AudioUnit, source: StretchSource) throws {
        var cb = AURenderCallbackStruct(inputProc: stretchInputCallback, inputProcRefCon: Unmanaged.passUnretained(source).toOpaque())
        let status = AudioUnitSetProperty(
            unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
            &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard status == noErr else { throw AudioTimeStretchError.audioUnitSetupFailed(status) }
        let initialized = AudioUnitInitialize(unit)
        guard initialized == noErr else { throw AudioTimeStretchError.audioUnitSetupFailed(initialized) }
    }

    private static func dispose(_ unit: AudioUnit, keepingAlive source: AnyObject) {
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        withExtendedLifetime(source) {}
    }

    @inline(__always)
    private static func renderSlice(
        unit: AudioUnit,
        abl: UnsafeMutableAudioBufferListPointer,
        count: Int,
        sampleTime: Double,
        time: inout AudioTimeStamp,
        dstL: UnsafeMutablePointer<Float>,
        dstR: UnsafeMutablePointer<Float>,
        source: StretchSource
    ) throws {
        let bytes = UInt32(count * MemoryLayout<Float>.size)
        abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: dstL)
        abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: dstR)
        var flags = AudioUnitRenderActionFlags()
        time.mSampleTime = sampleTime
        let status = AudioUnitRender(unit, &flags, &time, 0, UInt32(count), abl.unsafeMutablePointer)
        if let error = source.readError { throw error }
        guard status == noErr else { throw AudioTimeStretchError.audioUnitSetupFailed(status) }

        // L1-hot per-slice soft-knee peak guard (bit-identical to full-buffer pass, zero extra DRAM traffic).
        applyGentlePeakGuard(dstL, count: count)
        applyGentlePeakGuard(dstR, count: count)
    }

    private static func runStereoStreamingSession(
        source: StretchSource,
        sampleRate: Double,
        rate: Double,
        targetOutFrames: Int,
        firstChunkSeconds: Double,
        streamChunkSeconds: Double,
        isCancelled: () -> Bool,
        onChunk: ([Float], [Float], Bool) throws -> Void
    ) throws {
        let unit = try makeConfiguredUnit(sampleRate: sampleRate, rate: rate)
        defer { dispose(unit, keepingAlive: source) }
        try initialize(unit, source: source)

        let firstThreshold = max(renderSliceFrames, Int((sampleRate * firstChunkSeconds).rounded()))
        let nextThreshold = max(renderSliceFrames * 4, Int((sampleRate * streamChunkSeconds).rounded()))
        let ablMem = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(ablMem.unsafeMutablePointer) }

        var produced = 0
        var sentFirst = false
        var timeStamp = AudioTimeStamp()
        timeStamp.mFlags = .sampleTimeValid

        while produced < targetOutFrames {
            if isCancelled() { throw AudioTimeStretchError.cancelled }
            let flushGoal = sentFirst ? nextThreshold : firstThreshold
            let roundedGoal = ((flushGoal + renderSliceFrames - 1) / renderSliceFrames) * renderSliceFrames
            let chunkFrames = min(targetOutFrames - produced, roundedGoal)

            var chunkL = [Float](unsafeUninitializedCapacity: chunkFrames) { _, count in count = chunkFrames }
            var chunkR = [Float](unsafeUninitializedCapacity: chunkFrames) { _, count in count = chunkFrames }

            try chunkL.withUnsafeMutableBufferPointer { lBuf in
                try chunkR.withUnsafeMutableBufferPointer { rBuf in
                    guard let lBase = lBuf.baseAddress, let rBase = rBuf.baseAddress else { return }
                    var offset = 0
                    while offset < chunkFrames {
                        if isCancelled() { throw AudioTimeStretchError.cancelled }
                        let want = min(renderSliceFrames, chunkFrames - offset)
                        try renderSlice(
                            unit: unit, abl: ablMem, count: want,
                            sampleTime: Float64(produced + offset), time: &timeStamp,
                            dstL: lBase.advanced(by: offset), dstR: rBase.advanced(by: offset),
                            source: source
                        )
                        offset += want
                    }
                }
            }

            produced += chunkFrames
            try onChunk(chunkL, chunkR, produced >= targetOutFrames)
            sentFirst = true
        }
    }

    /// Transparent soft knee above 0.985 (-0.13 dBFS) so phase-vocoder transient overshoot never hard-clips.
    @inline(__always)
    private static func applyGentlePeakGuard(_ samples: UnsafeMutablePointer<Float>, count: Int) {
        guard count > 0 else { return }
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(count))
        guard peak > 0.985 else { return }
        for i in 0..<count { samples[i] = protectPeak(samples[i]) }
    }

    @inline(__always)
    private static func protectPeak(_ sample: Float) -> Float {
        let knee: Float = 0.985
        let headroom: Float = 0.014
        let magnitude = abs(sample)
        guard magnitude > knee else { return sample }
        let limited = knee + headroom * tanh((magnitude - knee) / headroom)
        return sample >= 0 ? limited : -limited
    }
}

// MARK: - Unified AU Input Pull Source (2-Case Value Backing, Zero-Copy File Pull)

private final class StretchSource {
    private enum Kind {
        case chunks(left: [[Float]], right: [[Float]], totalFrames: Int, chunkIndex: Int, chunkOffset: Int, consumed: Int)
        case file(decoder: StereoFileDecoder, ended: Bool, scratchABL: UnsafeMutableAudioBufferListPointer)
    }

    var readError: Error?
    private var kind: Kind

    private init(kind: Kind) {
        self.kind = kind
    }

    deinit {
        if case .file(_, _, let scratchABL) = kind {
            free(scratchABL.unsafeMutablePointer)
        }
    }

    static func chunks(left: [[Float]], right: [[Float]], totalFrames: Int) -> StretchSource {
        StretchSource(kind: .chunks(left: left, right: right, totalFrames: totalFrames, chunkIndex: 0, chunkOffset: 0, consumed: 0))
    }

    static func file(_ decoder: StereoFileDecoder) -> StretchSource {
        let scratchABL = AudioBufferList.allocate(maximumBuffers: 2)
        return StretchSource(kind: .file(decoder: decoder, ended: false, scratchABL: scratchABL))
    }

    func fill(frames want: Int, abl: UnsafeMutableAudioBufferListPointer) -> OSStatus {
        guard abl.count >= 2 else { return kAudio_ParamError }
        switch kind {
        case .chunks(let leftChunks, let rightChunks, let totalFrames, var chunkIndex, var chunkOffset, var consumed):
            guard let dstL = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let dstR = abl[1].mData?.assumingMemoryBound(to: Float.self) else { return kAudio_ParamError }
            var written = 0
            let maxReadable = min(want, max(0, totalFrames - consumed))
            while written < maxReadable && chunkIndex < leftChunks.count && chunkIndex < rightChunks.count {
                let lChunk = leftChunks[chunkIndex]
                let rChunk = rightChunks[chunkIndex]
                let chunkLen = min(lChunk.count, rChunk.count)
                let avail = chunkLen - chunkOffset
                if avail <= 0 { chunkIndex += 1; chunkOffset = 0; continue }
                let take = min(maxReadable - written, avail)
                lChunk.withUnsafeBufferPointer { dstL.advanced(by: written).update(from: $0.baseAddress!.advanced(by: chunkOffset), count: take) }
                rChunk.withUnsafeBufferPointer { dstR.advanced(by: written).update(from: $0.baseAddress!.advanced(by: chunkOffset), count: take) }
                written += take; consumed += take; chunkOffset += take
                if chunkOffset >= chunkLen { chunkIndex += 1; chunkOffset = 0 }
            }
            kind = .chunks(left: leftChunks, right: rightChunks, totalFrames: totalFrames, chunkIndex: chunkIndex, chunkOffset: chunkOffset, consumed: consumed)
            zeroTail(from: written, total: want, abl: abl)
            return noErr

        case .file(let decoder, var ended, let scratchABL):
            var written = 0
            while written < want && !ended {
                do {
                    let got = try decoder.readDirect(frames: want - written, atFrameOffset: written, into: abl, scratchABL: scratchABL)
                    if got == 0 { ended = true; break }
                    written += got
                } catch let StereoFileDecoder.DecodeError.io(status) {
                    readError = StereoFileDecoder.DecodeError.io(status)
                    zeroTail(from: written, total: want, abl: abl)
                    return status
                } catch {
                    readError = error
                    zeroTail(from: written, total: want, abl: abl)
                    return kAudio_ParamError
                }
            }
            kind = .file(decoder: decoder, ended: ended, scratchABL: scratchABL)
            zeroTail(from: written, total: want, abl: abl)
            return noErr
        }
    }

    @inline(__always)
    private func zeroTail(from offset: Int, total: Int, abl: UnsafeMutableAudioBufferListPointer) {
        guard offset < total else { return }
        let rem = total - offset
        for c in 0..<2 {
            if let dst = abl[c].mData?.assumingMemoryBound(to: Float.self) {
                dst.advanced(by: offset).update(repeating: 0, count: rem)
            }
        }
    }
}

private let stretchInputCallback: AURenderCallback = { refCon, _, _, _, inNumberFrames, ioData in
    guard let ioData else { return kAudio_ParamError }
    let source = Unmanaged<StretchSource>.fromOpaque(refCon).takeUnretainedValue()
    let abl = UnsafeMutableAudioBufferListPointer(ioData)
    let want = Int(inNumberFrames)
    let status = source.fill(frames: want, abl: abl)
    guard status == noErr else { return status }
    let bytes = UInt32(want * MemoryLayout<Float>.size)
    for c in 0..<2 {
        abl[c].mDataByteSize = bytes
    }
    return noErr
}
