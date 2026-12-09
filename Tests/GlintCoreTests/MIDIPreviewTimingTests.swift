import Foundation
import Testing
@testable import GlintCore

@Suite("MIDI BPM Sync and transport")
struct MIDIPreviewTimingTests {
    @Test("Fixed tempo adapts starts, short gates, and trailing rests with no audio rate limits")
    func fixedTempo() throws {
        let data = try MIDIFileParser.parse(data: midiFile([
            [0, 0xff, 0x51, 3, 0x09, 0x27, 0xc0,                 // 100 BPM
             0, 0x90, 60, 91, 8, 0x80, 60, 0,                  // 0 … .010 s
             0x83, 0x58, 0x90, 64, 72, 0x83, 0x60, 64, 0,     // ticks 480 … 960, .600 … 1.200 s
             0x83, 0x60, 0xff, 0x2f, 0]                         // trailing quarter, total 1.800 s
        ]))
        #expect(data.initialBPM == 100)
        #expect(abs(data.notes[0].duration - 0.010) < 1e-12)
        for (enabled, target, expectedRate) in [(false, 240.0, 1.0), (true, 100, 1), (true, 240, 2.4), (true, 40, 0.4)] {
            let timing = MIDIPreviewTiming(data: data, config: .init(isEnabled: enabled, targetBPM: target))
            #expect(timing.rate == expectedRate)
            #expect(abs(timing.duration - 1.8 / expectedRate) < 1e-12)
            checkSequence(data, timing: timing, expected: [0, 0.010, 0.600, 1.200, 1.800].map { $0 / expectedRate },
                          events: [[.noteOn(data.notes[0])], [.noteOff(data.notes[0])],
                                   [.noteOn(data.notes[1])], [.noteOff(data.notes[1])], []])
            if !enabled { #expect(timing.tempoState == .inactive) }
            if enabled && target == 100 { #expect(timing.tempoState == .bypassed(sourceBPM: 100, targetBPM: 100)) }
        }
    }

    @Test("SMF 1 uses the tempo at tick zero and retains changes, crossed gates, velocity and channel")
    func multiTempo() throws {
        let data = try MIDIFileParser.parse(data: multiTempoFile)
        let timing = MIDIPreviewTiming(data: data, config: .init(isEnabled: true, targetBPM: 180))
        #expect(timing.tempoState == .adapted(sourceBPM: 120, targetBPM: 180, rate: 1.5))
        // tick 0, 240, 480, 720, 960, 1440: original times 0, .25, .5, 1, 1.5, 1.75.
        // One note spans the 120→60 event; the final quarter is at 240 BPM.
        #expect(abs(data.duration - 1.75) < 1e-12)
        #expect(abs(timing.duration - 7.0 / 6) < 1e-12)
        let head = data.notes[0], cross = data.notes[1], drum = data.notes[2]
        #expect(head.pitch == 60 && head.velocity == 96 && head.channel == 0)
        #expect(cross.pitch == 64 && cross.velocity == 81 && cross.channel == 0)
        #expect(drum.pitch == 36 && drum.velocity == 118 && drum.isPercussion)
        #expect(cross.startTime == 0.25 && cross.duration == 0.75)
        #expect(drum.startTime == 1.5 && drum.duration == 0.25)
        checkSequence(data, timing: timing, expected: [0, 1.0 / 6, 1.0 / 3, 2.0 / 3, 1, 7.0 / 6],
                      events: [[.noteOn(head)], [.noteOn(cross)], [.noteOff(head)], [.noteOff(cross)],
                               [.noteOn(drum)], [.noteOff(drum)]])
    }

    @Test("Implicit SMF tempo remains 120 BPM before the first tempo event, without inventing index metadata")
    func implicitTempo() throws {
        let noTempo = try MIDIFileParser.parse(data: midiFile([
            [0, 0x90, 60, 96, 0x83, 0x60, 60, 0, 0, 0xff, 0x2f, 0]
        ]))
        let lateTempo = try MIDIFileParser.parse(data: midiFile([
            [0, 0x90, 60, 96, 0x83, 0x60, 0xff, 0x51, 3, 0x0f, 0x42, 0x40,
             0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0]
        ]))
        #expect(noTempo.initialBPM == 120 && !noTempo.metadata.hasExplicitTempo)
        #expect(lateTempo.initialBPM == 120 && lateTempo.metadata.hasExplicitTempo)
        #expect(MIDIPreviewTiming(data: noTempo, config: .init(isEnabled: true, targetBPM: 240)).duration == 0.25)
        #expect(MIDIPreviewTiming(data: lateTempo, config: .init(isEnabled: true, targetBPM: 240)).duration == 0.75)
    }

    @Test("Live rate changes leave held notes and the source playhead intact and retime future offs")
    func liveRateChange() throws {
        let data = try MIDIFileParser.parse(data: multiTempoFile)
        let score = MIDIPreviewScore(data: data)
        var timeline = MIDIPlaybackTimeline(score: score, rate: 1, looping: false, offset: 0, now: 10)
        var events: [MIDIPlaybackEvent] = []
        let send: (MIDIPlaybackEvent) -> Void = { events.append($0) }
        timeline.begin(send: send)
        func advance(_ now: TimeInterval) -> Bool { timeline.advance(to: now, send: send) }
        #expect(!advance(10.125))
        timeline.setRate(2, at: 10.125)
        #expect(timeline.position(at: 10.125) == 0.125)
        #expect(events == [.noteOn(data.notes[0])])
        #expect(timeline.nextDeadline == 10.1875)
        #expect(!advance(10.1875))
        #expect(timeline.nextDeadline == 10.3125)
        #expect(!advance(10.3125))
        timeline.setRate(1, at: 10.375)
        #expect(timeline.position(at: 10.375) == 0.625)
        #expect(timeline.nextDeadline == 10.75)
        #expect(!advance(10.75))
        #expect(timeline.nextDeadline == 11.25)
        #expect(!advance(11.25))
        #expect(advance(11.5))
        #expect(events == [.noteOn(data.notes[0]), .noteOn(data.notes[1]), .noteOff(data.notes[0]),
                           .noteOff(data.notes[1]), .noteOn(data.notes[2]), .noteOff(data.notes[2])])
    }

