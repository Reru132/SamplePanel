import Foundation

/// A preview-only transform of the SMF tempo map, already integrated into source seconds by the parser.
/// Multiplying every tempo by the same rate is equivalent to dividing every event time by that rate.
/// The beat-zero tempo (120 BPM when implicit) is authoritative; filename BPM and audio stretch limits
/// don't apply. Neither the parsed data nor anything used for indexing/export is rewritten.
struct MIDIPreviewTiming {
    let rate: Double
    let tempoState: PreviewTempoState
    let duration: TimeInterval

    init(data: MIDIFileData, config: TempoAdaptationConfig) {
        tempoState = TempoAdaptationPolicy.midiPreviewState(sourceBPM: data.previewSourceBPM, config: config)
        if case .adapted(_, _, let previewRate) = tempoState {
            rate = previewRate
        } else {
            rate = 1
        }
        duration = data.duration / rate
    }
}

struct MIDIChannelProgram: Equatable, Hashable, Sendable {
    let channel: UInt8
    let program: UInt8
    let bankMSB: UInt8
    let bankLSB: UInt8

    init(channel: UInt8, program: UInt8 = 0, bankMSB: UInt8 = 0, bankLSB: UInt8 = 0) {
        self.channel = channel
        self.program = program
        self.bankMSB = bankMSB
        self.bankLSB = bankLSB
    }

    init(event: MIDIProgramEvent) {
        self.init(channel: event.channel, program: event.program, bankMSB: event.bankMSB, bankLSB: event.bankLSB)
    }
}

/// Cached with the parsed file. Merges sorted note starts and ends without a per-voice timer or
/// resorting when seeking/changing BPM. `notePrograms` resolves the audible instrument at each attack.
struct MIDIPreviewScore: Sendable {
    let data: MIDIFileData
    let endOrder: [Int]
    let channels: UInt16
    let notePrograms: [MIDIChannelProgram]

    init(data: MIDIFileData) {
        self.data = data
        let notes = data.notes
        endOrder = notes.indices.sorted { notes[$0].endTime < notes[$1].endTime }
        channels = notes.reduce(into: 0) { $0 |= UInt16(1) << $1.channel }

        var latest = [MIDIChannelProgram?](repeating: nil, count: 16)
        var programs: [MIDIChannelProgram] = []
        programs.reserveCapacity(notes.count)
        var programIndex = 0
        let changes = data.programChanges
        for note in notes {
            while programIndex < changes.count && changes[programIndex].time <= note.startTime {
                let change = changes[programIndex]
                latest[Int(change.channel)] = MIDIChannelProgram(event: change)
                programIndex += 1
            }
            programs.append(latest[Int(note.channel)] ?? MIDIChannelProgram(channel: note.channel))
        }
        notePrograms = programs
    }

    var cacheCost: Int {
        256 + data.notes.count * (MemoryLayout<MIDINoteEvent>.stride + MemoryLayout<Int>.stride + MemoryLayout<MIDIChannelProgram>.stride)
            + data.programChanges.count * MemoryLayout<MIDIProgramEvent>.stride
    }
}

enum MIDIPlaybackEvent: Equatable {
    case programChange(MIDIChannelProgram)
    case noteOn(MIDINoteEvent)
    case noteOff(MIDINoteEvent)
    case cut(UInt16)
}

/// Source-time transport. It runs on a monotonic, unscaled host clock and is independent of the
/// sampler and timer, so the actual event sequence can also be exercised with a deterministic clock.
struct MIDIPlaybackTimeline {
    let score: MIDIPreviewScore
    private(set) var rate: Double
    var looping: Bool
    private var anchorHost: TimeInterval
    private var anchorSource: TimeInterval
    private var nextOn = 0
    private var nextOff = 0
    private var held: [UInt16: Int] = [:]
    private var sentPrograms = [MIDIChannelProgram?](repeating: nil, count: 16)

    private var duration: TimeInterval { score.data.duration }
    private var nextStart: TimeInterval {
        nextOn < score.data.notes.count ? score.data.notes[nextOn].startTime : .infinity
    }
    private var nextEnd: TimeInterval {
        nextOff < score.endOrder.count ? score.data.notes[score.endOrder[nextOff]].endTime : .infinity
    }

    init(score: MIDIPreviewScore, rate: Double, looping: Bool, offset: TimeInterval, now: TimeInterval) {
        self.score = score
        self.rate = rate
        self.looping = looping
        anchorHost = now
        anchorSource = looping && offset >= score.data.duration ? 0 : offset
        // MIDIPlayer resets audible channels to GM defaults before construction; mirror that state here.
        for channel: UInt8 in 0..<16 where score.channels & (1 << channel) != 0 {
            sentPrograms[Int(channel)] = MIDIChannelProgram(channel: channel)
        }
    }

