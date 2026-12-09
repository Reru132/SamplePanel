import Foundation
import AVFAudio
import AudioToolbox

/// Drives one system GM/GS synth using the existing deadline clock. Transport and instrument
/// messages share a control-side lock; nothing takes it in the Core Audio render callback.
final class MIDIPlayer: @unchecked Sendable {
    struct PreparedStart: Sendable {
        var timeline: MIDIPlaybackTimeline
        let events: [MIDIPlaybackEvent]
    }
    private let lock = NSLock()
    private let schedulerQueue = DispatchQueue(label: "com.glint.midi.scheduler", qos: .userInteractive)
    private var instrument: AVAudioUnitMIDIInstrument?
    private var selection = [MIDIChase.PatchSelection](repeating: .init(), count: 16)
    private var loadedPatch = [MIDIChase.Patch](repeating: .init(), count: 16)
    private var volumeValue: Float = 0.85

    private var timer: DispatchSourceTimer?
    private var generation: UInt64 = 0
    private var timeline: MIDIPlaybackTimeline?
    private var stoppedPosition: TimeInterval = 0
    private var audibleChannels: UInt16 = 0
    var onPlaybackFinished: (@Sendable () -> Void)?

    var hasAllocatedInstrument: Bool { lock.withLock { instrument != nil } }
    var isPlaying: Bool { lock.withLock { timeline != nil } }

    var volume: Float {
        get { lock.withLock { volumeValue } }
        set {
            lock.withLock {
                volumeValue = min(max(newValue, 0), 1)
                instrument?.volume = audibleChannels != 0 ? volumeValue : 0
            }
        }
    }

    /// Called only from the audio graph's serial queue. Audio-only browsing never creates this node.
    func ensureInstrument() -> AVAudioUnitMIDIInstrument? {
        if let existing = lock.withLock({ instrument }) { return existing }
        var description = AudioComponentDescription(componentType: kAudioUnitType_MusicDevice,
            componentSubType: kAudioUnitSubType_DLSSynth, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard AudioComponentFindNext(nil, &description) != nil else { return nil }
        let node = AVAudioUnitMIDIInstrument(audioComponentDescription: description)
        return lock.withLock {
            node.volume = 0
            instrument = node
            return node
        }
    }

    static func prepareSeek(_ score: MIDIPreviewScore, offset: TimeInterval, isCancelled: () -> Bool) -> PreparedStart? {
        var timeline = MIDIPlaybackTimeline(score: score, rate: 1, looping: false, offset: offset, now: 0)
        var events: [MIDIPlaybackEvent] = []
        guard timeline.begin(isCancelled: isCancelled, send: { events.append($0) }) else { return nil }
        return PreparedStart(timeline: timeline, events: events)
    }

    func progress(timing: MIDIPreviewTiming) -> PlaybackProgress {
        lock.withLock {
            PlaybackProgress(isPlaying: timeline != nil,
                             currentTime: (timeline?.position(at: Self.now) ?? stoppedPosition) / timing.rate,
                             duration: timing.duration)
        }
    }

    func play(_ score: MIDIPreviewScore, from offset: TimeInterval, rate: Double, looping: Bool, prepared: PreparedStart? = nil) {
        lock.withLock {
            stopLocked()
            guard looping || offset < score.data.duration else {
                stoppedPosition = score.data.duration
                return
            }
            audibleChannels = score.channels
            send(.reset(score.channels))
            instrument?.volume = volumeValue
            if var ready = prepared?.timeline {
                ready.looping = looping
                ready.setRate(rate, at: 0)
                ready.setStartHost(Self.now)
                timeline = ready
                prepared?.events.forEach(send)
            } else {
                timeline = MIDIPlaybackTimeline(score: score, rate: rate, looping: looping, offset: offset, now: Self.now)
                timeline?.begin(send: send)
                timeline?.setStartHost(Self.now)
            }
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
        if audibleChannels != 0 {
            send(.cut(audibleChannels))
            // Stop is immediate even if the file explicitly enabled synth reverb. On natural
            // completion (no stop), keep the user's authored effect/ordinary release tail.
            instrument?.volume = 0
            audibleChannels = 0
        }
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
        guard let instrument else { return }
        switch event {
        case .noteOn(let note):
            let index = Int(note.channel)
            let patch = selection[index].patch
            if patch != loadedPatch[index] {
                patch.emit(channel: note.channel) { event in
                    if case .channel(let message) = event { Self.sendChannel(message, to: instrument) }
                }
                loadedPatch[index] = patch
            }
            instrument.startNote(note.pitch, withVelocity: note.velocity, onChannel: note.channel)
        case .noteOff(let note):
            instrument.sendMIDIEvent(0x80 | note.channel, data1: note.pitch, data2: note.releaseVelocity)
        case .channel(let message):
            // A PC affects subsequent attacks, not the old voice. DLS otherwise applies the
            // last PC within a render quantum even to Note Ons already submitted for it.
            // This also lets the seek restore its final patch without recoloring a chased key.
            if !selection[Int(message.channel)].select(message) { Self.sendChannel(message, to: instrument) }
        case .cut(let channels):
            for channel: UInt8 in 0..<16 where channels & (1 << channel) != 0 {
                instrument.sendController(120, withValue: 0, onChannel: channel)
            }
        case .reset(let channels):
            // DLS accepts GM/GS SysEx but on macOS 27 does not reliably reset state in response.
            // CC121 resets pitch and pedals but preserves patch, volume, pan and effect sends.
            for channel: UInt8 in 0..<16 where channels & (1 << channel) != 0 {
                instrument.sendController(120, withValue: 0, onChannel: channel)
                instrument.sendController(121, withValue: 0, onChannel: channel)
                instrument.sendController(124, withValue: 0, onChannel: channel) // Omni off
                instrument.sendController(127, withValue: 0, onChannel: channel) // Poly mode
                instrument.sendController(7, withValue: 100, onChannel: channel)
                instrument.sendController(10, withValue: 64, onChannel: channel)
                // Audition is dry by default, as with the former sampler. Keep the built-in
                // effect enabled so an authored CC91 still takes effect.
                for controller: UInt8 in 91...95 { instrument.sendController(controller, withValue: 0, onChannel: channel) }
                instrument.sendProgramChange(0, bankMSB: 0, bankLSB: 0, onChannel: channel)
                selection[Int(channel)] = .init()
                loadedPatch[Int(channel)] = .init()
            }
        }
    }

    private static func sendChannel(_ message: MIDIMessage, to instrument: AVAudioUnitMIDIInstrument) {
        if message.kind == 0xc0 || message.kind == 0xd0 {
            instrument.sendMIDIEvent(message.status, data1: message.data1)
        } else {
            instrument.sendMIDIEvent(message.status, data1: message.data1, data2: message.data2)
        }
    }
}