    @Test("Seek chases half-open gates, exact note boundaries and EOF with the same scaled clock")
    func seek() throws {
        let score = MIDIPreviewScore(data: try MIDIFileParser.parse(data: multiTempoFile))
        let notes = score.data.notes
        var events: [MIDIPlaybackEvent] = []
        let send: (MIDIPlaybackEvent) -> Void = { events.append($0) }
        let seeks: [(TimeInterval, [MIDIPlaybackEvent], TimeInterval)] = [
            (0.25, [.noteOn(notes[0]), .noteOn(notes[1])], 0.50), (0.50, [.noteOn(notes[1])], 1.0),
            (1.0, [], 1.50), (1.5, [.noteOn(notes[2])], 1.75)
        ]
        for (offset, expected, next) in seeks {
            var timeline = MIDIPlaybackTimeline(score: score, rate: 2, looping: false, offset: offset, now: 20)
            timeline.begin(send: send)
            #expect(events == expected)
            #expect(timeline.nextDeadline == 20 + (next - offset) / 2)
            events.removeAll()
        }
        var wrap = MIDIPlaybackTimeline(score: score, rate: 2, looping: true, offset: score.data.duration, now: 20)
        wrap.begin(send: send)
        #expect(events == [.noteOn(notes[0])])
    }

    @Test("A late loop wake preserves beat zero, the next deadline and the final pass after Loop Off")
    func loop() throws {
        let score = MIDIPreviewScore(data: try MIDIFileParser.parse(data: multiTempoFile))
        let notes = score.data.notes
        var events: [MIDIPlaybackEvent] = []
        let send: (MIDIPlaybackEvent) -> Void = { events.append($0) }
        var timeline = MIDIPlaybackTimeline(score: score, rate: 2, looping: true, offset: 1.5, now: 100)
        timeline.begin(send: send)
        let finishedAtWrap = timeline.advance(to: 100.127, send: send)
        #expect(!finishedAtWrap)
        #expect(events == [.noteOn(notes[2]), .noteOff(notes[2]), .resetPerformanceState(score.channels), .noteOn(notes[0])])
        #expect(abs(timeline.position(at: 100.127) - 0.004) < 1e-12)
        #expect(timeline.nextDeadline == 100.25)
        timeline.looping = false
        events.removeAll()
        let finished = timeline.advance(to: 101, send: send)
        #expect(finished)
        #expect(events == [.noteOn(notes[1]), .noteOff(notes[0]), .noteOff(notes[1]), .noteOn(notes[2]), .noteOff(notes[2])])
    }

