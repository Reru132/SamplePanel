import Foundation
import AVFAudio
import AudioToolbox

/// Drives Apple's multi-timbral DLS synth at event deadlines. All transport mutations and synth
/// messages are serialized by a control-side lock, never taken by the Core Audio render callback.
final class MIDIPlayer: @unchecked Sendable {
    private let lock = NSLock()
    private let schedulerQueue = DispatchQueue(label: "com.glint.midi.scheduler", qos: .userInteractive)
    private var synth: AVAudioUnitMIDIInstrument?
    private var volumeValue: Float = 0.85

    private var timer: DispatchSourceTimer?
    private var generation: UInt64 = 0
    private var timeline: MIDIPlaybackTimeline?
    private var stoppedPosition: TimeInterval = 0
    private var audibleChannels: UInt16 = 0
    var onPlaybackFinished: (@Sendable () -> Void)?

    var hasAllocatedSynth: Bool { lock.withLock { synth != nil } }
    var isPlaying: Bool { lock.withLock { timeline != nil } }

    var volume: Float {
        get { lock.withLock { volumeValue } }
        set {
            lock.withLock {
                volumeValue = min(max(newValue, 0), 1)
                synth?.volume = volumeValue
            }
        }
    }

    func ensureSynth() -> AVAudioUnitMIDIInstrument {
        if let existing = lock.withLock({ synth }) { return existing }
        let description = AudioComponentDescription(
            componentType: kAudioUnitType_MusicDevice,
            componentSubType: kAudioUnitSubType_DLSSynth,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        let created = AVAudioUnitMIDIInstrument(audioComponentDescription: description)
        return lock.withLock {
            if let existing = synth { return existing }
            created.volume = volumeValue
            synth = created
            return created
        }
    }

    func progress(timing: MIDIPreviewTiming) -> PlaybackProgress {
        lock.withLock {
            PlaybackProgress(isPlaying: timeline != nil,
                             currentTime: (timeline?.position(at: Self.now) ?? stoppedPosition) / timing.rate,
                             duration: timing.duration)
        }
    }

    func play(_ score: MIDIPreviewScore, from offset: TimeInterval, rate: Double, looping: Bool) {
        lock.withLock {
            stopLocked()
            guard looping || offset < score.data.duration else {
                stoppedPosition = score.data.duration
                return
            }
            audibleChannels = score.channels
            if let synth {
                for channel: UInt8 in 0..<16 where score.channels & (1 << channel) != 0 {
                    synth.sendProgramChange(0, bankMSB: 0, bankLSB: 0, onChannel: channel)
                }
            }
            timeline = MIDIPlaybackTimeline(score: score, rate: rate, looping: looping, offset: offset, now: Self.now)
            timeline?.begin(send: send)
            let token = generation
            let source = DispatchSource.makeTimerSource(flags: .strict, queue: schedulerQueue)
            source.setEventHandler { [weak self] in self?.wake(generation: token) }
            timer = source
            armDeadlineLocked()
            source.activate()
        }
    }

    func setRate(_ rate: Double) {
        let finished = lock.withLock {
            guard let oldRate = timeline?.rate, oldRate != rate else { return false }
            let now = Self.now
            let finished = advanceLocked(to: now)
            timeline?.setRate(rate, at: now)
            armDeadlineLocked()
            return finished
        }
        if finished { onPlaybackFinished?() }
    }

    func setLooping(_ looping: Bool) {
        let finished = lock.withLock {
            guard let oldLooping = timeline?.looping, oldLooping != looping else { return false }
            // Settle any wrap already due before disabling Loop; finish the current pass, not the old one.
            let finished = advanceLocked(to: Self.now)
            timeline?.looping = looping
            armDeadlineLocked()
            return finished
        }
        if finished { onPlaybackFinished?() }
    }

    func stop() { lock.withLock { stopLocked() } }

    private func stopLocked() {
        clearTimelineLocked()
        // Also cut release tails from the preceding file on a seek/replacement. At natural EOF
        // the authored note-offs leave the instrument's ordinary release envelope intact.
        if audibleChannels != 0 { send(.cut(audibleChannels)); audibleChannels = 0 }
        stoppedPosition = 0
    }

    private func clearTimelineLocked() {
        generation &+= 1
        timer?.cancel()
        timer = nil
        timeline = nil
    }

    private func wake(generation token: UInt64) {
        let finished = lock.withLock {
            guard token == generation else { return false }
            let finished = advanceLocked(to: Self.now)
            armDeadlineLocked()
            return finished
        }
        if finished { onPlaybackFinished?() }
    }

    private func advanceLocked(to now: TimeInterval) -> Bool {
        guard timeline?.advance(to: now, send: send) == true else { return false }
        stoppedPosition = timeline?.score.data.duration ?? 0
        clearTimelineLocked()
        return true
    }

    private func armDeadlineLocked() {
        guard let deadline = timeline?.nextDeadline else { return }
        let nanos = (deadline * 1e9).rounded(.up)
        let time: DispatchTime
        if nanos <= 0 {
            time = DispatchTime(uptimeNanoseconds: 0)
        } else if nanos < Double(Int64.max) {
            time = DispatchTime(uptimeNanoseconds: UInt64(nanos))
        } else {
            time = .distantFuture
        }
        timer?.schedule(deadline: time, leeway: .microseconds(100))
    }

    private static var now: TimeInterval { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    private func send(_ event: MIDIPlaybackEvent) {
        guard let synth else { return }
        switch event {
        case .programChange(let program):
            synth.sendProgramChange(program.program, bankMSB: program.bankMSB, bankLSB: program.bankLSB, onChannel: program.channel)
        case .noteOn(let note):
            synth.startNote(note.pitch, withVelocity: note.velocity, onChannel: note.channel)
        case .noteOff(let note):
            synth.stopNote(note.pitch, onChannel: note.channel)
        case .cut(let channels):
            for channel: UInt8 in 0..<16 where channels & (1 << channel) != 0 {
                synth.sendController(120, withValue: 0, onChannel: channel)
            }
        }
    }
}
