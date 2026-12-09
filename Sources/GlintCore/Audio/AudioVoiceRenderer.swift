import Foundation
import Synchronization

/// A single render consumer owns both voices. Control threads publish the latest command via
/// a mailbox, and observe progress atomically; neither can take a lock away from the IO thread.
public final class AudioVoiceRenderer: @unchecked Sendable {
    private final class Command {
        let audio: StreamableStereoAudio?
        let sampleRate: Double
        let fadeIn: Int
        let fadeOut: Int
        let stopEpoch: UInt
        let position: Atomic<Int>
        let looping: Atomic<Bool>
        var nextRetired: UnsafeRawPointer? // render-owned until published to the retirement stack

        init(audio: StreamableStereoAudio?, sampleRate: Double, frame: Int, looping: Bool, fadeIn: Int, stopEpoch: UInt) {
            self.audio = audio
            self.sampleRate = sampleRate
            self.fadeIn = fadeIn
            self.fadeOut = max(32, Int(sampleRate * 0.0025))
            self.stopEpoch = stopEpoch
            position = Atomic(audio == nil ? -1 : frame + (audio?.rolling?.timelineOffset ?? 0))
            self.looping = Atomic(looping)
        }
    }

    private struct Voice {
        let command: Unmanaged<Command>
        var frame: Int
        var cycleStart = 0
        var chunk: UnsafeRawPointer?
        var rampInRemaining: Int
        var rampInTotal: Int
        var fadeOutRemaining = 0
        var fadeOutTotal = 0
        var underrunTailRemaining = 0
        var lastL: Float = 0
        var lastR: Float = 0
        var rebuffering = false
        var previewGain: Float = 1
        var previewGainTarget: Float = 1
        var previewGainStep: Float = 0
        var previewGainRampRemaining = 0
    }

    // Mutated only by control threads. Never taken from render().
    private let controlLock = NSLock()
    private var current: Command?
    private var sampleRate: Double
    private let gain = Atomic<Float>(0.85)
    private let mailbox = Atomic<UnsafeRawPointer?>(nil)
    private let hardStop = Atomic<UInt>(0)
    private let underruns = Atomic<Int>(0)

    // Render-owned state. Raw command references carry the +1 transferred from the mailbox until
    // the main thread retires them (including their PCM); there is no capacity-limited release queue.
    private var active: Voice?
    private var fading: Voice?
    private var seenHardStop: UInt = 0
    private let retired = Atomic<UnsafeRawPointer?>(nil)
    private let notifications: DispatchSourceUserDataOr
    private let scratchL: UnsafeMutablePointer<Float>
    private let scratchR: UnsafeMutablePointer<Float>
    private let scratchCount: Int
    public var onNaturalFinish: (@Sendable () -> Void)?

    public init(sampleRate: Double = 48000, maxRenderFrames: Int = 4096) {
        self.sampleRate = sampleRate
        scratchCount = max(1, maxRenderFrames)
        scratchL = .allocate(capacity: scratchCount)
        scratchR = .allocate(capacity: scratchCount)
        scratchL.initialize(repeating: 0, count: scratchCount)
        scratchR.initialize(repeating: 0, count: scratchCount)
        notifications = DispatchSource.makeUserDataOrSource(queue: .main)
        notifications.setEventHandler { [weak self] in
            guard let self else { return }
            let flags = self.notifications.data
            self.releaseRetired()
            if flags & 2 != 0, !self.isPlaying { self.onNaturalFinish?() }
        }
        notifications.resume()
    }

    deinit {
        notifications.cancel()
        if let pending = mailbox.exchange(nil, ordering: .acquiringAndReleasing) { Self.command(at: pending).release() }
        active?.command.release()
        fading?.command.release()
        releaseRetired()
        scratchL.deallocate()
        scratchR.deallocate()
    }

    private static func command(at pointer: UnsafeRawPointer) -> Unmanaged<Command> {
        Unmanaged<Command>.fromOpaque(pointer)
    }

