import Testing
import Foundation
@testable import GlintCore

@Suite("Standard MIDI File Parser Tests")
struct MIDIFileParserTests {
    /// Builds a valid minimal SMF Format 0 or 1 byte stream for deterministic unit testing.
    private func buildMIDIFile(ppqn: UInt16 = 480, tracks: [[UInt8]]) -> Data {
        var bytes: [UInt8] = []
        // MThd
        bytes.append(contentsOf: [0x4D, 0x54, 0x68, 0x64])
        bytes.append(contentsOf: [0x00, 0x00, 0x00, 0x06]) // length = 6
        let format: UInt16 = tracks.count > 1 ? 1 : 0
        bytes.append(contentsOf: [UInt8(format >> 8), UInt8(format & 0xFF)])
        let count = UInt16(tracks.count)
        bytes.append(contentsOf: [UInt8(count >> 8), UInt8(count & 0xFF)])
        bytes.append(contentsOf: [UInt8(ppqn >> 8), UInt8(ppqn & 0xFF)])

        for track in tracks {
            bytes.append(contentsOf: [0x4D, 0x54, 0x72, 0x6B])
            let len = UInt32(track.count)
            bytes.append(contentsOf: [
                UInt8((len >> 24) & 0xFF),
                UInt8((len >> 16) & 0xFF),
                UInt8((len >> 8) & 0xFF),
                UInt8(len & 0xFF)
            ])
            bytes.append(contentsOf: track)
        }
        return Data(bytes)
    }

    @Test("Parses tempo map, notes, running status, program change, and percussion channel accurately")
    func parsesValidMultiTrackMIDI() throws {
        // Track 0: 120 BPM (500,000 us = 0x07A120), Time Sig 3/4, then at tick 480 switch to 60 BPM (1,000,000 us = 0x0F4240)
        let tempoTrack: [UInt8] = [
            0x00, 0xFF, 0x51, 0x03, 0x07, 0xA1, 0x20, // tick 0: 120 BPM (0.5s per quarter)
            0x00, 0xFF, 0x58, 0x04, 0x03, 0x02, 0x18, 0x08, // 3/4 time signature
            0x83, 0x60, 0xFF, 0x51, 0x03, 0x0F, 0x42, 0x40, // +480 ticks (0.5s): 60 BPM (1.0s per quarter)
            0x00, 0xFF, 0x2F, 0x00 // End of track
        ]

        // Track 1: Program change ch0 -> 4 (Electric Piano), Note C4 (60) ticks 0..480 (0.5s), then Note E4 (64) ticks 480..960 (1.0s due to 60 BPM!), plus Drum ch9 pitch 36
        let noteTrack: [UInt8] = [
            0x00, 0xC0, 0x04, // Program change ch0 -> 4
            0x00, 0x90, 60, 100, // Note On ch0 C4 at tick 0
            0x00, 0x99, 36, 110, // Percussion Kick on ch9 at tick 0
            0x83, 0x60, 0x80, 60, 0, // +480: Note Off C4 (duration = 0.5s)
            0x00, 0x89, 36, 0, // Note Off drum 36
            0x00, 0x90, 64, 90, // Note On E4 at tick 480 (t = 0.5s)
            0x83, 0x60, 64, 0, // Running status Note On vel 0 (Note Off!) at tick 960 (t = 1.5s, duration = 1.0s)
            0x00, 0xFF, 0x2F, 0x00
        ]

        let data = buildMIDIFile(ppqn: 480, tracks: [tempoTrack, noteTrack])
        let parsed = try MIDIFileParser.parse(data: data)

        #expect(parsed.trackCount == 2)
        #expect(abs(parsed.initialBPM - 120.0) < 0.01)
        #expect(parsed.timeSignature == "3/4")
        #expect(parsed.notes.count == 3)
        #expect(parsed.programChanges.first?.program == 4)

        let c4 = try #require(parsed.notes.first(where: { $0.pitch == 60 }))
        #expect(abs(c4.startTime - 0.0) < 0.001)
        #expect(abs(c4.duration - 0.5) < 0.001)
        #expect(!c4.isPercussion)

        let drum = try #require(parsed.notes.first(where: { $0.pitch == 36 }))
        #expect(drum.isPercussion)

        let e4 = try #require(parsed.notes.first(where: { $0.pitch == 64 }))
        #expect(abs(e4.startTime - 0.5) < 0.001)
        #expect(abs(e4.duration - 1.0) < 0.001)
        #expect(abs(parsed.duration - 1.5) < 0.01)
    }