    @Test("Overlapping equal pitches retain each attack and a shared gate until the final release")
    func overlap() throws {
        let data = try MIDIFileParser.parse(data: midiFile([
            [0, 0x90, 60, 90, 0x81, 0x70, 60, 93, 0x81, 0x70, 60, 0, 0x81, 0x70, 60, 0,
             0, 0x90, 60, 96, 0x81, 0x70, 60, 0, 0, 0xff, 0x2f, 0]
        ]))
        let notes = data.notes
        checkSequence(data, timing: MIDIPreviewTiming(data: data, config: .init()),
                      expected: [0, 0.25, 0.5, 0.75, 1.0], events: [
                        [.noteOn(notes[0])], [.noteOn(notes[1])], [],
                        [.noteOff(notes[1]), .noteOn(notes[2])], [.noteOff(notes[2])]
                      ])
        var events: [MIDIPlaybackEvent] = []
        let send: (MIDIPlaybackEvent) -> Void = { events.append($0) }
        var seek = MIDIPlaybackTimeline(score: MIDIPreviewScore(data: data), rate: 1, looping: false, offset: 0.375, now: 0)
        seek.begin(send: send)
        #expect(events == [.noteOn(notes[1])])
        _ = seek.advance(to: 0.125, send: send)
        #expect(events == [.noteOn(notes[1])])  // old gate ended; chased voice is still held
        _ = seek.advance(to: 0.375, send: send)
        #expect(events == [.noteOn(notes[1]), .noteOff(notes[1]), .noteOn(notes[2])])
    }

    @Test("All Notes Off terminates live voice tracking and is not resurrected by seek chasing")
    func allNotesOffCutsVoiceState() throws {
        let data = try MIDIFileParser.parse(data: midiFile([
            [0, 0x90, 60, 96,
             0x83, 0x60, 0xB0, 123, 0,
             0x83, 0x60, 0x80, 60, 0,
             0, 0xff, 0x2f, 0]
        ]))
        let allNotesOff = data.channelEvents[0]
        checkSequence(data, timing: MIDIPreviewTiming(data: data, config: .init()),
                      expected: [0, 0.5, 1.0], events: [
                        [.noteOn(data.notes[0])], [.channel(allNotesOff)], []
                      ])

        var events: [MIDIPlaybackEvent] = []
        let send: (MIDIPlaybackEvent) -> Void = { events.append($0) }
        var seek = MIDIPlaybackTimeline(score: MIDIPreviewScore(data: data), rate: 1,
                                        looping: false, offset: 0.75, now: 10)
        seek.begin(send: send)
        #expect(events == [])
        #expect(seek.nextDeadline == 10.25)
    }

    @Test("Program changes retain SMF event order relative to overlapping note gates")
    func programChangeOrdering() throws {
        let data = try MIDIFileParser.parse(data: midiFile([
            [0, 0xC0, 10,
             0, 0x90, 60, 96,
             0x83, 0x60, 0x80, 60, 0,
             0, 0xC0, 20,
             0, 0x90, 64, 96,
             0x83, 0x60, 0x80, 64, 0,
             0, 0xff, 0x2f, 0]
        ]))
        let notes = data.notes
        let pc10 = data.channelEvents.first { $0.data1 == 10 }!
        let pc20 = data.channelEvents.first { $0.data1 == 20 }!
        checkSequence(data, timing: MIDIPreviewTiming(data: data, config: .init()),
                      expected: [0, 0.5, 1.0], events: [
                        [.channel(pc10), .noteOn(notes[0])],
                        [.noteOff(notes[0]), .channel(pc20), .noteOn(notes[1])],
                        [.noteOff(notes[1])]
                      ])
    }

