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

/// Cached with the parsed file. Merge the sorted note starts/ends and channel events without a
/// per-voice timer, sort, or second copy of the score when seeking or changing BPM.
struct MIDIPreviewScore: Sendable {
    let data: MIDIFileData
    let endOrder: [Int]
    let channelEventOrder: [Int]
    let systemExclusiveOrder: [Int]
    let systemExclusiveBytes: Int
    let channels: UInt16
    let initialProgram: UInt8

    init(data: MIDIFileData) {
        self.data = data
        let notes = data.notes
        endOrder = notes.indices.sorted {
            notes[$0].endTime != notes[$1].endTime ? notes[$0].endTime < notes[$1].endTime
                : notes[$0].endOrder < notes[$1].endOrder
        }
        let events = data.channelEvents
        channelEventOrder = events.indices.sorted {
            events[$0].time != events[$1].time ? events[$0].time < events[$1].time
                : events[$0].order < events[$1].order
        }
        let systemEvents = data.systemExclusiveEvents
        systemExclusiveOrder = systemEvents.indices.sorted {
            systemEvents[$0].time != systemEvents[$1].time ? systemEvents[$0].time < systemEvents[$1].time
                : systemEvents[$0].order < systemEvents[$1].order
        }
        systemExclusiveBytes = systemEvents.reduce(0) { $0 + $1.data.count }
        channels = notes.reduce(into: 0) { $0 |= UInt16(1) << $1.channel }
        initialProgram = data.programChanges.first(where: { $0.channel != 9 })?.program ?? 0
    }

    var cacheCost: Int {
        256 + data.notes.count * (MemoryLayout<MIDINoteEvent>.stride + MemoryLayout<Int>.stride)
            + data.programChanges.count * MemoryLayout<MIDIProgramEvent>.stride
            + data.channelEvents.count * (MemoryLayout<MIDIChannelEvent>.stride + MemoryLayout<Int>.stride)
            + data.systemExclusiveEvents.count * (MemoryLayout<MIDISystemExclusiveEvent>.stride + MemoryLayout<Int>.stride)
            + systemExclusiveBytes
    }
}

enum MIDIPlaybackEvent: Equatable {
    case noteOn(MIDINoteEvent)
    case noteOff(MIDINoteEvent)
    case channel(MIDIChannelEvent)
    case systemExclusive(MIDISystemExclusiveEvent)
    case resetPerformanceState(UInt16)
    case cut(UInt16)
}

private struct MIDISeekPerformanceState {
    var noteCuts: [UInt8: (time: TimeInterval, order: UInt32)] = [:]
    var polyphonicPressure: [UInt8: [UInt8: (value: UInt8, time: TimeInterval, order: UInt32)]] = [:]
    var sustainedNotes: [UInt8: [UInt16: [MIDINoteEvent]]] = [:]
}

/// Source-time transport. It runs on a monotonic, unscaled host clock and is independent of the
/// instrument and timer, so the actual event sequence can also be exercised with a deterministic clock.
struct MIDIPlaybackTimeline {
    let score: MIDIPreviewScore
    private(set) var rate: Double
    var looping: Bool
    private var anchorHost: TimeInterval
    private var anchorSource: TimeInterval
    private var nextOn = 0
    private var nextOff = 0
    private var nextChannelEvent = 0
    private var nextSystemExclusive = 0
    private var held: [UInt16: Int] = [:]

    private var duration: TimeInterval { score.data.duration }
    private var nextStart: TimeInterval {
        nextOn < score.data.notes.count ? score.data.notes[nextOn].startTime : .infinity
    }
    private var nextEnd: TimeInterval {
        nextOff < score.endOrder.count ? score.data.notes[score.endOrder[nextOff]].endTime : .infinity
    }
    private var nextChannelTime: TimeInterval {
        nextChannelEvent < score.channelEventOrder.count ? channelEvent(at: nextChannelEvent).time : .infinity
    }
    private var nextSystemExclusiveTime: TimeInterval {
        nextSystemExclusive < score.systemExclusiveOrder.count ? systemExclusiveEvent(at: nextSystemExclusive).time : .infinity
    }

