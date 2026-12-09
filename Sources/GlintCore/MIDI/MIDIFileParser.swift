import Foundation

public struct MIDINoteEvent: Equatable, Sendable {
    public let startTime: TimeInterval
    public let endTime: TimeInterval
    public let pitch: UInt8
    public let velocity: UInt8
    public let channel: UInt8
    let startOrder: UInt32
    let endOrder: UInt32

    public var duration: TimeInterval { endTime - startTime }
    public var isPercussion: Bool { channel == 9 } // GM Channel 10 (0-indexed 9)

    public init(startTime: TimeInterval, duration: TimeInterval, pitch: UInt8, velocity: UInt8, channel: UInt8) {
        self.init(startTime: startTime, endTime: startTime + max(0, duration), pitch: pitch, velocity: velocity, channel: channel)
    }

    init(startTime: TimeInterval, endTime: TimeInterval, pitch: UInt8, velocity: UInt8, channel: UInt8,
         startOrder: UInt32 = 0, endOrder: UInt32 = 0) {
        self.startTime = startTime
        self.endTime = endTime
        self.pitch = pitch
        self.velocity = velocity
        self.channel = channel
        self.startOrder = startOrder
        self.endOrder = endOrder
    }
}

public struct MIDIProgramEvent: Equatable, Sendable {
    public let time: TimeInterval
    public let channel: UInt8
    public let program: UInt8

    public init(time: TimeInterval, channel: UInt8, program: UInt8) {
        self.time = time
        self.channel = channel
        self.program = program
    }
}

public enum MIDIChannelEventKind: UInt8, Equatable, Sendable {
    case polyphonicPressure = 0xA0
    case controlChange = 0xB0
    case programChange = 0xC0
    case channelPressure = 0xD0
    case pitchBend = 0xE0
}

public struct MIDIChannelEvent: Equatable, Sendable {
    public let time: TimeInterval
    public let channel: UInt8
    public let kind: MIDIChannelEventKind
    public let data1: UInt8
    public let data2: UInt8
    let order: UInt32

    public init(time: TimeInterval, channel: UInt8, kind: MIDIChannelEventKind, data1: UInt8, data2: UInt8 = 0) {
        self.init(time: time, channel: channel, kind: kind, data1: data1, data2: data2, order: 0)
    }

    init(time: TimeInterval, channel: UInt8, kind: MIDIChannelEventKind, data1: UInt8, data2: UInt8, order: UInt32) {
        self.time = time
        self.channel = channel
        self.kind = kind
        self.data1 = data1
        self.data2 = data2
        self.order = order
    }
}

public struct MIDISystemExclusiveEvent: Equatable, Sendable {
    public let time: TimeInterval
    /// Complete message, including the leading F0 and terminating F7 bytes required by AVFAudio.
    public let data: Data
    let order: UInt32

    public init(time: TimeInterval, data: Data) {
        self.init(time: time, data: data, order: 0)
    }

    init(time: TimeInterval, data: Data, order: UInt32) {
        self.time = time
        self.data = data
        self.order = order
    }
}

public struct MIDIFileData: Equatable, Sendable {
    public let notes: [MIDINoteEvent]
    public let programChanges: [MIDIProgramEvent]
    public let channelEvents: [MIDIChannelEvent]
    public let systemExclusiveEvents: [MIDISystemExclusiveEvent]
    public let duration: TimeInterval
    public let initialBPM: Double
    public let hasExplicitTempo: Bool

    var previewSourceBPM: Double? { notes.isEmpty || duration <= 0 ? nil : initialBPM }
    public let trackCount: Int
    public let timeSignature: String
    public let keySignature: MusicalKey?
    public let minPitch: UInt8
    public let maxPitch: UInt8

    public var metadata: MIDIMetadata {
        MIDIMetadata(
            duration: duration, bpm: initialBPM, hasExplicitTempo: hasExplicitTempo,
            trackCount: trackCount, noteCount: notes.count,
            timeSignature: timeSignature, keySignature: keySignature
        )
    }