    private func releaseRetired() {
        var raw = retired.exchange(nil, ordering: .acquiringAndReleasing)
        while let pointer = raw {
            let command = Self.command(at: pointer)
            let value = command.takeUnretainedValue()
            raw = value.nextRetired
            value.audio?.rolling?.wakeProducer()
            command.release()
        }
    }

    public var volume: Float {
        get { gain.load(ordering: .relaxed) }
        set { gain.store(min(max(newValue, 0), 1), ordering: .relaxed) }
    }

    public var isPlaying: Bool { currentFrame >= 0 }
    private var currentFrame: Int { controlLock.withLock { current?.position.load(ordering: .acquiring) ?? -1 } }
    public var currentFramePosition: Int { max(0, currentFrame) }
    public var currentTimeSeconds: TimeInterval {
        controlLock.withLock {
            guard let current else { return 0 }
            return Double(max(0, current.position.load(ordering: .acquiring))) / current.sampleRate
        }
    }
    var underrunCount: Int { underruns.load(ordering: .relaxed) }

    public func setLooping(_ looping: Bool) {
        controlLock.withLock { current?.looping.store(looping, ordering: .releasing) }
    }

    public func setSampleRate(_ newRate: Double) {
        if newRate > 0 { controlLock.withLock { sampleRate = newRate } }
    }

    public func trigger(audio: StreamableStereoAudio, startFrame: Int = 0, looping: Bool) {
        let start = max(0, startFrame)
        let magnitude = start == 0 ? audio.initialMagnitude() : 0
        let displaced = controlLock.withLock {
            let fadeIn = start > 0 || (audio.rolling?.timelineOffset ?? 0) > 0
                ? max(32, Int(sampleRate * 0.002))
                : (magnitude > 0.15 ? max(8, Int(sampleRate * 0.00025)) : 0)
            let command = Command(audio: audio, sampleRate: sampleRate, frame: start, looping: looping, fadeIn: fadeIn,
                                  stopEpoch: hardStop.load(ordering: .relaxed))
            current = command
            return exchange(command)
        }
        releaseSuperseded(displaced)
    }

    public func stop(immediate: Bool = false) {
        let displaced = controlLock.withLock {
            current = nil
            if immediate { _ = hardStop.wrappingAdd(1, ordering: .releasing) }
            return exchange(Command(audio: nil, sampleRate: sampleRate, frame: 0, looping: false, fadeIn: 0,
                                    stopEpoch: hardStop.load(ordering: .relaxed)))
        }
        releaseSuperseded(displaced)
    }

    private func exchange(_ command: Command) -> UnsafeRawPointer? {
        mailbox.exchange(UnsafeRawPointer(Unmanaged.passRetained(command).toOpaque()), ordering: .acquiringAndReleasing)
    }

    private func releaseSuperseded(_ pointer: UnsafeRawPointer?) {
        guard let pointer else { return }
        let command = Self.command(at: pointer).takeRetainedValue()
        command.audio?.rolling?.finishVoice()
        command.audio?.rolling?.wakeProducer()
    }

    public func render(frameCount: Int, outLeft: UnsafeMutablePointer<Float>, outRight: UnsafeMutablePointer<Float>) {
        guard frameCount > 0 else { return }
        let (head, tail, finished) = renderBlock(frameCount, outLeft, outRight)
        var flags: UInt = finished ? 2 : 0
        if let head, let tail {
            // Only the renderer adds entries; the sole competing operation clears the head. A
            // failed CAS therefore retries with nil. No allocation, free or wait on the IO thread.
            var previous = retired.load(ordering: .relaxed)
            while true {
                Self.command(at: tail).takeUnretainedValue().nextRetired = previous
                let result = retired.compareExchange(expected: previous, desired: head, ordering: .acquiringAndReleasing)
                if result.exchanged { break }
                previous = result.original
            }
            flags |= 1
        }
        if flags != 0 { notifications.or(data: flags) }
    }