    init(score: MIDIPreviewScore, rate: Double, looping: Bool, offset: TimeInterval, now: TimeInterval) {
        self.score = score
        self.rate = rate
        self.looping = looping
        anchorHost = now
        anchorSource = looping && offset >= score.data.duration ? 0 : offset
    }

    /// Start, or chase notes intersecting the seek point. [start, end) avoids replaying a note
    /// exactly at its end, or starting a note twice exactly at its onset. MIDIPlayer resets the
    /// instrument immediately before this, so reconstruction starts from a known default state.
    mutating func begin(send: (MIDIPlaybackEvent) -> Void) {
        if anchorSource > 0 { resetCursors(at: anchorSource, send: send) }
        emitDue(through: anchorSource, send: send)
    }

    var nextDeadline: TimeInterval {
        anchorHost + (min(duration, nextStart, nextEnd, nextChannelTime, nextSystemExclusiveTime) - anchorSource) / rate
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

        // Wrap at the exact boundary, not at the timer's (possibly late) wakeup. Reset the
        // controller/program state as well as sounding voices. After a long system stall, don't
        // send every event of the missed passes; reconstruct the channel state and chase the phase.
        send(.resetPerformanceState(score.channels))
        held.removeAll(keepingCapacity: true)
        let phase = overflow.truncatingRemainder(dividingBy: duration)
        anchorHost = now - phase / rate
        anchorSource = 0
        nextOn = 0
        nextOff = 0
        nextChannelEvent = 0
        nextSystemExclusive = 0
        if overflow >= duration { resetCursors(at: phase, send: send) }
        emitDue(through: phase, send: send)
        return false
    }

    private func sourcePosition(at now: TimeInterval) -> TimeInterval {
        anchorSource + max(0, now - anchorHost) * rate
    }

    private func channelEvent(at orderedIndex: Int) -> MIDIChannelEvent {
        score.data.channelEvents[score.channelEventOrder[orderedIndex]]
    }

    private func systemExclusiveEvent(at orderedIndex: Int) -> MIDISystemExclusiveEvent {
        score.data.systemExclusiveEvents[score.systemExclusiveOrder[orderedIndex]]
    }

    private mutating func resetCursors(at source: TimeInterval, send: (MIDIPlaybackEvent) -> Void) {
        let notes = score.data.notes
        nextOn = Self.firstIndex(count: notes.count) { notes[$0].startTime >= source }
        let ends = score.endOrder
        nextOff = Self.firstIndex(count: ends.count) { notes[ends[$0]].endTime > source }
        let events = score.channelEventOrder
        nextChannelEvent = Self.firstIndex(count: events.count) { channelEvent(at: $0).time >= source }
        let systemEvents = score.systemExclusiveOrder
        nextSystemExclusive = Self.firstIndex(count: systemEvents.count) { systemExclusiveEvent(at: $0).time >= source }
        for orderedIndex in 0..<nextSystemExclusive {
            let original = systemExclusiveEvent(at: orderedIndex)
            guard original.time < source else { continue }
            send(.systemExclusive(MIDISystemExclusiveEvent(time: source, data: original.data)))
        }
        let performanceState = emitChannelState(before: source, send: send)

        // A note whose key release was captured by the sustain pedal still sounds after its
        // authored end. Re-attack it and immediately re-send that key-off while the reconstructed
        // pedal is down, so the later pedal release terminates it rather than leaving a stuck key.
        for channel in performanceState.sustainedNotes.keys.sorted() {
            for key in performanceState.sustainedNotes[channel]?.keys.sorted() ?? [] {
                guard let notes = performanceState.sustainedNotes[channel]?[key] else { continue }
                for note in notes {
                    send(.noteOn(note))
                    send(.noteOff(note))
                }
            }
        }

        // Recreate each instrument voice once, with the latest still-held velocity when equal
        // pitches overlap. Keep every gate in the release count, without stacking new attacks.
        // A channel-mode All Notes/All Sound Off before the seek ended the key-held gate even
        // when the authored SMF note extends beyond it. Sustain-held tails are handled separately.
        for i in (0..<nextOn).reversed() where notes[i].endTime > source {
            let note = notes[i]
            if let cut = performanceState.noteCuts[note.channel],
               cut.time > note.startTime || (cut.time == note.startTime && cut.order > note.startOrder) {
                continue
            }
            let key = Self.voiceKey(note)
            if held[key] == nil {
                send(.noteOn(note))
                if let pressure = performanceState.polyphonicPressure[note.channel]?[note.pitch],
                   pressure.time > note.startTime || (pressure.time == note.startTime && pressure.order > note.startOrder) {
                    send(.channel(MIDIChannelEvent(time: source, channel: note.channel, kind: .polyphonicPressure,
                                                   data1: note.pitch, data2: pressure.value)))
                }
            }
            held[key, default: 0] += 1
        }
    }

