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
        #expect(events == [.noteOn(notes[2]), .noteOff(notes[2]), .cut(score.channels), .noteOn(notes[0])])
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

    @Test("Program changes are emitted immediately before the first affected note")
    func programChangesBeforeAffectedNotes() throws {
        let data = try MIDIFileParser.parse(data: midiFile([
            [0, 0xb0, 0, 8,
             0, 0xb0, 32, 2,
             0, 0xc0, 24,
             0, 0x90, 60, 96, 0x83, 0x60, 0x80, 60, 0,
             0, 0xc0, 40,
             0, 0x90, 62, 96, 0x81, 0x70, 0x80, 62, 0,
             0, 0xff, 0x2f, 0]
        ]))
        let notes = data.notes
        let p24 = MIDIChannelProgram(channel: 0, program: 24, bankMSB: 8, bankLSB: 2)
        let p40 = MIDIChannelProgram(channel: 0, program: 40, bankMSB: 8, bankLSB: 2)
        checkSequence(data, timing: MIDIPreviewTiming(data: data, config: .init()),
                      expected: [0, 0.5, 0.75], events: [
                        [.programChange(p24), .noteOn(notes[0])],
                        [.noteOff(notes[0]), .programChange(p40), .noteOn(notes[1])],
                        [.noteOff(notes[1])]
                      ])
    }

    @Test("Independent channels retain distinct simultaneous programs")
    func multiChannelProgramsRemainIndependent() throws {
        let data = try MIDIFileParser.parse(data: midiFile([
            [0, 0xc0, 24,
             0, 0xc1, 40,
             0, 0x90, 60, 96,
             0, 0x91, 64, 96,
             0x81, 0x70, 0x80, 60, 0,
             0, 0x81, 64, 0,
             0, 0xff, 0x2f, 0]
        ]))
        let notes = data.notes
        let score = MIDIPreviewScore(data: data)
        #expect(score.notePrograms == [
            MIDIChannelProgram(channel: 0, program: 24),
            MIDIChannelProgram(channel: 1, program: 40)
        ])
        var events: [MIDIPlaybackEvent] = []
        var timeline = MIDIPlaybackTimeline(score: score, rate: 1, looping: false, offset: 0, now: 0)
        timeline.begin(send: { events.append($0) })
        #expect(events == [
            .programChange(MIDIChannelProgram(channel: 0, program: 24)), .noteOn(notes[0]),
            .programChange(MIDIChannelProgram(channel: 1, program: 40)), .noteOn(notes[1])
        ])
    }

    @Test("Seeking into a held note restores the program from that note's original attack")
    func seekRestoresAttackProgram() throws {
        let data = try MIDIFileParser.parse(data: midiFile([
            [0, 0xc0, 24,
             0, 0x90, 60, 96,
             0x81, 0x70, 0xc0, 40,       // tick 240 (.25 s): change while the first note is held
             0x81, 0x70, 0x90, 62, 96,   // tick 480 (.5 s): second note uses program 40
             0x81, 0x70, 0x80, 60, 0,
             0, 0x80, 62, 0,
             0, 0xff, 0x2f, 0]
        ]))
        let notes = data.notes
        let score = MIDIPreviewScore(data: data)
        #expect(score.notePrograms == [
            MIDIChannelProgram(channel: 0, program: 24),
            MIDIChannelProgram(channel: 0, program: 40)
        ])
        var events: [MIDIPlaybackEvent] = []
        var timeline = MIDIPlaybackTimeline(score: score, rate: 1, looping: false, offset: 0.3, now: 0)
        timeline.begin(send: { events.append($0) })
        #expect(events == [.programChange(MIDIChannelProgram(channel: 0, program: 24)), .noteOn(notes[0])])
    }

    @Test("Loop wrap restores the initial default program before retriggering beat zero")
    func loopRestoresInitialProgram() throws {
        let data = try MIDIFileParser.parse(data: midiFile([
            [0, 0x90, 60, 96, 0x81, 0x70, 0x80, 60, 0,
             0, 0xc0, 40,
             0, 0x90, 62, 96, 0x81, 0x70, 0x80, 62, 0,
             0, 0xff, 0x2f, 0]
        ]))
        let notes = data.notes
        let score = MIDIPreviewScore(data: data)
        var events: [MIDIPlaybackEvent] = []
        let send: (MIDIPlaybackEvent) -> Void = { events.append($0) }
        var timeline = MIDIPlaybackTimeline(score: score, rate: 1, looping: true, offset: 0, now: 0)
        timeline.begin(send: send)
        #expect(events == [.noteOn(notes[0])])
        events.removeAll()
        let reachedFirstChange = timeline.advance(to: 0.25, send: send)
        #expect(!reachedFirstChange)
        #expect(events == [.noteOff(notes[0]), .programChange(MIDIChannelProgram(channel: 0, program: 40)), .noteOn(notes[1])])
        events.removeAll()
        let finishedAtWrap = timeline.advance(to: 0.5, send: send)
        #expect(!finishedAtWrap)
        #expect(events == [.noteOff(notes[1]), .cut(score.channels),
                           .programChange(MIDIChannelProgram(channel: 0)), .noteOn(notes[0])])
    }

    @Test("Latest request owns the sampler; pending BPM/seek changes and Stop cannot publish a stale voice")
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