    @Test("Seek reconstructs bank, program, controllers, pitch bend and pressure before chasing a held note")
    func seekRestoresChannelState() throws {
        let data = try MIDIFileParser.parse(data: midiFile([
            [0, 0xF0, 0x05, 0x7E, 0x7F, 0x09, 0x01, 0xF7,
             0, 0xB0, 0, 1,
             0, 0xB0, 32, 2,
             0, 0xC0, 5,
             0, 0xB0, 1, 77,
             0, 0xB0, 121, 0,
             0, 0xB0, 101, 0,
             0, 0xB0, 100, 2,
             0, 0xB0, 6, 12,
             0, 0xB0, 38, 0,
             0, 0xB0, 101, 127,
             0, 0xB0, 100, 127,
             0, 0xB0, 39, 127,
             0, 0xB0, 7, 90,
             0, 0xE0, 0x00, 0x48,
             0, 0xD0, 44,
             0, 0x90, 60, 96,
             0x81, 0x70, 0xA0, 60, 30,
             0x85, 0x50, 0x80, 60, 0,
             0, 0xff, 0x2f, 0]
        ]))
        var events: [MIDIPlaybackEvent] = []
        let send: (MIDIPlaybackEvent) -> Void = { events.append($0) }
        var timeline = MIDIPlaybackTimeline(score: MIDIPreviewScore(data: data), rate: 1,
                                            looping: false, offset: 0.5, now: 20)
        timeline.begin(send: send)

        func e(_ kind: MIDIChannelEventKind, _ data1: UInt8, _ data2: UInt8 = 0) -> MIDIPlaybackEvent {
            .channel(MIDIChannelEvent(time: 0.5, channel: 0, kind: kind, data1: data1, data2: data2))
        }
        #expect(events == [
            .systemExclusive(MIDISystemExclusiveEvent(time: 0.5, data: Data([0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7]))),
            e(.controlChange, 0, 1), e(.controlChange, 32, 2), e(.programChange, 5),
            e(.controlChange, 121, 0),
            e(.controlChange, 101, 0), e(.controlChange, 100, 2), e(.controlChange, 6, 12),
            e(.controlChange, 38, 0), e(.controlChange, 101, 127), e(.controlChange, 100, 127),
            e(.controlChange, 7, 90), e(.pitchBend, 0, 0x48), e(.channelPressure, 44),
            .noteOn(data.notes[0]), e(.polyphonicPressure, 60, 30)
        ])
        #expect(timeline.nextDeadline == 20.5)
    }

    @Test("Latest request owns the instrument; pending BPM/seek changes and Stop cannot publish a stale voice")
    func engineIntegration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let oldURL = root.appendingPathComponent("Prior_Preview.mid")
        let url = root.appendingPathComponent("Conflicting_87BPM.mid")
        try multiTempoFile.write(to: oldURL)
        try multiTempoFile.write(to: url)
        let old = FileEntry(path: oldURL.path)
        let entry = FileEntry(path: url.path)
        let engine = AudioPreviewEngine(manualSampleRate: 48000)
        defer { engine.stopPlayback() }
        engine.preview(entry: old, autoPlay: true)
        let generation = engine.preview(entry: entry, autoPlay: true)
        engine.tempoConfig = .init(isEnabled: true, targetBPM: 180)
        #expect(engine.currentGenerationID == generation)
        try await waitForMIDI { engine.isPlaying }
        let snap = engine.snapshot
        #expect(snap.activeFilePath == entry.path && snap.isPlaying)
        #expect(snap.tempoState == .adapted(sourceBPM: 120, targetBPM: 180, rate: 1.5))
        #expect(abs(snap.duration - 7.0 / 6) < 1e-12)
        let fileMetadata = MetadataExtractor.extractFastMetadata(for: entry)
        engine.updateActiveMetadata(fileMetadata)
        #expect(fileMetadata.bpm == 120 && fileMetadata.duration == 1.75)
        #expect(engine.snapshot.tempoState == snap.tempoState)
        engine.loopEnabled = true
        engine.seek(normalizedProgress: 0.5)
        try await waitForMIDI { engine.playbackProgress.currentTime > 0.58 }
        engine.tempoConfig = .init(isEnabled: false, targetBPM: 180)
        #expect(engine.playbackProgress.duration == 1.75)
        #expect(engine.playbackProgress.currentTime >= 0.875)
        #expect(engine.isPlaying)
        engine.loopEnabled = false
        engine.seek(normalizedProgress: 0.94)
        try await waitForMIDI { !engine.isPlaying && engine.playbackProgress.currentTime == 1.75 }
        for _ in 0..<20 {
            engine.preview(entry: old, autoPlay: true)
            engine.seek(normalizedProgress: 0.1)
            engine.stopPlayback()
        }
        engine.preview(entry: entry, autoPlay: false)
        try await waitForMIDI {
            if case .midi(let displayed, _) = engine.snapshot.content { return displayed.path == entry.path }
            return false
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(engine.playbackProgress == PlaybackProgress(isPlaying: false, currentTime: 0, duration: 1.75))
        #expect(try Data(contentsOf: url) == multiTempoFile)
    }

    @Test("Seek preserves sustain-pedal tails without resurrecting them after pedal release")
    func seekRestoresSustainPedalTail() throws {
        let data = try MIDIFileParser.parse(data: midiFile([[
            0, 0xB0, 64, 127,
            0, 0x90, 60, 96,
            0x81, 0x70, 0x80, 60, 0,       // key-off at tick 240 (.25 s)
            0x81, 0x70, 0xB0, 64, 0,       // pedal release at tick 480 (.5 s)
            0x81, 0x70, 0xFF, 0x2F, 0
        ]]))
        let score = MIDIPreviewScore(data: data)
        func events(at offset: TimeInterval) -> [MIDIPlaybackEvent] {
            var timeline = MIDIPlaybackTimeline(score: score, rate: 1, looping: false, offset: offset, now: 0)
            var events: [MIDIPlaybackEvent] = []
            timeline.begin { events.append($0) }
            return events
        }

        let sustained = events(at: 0.4)
        let note = data.notes[0]
        #expect(sustained == [
            .channel(MIDIChannelEvent(time: 0.4, channel: 0, kind: .controlChange, data1: 64, data2: 127)),
            .noteOn(note),
            .noteOff(note)
        ])

        let released = events(at: 0.6)
        #expect(!released.contains { if case .noteOn = $0 { return true }; return false })
        #expect(!released.contains { if case .noteOff = $0 { return true }; return false })

        let cutData = try MIDIFileParser.parse(data: midiFile([[
            0, 0xB0, 64, 127,
            0, 0x90, 60, 96,
            0x81, 0x70, 0xB0, 120, 0,        // All Sound Off before the authored key-off
            0x81, 0x70, 0x80, 60, 0,
            0x81, 0x70, 0xFF, 0x2F, 0
        ]]))
        var cutTimeline = MIDIPlaybackTimeline(score: MIDIPreviewScore(data: cutData), rate: 1,
                                               looping: false, offset: 0.6, now: 0)
        var cutEvents: [MIDIPlaybackEvent] = []
        cutTimeline.begin { cutEvents.append($0) }
        #expect(!cutEvents.contains { if case .noteOn = $0 { return true }; return false })

        let allNotesOffData = try MIDIFileParser.parse(data: midiFile([[
            0, 0xB0, 64, 127,
            0, 0x90, 60, 96,
            0x81, 0x70, 0xB0, 123, 0,        // implicit key-off at .25 s while sustain is down
            0x81, 0x70, 0x80, 60, 0,         // authored key-off at .5 s
            0x81, 0x70, 0xB0, 64, 0,         // pedal release at .75 s
            0x81, 0x70, 0xFF, 0x2F, 0
        ]]))
        let allNotesOffScore = MIDIPreviewScore(data: allNotesOffData)
        func allNotesOffEvents(at offset: TimeInterval) -> [MIDIPlaybackEvent] {
            var timeline = MIDIPlaybackTimeline(score: allNotesOffScore, rate: 1, looping: false, offset: offset, now: 0)
            var events: [MIDIPlaybackEvent] = []
            timeline.begin { events.append($0) }
            return events
        }
        let chasedTail = allNotesOffEvents(at: 0.4)
        let tailNote = allNotesOffData.notes[0]
        #expect(chasedTail == [
            .channel(MIDIChannelEvent(time: 0.4, channel: 0, kind: .controlChange, data1: 64, data2: 127)),
            .noteOn(tailNote),
            .noteOff(tailNote)
        ])
        #expect(allNotesOffEvents(at: 0.6).contains(.noteOff(tailNote)))
        #expect(!allNotesOffEvents(at: 0.8).contains { if case .noteOn = $0 { return true }; return false })
    }

    @Test("Dense channel automation keeps seek reconstruction compressed and control-side cost bounded")
    func denseAutomationSeekCost() throws {
        var track: [UInt8] = [0, 0x90, 60, 96]
        for index in 0..<10_000 {
            track.append(1) // one-tick spacing: ten seconds of dense 1 ms-class automation
            if index % 2 == 0 {
                track += [0xB0, 11, UInt8(32 + (index % 96))]
            } else {
                track += [0xE0, UInt8(index % 128), UInt8((index * 3) % 128)]
            }
        }
        track += [1, 0x80, 60, 0, 0, 0xFF, 0x2F, 0]
        let parseStart = ContinuousClock.now
        let data = try MIDIFileParser.parse(data: midiFile([track]))
        let parseMs = Double((ContinuousClock.now - parseStart).components.attoseconds) / 1e15
            + Double((ContinuousClock.now - parseStart).components.seconds) * 1000
        #expect(data.channelEvents.count == 10_000)
        let score = MIDIPreviewScore(data: data)
        var sent = 0
        let seekStart = ContinuousClock.now
        for _ in 0..<100 {
            var timeline = MIDIPlaybackTimeline(score: score, rate: 1, looping: false,
                                                offset: data.duration / 2, now: 0)
            timeline.begin { _ in sent += 1 }
        }
        let seekElapsed = ContinuousClock.now - seekStart
        let seekMs = Double(seekElapsed.components.attoseconds) / 1e15 + Double(seekElapsed.components.seconds) * 1000
        print(String(format: "[BENCH] 10,000-event MIDI parse=%.2f ms, compressed seek reconstruction=%.3f ms/seek", parseMs, seekMs / 100))
        #expect(sent < 2_000) // 100 seeks must not replay the 1,000,000 scanned automation events.
        #expect(seekMs / 100 < 20)
    }

    private func checkSequence(_ data: MIDIFileData, timing: MIDIPreviewTiming, expected: [Double], events: [[MIDIPlaybackEvent]]) {
        var actual: [MIDIPlaybackEvent] = []
        let send: (MIDIPlaybackEvent) -> Void = { actual.append($0) }
        let origin = 42.0
        var timeline = MIDIPlaybackTimeline(score: MIDIPreviewScore(data: data), rate: timing.rate,
                                            looping: false, offset: 0, now: origin)
        timeline.begin(send: send)
        #expect(actual == events[0])
        for i in expected.indices.dropFirst() {
            actual.removeAll()
            #expect(abs(timeline.nextDeadline - origin - expected[i]) < 1e-10)
            let finished = timeline.advance(to: origin + expected[i], send: send)
            #expect(finished == (i == expected.count - 1))
            #expect(actual == events[i])
        }
    }
}