    @discardableResult
    private func emitChannelState(before source: TimeInterval, send: (MIDIPlaybackEvent) -> Void) -> MIDISeekPerformanceState {
        struct PerformanceState {
            var pendingBankMSB: UInt8?
            var pendingBankLSB: UInt8?
            var program: UInt8?
            var programBankMSB: UInt8?
            var programBankLSB: UInt8?
            var controllers: [UInt8: UInt8] = [:]
            var parameterEvents: [MIDIChannelEvent] = []
            var modeEvents: [MIDIChannelEvent] = []
            var resetAllControllers = false
            var pitchBend: UInt16?
            var channelPressure: UInt8?
            var polyphonicPressure: [UInt8: (value: UInt8, time: TimeInterval, order: UInt32)] = [:]
        }

        var states: [UInt8: PerformanceState] = [:]
        var sustainControlEvents: [MIDIChannelEvent] = []
        var result = MIDISeekPerformanceState()
        for orderedIndex in 0..<nextChannelEvent {
            let event = channelEvent(at: orderedIndex)
            guard event.time < source else { continue }
            var state = states[event.channel] ?? PerformanceState()
            if event.kind == .controlChange, event.data1 == 120 || event.data1 >= 123 {
                result.noteCuts[event.channel] = (event.time, event.order)
            }
            if event.kind == .controlChange,
               event.data1 == 64 || event.data1 == 120 || event.data1 == 121 || event.data1 >= 123 {
                sustainControlEvents.append(event)
            }
            switch event.kind {
            case .controlChange:
                if event.data1 == 121 {
                    // RP-015: performance controllers, pitch/pressure and the RPN/NRPN selection reset;
                    // bank, volume and pan explicitly do not. Model the reset while scanning so stale
                    // pre-reset automation is not replayed after a seek.
                    state.resetAllControllers = true
                    state.controllers = state.controllers.filter { [0, 7, 10, 32, 39, 42].contains($0.key) }
                    state.parameterEvents.removeAll()
                    state.pitchBend = nil
                    state.channelPressure = nil
                    state.polyphonicPressure.removeAll()
                    states[event.channel] = state
                    continue
                }
                if event.data1 == 0 {
                    state.pendingBankMSB = event.data2
                    state.pendingBankLSB = nil // A fresh MSB invalidates the prior 14-bit LSB.
                    state.controllers[32] = nil
                }
                if event.data1 == 32 { state.pendingBankLSB = event.data2 }
                // RPN/NRPN selection and Data Entry are order-dependent as a sequence. Retain those
                // events exactly; independent continuous controllers below only need their final value.
                if event.data1 == 6 || event.data1 == 38 || (96...101).contains(event.data1) {
                    state.parameterEvents.append(event)
                } else if event.data1 == 122 || event.data1 >= 124 {
                    state.modeEvents.append(event)
                } else {
                    if event.data1 < 32 { state.controllers[event.data1 + 32] = nil }
                    state.controllers[event.data1] = event.data2
                }
            case .programChange:
                state.program = event.data1
                state.programBankMSB = state.pendingBankMSB
                state.programBankLSB = state.pendingBankLSB
            case .pitchBend:
                state.pitchBend = (UInt16(event.data2) << 7) | UInt16(event.data1)
            case .channelPressure:
                state.channelPressure = event.data1
            case .polyphonicPressure:
                state.polyphonicPressure[event.data1] = (event.data2, event.time, event.order)
            }
            states[event.channel] = state
        }

        func event(_ channel: UInt8, _ kind: MIDIChannelEventKind, _ data1: UInt8, _ data2: UInt8 = 0) -> MIDIChannelEvent {
            MIDIChannelEvent(time: source, channel: channel, kind: kind, data1: data1, data2: data2)
        }

        for channel: UInt8 in 0..<16 where score.channels & (1 << channel) != 0 {
            guard let state = states[channel] else { continue }
            if let program = state.program {
                if let msb = state.programBankMSB { send(.channel(event(channel, .controlChange, 0, msb))) }
                if let lsb = state.programBankLSB { send(.channel(event(channel, .controlChange, 32, lsb))) }
                send(.channel(event(channel, .programChange, program)))
            }
            if state.pendingBankMSB != state.programBankMSB, let msb = state.pendingBankMSB {
                send(.channel(event(channel, .controlChange, 0, msb)))
            }
            if state.pendingBankLSB != state.programBankLSB, let lsb = state.pendingBankLSB {
                send(.channel(event(channel, .controlChange, 32, lsb)))
            }
            if state.resetAllControllers {
                send(.channel(event(channel, .controlChange, 121, 0)))
            }
            for parameterEvent in state.parameterEvents {
                send(.channel(MIDIChannelEvent(time: source, channel: channel, kind: .controlChange,
                                               data1: parameterEvent.data1, data2: parameterEvent.data2)))
            }
            for modeEvent in state.modeEvents {
                send(.channel(MIDIChannelEvent(time: source, channel: channel, kind: .controlChange,
                                               data1: modeEvent.data1, data2: modeEvent.data2)))
            }
            for controller in state.controllers.keys.sorted() where controller != 0 && controller != 32 && controller < 120 {
                if let value = state.controllers[controller] {
                    send(.channel(event(channel, .controlChange, controller, value)))
                }
            }
            if let bend = state.pitchBend {
                send(.channel(event(channel, .pitchBend, UInt8(bend & 0x7F), UInt8((bend >> 7) & 0x7F))))
            }
            if let pressure = state.channelPressure {
                send(.channel(event(channel, .channelPressure, pressure)))
            }
        }
        for (channel, pressures) in states {
            result.polyphonicPressure[channel] = pressures.polyphonicPressure
        }
        result.sustainedNotes = sustainedNotes(before: source, controlEvents: sustainControlEvents)
        return result
    }