    public init(
        notes: [MIDINoteEvent],
        programChanges: [MIDIProgramEvent],
        channelEvents: [MIDIChannelEvent]? = nil,
        systemExclusiveEvents: [MIDISystemExclusiveEvent]? = nil,
        duration: TimeInterval,
        initialBPM: Double,
        hasExplicitTempo: Bool = true,
        trackCount: Int,
        timeSignature: String,
        keySignature: MusicalKey? = nil,
        minPitch: UInt8,
        maxPitch: UInt8
    ) {
        self.notes = notes
        self.programChanges = programChanges
        self.channelEvents = channelEvents ?? programChanges.map {
            MIDIChannelEvent(time: $0.time, channel: $0.channel, kind: .programChange, data1: $0.program)
        }
        self.systemExclusiveEvents = systemExclusiveEvents ?? []
        self.duration = duration
        self.initialBPM = initialBPM
        self.hasExplicitTempo = hasExplicitTempo
        self.trackCount = trackCount
        self.timeSignature = timeSignature
        self.keySignature = keySignature
        self.minPitch = minPitch
        self.maxPitch = maxPitch
    }
}

public enum MIDIParseError: Error, LocalizedError, Equatable {
    case emptyOrTooShort
    case invalidHeader
    case unsupportedTimeDivision
    case malformedTrack

    public var errorDescription: String? {
        switch self {
        case .emptyOrTooShort: return "MIDI file is empty or truncated."
        case .invalidHeader: return "Invalid Standard MIDI File header."
        case .unsupportedTimeDivision: return "Unsupported SMPTE time division."
        case .malformedTrack: return "Malformed MIDI track data."
        }
    }
}

/// Compile-time event sink eliminating runtime `collectEvents` branches and dead array allocations in `parseMetadata`.
private protocol MIDITrackSink {
    static var collectsSystemExclusive: Bool { get }
    mutating func appendNote(startTick: UInt64, endTick: UInt64, pitch: UInt8, velocity: UInt8, channel: UInt8,
                             startOrder: UInt32, endOrder: UInt32)
    mutating func appendProgram(tick: UInt64, channel: UInt8, program: UInt8, order: UInt32)
    mutating func appendChannelEvent(tick: UInt64, channel: UInt8, kind: MIDIChannelEventKind,
                                     data1: UInt8, data2: UInt8, order: UInt32)
    mutating func appendSystemExclusive(tick: UInt64, data: Data, order: UInt32)
}

/// Pure Swift Standard MIDI File (SMF Format 0 & 1) parser with full tempo map conversion.
/// Operates zero-copy on mapped `Data` buffers and specializes `parseMetadata` at compile time
/// via a zero-cost `MetadataTrackSink` (no event-array allocations, tempo binary search, or sorting).
public enum MIDIFileParser {
    private static let mthdTag: UInt32 = 0x4D546864 // "MThd"
    private static let mtrkTag: UInt32 = 0x4D54726B // "MTrk"

    private struct TempoChange {
        let tick: UInt64
        let microsecondsPerQuarter: UInt32
    }

    private struct RawNote {
        let startTick: UInt64
        let endTick: UInt64
        let pitch: UInt8
        let velocity: UInt8
        let channel: UInt8
        let startOrder: UInt32
        let endOrder: UInt32
    }

    private struct RawProgram {
        let tick: UInt64
        let channel: UInt8
        let program: UInt8
        let order: UInt32
    }

    private struct RawChannelEvent {
        let tick: UInt64
        let channel: UInt8
        let kind: MIDIChannelEventKind
        let data1: UInt8
        let data2: UInt8
        let order: UInt32
    }

    private struct RawSystemExclusive {
        let tick: UInt64
        let data: Data
        let order: UInt32
    }

    private struct FullTrackSink: MIDITrackSink {
        static let collectsSystemExclusive = true
        var rawNotes: [RawNote] = []
        var rawPrograms: [RawProgram] = []
        var rawChannelEvents: [RawChannelEvent] = []
        var rawSystemExclusiveEvents: [RawSystemExclusive] = []