    /// Start, or chase notes intersecting the seek point. [start, end) avoids replaying a note
    /// exactly at its end, or starting a note twice exactly at its onset.
    mutating func begin(send: (MIDIPlaybackEvent) -> Void) {
        if anchorSource > 0 { resetCursors(at: anchorSource, send: send) }
        emitDue(through: anchorSource, send: send)
    }

    var nextDeadline: TimeInterval {
        anchorHost + (min(duration, nextStart, nextEnd) - anchorSource) / rate
    }

    func position(at now: TimeInterval) -> TimeInterval {
        let source = sourcePosition(at: now)
        return looping && source >= duration ? source.truncatingRemainder(dividingBy: duration) : min(duration, source)
    }

    /// Call after draining due events with the old slope. No cursor/voice reset when speed changes.
    mutating func setRate(_ newRate: Double, at now: TimeInterval) {
        anchorSource = position(at: now)
        anchorHost = now
        rate = newRate
    }

    /// Returns true on natural completion. No polling during a rest or after completion.
    mutating func advance(to now: TimeInterval, send: (MIDIPlaybackEvent) -> Void) -> Bool {
        let source = sourcePosition(at: now)
        let due = source + min(1e-8 * rate, duration / 4) // inverse-clock floating-point round-off
        if due < duration {
            emitDue(through: due, send: send)
            return false
        }
        let overflow = max(0, source - duration)
        if overflow < duration || !looping { emitDue(through: duration, send: send) }
        guard looping else { return true }

        // Wrap at the exact boundary, not at the timer's (possibly late) wakeup. Begin the new
        // pass at index zero so a note at t=0 survives even a late wakeup. After a long system
        // stall, don't send every event of the missed passes; chase the current phase instead.
        send(.cut(score.channels))
        held.removeAll(keepingCapacity: true)
        let phase = overflow.truncatingRemainder(dividingBy: duration)
        anchorHost = now - phase / rate
        anchorSource = 0
        nextOn = 0
        nextOff = 0
        if overflow >= duration { resetCursors(at: phase, send: send) }
        emitDue(through: phase, send: send)
        return false
    }

    private func sourcePosition(at now: TimeInterval) -> TimeInterval {
        anchorSource + max(0, now - anchorHost) * rate
    }

    private mutating func resetCursors(at source: TimeInterval, send: (MIDIPlaybackEvent) -> Void) {
        let notes = score.data.notes
        nextOn = Self.firstIndex(count: notes.count) { notes[$0].startTime >= source }
        let ends = score.endOrder
        nextOff = Self.firstIndex(count: ends.count) { notes[ends[$0]].endTime > source }
        // Recreate each sampler voice once, with the latest still-held velocity when equal
        // pitches overlap. Keep every gate in the release count, without stacking new attacks.
        for i in (0..<nextOn).reversed() where notes[i].endTime > source {
            let note = notes[i]
            let key = Self.voiceKey(note)
            if held[key] == nil {
                emitProgramIfNeeded(for: i, send: send)
                send(.noteOn(note))
            }
            held[key, default: 0] += 1
        }
    }

    private mutating func emitDue(through source: TimeInterval, send: (MIDIPlaybackEvent) -> Void) {
        while true {
            let start = nextStart
            let end = nextEnd
            guard min(start, end) <= source else { return }
            if end <= start {
                let note = score.data.notes[score.endOrder[nextOff]]
                nextOff += 1
                let key = Self.voiceKey(note)
                if let count = held[key] {
                    if count == 1 {
                        held[key] = nil
                        send(.noteOff(note))
                    } else {
                        held[key] = count - 1
                    }
                }
            } else {
                let index = nextOn
                nextOn += 1
                noteOn(index: index, send: send)
            }
        }
    }

    private mutating func noteOn(index: Int, send: (MIDIPlaybackEvent) -> Void) {
        let note = score.data.notes[index]
        // DLS retriggers an already sounding channel/pitch rather than giving it an independently
        // addressable voice. Keep each attack, but don't release it until the last overlapping gate ends.
        emitProgramIfNeeded(for: index, send: send)
        held[Self.voiceKey(note), default: 0] += 1
        send(.noteOn(note))
    }

    private mutating func emitProgramIfNeeded(for noteIndex: Int, send: (MIDIPlaybackEvent) -> Void) {
        let desired = score.notePrograms[noteIndex]
        let channel = Int(desired.channel)
        guard sentPrograms[channel] != desired else { return }
        sentPrograms[channel] = desired
        send(.programChange(desired))
    }

    private static func voiceKey(_ note: MIDINoteEvent) -> UInt16 {
        (UInt16(note.channel) << 8) | UInt16(note.pitch)
    }

    private static func firstIndex(count: Int, atOrAfter: (Int) -> Bool) -> Int {
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if atOrAfter(mid) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }
}