    @inline(__always)
    private static func applyVolumeAndPreviewGain(
        to left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, count: Int,
        voice: inout Voice, targetPreviewGain: Float, volume: Float, sampleRate: Double
    ) {
        guard count > 0 else { return }
        let target = targetPreviewGain.isFinite && targetPreviewGain > 0 ? targetPreviewGain : 1
        if !voice.previewGain.isFinite || voice.previewGain <= 0 {
            voice.previewGain = target
            voice.previewGainTarget = target
            voice.previewGainRampRemaining = 0
        }
        if abs(target - voice.previewGainTarget) >= 0.000_01 {
            let rampFrames = max(1, Int(sampleRate * 0.08))
            voice.previewGainTarget = target
            voice.previewGainStep = (target - voice.previewGain) / Float(rampFrames)
            voice.previewGainRampRemaining = rampFrames
        }
        if voice.previewGainRampRemaining == 0 {
            voice.previewGain = target
            let combined = volume * target
            guard combined != 1 else { return }
            for i in 0..<count {
                left[i] *= combined
                right[i] *= combined
            }
            return
        }

        for i in 0..<count {
            if voice.previewGainRampRemaining > 0 {
                voice.previewGain += voice.previewGainStep
                voice.previewGainRampRemaining -= 1
                if voice.previewGainRampRemaining == 0 { voice.previewGain = voice.previewGainTarget }
            }
            let combined = volume * voice.previewGain
            left[i] *= combined
            right[i] *= combined
        }
    }