        @inline(__always)
        mutating func appendNote(startTick: UInt64, endTick: UInt64, pitch: UInt8, velocity: UInt8, channel: UInt8,
                                 startOrder: UInt32, endOrder: UInt32) {
            rawNotes.append(RawNote(startTick: startTick, endTick: endTick, pitch: pitch, velocity: velocity,
                                    channel: channel, startOrder: startOrder, endOrder: endOrder))
        }

        @inline(__always)
        mutating func appendProgram(tick: UInt64, channel: UInt8, program: UInt8, order: UInt32) {
            rawPrograms.append(RawProgram(tick: tick, channel: channel, program: program, order: order))
        }

        @inline(__always)
        mutating func appendChannelEvent(tick: UInt64, channel: UInt8, kind: MIDIChannelEventKind,
                                         data1: UInt8, data2: UInt8, order: UInt32) {
            rawChannelEvents.append(RawChannelEvent(tick: tick, channel: channel, kind: kind,
                                                    data1: data1, data2: data2, order: order))
        }

        @inline(__always)
        mutating func appendSystemExclusive(tick: UInt64, data: Data, order: UInt32) {
            rawSystemExclusiveEvents.append(RawSystemExclusive(tick: tick, data: data, order: order))
        }
    }

    private struct MetadataTrackSink: MIDITrackSink {
        static let collectsSystemExclusive = false
        @inline(__always)
        mutating func appendNote(startTick: UInt64, endTick: UInt64, pitch: UInt8, velocity: UInt8, channel: UInt8,
                                 startOrder: UInt32, endOrder: UInt32) {}
        @inline(__always)
        mutating func appendProgram(tick: UInt64, channel: UInt8, program: UInt8, order: UInt32) {}
        @inline(__always)
        mutating func appendChannelEvent(tick: UInt64, channel: UInt8, kind: MIDIChannelEventKind,
                                         data1: UInt8, data2: UInt8, order: UInt32) {}
        @inline(__always)
        mutating func appendSystemExclusive(tick: UInt64, data: Data, order: UInt32) {}
    }

    /// Inline first active note per (channel, pitch) avoids per-note heap Array allocation for the 99.9% non-overlapping case.
    private struct ActiveNoteSlot {
        var startTick: UInt64
        var velocity: UInt8
        var startOrder: UInt32
        var overflow: ArraySlice<(UInt64, UInt8, UInt32)> = []
    }

    private struct TempoMap {
        let ppqn: Double
        let changes: [TempoChange]
        let segmentStartSeconds: [TimeInterval]
        let singleSecPerTick: Double?

        init(rawChanges: [TempoChange], ppqn: Double) {
            self.ppqn = ppqn
            var sorted = rawChanges
            if sorted.count > 1 {
                sorted.sort { $0.tick < $1.tick }
                // In-place deduplication keeping the last tempo change at each tick.
                var writeIdx = 0
                for readIdx in 1..<sorted.count {
                    if sorted[readIdx].tick == sorted[writeIdx].tick {
                        sorted[writeIdx] = sorted[readIdx]
                    } else {
                        writeIdx += 1
                        if writeIdx != readIdx { sorted[writeIdx] = sorted[readIdx] }
                    }
                }
                sorted.removeLast(sorted.count - (writeIdx + 1))
            }
            if sorted.isEmpty {
                sorted = [TempoChange(tick: 0, microsecondsPerQuarter: 500_000)]
            }
            self.changes = sorted
            if sorted.count == 1 {
                self.segmentStartSeconds = [0]
                self.singleSecPerTick = (Double(sorted[0].microsecondsPerQuarter) / 1_000_000.0) / ppqn
            } else {
                var starts: [TimeInterval] = [0]
                starts.reserveCapacity(sorted.count)
                for i in 1..<sorted.count {
                    let prev = sorted[i - 1]
                    let curr = sorted[i]
                    let deltaTicks = Double(curr.tick - prev.tick)
                    let secPerTick = (Double(prev.microsecondsPerQuarter) / 1_000_000.0) / ppqn
                    starts.append(starts[i - 1] + deltaTicks * secPerTick)
                }
                self.segmentStartSeconds = starts
                self.singleSecPerTick = nil
            }
        }