    /// Reconstruct notes whose key-off was absorbed by sustain before the seek point. This scans
    /// note starts/ends together with pedal and mode messages so All Notes Off has the same meaning
    /// as in the original transport: it releases currently held keys, but sustain-held tails remain
    /// until pedal release; only All Sound Off cuts them immediately.
    private func sustainedNotes(before source: TimeInterval,
                                controlEvents: [MIDIChannelEvent]) -> [UInt8: [UInt16: [MIDINoteEvent]]] {
        guard controlEvents.contains(where: { $0.data1 == 64 && $0.data2 >= 64 }) else { return [:] }
        var sustained: [UInt8: [UInt16: [MIDINoteEvent]]] = [:]
        var active: [UInt8: [UInt16: [MIDINoteEvent]]] = [:]
        var pedalDown: [UInt8: (time: TimeInterval, order: UInt32)] = [:]
        var nextStartIndex = 0
        var nextEndIndex = 0
        var nextEventIndex = 0

        while true {
            let start = nextStartIndex < score.data.notes.count && score.data.notes[nextStartIndex].startTime < source
                ? score.data.notes[nextStartIndex] : nil
            let end: MIDINoteEvent?
            if nextEndIndex < score.endOrder.count {
                let candidate = score.data.notes[score.endOrder[nextEndIndex]]
                end = candidate.endTime < source ? candidate : nil
            } else {
                end = nil
            }
            let controller = nextEventIndex < controlEvents.count ? controlEvents[nextEventIndex] : nil
            guard start != nil || end != nil || controller != nil else { break }

            var kind = 0 // synthetic zero-order priority: end, controller, start; parsed SMF order is normally unique
            var bestTime = TimeInterval.infinity
            var bestOrder = UInt32.max
            var bestPriority = Int.max
            func consider(_ candidate: Int, _ time: TimeInterval?, _ order: UInt32, _ priority: Int) {
                guard let time else { return }
                if time < bestTime || (time == bestTime
                    && (order < bestOrder || (order == bestOrder && priority < bestPriority))) {
                    kind = candidate
                    bestTime = time
                    bestOrder = order
                    bestPriority = priority
                }
            }
            consider(0, end?.endTime, end?.endOrder ?? 0, 0)
            consider(1, controller?.time, controller?.order ?? 0, 1)
            consider(2, start?.startTime, start?.startOrder ?? 0, 2)

            if kind == 0, let note = end {
                nextEndIndex += 1
                let key = Self.voiceKey(note)
                var wasActive = false
                if var channelActive = active[note.channel], var keyNotes = channelActive[key],
                   let index = keyNotes.firstIndex(of: note) {
                    keyNotes.remove(at: index)
                    wasActive = true
                    if keyNotes.isEmpty { channelActive[key] = nil } else { channelActive[key] = keyNotes }
                    active[note.channel] = channelActive
                }
                if wasActive, pedalDown[note.channel] != nil {
                    sustained[note.channel, default: [:]][key, default: []].append(note)
                }
            } else if kind == 1, let event = controller {
                nextEventIndex += 1
                switch event.data1 {
                case 64:
                    if event.data2 >= 64 {
                        pedalDown[event.channel] = (event.time, event.order)
                    } else {
                        pedalDown[event.channel] = nil
                        sustained[event.channel] = nil
                    }
                case 120:
                    active[event.channel] = nil
                    sustained[event.channel] = nil
                case 121:
                    pedalDown[event.channel] = nil
                    sustained[event.channel] = nil
                default: // 123...127: All Notes Off releases keys; sustain keeps their tails alive.
                    if pedalDown[event.channel] != nil, let channelActive = active[event.channel] {
                        for (key, notes) in channelActive {
                            sustained[event.channel, default: [:]][key, default: []].append(contentsOf: notes)
                        }
                    }
                    active[event.channel] = nil
                }
            } else if let note = start {
                nextStartIndex += 1
                let key = Self.voiceKey(note)
                active[note.channel, default: [:]][key, default: []].append(note)
            }
        }
        return sustained
    }

