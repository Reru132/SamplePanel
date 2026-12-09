import AVFAudio
import Foundation
import Testing
@testable import GlintCore

@Suite("MIDI performance preview", .serialized)
struct MIDIPerformanceTests {
    @Test("Non-standard SMF running status across non-channel events does not truncate preview or index notes")
    func tolerantRunningStatus() throws {
        let bytes = midiFile([[0, 0x90, 60, 96, 120, 60, 0,
            0, 0xff, 0x01, 1, 0x41, 0, 62, 96, 120, 62, 0,
            0, 0xf0, 2, 0x7d, 0xf7, 0, 64, 96, 120, 64, 0,
            0, 0xff, 0x2f, 0]])
        let data = try MIDIFileParser.parse(data: bytes)
        #expect(data.notes.map(\.pitch) == [60, 62, 64])
        #expect(try MIDIFileParser.parseMetadata(data: bytes) == data.metadata)
    }

    @Test("SMF order survives same-tick voice and controller events; metadata follows the same tempo map")
    func orderedPlayback() throws {
        let bytes = midiFile([[0, 0xc0, 24,
                               0, 0x90, 60, 90,
                               0, 0xc0, 40,
                               0, 0xb0, 7, 87,
                               0, 11, 101,             // running CC status
                               0, 0xe0, 0, 72,
                               0, 0xd0, 30,
                               0, 0xa0, 60, 20,
                               0x83, 0x60, 0x80, 60, 19, 0, 0xff, 0x2f, 0]])
        let parsed = try MIDIFileParser.parse(data: bytes)
        #expect(try MIDIFileParser.parseMetadata(data: bytes) == parsed.metadata)
        #expect(parsed.notes.first?.releaseVelocity == 19)
        var timeline = timeline(parsed)
        var events: [MIDIPlaybackEvent] = []
        timeline.begin { events.append($0) }
        #expect(events == [.channel(MIDIMessage(0xc0, 24)), .noteOn(parsed.notes[0]), .channel(MIDIMessage(0xc0, 40)),
                           .channel(MIDIMessage(0xb0, 7, 87)), .channel(MIDIMessage(0xb0, 11, 101)),
                           .channel(MIDIMessage(0xe0, 0, 72)), .channel(MIDIMessage(0xd0, 30)),
                           .channel(MIDIMessage(0xa0, 60, 20))])
        let finished = timeline.advance(to: 0.5) { events.append($0) }
        #expect(finished)
        #expect(events.last == .noteOff(parsed.notes[0]))
    }

    @Test("Seek restores the attack bank/program and leaves the latest program and pending bank for future notes")
    func chasePatchAndBank() throws {
        let data = try MIDIFileParser.parse(data: midiFile([[0, 0xb0, 0, 120,
            0, 32, 1, 0, 0xc0, 8, 0, 0x90, 60, 95,
            0x81, 0x70, 0xb0, 0, 0, 0, 32, 0, 0, 0xc0, 24,
            0, 0xb0, 32, 9, 0, 0xe0, 0, 80, 0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0]]))
        var timeline = timeline(data, offset: 0.5)
        var events: [MIDIPlaybackEvent] = []
        timeline.begin { events.append($0) }
        let pcs = events.compactMap { if case .channel(let m) = $0, m.kind == 0xc0 { m.data1 } else { nil } }
        #expect(pcs == [8, 24])
        let attack = try #require(events.firstIndex(of: .noteOn(data.notes[0])))
        #expect(Array(events[..<attack].suffix(3)) == [.channel(MIDIMessage(0xb0, 0, 120)),
                                                       .channel(MIDIMessage(0xb0, 32, 1)), .channel(MIDIMessage(0xc0, 8))])
        #expect(events.last == .channel(MIDIMessage(0xb0, 32, 9)))
    }

    @Test("Old note-offs cannot release a replacement gate after All Sound Off, also after seeking")
    func cutDoesNotConsumeNewNote() throws {
        let data = try MIDIFileParser.parse(data: midiFile([
            [0, 0x90, 60, 90, 0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0],
            [120, 0xb0, 120, 0, 120, 0x90, 60, 92, 0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0]
        ]))
        for offset in [0.0, 0.4] {
            var timeline = timeline(data, offset: offset)
            var noteOffs: [MIDINoteEvent] = []
            func receive(_ event: MIDIPlaybackEvent) { if case .noteOff(let note) = event { noteOffs.append(note) } }
            timeline.begin(send: receive)
            let finishedAtCut = timeline.advance(to: 0.5 - offset, send: receive)
            #expect(!finishedAtCut)
            #expect(noteOffs.isEmpty)
            let finished = timeline.advance(to: 0.75 - offset, send: receive)
            #expect(finished)
            #expect(noteOffs == [data.notes[1]])
        }
    }

    @Test("Sustain chase includes a released gate, honors sound-off, and releases pedals at EOF")
    func sustainAndEOF() throws {
        let data = try MIDIFileParser.parse(data: midiFile([[0, 0xb0, 64, 127, 0, 0x90, 60, 100,
            120, 60, 0, 0x81, 0x70, 0xb0, 123, 0, 120, 0xb0, 120, 0,
            0x81, 0x70, 0xff, 0x2f, 0]]))
        var afterRelease = timeline(data, offset: 0.4)
        var events: [MIDIPlaybackEvent] = []
        afterRelease.begin { events.append($0) }
        #expect(events == [.channel(MIDIMessage(0xb0, 64, 127)), .noteOn(data.notes[0]), .noteOff(data.notes[0])])
        var afterCut = timeline(data, offset: 0.55)
        events.removeAll()
        afterCut.begin { events.append($0) }
        #expect(events == [.channel(MIDIMessage(0xb0, 64, 127))])
        let finished = afterCut.advance(to: 1) { events.append($0) }
        #expect(finished)
        #expect(events.last == .channel(MIDIMessage(0xb0, 64, 0)))
    }

    @Test("Dense RPN automation yields small state; superseding a seek cancels its prefix scan")
    func denseParameterChase() throws {
        var track: [UInt8] = [0, 0xb0, 101, 0, 0, 100, 0]
        for i in 0..<25_000 { track += [1, 6, UInt8(i % 13)] }
        track += [0, 38, 45, 0, 0xe0, 127, 127, 0, 0x90, 60, 100, 0x83, 0x60, 60, 0, 0, 0xff, 0x2f, 0]
        let data = try MIDIFileParser.parse(data: midiFile([track]))
        let score = MIDIPreviewScore(data: data)
        #expect(score.prefersAsyncSeek)
        let ready = try #require(MIDIPlayer.prepareSeek(score, offset: data.duration - 0.25, isCancelled: { false }))
        #expect(ready.events.count < 20)
        #expect(ready.events.contains(.channel(MIDIMessage(0xb0, 6, UInt8(24_999 % 13)))))
        #expect(ready.events.contains(.channel(MIDIMessage(0xb0, 38, 45))))
        #expect(ready.events.last == .noteOn(data.notes[0]))
        var cancellationChecks = 0
        #expect(MIDIPlayer.prepareSeek(score, offset: data.duration - 0.25) {
            cancellationChecks += 1
            return cancellationChecks == 3
        } == nil)
    }

    @Test("Actual preview PCM distinguishes patches and preserves the original patch when chasing a held key")
    func rendersPatches() async throws {
        let end: [UInt8] = [0x96, 0x40, 0x80, 60, 0, 0, 0xff, 0x2f, 0] // tick 2880, 3s
        let piano = try await render([0, 0xc0, 0, 0, 0x90, 60, 96] + end)
        let guitar = try await render([0, 0xc0, 24, 0, 0x90, 60, 96] + end)
        let same = try await render([0, 0xc1, 24, 0, 0x90, 60, 96] + end)
        let chased = try await render([0, 0x90, 60, 96, 0x83, 0x60, 0xc0, 24] + end, seek: 0.25)
        let pcAfterAttack = try await render([0, 0x90, 60, 96, 0, 0xc0, 24] + end)
        let percussion = try await render([0, 0xb0, 0, 120, 0, 32, 0, 0, 0xc0, 0, 0, 0x90, 60, 96] + end)
        #expect(rms(piano) > 0.01 && rms(guitar) > 0.01)
        #expect(abs(cosine(piano, guitar)) < 0.8)
        #expect(cosine(piano, same) > 0.97)
        #expect(cosine(piano, chased) > 0.97)
        #expect(cosine(piano, pcAfterAttack) > 0.97)
        #expect(rms(percussion) > 0.002 && abs(cosine(piano, percussion)) < 0.5)
    }

    @Test("Actual preview PCM recovers after a GM reset and reproduces an authored bend range")
    func rendersResetAndBend() async throws {
        let note: [UInt8] = [0, 0x90, 60, 96, 0x96, 0x40, 60, 0, 0, 0xff, 0x2f, 0]
        let mute: [UInt8] = [0, 0xb0, 7, 0]
        let gm: [UInt8] = [0, 0xf0, 5, 0x7e, 0x7f, 9, 1, 0xf7]
        #expect(rms(try await render(mute + note)) < 0.00001)
        #expect(rms(try await render(mute + gm + note)) > 0.01)
        let rpn: [UInt8] = [0, 0xb0, 101, 0, 0, 100, 0, 0, 6, 12, 0, 0xe0, 127, 127]
        for offset in [nil, 0.10] as [Double?] {
            let pcm = try await render(rpn + note, seek: offset)
            #expect(tone(pcm, hz: 523.25) > 8 * tone(pcm, hz: 293.66))
            #expect(tone(pcm, hz: 523.25) > 0.005)
        }
    }

    private func timeline(_ data: MIDIFileData, offset: Double = 0) -> MIDIPlaybackTimeline {
        MIDIPlaybackTimeline(score: MIDIPreviewScore(data: data), rate: 1, looping: false, offset: offset, now: 0)
    }

    private func render(_ track: [UInt8], seek: Double? = nil) async throws -> [Float] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mid")
        try midiFile([track]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = AudioPreviewEngine(manualSampleRate: 48_000)
        defer { engine.stopPlayback() }
        engine.volume = 0.8
        engine.preview(entry: FileEntry(path: url.path), autoPlay: true)
        try await waitForMIDI { engine.isPlaying }
        if let seek { engine.seek(normalizedProgress: seek) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384))
        let status = try engine.renderOffline(frames: 16_384, into: pcm)
        #expect(status == .success)
        let samples = try #require(pcm.floatChannelData)
        return Array(UnsafeBufferPointer(start: samples[0], count: Int(pcm.frameLength)))
    }

    private func rms(_ pcm: [Float]) -> Float { sqrt(pcm.reduce(0) { $0 + $1 * $1 } / Float(max(1, pcm.count))) }
    private func cosine(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } / max(1e-12, rms(a) * rms(b) * Float(a.count))
    }
    private func tone(_ pcm: [Float], hz: Double) -> Double {
        let sample = pcm.dropFirst(pcm.count / 4)
        var re = 0.0, im = 0.0
        for (i, value) in sample.enumerated() {
            let phase = Double(i) * (2 * Double.pi * hz / 48_000)
            re += Double(value) * cos(phase)
            im += Double(value) * sin(phase)
        }
        return 2 * hypot(re, im) / Double(max(1, sample.count))
    }
}