        var initialBPM: Double {
            let initialUS = changes.first?.microsecondsPerQuarter ?? 500_000
            return initialUS > 0 ? (60_000_000.0 / Double(initialUS)) : 120.0
        }

        @inline(__always)
        func tickToSeconds(_ tick: UInt64) -> TimeInterval {
            if let singleSecPerTick { return Double(tick) * singleSecPerTick }
            var lo = 0
            var hi = changes.count - 1
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if changes[mid].tick <= tick { lo = mid } else { hi = mid - 1 }
            }
            let seg = changes[lo]
            let secPerTick = (Double(seg.microsecondsPerQuarter) / 1_000_000.0) / ppqn
            return segmentStartSeconds[lo] + Double(tick - seg.tick) * secPerTick
        }
    }

    public static func parse(url: URL) throws -> MIDIFileData {
        try parse(data: try Data(contentsOf: url, options: [.mappedIfSafe]))
    }

    public static func parse(data: Data) throws -> MIDIFileData {
        try data.withUnsafeBytes { try parseFull(bytes: $0.bindMemory(to: UInt8.self)) }
    }

    public static func parseMetadata(url: URL) throws -> MIDIMetadata {
        try parseMetadata(data: try Data(contentsOf: url, options: [.mappedIfSafe]))
    }

    public static func parseMetadata(data: Data) throws -> MIDIMetadata {
        try data.withUnsafeBytes { try parseMetadataOnly(bytes: $0.bindMemory(to: UInt8.self)) }
    }

    private struct ParsedHeader {
        let declaredTracks: Int
        let ppqn: Double
        let firstChunkOffset: Int
    }

    private static func parseHeader(_ bytes: UnsafeBufferPointer<UInt8>) throws -> ParsedHeader {
        guard bytes.count >= 14 else { throw MIDIParseError.emptyOrTooShort }
        var offset = 0
        guard readUInt32BE(bytes, at: &offset) == mthdTag else { throw MIDIParseError.invalidHeader }
        let headerLength = Int(readUInt32BE(bytes, at: &offset))
        guard headerLength >= 6, offset + headerLength <= bytes.count else { throw MIDIParseError.invalidHeader }
        _ = readUInt16BE(bytes, at: &offset)
        let declaredTracks = Int(readUInt16BE(bytes, at: &offset))
        let division = readUInt16BE(bytes, at: &offset)
        if headerLength > 6 { offset += (headerLength - 6) }
        guard (division & 0x8000) == 0, division > 0 else { throw MIDIParseError.unsupportedTimeDivision }
        return ParsedHeader(declaredTracks: declaredTracks, ppqn: Double(division), firstChunkOffset: offset)
    }

    private struct TrackScan<Sink: MIDITrackSink> {
        let header: ParsedHeader
        var tempoChanges: [TempoChange] = [TempoChange(tick: 0, microsecondsPerQuarter: 500_000)]
        var hasExplicitTempo = false
        var sink: Sink
        var timeSignature = "4/4"
        var keySignature: MusicalKey?
        var maxTick: UInt64 = 0
        var maxNoteEndTick: UInt64 = 0
        var noteCount = 0
        var parsedTracks = 0
        var eventOrder: UInt32 = 0

        @inline(__always)
        mutating func nextEventOrder() -> UInt32 {
            eventOrder &+= 1
            return eventOrder
        }

        @inline(__always)
        mutating func recordNote(startTick: UInt64, endTick: UInt64, pitch: UInt8, velocity: UInt8, channel: UInt8,
                                 startOrder: UInt32, endOrder: UInt32) {
            noteCount += 1
            let effectiveEnd = max(endTick, startTick + 1)
            if effectiveEnd > maxNoteEndTick { maxNoteEndTick = effectiveEnd }
            sink.appendNote(startTick: startTick, endTick: endTick, pitch: pitch, velocity: velocity, channel: channel,
                            startOrder: startOrder, endOrder: endOrder)
        }
    }

    private static func scanTracks<Sink: MIDITrackSink>(bytes: UnsafeBufferPointer<UInt8>, sink: Sink) throws -> TrackScan<Sink> {
        let header = try parseHeader(bytes)
        var scan = TrackScan(header: header, sink: sink)
        var offset = header.firstChunkOffset
        while offset + 8 <= bytes.count {
            let chunkTag = readUInt32BE(bytes, at: &offset)
            let chunkLength = Int(readUInt32BE(bytes, at: &offset))
            guard chunkLength >= 0, offset + chunkLength <= bytes.count else { break }
            let chunkEnd = offset + chunkLength
            if chunkTag == mtrkTag {
                scan.parsedTracks += 1
                parseTrack(bytes: bytes, start: offset, end: chunkEnd, scan: &scan)
            }
            offset = chunkEnd
        }
        guard scan.parsedTracks > 0 else { throw MIDIParseError.malformedTrack }
        return scan
    }

    private static func parseFull(bytes: UnsafeBufferPointer<UInt8>) throws -> MIDIFileData {
        let scan = try scanTracks(bytes: bytes, sink: FullTrackSink())
        let tempoMap = TempoMap(rawChanges: scan.tempoChanges, ppqn: scan.header.ppqn)

        var notes: [MIDINoteEvent] = []
        notes.reserveCapacity(scan.sink.rawNotes.count)
        var minP: UInt8 = 127
        var maxP: UInt8 = 0

        for r in scan.sink.rawNotes {
            let start = tempoMap.tickToSeconds(r.startTick)
            let end = tempoMap.tickToSeconds(max(r.endTick, r.startTick + 1))
            notes.append(MIDINoteEvent(startTime: start, endTime: end, pitch: r.pitch, velocity: r.velocity,
                                       channel: r.channel, startOrder: r.startOrder, endOrder: r.endOrder))
            if r.pitch < minP { minP = r.pitch }
            if r.pitch > maxP { maxP = r.pitch }
        }
        notes.sort {
            $0.startTime != $1.startTime ? $0.startTime < $1.startTime
                : ($0.startOrder != $1.startOrder ? $0.startOrder < $1.startOrder : $0.pitch < $1.pitch)
        }

        let programs = scan.sink.rawPrograms
            .map { (event: $0, time: tempoMap.tickToSeconds($0.tick)) }
            .sorted { $0.time != $1.time ? $0.time < $1.time : $0.event.order < $1.event.order }
            .map { MIDIProgramEvent(time: $0.time, channel: $0.event.channel, program: $0.event.program) }
        let channelEvents = scan.sink.rawChannelEvents
            .map {
                MIDIChannelEvent(time: tempoMap.tickToSeconds($0.tick), channel: $0.channel, kind: $0.kind,
                                 data1: $0.data1, data2: $0.data2, order: $0.order)
            }
            .sorted { $0.time != $1.time ? $0.time < $1.time : $0.order < $1.order }
        let systemExclusiveEvents = scan.sink.rawSystemExclusiveEvents
            .map { MIDISystemExclusiveEvent(time: tempoMap.tickToSeconds($0.tick), data: $0.data, order: $0.order) }
            .sorted { $0.time != $1.time ? $0.time < $1.time : $0.order < $1.order }

        let totalDuration = tempoMap.tickToSeconds(max(scan.maxNoteEndTick, scan.maxTick))
        if notes.isEmpty { minP = 48; maxP = 72 }

        return MIDIFileData(
            notes: notes, programChanges: programs, channelEvents: channelEvents,
            systemExclusiveEvents: systemExclusiveEvents,
            duration: totalDuration > 0 ? totalDuration : 0.1,
            initialBPM: tempoMap.initialBPM, hasExplicitTempo: scan.hasExplicitTempo,
            trackCount: max(scan.parsedTracks, scan.header.declaredTracks),
            timeSignature: scan.timeSignature, keySignature: scan.keySignature,
            minPitch: minP, maxPitch: maxP
        )
    }

    private static func parseMetadataOnly(bytes: UnsafeBufferPointer<UInt8>) throws -> MIDIMetadata {
        let scan = try scanTracks(bytes: bytes, sink: MetadataTrackSink())
        let tempoMap = TempoMap(rawChanges: scan.tempoChanges, ppqn: scan.header.ppqn)
        let totalDuration = tempoMap.tickToSeconds(max(scan.maxNoteEndTick, scan.maxTick))
        return MIDIMetadata(
            duration: totalDuration > 0 ? totalDuration : 0.1,
            bpm: tempoMap.initialBPM, hasExplicitTempo: scan.hasExplicitTempo,
            trackCount: max(scan.parsedTracks, scan.header.declaredTracks),
            noteCount: scan.noteCount, timeSignature: scan.timeSignature, keySignature: scan.keySignature
        )
    }

    private static func parseTrack<Sink: MIDITrackSink>(
        bytes: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        scan: inout TrackScan<Sink>
    ) {
        var idx = start
        var currentTick: UInt64 = 0
        var runningStatus: UInt8 = 0
        var activeNotes: [UInt16: ActiveNoteSlot] = [:]

        @inline(__always)
        func closeNote(channel: UInt8, pitch: UInt8, endOrder: UInt32) {
            let key = (UInt16(channel) << 8) | UInt16(pitch)
            guard let dictIdx = activeNotes.index(forKey: key) else { return }
            let slot = activeNotes.values[dictIdx]
            scan.recordNote(startTick: slot.startTick, endTick: currentTick, pitch: pitch, velocity: slot.velocity,
                            channel: channel, startOrder: slot.startOrder, endOrder: endOrder)
            if slot.overflow.isEmpty {
                activeNotes.remove(at: dictIdx)
            } else {
                var updated = slot
                let (nextTick, nextVel, nextOrder) = updated.overflow.removeFirst()
                updated.startTick = nextTick
                updated.velocity = nextVel
                updated.startOrder = nextOrder
                activeNotes.values[dictIdx] = updated
            }
        }

        while idx < end {
            guard let delta = readVLQ(bytes, at: &idx, end: end) else { break }
            currentTick &+= UInt64(delta)
            if currentTick > scan.maxTick { scan.maxTick = currentTick }
            guard idx < end else { break }

            var status = bytes[idx]
            if status >= 0x80 {
                idx += 1
                if status < 0xF0 { runningStatus = status }
            } else {
                guard runningStatus >= 0x80 else { break }
                status = runningStatus
            }

            if status == 0xFF {
                guard idx < end else { break }
                let metaType = bytes[idx]
                idx += 1
                guard let len = readVLQ(bytes, at: &idx, end: end), idx + Int(len) <= end else { break }
                let dataStart = idx
                idx += Int(len)

                if metaType == 0x2F {
                    break
                } else if metaType == 0x51 && len == 3 {
                    let us = (UInt32(bytes[dataStart]) << 16) | (UInt32(bytes[dataStart + 1]) << 8) | UInt32(bytes[dataStart + 2])
                    if us > 0 {
                        scan.tempoChanges.append(TempoChange(tick: currentTick, microsecondsPerQuarter: us))
                        scan.hasExplicitTempo = true
                    }
                } else if metaType == 0x58 && len >= 2 {
                    scan.timeSignature = "\(bytes[dataStart])/\(1 << min(bytes[dataStart + 1], 6))"
                } else if metaType == 0x59 && len == 2 {
                    let sf = Int8(bitPattern: bytes[dataStart])
                    let mi = bytes[dataStart + 1]
                    if scan.keySignature == nil, (mi == 0 || mi == 1), let parsedKey = MusicalKey(midiSharpsFlats: sf, isMinor: mi == 1) {
                        scan.keySignature = parsedKey
                    }
                }
            } else if status == 0xF0 || status == 0xF7 {
                guard let len = readVLQ(bytes, at: &idx, end: end), idx + Int(len) <= end else { break }
                let length = Int(len)
                if Sink.collectsSystemExclusive, status == 0xF0, length > 0, bytes[idx + length - 1] == 0xF7 {
                    var message = Data([0xF0])
                    message.append(contentsOf: bytes[idx..<(idx + length)])
                    scan.sink.appendSystemExclusive(tick: currentTick, data: message, order: scan.nextEventOrder())
                }
                idx += length
            } else {
                let type = status & 0xF0
                let channel = status & 0x0F
                switch type {
                case 0x80:
                    guard idx + 2 <= end else { idx = end; break }
                    let pitch = bytes[idx] & 0x7F
                    idx += 2
                    closeNote(channel: channel, pitch: pitch, endOrder: scan.nextEventOrder())
                case 0x90:
                    guard idx + 2 <= end else { idx = end; break }
                    let pitch = bytes[idx] & 0x7F
                    let vel = bytes[idx + 1] & 0x7F
                    idx += 2
                    let order = scan.nextEventOrder()
                    if vel == 0 {
                        closeNote(channel: channel, pitch: pitch, endOrder: order)
                    } else {
                        let key = (UInt16(channel) << 8) | UInt16(pitch)
                        if let dictIdx = activeNotes.index(forKey: key) {
                            activeNotes.values[dictIdx].overflow.append((currentTick, vel, order))
                        } else {
                            activeNotes[key] = ActiveNoteSlot(startTick: currentTick, velocity: vel, startOrder: order)
                        }
                    }
                case 0xA0, 0xB0, 0xE0:
                    guard idx + 2 <= end else { idx = end; break }
                    let data1 = bytes[idx] & 0x7F
                    let data2 = bytes[idx + 1] & 0x7F
                    idx += 2
                    let order = scan.nextEventOrder()
                    if let kind = MIDIChannelEventKind(rawValue: type) {
                        scan.sink.appendChannelEvent(tick: currentTick, channel: channel, kind: kind,
                                                     data1: data1, data2: data2, order: order)
                    }
                case 0xC0:
                    guard idx + 1 <= end else { idx = end; break }
                    let program = bytes[idx] & 0x7F
                    idx += 1
                    let order = scan.nextEventOrder()
                    scan.sink.appendProgram(tick: currentTick, channel: channel, program: program, order: order)
                    scan.sink.appendChannelEvent(tick: currentTick, channel: channel, kind: .programChange,
                                                 data1: program, data2: 0, order: order)
                case 0xD0:
                    guard idx + 1 <= end else { idx = end; break }
                    let pressure = bytes[idx] & 0x7F
                    idx += 1
                    scan.sink.appendChannelEvent(tick: currentTick, channel: channel, kind: .channelPressure,
                                                 data1: pressure, data2: 0, order: scan.nextEventOrder())
                default:
                    idx = end
                }
            }
        }

        // Close any dangling notes cleanly at track end.
        for (key, slot) in activeNotes {
            let channel = UInt8(key >> 8)
            let pitch = UInt8(key & 0xFF)
            let endOrder = scan.nextEventOrder()
            scan.recordNote(startTick: slot.startTick, endTick: max(currentTick, slot.startTick + 60), pitch: pitch,
                            velocity: slot.velocity, channel: channel, startOrder: slot.startOrder, endOrder: endOrder)
            for (startTick, vel, startOrder) in slot.overflow {
                scan.recordNote(startTick: startTick, endTick: max(currentTick, startTick + 60), pitch: pitch,
                                velocity: vel, channel: channel, startOrder: startOrder, endOrder: endOrder)
            }
        }
    }

    @inline(__always)
    private static func readUInt32BE(_ bytes: UnsafeBufferPointer<UInt8>, at offset: inout Int) -> UInt32 {
        let val = (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
        offset += 4
        return val
    }

    @inline(__always)
    private static func readUInt16BE(_ bytes: UnsafeBufferPointer<UInt8>, at offset: inout Int) -> UInt16 {
        let val = (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
        offset += 2
        return val
    }

    /// Reads an SMF variable-length quantity (1–4 bytes). Returns `nil` on truncation or invalid >4-byte VLQ.
    @inline(__always)
    private static func readVLQ(_ bytes: UnsafeBufferPointer<UInt8>, at offset: inout Int, end: Int) -> UInt32? {
        var value: UInt32 = 0
        for _ in 0..<4 {
            guard offset < end else { return nil }
            let byte = bytes[offset]
            offset += 1
            value = (value << 7) | UInt32(byte & 0x7F)
            if (byte & 0x80) == 0 { return value }
        }
        return nil
    }
}
