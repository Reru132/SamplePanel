import Foundation

/// Source seconds are already integrated through the SMF tempo map. Scaling every tempo by
/// the same amount is equivalent to changing the slope of this clock, without rewriting MIDI.
struct MIDIPreviewTiming {
    let rate: Double
    let tempoState: PreviewTempoState
    let duration: TimeInterval

    init(data: MIDIFileData, config: TempoAdaptationConfig) {
        tempoState = TempoAdaptationPolicy.midiPreviewState(sourceBPM: data.previewSourceBPM, config: config)
        if case .adapted(_, _, let previewRate) = tempoState { rate = previewRate } else { rate = 1 }
        duration = data.duration / rate
    }
}

struct MIDIPreviewScore: Sendable {
    let data: MIDIFileData
    let endOrder: [Int]
    let channels: UInt16

    init(data: MIDIFileData) {
        self.data = data
        let notes = data.notes
        endOrder = notes.indices.sorted {
            let a = notes[$0], b = notes[$1]
            return a.endTime != b.endTime ? a.endTime < b.endTime : a.endOrder < b.endOrder
        }
        var used = notes.reduce(into: UInt16(0)) { $0 |= 1 << $1.channel }
        for event in data.performance where event.message != .reset { used |= 1 << event.message.channel }
        channels = used
    }

    // Keep routine sample scrubs synchronous; prepare dense scores outside the UI/session lock.
    var prefersAsyncSeek: Bool { data.notes.count * 2 + data.performance.count > 8192 }

    var cacheCost: Int {
        256 + data.notes.count * (MemoryLayout<MIDINoteEvent>.stride + MemoryLayout<Int>.stride)
            + data.performance.count * MemoryLayout<MIDIPerformanceEvent>.stride
    }
}

enum MIDIPlaybackEvent: Equatable {
    case noteOn(MIDINoteEvent)
    case noteOff(MIDINoteEvent)
    case channel(MIDIMessage)
    case reset(UInt16)
    case cut(UInt16)
}

/// Merge three sorted views without allocating a second timeline. The parser supplies a common
/// order across tracks; the end/message/start tie-breaker is only needed for synthetic notes.
private struct MIDICursor {
    enum Item {
        case start(Int), end(Int), performance(Int)
    }
    var on = 0
    var off = 0
    var performance = 0

    func endTime(_ score: MIDIPreviewScore) -> TimeInterval {
        off < score.endOrder.count ? score.data.notes[score.endOrder[off]].endTime : .infinity
    }
    func messageTime(_ score: MIDIPreviewScore) -> TimeInterval {
        performance < score.data.performance.count ? score.data.performance[performance].time : .infinity
    }
    func startTime(_ score: MIDIPreviewScore) -> TimeInterval {
        on < score.data.notes.count ? score.data.notes[on].startTime : .infinity
    }

    mutating func pop(_ score: MIDIPreviewScore, until source: TimeInterval, inclusive: Bool) -> Item? {
        let notes = score.data.notes
        let end = endTime(score), start = startTime(score), message = messageTime(score)
        let time = min(end, start, message)
        guard time < source || (inclusive && time == source) else { return nil }
        func precedes(_ time: TimeInterval, _ order: UInt32, _ other: TimeInterval, _ otherOrder: UInt32) -> Bool {
            time < other || (time == other && order <= otherOrder)
        }
        let endOrder = end == time ? notes[score.endOrder[off]].endOrder : .max
        let startOrder = start == time ? notes[on].startOrder : .max
        let messageOrder = message == time ? score.data.performance[performance].order : .max
        if end == time && precedes(end, endOrder, start, startOrder) && precedes(end, endOrder, message, messageOrder) {
            defer { off += 1 }
            return .end(score.endOrder[off])
        }
        if message == time && precedes(message, messageOrder, start, startOrder) {
            defer { performance += 1 }
            return .performance(performance)
        }
        defer { on += 1 }
        return .start(on)
    }
}