    // Finish all borrowed accesses before transferring the retirement chain to the main thread.
    @inline(never)
    private func renderBlock(_ count: Int, _ outL: UnsafeMutablePointer<Float>, _ outR: UnsafeMutablePointer<Float>)
        -> (UnsafeRawPointer?, UnsafeRawPointer?, Bool) {
        var head: UnsafeRawPointer?, tail: UnsafeRawPointer?
        func retire(_ command: Unmanaged<Command>) {
            command.takeUnretainedValue().audio?.rolling?.finishVoice()
            command.takeUnretainedValue().nextRetired = head
            let pointer = UnsafeRawPointer(command.toOpaque())
            if tail == nil { tail = pointer }
            head = pointer
        }

        let pending = mailbox.load(ordering: .relaxed) != nil ? mailbox.exchange(nil, ordering: .acquiringAndReleasing) : nil
        let stop = hardStop.load(ordering: .acquiring)
        if stop != seenHardStop {
            seenHardStop = stop
            if let active { retire(active.command) }
            if let fading { retire(fading.command) }
            active = nil
            fading = nil
        }
        if let pending {
            let unmanaged = Self.command(at: pending)
            let command = unmanaged.takeUnretainedValue()
            // A hard stop can land after the mailbox exchange but before the epoch load.
            if command.stopEpoch != stop {
                retire(unmanaged)
                outL.update(repeating: 0, count: count)
                outR.update(repeating: 0, count: count)
                return (head, tail, false)
            }
            if var old = active {
                if let fading { retire(fading.command) }
                old.fadeOutRemaining = command.fadeOut
                old.fadeOutTotal = command.fadeOut
                fading = old
            }
            if let audio = command.audio {
                let frame = command.position.load(ordering: .relaxed) - (audio.rolling?.timelineOffset ?? 0)
                var voice = Voice(command: unmanaged, frame: frame, rampInRemaining: command.fadeIn, rampInTotal: command.fadeIn)
                let initialPreviewGain = audio.previewGain.load(ordering: .acquiring)
                voice.previewGain = initialPreviewGain
                voice.previewGainTarget = initialPreviewGain
                active = voice
            } else {
                active = nil
                retire(unmanaged)
            }
        }

        let volume = gain.load(ordering: .relaxed)
        var written = 0
        var finished = false
        if var voice = active {
            let command = voice.command.takeUnretainedValue()
            let audio = command.audio!
            let rolling = audio.rolling
            let canResume: Bool
            if voice.rebuffering {
                let minimum = max(count, Int(command.sampleRate * 0.15))
                let ready = rolling?.readyToResume(at: voice.frame, cycleStart: voice.cycleStart, minimum: minimum)
                    ?? (audio.isFullyLoaded || audio.loadedFrames - voice.frame >= minimum)
                canResume = voice.underrunTailRemaining == 0 && ready
            } else {
                canResume = true
            }
            if canResume { voice.rebuffering = false }
            while canResume && written < count {
                let result = audio.read(start: voice.frame, cycleStart: voice.cycleStart, cursor: &voice.chunk,
                                        count: count - written, left: outL + written, right: outR + written)
                let end = written + result.copied
                while written < end && voice.rampInRemaining > 0 {
                    let rampGain = volume * voice.previewGain * Float(voice.rampInTotal - voice.rampInRemaining) / Float(voice.rampInTotal)
                    outL[written] *= rampGain
                    outR[written] *= rampGain
                    voice.rampInRemaining -= 1
                    written += 1
                }
                Self.applyVolumeAndPreviewGain(
                    to: outL + written, outR + written, count: end - written,
                    voice: &voice, targetPreviewGain: audio.previewGain.load(ordering: .relaxed),
                    volume: volume, sampleRate: command.sampleRate
                )
                if result.copied > 0 { voice.lastL = outL[end - 1]; voice.lastR = outR[end - 1] }
                written = end
                voice.frame += result.copied
                if result.eof {
                    if result.loaded > 0 && command.looping.load(ordering: .acquiring) {
                        if rolling == nil { voice.frame = 0; voice.chunk = nil }
                        else { voice.cycleStart = voice.frame }
                        voice.rampInRemaining = 0
                    } else {
                        command.position.store(-1, ordering: .releasing)
                        retire(voice.command)
                        active = nil
                        finished = true
                        break
                    }
                } else if written < count {
                    // Real producer starvation, not EOF. Keep the unplayed source position and
                    // re-prime before resuming. No DSP can render bytes that have not arrived.
                    _ = underruns.wrappingAdd(1, ordering: .relaxed)
                    voice.rebuffering = true
                    voice.rampInTotal = max(32, Int(command.sampleRate * 0.002))
                    voice.rampInRemaining = voice.rampInTotal
                    voice.underrunTailRemaining = voice.rampInTotal
                    break
                }
            }
            if !finished {
                let tail = min(count - written, voice.underrunTailRemaining)
                for i in 0..<tail {
                    let g = Float(voice.underrunTailRemaining - i - 1) / Float(voice.rampInTotal)
                    outL[written + i] = voice.lastL * g
                    outR[written + i] = voice.lastR * g
                }
                voice.underrunTailRemaining -= tail
                written += tail
                let offset = voice.cycleStart == 0 ? rolling?.timelineOffset ?? 0 : 0
                command.position.store(voice.frame - voice.cycleStart + offset, ordering: .releasing)
                active = voice
            }
        }
        if written < count {
            outL.advanced(by: written).update(repeating: 0, count: count - written)
            outR.advanced(by: written).update(repeating: 0, count: count - written)
        }

        if var old = fading {
            let audio = old.command.takeUnretainedValue().audio!
            var offset = 0
            while offset < count && old.fadeOutRemaining > 0 {
                let want = min(count - offset, scratchCount, old.fadeOutRemaining)
                let read = audio.read(start: old.frame, cycleStart: old.cycleStart, cursor: &old.chunk,
                                      count: want, left: scratchL, right: scratchR)
                for i in 0..<read.copied {
                    let g = volume * old.previewGain * Float(old.fadeOutRemaining - i) / Float(old.fadeOutTotal)
                    outL[offset + i] += scratchL[i] * g
                    outR[offset + i] += scratchR[i] * g
                }
                offset += read.copied
                old.frame += read.copied
                old.fadeOutRemaining -= read.copied
                if read.eof || read.copied < want { old.fadeOutRemaining = 0; break }
            }
            if old.fadeOutRemaining == 0 { retire(old.command); fading = nil }
            else { fading = old }
        }
        return (head, tail, finished)
    }
}
