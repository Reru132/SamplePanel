import Foundation
import AVFAudio

/// Drives the native DLS samplers at event deadlines. All transport mutations and sampler messages
/// are serialized by a control-side lock, never taken by the Core Audio render callback.
final class MIDIPlayer: @unchecked Sendable {
    static let systemSoundBankURL = URL(fileURLWithPath: "/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls")

    private let lock = NSLock()
    private let schedulerQueue = DispatchQueue(label: "com.glint.midi.scheduler", qos: .userInteractive)
    private var samplerPair: (melodic: AVAudioUnitSampler, percussion: AVAudioUnitSampler)?
    private var volumeValue: Float = 0.85
    // Sound bank setup belongs to AudioPreviewEngine's engine queue, outside either transport lock.
    private var percussionPrepared = false
    private var melodicProgram: UInt8?

    private var timer: DispatchSourceTimer?
    private var generation: UInt64 = 0
    private var timeline: MIDIPlaybackTimeline?
    private var stoppedPosition: TimeInterval = 0
    private var audibleChannels: UInt16 = 0
    var onPlaybackFinished: (@Sendable () -> Void)?

    var hasAllocatedSamplers: Bool { lock.withLock { samplerPair != nil } }
    var isPlaying: Bool { lock.withLock { timeline != nil } }

    var volume: Float {
        get { lock.withLock { volumeValue } }
        set {
            lock.withLock {
                volumeValue = min(max(newValue, 0), 1)
                samplerPair?.melodic.volume = volumeValue
                samplerPair?.percussion.volume = volumeValue
            }
        }
    }

    func ensureSamplers() -> (melodic: AVAudioUnitSampler, percussion: AVAudioUnitSampler) {
        if let pair = lock.withLock({ samplerPair }) { return pair }
        let pair = (melodic: AVAudioUnitSampler(), percussion: AVAudioUnitSampler())
        return lock.withLock {
            pair.melodic.volume = volumeValue
            pair.percussion.volume = volumeValue
            samplerPair = pair
            return pair
        }
    }

    func prepareInstrument(for score: MIDIPreviewScore) {
        let needsPercussion = (score.channels & (1 << 9)) != 0
        let needsMelodic = melodicProgram != score.initialProgram
        let loadPercussion = needsPercussion && !percussionPrepared
        guard needsMelodic || loadPercussion else { return }
        let (melodic, percussion) = ensureSamplers()
        if needsMelodic {
            try? melodic.loadSoundBankInstrument(at: Self.systemSoundBankURL, program: score.initialProgram,
                                                bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: 0)
            melodicProgram = score.initialProgram
        }
        if loadPercussion {
            try? percussion.loadSoundBankInstrument(at: Self.systemSoundBankURL, program: 0,
                                                    bankMSB: UInt8(kAUSampler_DefaultPercussionBankMSB), bankLSB: 0)
            percussionPrepared = true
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
        guard let pair = samplerPair else { return }
        switch event {
        case .noteOn(let note):
            (note.isPercussion ? pair.percussion : pair.melodic).startNote(note.pitch, withVelocity: note.velocity, onChannel: note.channel)
        case .noteOff(let note):
            (note.isPercussion ? pair.percussion : pair.melodic).stopNote(note.pitch, onChannel: note.channel)
        case .cut(let channels):
            for channel: UInt8 in 0..<16 where channels & (1 << channel) != 0 {
                (channel == 9 ? pair.percussion : pair.melodic).sendController(120, withValue: 0, onChannel: channel)
            }
        }
    }
}