private let multiTempoFile = midiFile([
    [0, 0xff, 0x51, 3, 0x06, 0x1a, 0x80,               // overridden at the same tick
     0, 0xff, 0x51, 3, 0x07, 0xa1, 0x20,               // 120 BPM
     0x83, 0x60, 0xff, 0x51, 3, 0x0f, 0x42, 0x40,     // 60 BPM from tick 480
     0x83, 0x60, 0xff, 0x51, 3, 0x03, 0xd0, 0x90,     // 240 BPM from tick 960
     0, 0xff, 0x2f, 0],
    [0, 0x90, 60, 96, 0x81, 0x70, 64, 81,
     0x81, 0x70, 60, 0, 0x81, 0x70, 64, 0,
     0x81, 0x70, 0x99, 36, 118, 0x83, 0x60, 36, 0,
     0, 0xff, 0x2f, 0]
])

func midiFile(_ tracks: [[UInt8]]) -> Data {
    var bytes: [UInt8] = [0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, tracks.count > 1 ? 1 : 0, 0, UInt8(tracks.count), 0x01, 0xe0]
    for track in tracks {
        let len = track.count
        bytes += [0x4d, 0x54, 0x72, 0x6b, UInt8(truncatingIfNeeded: len >> 24), UInt8(truncatingIfNeeded: len >> 16),
                  UInt8(truncatingIfNeeded: len >> 8), UInt8(truncatingIfNeeded: len)]
        bytes += track
    }
    return Data(bytes)
}

func waitForMIDI(_ predicate: () -> Bool) async throws {
    for _ in 0..<400 {
        if predicate() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    try #require(predicate(), "MIDI transport did not reach the expected state")
}