private struct MIDIGates {
    struct Gate { var count: Int; var attack: Int }
    private(set) var held: [UInt16: Gate] = [:]
    private var firstValidStart = [Int](repeating: 0, count: 16)

    static func key(_ note: MIDINoteEvent) -> UInt16 { UInt16(note.channel) << 8 | UInt16(note.pitch) }

    mutating func start(_ index: Int, key: UInt16) {
        held[key] = Gate(count: (held[key]?.count ?? 0) + 1, attack: index)
    }

    mutating func end(_ index: Int, key: UInt16) -> Int? {
        // Ordinal of the note's start in score order, not its release. A late key-off for a
        // voice killed by a channel-mode/reset message must never terminate a new attack.
        guard index >= firstValidStart[Int(key >> 8)], var gate = held[key] else { return nil }
        if gate.count == 1 {
            held[key] = nil
            return gate.attack
        }
        gate.count -= 1
        held[key] = gate
        return nil
    }

    mutating func cut(channel: UInt8, nextOn: Int) {
        firstValidStart[Int(channel)] = nextOn
        if !held.isEmpty { held = held.filter { UInt8($0.key >> 8) != channel } }
    }

    mutating func reset(nextOn: Int) {
        held.removeAll(keepingCapacity: true)
        for channel in firstValidStart.indices { firstValidStart[channel] = nextOn }
    }
}

/// Deadline-driven source transport, independent of AVFAudio. The same cursor and gate logic
/// drive ordinary playback and reconstruct the state at a scrub point.
struct MIDIPlaybackTimeline {
    let score: MIDIPreviewScore
    private(set) var rate: Double
    var looping: Bool
    private var anchorHost: TimeInterval
    private var anchorSource: TimeInterval
    private var cursor = MIDICursor()
    private var gates = MIDIGates()
    private var sustain: UInt16 = 0
    private var sostenuto: UInt16 = 0

    private var duration: TimeInterval { score.data.duration }

    init(score: MIDIPreviewScore, rate: Double, looping: Bool, offset: TimeInterval, now: TimeInterval) {
        self.score = score
        self.rate = rate
        self.looping = looping
        anchorHost = now
        anchorSource = looping && offset >= score.data.duration ? 0 : offset
    }

    @discardableResult
    mutating func begin(isCancelled: () -> Bool = { false }, send: (MIDIPlaybackEvent) -> Void) -> Bool {
        if anchorSource > 0, !chase(to: anchorSource, isCancelled: isCancelled, send: send) { return false }
        guard !isCancelled() else { return false }
        emitDue(through: anchorSource, send: send)
        return true
    }

    var nextDeadline: TimeInterval {
        let next = min(duration, cursor.startTime(score), cursor.endTime(score), cursor.messageTime(score))
        return anchorHost + (next - anchorSource) / rate
    }

    func position(at now: TimeInterval) -> TimeInterval {
        let source = sourcePosition(at: now)
        return looping && source >= duration ? source.truncatingRemainder(dividingBy: duration) : min(duration, source)
    }

    mutating func setRate(_ newRate: Double, at now: TimeInterval) {
        anchorSource = position(at: now)
        anchorHost = now
        rate = newRate
    }

    mutating func advance(to now: TimeInterval, send: (MIDIPlaybackEvent) -> Void) -> Bool {
        let source = sourcePosition(at: now)
        let due = source + min(1e-8 * rate, duration / 4) // inverse-clock round-off
        if due < duration {
            emitDue(through: due, send: send)
            return false
        }
        let overflow = max(0, source - duration)
        if overflow < duration || !looping { emitDue(through: duration, send: send) }
        guard looping else {
            // SMFs may end with a pedal still down. Let the natural release ring out, but
            // don't leave an indefinitely sustained voice with no scheduled pedal-up.
            for channel: UInt8 in 0..<16 {
                if sustain & (1 << channel) != 0 { send(.channel(MIDIMessage(0xb0 | channel, 64, 0))) }
                if sostenuto & (1 << channel) != 0 { send(.channel(MIDIMessage(0xb0 | channel, 66, 0))) }
            }
            return true
        }

        send(.reset(score.channels))
        cursor = MIDICursor()
        resetVoices()
        let phase = overflow.truncatingRemainder(dividingBy: duration)
        anchorHost = now - phase / rate
        anchorSource = 0
        // After a system stall, chase the phase rather than burst all the missed passes.
        if overflow >= duration { _ = chase(to: phase, send: send) }
        emitDue(through: phase, send: send)
        return false
    }

