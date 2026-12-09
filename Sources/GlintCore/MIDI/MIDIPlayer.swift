import Foundation
import AVFAudio
import AudioToolbox

/// Drives the macOS-native multi-timbral DLS synthesizer at event deadlines. All transport
/// mutations and instrument messages are serialized by a control-side lock, never taken by the
/// Core Audio render callback. The mono-timbral AUSampler pair remains only as a defensive
/// fallback if the system DLS component is unavailable.
final class MIDIPlayer: @unchecked Sendable {
    static let systemSoundBankURL = URL(fileURLWithPath: "/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls")

    private enum InstrumentSet {
        case dls(AVAudioUnitMIDIInstrument)
        case legacySamplers(melodic: AVAudioUnitSampler, percussion: AVAudioUnitSampler)

        var nodes: [AVAudioUnitMIDIInstrument] {
            switch self {
            case .dls(let instrument): return [instrument]
            case .legacySamplers(let melodic, let percussion): return [melodic, percussion]
            }
        }
    }

    private let lock = NSLock()
    private let schedulerQueue = DispatchQueue(label: "com.glint.midi.scheduler", qos: .userInteractive)
    private var instrumentSet: InstrumentSet?
    private var volumeValue: Float = 0.85
    // Legacy sound bank setup belongs to AudioPreviewEngine's engine queue, outside either transport lock.
    private var percussionPrepared = false
    private var melodicProgram: UInt8?

    private var timer: DispatchSourceTimer?
    private var generation: UInt64 = 0
    private var timeline: MIDIPlaybackTimeline?
    private var stoppedPosition: TimeInterval = 0
    private var audibleChannels: UInt16 = 0
    var onPlaybackFinished: (@Sendable () -> Void)?

    var hasAllocatedInstruments: Bool { lock.withLock { instrumentSet != nil } }
    var isPlaying: Bool { lock.withLock { timeline != nil } }

    var volume: Float {
        get { lock.withLock { volumeValue } }
        set {
            lock.withLock {
                volumeValue = min(max(newValue, 0), 1)
                if let instrumentSet {
                    for node in instrumentSet.nodes { node.volume = volumeValue }
                }
            }
        }
    }

    private static func makeDLSSynth() -> AVAudioUnitMIDIInstrument? {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_MusicDevice,
            componentSubType: kAudioUnitSubType_DLSSynth,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard AudioComponentFindNext(nil, &description) != nil else { return nil }
        return AVAudioUnitMIDIInstrument(audioComponentDescription: description)
    }

    @discardableResult
    private func ensureInstrumentSet() -> InstrumentSet {
        if let set = lock.withLock({ instrumentSet }) { return set }
        let set = Self.makeDLSSynth().map(InstrumentSet.dls)
            ?? InstrumentSet.legacySamplers(melodic: AVAudioUnitSampler(), percussion: AVAudioUnitSampler())
        return lock.withLock {
            for node in set.nodes { node.volume = volumeValue }
            instrumentSet = set
            return set
        }
    }

    func ensureInstruments() -> [AVAudioUnitMIDIInstrument] {
        ensureInstrumentSet().nodes
    }