    private mutating func emitDue(through source: TimeInterval, send: (MIDIPlaybackEvent) -> Void) {
        while true {
            var kind = 0 // 0: note-off, 1: channel event, 2: note-on, 3: SysEx; priority only matters for synthetic zero-order data.
            var bestTime = nextEnd
            var bestOrder = nextOff < score.endOrder.count ? score.data.notes[score.endOrder[nextOff]].endOrder : UInt32.max
            var bestPriority = 0

            func consider(_ candidate: Int, _ time: TimeInterval, _ order: UInt32, _ priority: Int) {
                guard time.isFinite else { return }
                let better = time < bestTime
                    || (time == bestTime && (order < bestOrder || (order == bestOrder && priority < bestPriority)))
                if better {
                    kind = candidate
                    bestTime = time
                    bestOrder = order
                    bestPriority = priority
                }
            }

            if nextChannelEvent < score.channelEventOrder.count {
                let event = channelEvent(at: nextChannelEvent)
                consider(1, event.time, event.order, 1)
            }
            if nextOn < score.data.notes.count {
                let note = score.data.notes[nextOn]
                consider(2, note.startTime, note.startOrder, 2)
            }
            if nextSystemExclusive < score.systemExclusiveOrder.count {
                let event = systemExclusiveEvent(at: nextSystemExclusive)
                consider(3, event.time, event.order, 3)
            }
            guard bestTime <= source else { return }

            switch kind {
            case 0:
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
            case 1:
                let event = channelEvent(at: nextChannelEvent)
                send(.channel(event))
                if event.kind == .controlChange, event.data1 == 120 || event.data1 >= 123 {
                    held = held.filter { UInt8($0.key >> 8) != event.channel }
                }
                nextChannelEvent += 1
            case 3:
                send(.systemExclusive(systemExclusiveEvent(at: nextSystemExclusive)))
                nextSystemExclusive += 1
            default:
                let note = score.data.notes[nextOn]
                nextOn += 1
                noteOn(note, send: send)
            }
        }
    }

    private mutating func noteOn(_ note: MIDINoteEvent, send: (MIDIPlaybackEvent) -> Void) {
        // DLS retriggers an already sounding channel/pitch rather than giving it an independently
        // addressable voice. Keep each attack, but don't release it until the last overlapping gate ends.
        held[Self.voiceKey(note), default: 0] += 1
        send(.noteOn(note))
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