    @Test("Parses ordered channel performance events while preserving the legacy program list")
    func parsesChannelPerformanceEvents() throws {
        let track: [UInt8] = [
            0x00, 0xF0, 0x05, 0x7E, 0x7F, 0x09, 0x01, 0xF7, // GM system on
            0x00, 0xB0, 0, 1,       // Bank Select MSB = 1
            0x00, 0xB0, 32, 2,      // Bank Select LSB = 2
            0x00, 0xC0, 5,          // Program 5
            0x00, 0xB0, 7, 90,      // Channel volume
            0x00, 0xE0, 0x00, 0x48, // Pitch bend 0x2400
            0x00, 0xD0, 44,         // Channel pressure
            0x00, 0xA0, 60, 30,     // Polyphonic pressure
            0x00, 0x90, 60, 96,
            0x83, 0x60, 0x80, 60, 0,
            0x00, 0xF0, 0x02, 0x7E, 0x7F, // unterminated SysEx is ignored rather than forwarded partially
            0x00, 0xFF, 0x2F, 0x00
        ]
        let parsed = try MIDIFileParser.parse(data: buildMIDIFile(tracks: [track]))

        #expect(parsed.programChanges.count == 1)
        #expect(parsed.programChanges.first?.program == 5)
        #expect(parsed.systemExclusiveEvents.count == 1)
        #expect(parsed.systemExclusiveEvents.first?.time == 0)
        #expect(parsed.systemExclusiveEvents.first?.data == Data([0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7]))
        #expect(parsed.channelEvents.count == 7)
        #expect(parsed.channelEvents.map(\.kind) == [
            .controlChange, .controlChange, .programChange, .controlChange,
            .pitchBend, .channelPressure, .polyphonicPressure
        ])
        #expect(parsed.channelEvents[0].data1 == 0 && parsed.channelEvents[0].data2 == 1)
        #expect(parsed.channelEvents[1].data1 == 32 && parsed.channelEvents[1].data2 == 2)
        #expect(parsed.channelEvents[2].data1 == 5)
        #expect(parsed.channelEvents[3].data1 == 7 && parsed.channelEvents[3].data2 == 90)
        #expect(parsed.channelEvents[4].data1 == 0 && parsed.channelEvents[4].data2 == 0x48)
        #expect(parsed.channelEvents[5].data1 == 44)
        #expect(parsed.channelEvents[6].data1 == 60 && parsed.channelEvents[6].data2 == 30)
        #expect(parsed.channelEvents.map(\.order) == parsed.channelEvents.map(\.order).sorted())
    }

    @Test("Corrupted and empty MIDI files fail gracefully with typed errors")
    func handlesCorruptedMIDI() {
        #expect(throws: MIDIParseError.emptyOrTooShort) {
            _ = try MIDIFileParser.parse(data: Data([0x00, 0x01]))
        }
        #expect(throws: MIDIParseError.invalidHeader) {
            _ = try MIDIFileParser.parse(data: Data("NOT_A_MIDI_FILE_DATA".utf8))
        }
        // Valid header but truncated/missing track
        let noTrack = Data([0x4D, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 0x01, 0xE0])
        #expect(throws: MIDIParseError.malformedTrack) {
            _ = try MIDIFileParser.parse(data: noTrack)
        }
    }
}