    /// The host may prepare a seek before taking the output lock. Start its clock only when
    /// the prepared MIDI messages actually go to the device.
    mutating func setStartHost(_ now: TimeInterval) { anchorHost = now }

    private func sourcePosition(at now: TimeInterval) -> TimeInterval {
        anchorSource + max(0, now - anchorHost) * rate
    }

    private mutating func resetVoices() {
        gates.reset(nextOn: cursor.on)
        sustain = 0
        sostenuto = 0
    }

    private mutating func chase(to source: TimeInterval, isCancelled: () -> Bool = { false },
                                send: (MIDIPlaybackEvent) -> Void) -> Bool {
        var state: MIDIChase? = MIDIChase()
        var processed = 0
        while let item = cursor.pop(score, until: source, inclusive: false) {
            if processed & 1023 == 0, isCancelled() { return false }
            processed += 1
            apply(item, chase: &state, send: send)
        }
        guard !isCancelled() else { return false }
        if sustain == 0, sostenuto == 0, cursor.messageTime(score) > source {
            // The ordinary half-open note interval excludes a key-off exactly at the seek.
            while cursor.endTime(score) == source {
                let index = score.endOrder[cursor.off]
                cursor.off += 1
                _ = gates.end(index, key: MIDIGates.key(score.data.notes[index]))
            }
        }
        state?.restore(held: gates.held.mapValues(\.attack), score: score, send: send)
        return true
    }

    private mutating func emitDue(through source: TimeInterval, send: (MIDIPlaybackEvent) -> Void) {
        var noChase: MIDIChase?
        while let item = cursor.pop(score, until: source, inclusive: true) { apply(item, chase: &noChase, send: send) }
    }

    private mutating func apply(_ item: MIDICursor.Item, chase: inout MIDIChase?, send: (MIDIPlaybackEvent) -> Void) {
        switch item {
        case .start(let i):
            let note = score.data.notes[i]
            let key = MIDIGates.key(note)
            gates.start(i, key: key)
            if chase != nil { chase?.attack(key: key, channel: note.channel) } else { send(.noteOn(note)) }
        case .end(let i):
            let note = score.data.notes[i]
            let key = MIDIGates.key(note)
            if let attack = gates.end(i, key: key) {
                if chase != nil { chase?.release(key: key, attack: attack, sustained: sustain & (1 << note.channel) != 0) }
                else { send(.noteOff(note)) }
            }
        case .performance(let i):
            let message = score.data.performance[i].message
            if message == .reset {
                resetVoices()
                if chase != nil { chase = MIDIChase() } else { send(.reset(score.channels)) }
                return
            }
            let bit = UInt16(1) << message.channel
            if message.kind == 0xb0 {
                switch message.data1 {
                case 64: sustain = message.data2 >= 64 ? sustain | bit : sustain & ~bit
                case 66: sostenuto = message.data2 >= 64 ? sostenuto | bit : sostenuto & ~bit
                case 121: sustain &= ~bit; sostenuto &= ~bit
                default: break
                }
            }
            if message.releasesKeys {
                if chase != nil {
                    let leaveTail = message.data1 != 120 && sustain & bit != 0
                    for (key, gate) in gates.held where UInt8(key >> 8) == message.channel {
                        chase?.release(key: key, attack: gate.attack, sustained: leaveTail)
                    }
                }
                gates.cut(channel: message.channel, nextOn: cursor.on)
            }
            if chase != nil { chase?.control(message, index: i) } else { send(.channel(message)) }
        }
    }
}