    func prepareInstrument(for score: MIDIPreviewScore) {
        // DLSSynth is multi-timbral and already uses macOS's General MIDI bank. Only the legacy
        // fallback needs the old mono-timbral program preload path.
        let set = ensureInstrumentSet()
        guard case .legacySamplers(let melodic, let percussion) = set else { return }

        let needsPercussion = (score.channels & (1 << 9)) != 0
        let needsMelodic = melodicProgram != score.initialProgram
        let loadPercussion = needsPercussion && !percussionPrepared
        guard needsMelodic || loadPercussion else { return }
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
            resetPerformanceStateLocked(score.channels)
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

    private func resetPerformanceStateLocked(_ channels: UInt16) {
        guard let set = instrumentSet else { return }
        for channel: UInt8 in 0..<16 where channels & (1 << channel) != 0 {
            switch set {
            case .dls(let instrument):
                instrument.sendController(120, withValue: 0, onChannel: channel) // All Sound Off
                instrument.sendController(121, withValue: 0, onChannel: channel) // Reset All Controllers
                instrument.sendController(1, withValue: 0, onChannel: channel)
                instrument.sendController(7, withValue: 100, onChannel: channel)
                instrument.sendController(10, withValue: 64, onChannel: channel)
                instrument.sendController(11, withValue: 127, onChannel: channel)
                instrument.sendController(64, withValue: 0, onChannel: channel)
                instrument.sendController(65, withValue: 0, onChannel: channel)
                // RP-015 intentionally leaves effect depths unchanged, but a fresh DLSSynth starts
                // with reverb send 40 and the other effect sends at zero. Restore those defaults so
                // automation from one preview cannot color the next file that omits them.
                instrument.sendController(91, withValue: 40, onChannel: channel)
                instrument.sendController(92, withValue: 0, onChannel: channel)
                instrument.sendController(93, withValue: 0, onChannel: channel)
                instrument.sendController(94, withValue: 0, onChannel: channel)
                instrument.sendController(95, withValue: 0, onChannel: channel)
                instrument.sendController(0, withValue: 0, onChannel: channel)
                instrument.sendController(32, withValue: 0, onChannel: channel)
                instrument.sendProgramChange(0, onChannel: channel)
                instrument.sendPitchBend(8_192, onChannel: channel)
                instrument.sendPressure(0, onChannel: channel)
            case .legacySamplers(let melodic, let percussion):
                let target = channel == 9 ? percussion : melodic
                target.sendController(120, withValue: 0, onChannel: channel)
                target.sendController(121, withValue: 0, onChannel: channel)
            }
        }
    }

    private func send(_ event: MIDIPlaybackEvent) {
        guard let set = instrumentSet else { return }
        switch event {
        case .noteOn(let note):
            switch set {
            case .dls(let instrument):
                instrument.startNote(note.pitch, withVelocity: note.velocity, onChannel: note.channel)
            case .legacySamplers(let melodic, let percussion):
                (note.isPercussion ? percussion : melodic).startNote(note.pitch, withVelocity: note.velocity, onChannel: note.channel)
            }
        case .noteOff(let note):
            switch set {
            case .dls(let instrument):
                instrument.stopNote(note.pitch, onChannel: note.channel)
            case .legacySamplers(let melodic, let percussion):
                (note.isPercussion ? percussion : melodic).stopNote(note.pitch, onChannel: note.channel)
            }
        case .channel(let event):
            // Program/bank changes are inherently multi-timbral. The legacy mono-timbral fallback
            // intentionally ignores them rather than contaminating every channel with one patch.
            guard case .dls(let instrument) = set else { return }
            switch event.kind {
            case .controlChange:
                instrument.sendController(event.data1, withValue: event.data2, onChannel: event.channel)
            case .programChange:
                instrument.sendProgramChange(event.data1, onChannel: event.channel)
            case .pitchBend:
                instrument.sendPitchBend((UInt16(event.data2) << 7) | UInt16(event.data1), onChannel: event.channel)
            case .channelPressure:
                instrument.sendPressure(event.data1, onChannel: event.channel)
            case .polyphonicPressure:
                instrument.sendPressure(forKey: event.data1, withValue: event.data2, onChannel: event.channel)
            }
        case .systemExclusive(let event):
            guard case .dls(let instrument) = set else { return }
            instrument.sendMIDISysExEvent(event.data)
        case .resetPerformanceState(let channels):
            resetPerformanceStateLocked(channels)
        case .cut(let channels):
            for channel: UInt8 in 0..<16 where channels & (1 << channel) != 0 {
                switch set {
                case .dls(let instrument):
                    instrument.sendController(120, withValue: 0, onChannel: channel)
                case .legacySamplers(let melodic, let percussion):
                    (channel == 9 ? percussion : melodic).sendController(120, withValue: 0, onChannel: channel)
                }
            }
        }
    }
}
