/// Source-time reconstruction for the system DLS synth. Retains state, not a backlog of messages:
/// at most one controller value and one addressable voice per channel/key, plus standard GM RPNs.
/// The synth still receives every authored channel event during uninterrupted playback.
struct MIDIChase {
    struct Pair: Equatable {
        var msb: UInt8?
        var lsb: UInt8?
        var msbWasLast = false

        mutating func set(_ value: UInt8, isMSB: Bool) {
            if isMSB { msb = value } else { lsb = value }
            msbWasLast = isMSB
        }

        func emit(_ high: UInt8, _ low: UInt8, on status: UInt8, send: (MIDIPlaybackEvent) -> Void) {
            func top() { if let msb { send(.channel(MIDIMessage(status, high, msb))) } }
            func bottom() { if let lsb { send(.channel(MIDIMessage(status, low, lsb))) } }
            if msbWasLast { bottom(); top() } else { top(); bottom() }
        }
    }

    struct Patch: Equatable {
        var bank = Pair(msb: 0, lsb: 0)
        var program: UInt8 = 0

        func emit(channel: UInt8, send: (MIDIPlaybackEvent) -> Void) {
            bank.emit(0, 32, on: 0xb0 | channel, send: send)
            send(.channel(MIDIMessage(0xc0 | channel, program)))
        }
    }

    struct PatchSelection {
        var patch = Patch()
        var pending = Pair(msb: 0, lsb: 0)

        @discardableResult
        mutating func select(_ message: MIDIMessage) -> Bool {
            switch message.kind {
            case 0xc0: patch = Patch(bank: pending, program: message.data1)
            case 0xb0 where message.data1 == 0 || message.data1 == 32:
                pending.set(message.data2, isMSB: message.data1 == 0)
            default: return false
            }
            return true
        }
    }

    private struct Parameters {
        private var rpn = Pair(msb: 127, lsb: 127)
        private var nrpn = Pair(msb: 127, lsb: 127)
        private var registered: Bool?
        // Pitch-bend sensitivity, fine tuning and coarse tuning. DLS implements absolute
        // Data Entry for these; increment/decrement and device-specific NRPN aren't chased.
        private var values: [UInt8: Pair] = [:]

        mutating func record(_ controller: UInt8, _ value: UInt8) {
            switch controller {
            case 100, 101:
                registered = true
                rpn.set(value, isMSB: controller == 101)
            case 98, 99:
                registered = false
                nrpn.set(value, isMSB: controller == 99)
            case 6, 38:
                if registered == true, rpn.msb == 0, let address = rpn.lsb, address <= 2 {
                    values[address, default: Pair()].set(value, isMSB: controller == 6)
                }
            default: break
            }
        }

        func emit(on status: UInt8, send: (MIDIPlaybackEvent) -> Void) {
            for address: UInt8 in 0...2 {
                if let value = values[address] {
                    Pair(msb: 0, lsb: address).emit(101, 100, on: status, send: send)
                    value.emit(6, 38, on: status, send: send)
                }
            }
            // Restore the selector too: an authored Data Entry after the seek can omit it.
            if registered == true {
                nrpn.emit(99, 98, on: status, send: send)
                rpn.emit(101, 100, on: status, send: send)
            } else if registered == false {
                rpn.emit(101, 100, on: status, send: send)
                nrpn.emit(99, 98, on: status, send: send)
            }
        }
    }

    private struct Channel {
        var selection = PatchSelection()
        var controllers: [UInt8: Int] = [:] // latest event index of each persistent CC
        var parameters = Parameters()
        var bend: MIDIMessage?
        var pressure: MIDIMessage?
        var keyPressure: [UInt8: Int] = [:]

        mutating func record(_ message: MIDIMessage, index: Int) {
            if selection.select(message) { return }
            switch message.kind {
            case 0xa0: keyPressure[message.data1] = index
            case 0xb0:
                switch message.data1 {
                case 6, 38, 96...101: parameters.record(message.data1, message.data2)
                case 120, 123: break // one-shot commands, not chased
                case 121:
                    // Keep CC121 in order relative to volume/effects/etc. Let DLS decide which
                    // ordinary CC values survive it rather than approximating those rules.
                    controllers[121] = index
                    parameters = Parameters()
                    bend = nil
                    pressure = nil
                    keyPressure.removeAll(keepingCapacity: true)
                case 124, 125: controllers[124] = index // last Omni mode
                case 126, 127: controllers[126] = index // last Mono/Poly mode
                default: controllers[message.data1] = index
                }
            case 0xd0: pressure = message
            case 0xe0: bend = message
            default: break
            }
        }
    }

    private var channels = [Channel](repeating: Channel(), count: 16)
    private var patchesAtAttack: [UInt16: Patch] = [:]
    private var tails: [UInt16: (index: Int, patch: Patch)] = [:]

    mutating func attack(key: UInt16, channel: UInt8) {
        tails[key] = nil
        patchesAtAttack[key] = channels[Int(channel)].selection.patch
    }

    mutating func release(key: UInt16, attack: Int, sustained: Bool) {
        if let patch = patchesAtAttack.removeValue(forKey: key), sustained { tails[key] = (attack, patch) }
    }

    mutating func control(_ message: MIDIMessage, index: Int) {
        if message.kind == 0xb0,
           message.data1 == 120 || message.data1 == 121 || (message.data1 == 64 && message.data2 < 64),
           !tails.isEmpty {
            tails = tails.filter { UInt8($0.key >> 8) != message.channel }
        }
        channels[Int(message.channel)].record(message, index: index)
    }

    func restore(held: [UInt16: Int], score: MIDIPreviewScore, send: (MIDIPlaybackEvent) -> Void) {
        var loaded = [Patch](repeating: Patch(), count: 16)
        for channel in channels.indices where score.channels & (1 << channel) != 0 {
            let state = channels[channel]
            for index in state.controllers.values.sorted() { send(.channel(score.data.performance[index].message)) }
            state.parameters.emit(on: 0xb0 | UInt8(channel), send: send)
            if let message = state.bend { send(.channel(message)) }
            if let message = state.pressure { send(.channel(message)) }
        }

        func load(_ patch: Patch, channel: UInt8) {
            if loaded[Int(channel)] != patch {
                patch.emit(channel: channel, send: send)
                loaded[Int(channel)] = patch
            }
        }
        let voices = (Array(held.values) + tails.values.map(\.index)).sorted()
        for index in voices {
            let note = score.data.notes[index]
            let key = UInt16(note.channel) << 8 | UInt16(note.pitch)
            let tail = tails[key]
            load(tail?.patch ?? patchesAtAttack[key] ?? Patch(), channel: note.channel)
            send(.noteOn(note))
            if let pressure = channels[Int(note.channel)].keyPressure[note.pitch] {
                let event = score.data.performance[pressure]
                if event.time > note.startTime || (event.time == note.startTime && event.order > note.startOrder) {
                    send(.channel(event.message))
                }
            }
            if tail != nil { send(.noteOff(note)) }
        }
        for channel in channels.indices where score.channels & (1 << channel) != 0 {
            let state = channels[channel]
            load(state.selection.patch, channel: UInt8(channel))
            if state.selection.pending != state.selection.patch.bank {
                state.selection.pending.emit(0, 32, on: 0xb0 | UInt8(channel), send: send)
            }
        }
    }
}
