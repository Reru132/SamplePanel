import AudioToolbox
import AVFAudio
import Foundation
import Testing
#if GLINT_UI_TEST_HOOKS
import Synchronization
#endif
@testable import GlintCore

@Suite("Preview output PCM", .serialized)
struct AudioPlaybackPCMTests {
    private func fixture(_ body: (URL) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("glint-pcm-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        try await body(url)
    }

    private func value(_ frame: Int, channel: Int, silence: Range<Int>) -> Float {
        if silence.contains(frame) { return 0 }
        // Distinct, nonzero channels and nonperiodic frame values expose drops, repeats and swaps.
        let code = (frame &* 7919 + (frame / 199) &* 11) % 65521
        let ramp = 0.055 + Float(code) * 0.0000008
        return channel == 0 ? ramp : -ramp * 0.7 - 0.025
    }

    private func write(_ url: URL, rate: Double, frames: Int, channels: Int = 2,
                       silence: Range<Int> = 0..<0, smooth: Bool = false) throws -> FileEntry {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels))!
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                                       AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 32,
                                       AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192)!
        for offset in stride(from: 0, to: frames, by: 8192) {
            let count = min(8192, frames - offset)
            pcm.frameLength = AVAudioFrameCount(count)
            for c in 0..<channels {
                let dst = pcm.floatChannelData![c]
                for i in 0..<count {
                    let frame = offset + i
                    dst[i] = smooth ? 0.10 * sin(Float(frame) * 0.071) + 0.04 * sin(Float(frame) * Float(c + 1) * 0.019)
                                    : value(frame, channel: c, silence: silence)
                }
            }
            try file.write(from: pcm)
        }
        return FileEntry(path: url.path, fileSize: Int64(frames * channels * 4), modificationTime: 1)
    }

    private func waitFor(_ predicate: () -> Bool, comment: Comment = "Asynchronous audio readiness") async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while !predicate() && clock.now < deadline { try await Task.sleep(for: .microseconds(250)) }
        try #require(predicate(), comment)
    }

    /// Independent reader/pull sizes for resampled comparison. Native cases additionally compare
    /// every float against the original fixture, without using a decoder as the oracle.
    private func reference(_ url: URL, rate: Double) throws -> [[Float]] {
        var handle: ExtAudioFileRef?
        try #require(ExtAudioFileOpenURL(url as CFURL, &handle) == noErr)
        let ref = try #require(handle)
        defer { ExtAudioFileDispose(ref) }
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        var client = format.streamDescription.pointee
        try #require(ExtAudioFileSetProperty(ref, kExtAudioFileProperty_ClientDataFormat,
                                            UInt32(MemoryLayout.size(ofValue: client)), &client) == noErr)
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 7919)!
        var result = [[Float](), [Float]()]
        while true {
            pcm.frameLength = 7919
            var got = pcm.frameLength
            try #require(ExtAudioFileRead(ref, &got, pcm.mutableAudioBufferList) == noErr)
            if got == 0 { return result }
            for c in 0..<2 { result[c].append(contentsOf: UnsafeBufferPointer(start: pcm.floatChannelData![c], count: Int(got))) }
        }
    }

    private func stretchedReference(_ decoded: [[Float]], sampleRate: Double, scale: Double, entry: FileEntry) throws -> [[Float]] {
        let frames = decoded[0].count
        let source = StreamableStereoAudio(
            sampleRate: sampleRate, totalEstimatedFrames: frames,
            metadata: AudioMetadata(duration: Double(frames) / sampleRate, sampleRate: sampleRate,
                                    channelCount: 2, bitDepth: 32, formatLabel: "WAV"),
            cacheKey: FileCacheKey(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime)
        )
        source.appendChunk(left: decoded[0], right: decoded[1], isFinal: true)
        var output = [[Float](), [Float]()]
        // An independent decode and different chunk sizes may not change the delivered PCM.
        try AudioTimeStretcher.streamStretchedStereo(from: source, rate: scale,
            firstChunkSeconds: 0.11, streamChunkSeconds: 0.13) { left, right, _ in
            output[0].append(contentsOf: left)
            output[1].append(contentsOf: right)
        }
        return output
    }

    private func render(_ engine: AudioPreviewEngine, _ pcm: AVAudioPCMBuffer, _ count: Int) throws {
        try #require(engine.renderOffline(frames: count, into: pcm) == .success)
        try #require(Int(pcm.frameLength) == count)
    }

    private func compareWholeOutput(_ engine: AudioPreviewEngine, _ expected: [[Float]], at rate: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192)!
        let end = expected[0].count
        let blockSizes = [17, 256, 513, 8192, 997, 63]
        var start = 0, block = 0
        var maxError: Float = 0
        // Include silence *after* EOF and exercise a device block larger than the old 4096 cap.
        while start < end + 260 {
            let count = min(blockSizes[block % blockSizes.count], end + 260 - start)
            try render(engine, pcm, count)
            for c in 0..<2 {
                let actual = pcm.floatChannelData![c]
                for i in 0..<count {
                    let want = start + i < end ? expected[c][start + i] : 0
                    maxError = max(maxError, abs(actual[i] - want))
                }
            }
            if start + count < end { try #require(engine.isPlaying, "Early EOF at output frame \(start + count) of \(end)") }
            block += 1
            start += count
        }
        #expect(maxError <= 1e-6, "Max PCM error = \(maxError), source length \(end)")
        #expect(!engine.isPlaying)
        #expect(engine.playbackUnderruns == 0)
    }

    struct FormatCase: Sendable {
        let rate: Double
        let frames: Int
        let channels: Int
    }

    @Test("Cold and hot previews preserve stereo PCM, source silence and the resampler tail", arguments: [
        FormatCase(rate: 48000, frames: 178031, channels: 2),
        FormatCase(rate: 48000, frames: 48033, channels: 1),
        FormatCase(rate: 44100, frames: 19, channels: 1),
        FormatCase(rate: 44100, frames: 110579, channels: 2),
        FormatCase(rate: 8000, frames: 24003, channels: 2),
        FormatCase(rate: 96000, frames: 125183, channels: 2),
    ])
    func originalPCM(_ source: FormatCase) async throws {
        try await fixture { dir in
            let silence = 31501..<34481
            let url = dir.appendingPathComponent("Example.wav")
            let entry = try write(url, rate: source.rate, frames: source.frames, channels: source.channels, silence: silence)
            let expected = try reference(url, rate: 48000)
            #expect(abs(Double(expected[0].count) - Double(source.frames) * 48000 / source.rate) < 1)
            if source.rate == 48000 {
                for c in 0..<2 {
                    #expect(expected[c] == (0..<source.frames).map { value($0, channel: min(c, source.channels - 1), silence: silence) })
                }
            }
            let engine = AudioPreviewEngine(manualSampleRate: 48000)
            engine.volume = 1
            defer { engine.stopPlayback() }
            engine.preview(entry: entry, autoPlay: true)
            try await waitFor { engine.isPlaying }
            // Offline pulls below run many times faster than a device. Don't outrun the live producer.
            try await waitFor { engine.cachedPCMCount == 1 }
            try compareWholeOutput(engine, expected, at: 48000)
            engine.preview(entry: entry, autoPlay: true)
            try await waitFor { engine.isPlaying }
            try compareWholeOutput(engine, expected, at: 48000)
            print("[PCM] \(source.rate)Hz \(source.channels)ch \(source.frames) -> \(expected[0].count) frames (cold/cache)")
        }
    }

    @Test("BPM Sync disk input, native original PCM and stretched cache agree with a continuous reference", arguments: [44_100.0, 48_000.0])
    func stretchedPCM(sourceRate: Double) async throws {
        try await fixture { dir in
            let url = dir.appendingPathComponent("Lead_Loop_120BPM_Dm.wav")
            let entry = try write(url, rate: sourceRate, frames: Int(sourceRate * 3), smooth: true)
            let decoded = try reference(url, rate: 48000)
            let rate = 140.0 / 120.0
            var expected = try stretchedReference(decoded, sampleRate: 48000, scale: rate, entry: entry)
            #expect(expected[0].count == Int((3 * 48000 / rate).rounded()))
            if max(abs(expected[0][0]), abs(expected[1][0])) > 0.15 {
                for c in 0..<2 { for i in 0..<12 { expected[c][i] *= Float(i) / 12 } }
            }
            let engine = AudioPreviewEngine(manualSampleRate: 48000)
            defer { engine.stopPlayback() }
            engine.volume = 1
            if sourceRate == 48_000 {
                // Prime the original PCM cache so the first adapted render uses the memory input path.
                engine.preview(entry: entry, autoPlay: false)
                try await waitFor { engine.cachedPCMCount == 1 }
                engine.stopPlayback()
            }
            engine.tempoConfig = .init(isEnabled: true, targetBPM: 140)
            for _ in 0..<2 {
                engine.preview(entry: entry, autoPlay: true)
                try await waitFor { engine.isPlaying && engine.cachedStretchedPCMBytes > 0 }
                #expect(engine.snapshot.tempoState == .adapted(sourceBPM: 120, targetBPM: 140, rate: rate))
                try compareWholeOutput(engine, expected, at: 48000)
            }
            print("[PCM] BPM Sync 120→140, \(sourceRate)→48000 Hz, \(expected[0].count) frames (cold/cache)")
        }
    }

    @Test("Late BPM metadata cannot relabel or restart an original voice")
    func lateBPMDoesNotRelabelAnOriginalVoice() async throws {
        try await fixture { dir in
            let url = dir.appendingPathComponent("Unknown.wav")
            let entry = try write(url, rate: 48_000, frames: 144_000, smooth: true)
            let engine = AudioPreviewEngine(manualSampleRate: 48_000)
            defer { engine.stopPlayback() }
            engine.volume = 1
            engine.tempoConfig = .init(isEnabled: true, targetBPM: 150)
            let original = FileMetadataRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime, duration: 3)
            engine.preview(entry: entry, autoPlay: true, metadata: original)
            try await waitFor { engine.isPlaying && engine.cachedPCMCount == 1 }
            let state = engine.snapshot.tempoState
            let amended = FileMetadataRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
                                             duration: 3, bpm: 120, bpmSource: .embedded, bpmConfidence: 1)
            engine.updateActiveMetadata(amended)
            #expect(engine.snapshot.tempoState == state && engine.isPlaying)
            try compareWholeOutput(engine, reference(url, rate: 48_000), at: 48_000)
            engine.preview(entry: entry, autoPlay: true, metadata: amended)
            try await waitFor { engine.snapshot.tempoState == .adapted(sourceBPM: 120, targetBPM: 150, rate: 1.25) && engine.isPlaying }
        }
    }
    @Test("User BPM corrections re-evaluate the active voice")
    func userBPMCorrectionReevaluatesActiveVoice() async throws {
        try await fixture { dir in
            let url = dir.appendingPathComponent("Unknown.wav")
            let entry = try write(url, rate: 48_000, frames: 144_000, smooth: true)
            let engine = AudioPreviewEngine(manualSampleRate: 48_000)
            defer { engine.stopPlayback() }
            engine.volume = 1
            engine.tempoConfig = .init(isEnabled: true, targetBPM: 150)
            let original = FileMetadataRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime, duration: 3)
            engine.preview(entry: entry, autoPlay: true, metadata: original)
            try await waitFor { engine.isPlaying && engine.cachedPCMCount == 1 }

            let corrected = FileMetadataRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
                                               duration: 3, bpm: 120, bpmSource: .user, bpmConfidence: 1)
            engine.updateActiveMetadata(corrected)
            try await waitFor { engine.snapshot.tempoState == .adapted(sourceBPM: 120, targetBPM: 150, rate: 1.25) && engine.isPlaying }

            let cleared = FileMetadataRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
                                             duration: 3, bpmSource: .user)
            engine.updateActiveMetadata(cleared)
            try await waitFor { engine.snapshot.tempoState == .ineligible(.missingBPM) && engine.isPlaying }
        }
    }

    @Test("Bounded rolling playback crosses 180 seconds, wraps, and stops at the next true EOF")
    func longPCM() async throws {
        try await fixture { dir in
            let sr = 8000.0, frames = 181 * 8000 + 137
            let entry = try write(dir.appendingPathComponent("Long.wav"), rate: sr, frames: frames)
            let engine = AudioPreviewEngine(manualSampleRate: sr)
            defer { engine.stopPlayback() }
            engine.volume = 1
            engine.loopEnabled = true
            engine.preview(entry: entry, autoPlay: true)
            try await waitFor { engine.isPlaying }
            let audio = try #require(engine.decodedAudioForTesting)
            let ring = try #require(audio.rolling)
            #expect(audio.approximateMemoryBytes <= 2 * 8000 * 8)
            let pcm = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!, frameCapacity: 4096)!
            var maxError: Float = 0
            var head = 0
            while head < frames * 2 {
                let count = min(4096, frames * 2 - head)
                // Offline rendering has no I/O clock. Drain already-published blocks, then let the producer refill.
                try await waitFor { ring.produced >= head + count && (head + count < frames || ring.durationFrames != nil) }
                try render(engine, pcm, count)
                for c in 0..<2 {
                    let data = pcm.floatChannelData![c]
                    for i in 0..<count { maxError = max(maxError, abs(data[i] - value((head + i) % frames, channel: c, silence: 0..<0))) }
                }
                head += count
                if head > frames && engine.loopEnabled { engine.loopEnabled = false }
            }
            #expect(maxError == 0)
            #expect(engine.cachedPCMCount == 0)
            #expect(engine.playbackUnderruns == 0)
            #expect(!engine.isPlaying)
            try render(engine, pcm, 256)
            #expect(UnsafeBufferPointer(start: pcm.floatChannelData![0], count: 256).allSatisfy { $0 == 0 })
            print("[PCM] long \(frames) frames twice, no gaps/duplicates; ring=\(audio.approximateMemoryBytes)B")
        }
    }

    @Test("A stalled loop declicks across callbacks, keeps its position, and resumes at the first unplayed frame")
    func producerUnderrun() throws {
        let rate = 8000.0, frames = 63
        let ring = RollingStereoPCM(capacity: 4096, timelineOffset: 0)
        let metadata = AudioMetadata(duration: Double(frames) / rate, sampleRate: rate, channelCount: 2, bitDepth: 32, formatLabel: "WAV")
        let audio = StreamableStereoAudio(sampleRate: rate, totalEstimatedFrames: frames, metadata: metadata,
                                          cacheKey: FileCacheKey(path: "/test.wav", fileSize: 504, mtime: 0), rolling: ring)
        let renderer = AudioVoiceRenderer(sampleRate: rate)
        renderer.volume = 1
        func pull(_ frames: Int) -> [Float] {
            var left = [Float](repeating: -1, count: frames)
            var right = left
            renderer.render(frameCount: frames, outLeft: &left, outRight: &right)
            #expect(left == right)
            return left
        }
        let first = [Float](repeating: 0.125, count: frames)
        try #require(ring.append(left: first, right: first, keepGoing: { true }))
        ring.completeFirstPass()
        renderer.trigger(audio: audio, looping: true)
        let stalled = pull(64)
        #expect(Array(stalled.prefix(63)) == first)
        #expect(stalled[63] == 0.125 * 31 / 32)
        #expect(pull(17).last == 0.125 * 14 / 32)
        #expect(pull(16)[13...].allSatisfy { $0 == 0 })
        #expect(pull(64).allSatisfy { $0 == 0 })
        #expect(renderer.isPlaying && renderer.currentFramePosition == 0 && renderer.underrunCount == 1)
        // Less than the re-prime watermark, but this pass has a known EOF and is fully available.
        let next = (0..<frames).map { Float($0 + 1) / 1024 }
        try #require(ring.append(left: next, right: next, keepGoing: { true }))
        renderer.setLooping(false)
        let resumed = pull(64)
        let expected = next.enumerated().map { $0.element * min(1, Float($0.offset) / 32) } + [0]
        #expect(resumed == expected)
        #expect(!renderer.isPlaying && renderer.underrunCount == 1)
    }

    #if GLINT_UI_TEST_HOOKS
    private final class DeviceCapture: @unchecked Sendable {
        private let l = UnsafeMutablePointer<Float>.allocate(capacity: 1_048_576)
        private let r = UnsafeMutablePointer<Float>.allocate(capacity: 1_048_576)
        let count = Atomic<Int>(0)

        deinit { l.deallocate(); r.deallocate() }

        func append(_ pcm: AVReadOnlyAudioPCMBuffer) {
            let at = count.load(ordering: .relaxed)
            let length = min(pcm.frameLength, 1_048_576 - at)
            guard length > 0, pcm.format.channelCount == 2, pcm.stride == 1,
                  case let .float(left) = pcm.channelData(0), case let .float(right) = pcm.channelData(1) else { return }
            for i in 0..<length { l[at + i] = left[i]; r[at + i] = right[i] }
            count.store(at + length, ordering: .releasing)
        }

        func snapshot() -> [[Float]] {
            let length = count.load(ordering: .acquiring)
            return [l, r].map { Array(UnsafeBufferPointer(start: $0, count: length)) }
        }
    }

    @Test("Device-clocked mixer output preserves cold/cache PCM and BPM Sync", .enabled(if: ProcessInfo.processInfo.environment["GLINT_DEVICE_PCM_EVIDENCE"] != nil))
    func liveDevicePCM() async throws {
        let out = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["GLINT_DEVICE_PCM_EVIDENCE"]))
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for sync in [false, true] {
            let tag = sync ? "sync" : "original"
            let url = out.appendingPathComponent("Device_\(tag)_120BPM.wav")
            let entry = try write(url, rate: 44100, frames: 96137, silence: 30200..<40762, smooth: sync)
            let engine = AudioPreviewEngine()
            engine.volume = 0.125
            engine.tempoConfig = .init(isEnabled: sync, targetBPM: 135)
            let capture = DeviceCapture()
            let format = try #require(engine.installDevicePCMTap { pcm, _ in capture.append(pcm) }, "A stereo output device is required")
            defer { engine.removeDevicePCMTap(); engine.stopPlayback() }
            let rate = format.sampleRate
            let decoded = try reference(url, rate: rate)
            let expected = sync ? try stretchedReference(decoded, sampleRate: rate, scale: 135.0 / 120, entry: entry) : decoded
            let length = expected[0].count
            try await waitFor { capture.count.load(ordering: .acquiring) >= Int(rate * 0.15) }
            var searchStart = 0
            for run in ["cold", "cache"] {
                let before = capture.count.load(ordering: .acquiring)
                engine.preview(entry: entry, autoPlay: true)
                try await waitFor { engine.isPlaying }
                try await waitFor { !engine.isPlaying && capture.count.load(ordering: .acquiring) >= before + length + Int(rate * 0.30) }
                let pcm = capture.snapshot()
                let at = try #require(pcm[0].indices.dropFirst(searchStart).first { abs(pcm[0][$0]) + abs(pcm[1][$0]) > 0 })
                let last = try #require(pcm[0].indices.last { abs(pcm[0][$0]) + abs(pcm[1][$0]) > 0 })
                let expectedFirst = try #require(expected[0].indices.first { abs(expected[0][$0]) + abs(expected[1][$0]) > 0 })
                let start = at - expectedFirst
                try #require(start >= searchStart && start + length + 256 <= pcm[0].count)
                var maxError: Float = 0
                for c in 0..<2 {
                    for i in 0..<length { maxError = max(maxError, abs(pcm[c][start + i] - expected[c][i] * 0.125)) }
                    let data = pcm[c][searchStart...].withUnsafeBytes { Data($0) }
                    try data.write(to: out.appendingPathComponent("\(tag)-\(run)-ch\(c).f32le"))
                }
                let expectedLast = try #require(expected[0].indices.last { abs(expected[0][$0]) + abs(expected[1][$0]) > 0 })
                #expect(last == start + expectedLast, "The final non-silent sample is at the expected output frame")
                #expect(maxError <= 1e-6)
                #expect(engine.playbackUnderruns == 0)
                if sync { #expect(engine.cachedStretchedPCMBytes > 0) } else { #expect(engine.cachedPCMCount == 1) }
                print("[DEVICE PCM] \(tag) \(run) \(rate) Hz stereo: \(length) frames, start=\(start - searchStart), end=\(last - searchStart), captured=\(pcm[0].count - searchStart) frames, max error=\(maxError), underruns=\(engine.playbackUnderruns)")
                searchStart = pcm[0].count
            }
        }
    }

    @Test("Device MIDI: fixed/variable tempi, live BPM/Sync, loop, seek, Stop and late requests",
          .enabled(if: ProcessInfo.processInfo.environment["GLINT_MIDI_PCM_EVIDENCE"] != nil))
    func liveMIDIPCM() async throws {
        let out = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["GLINT_MIDI_PCM_EVIDENCE"]))
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        // DLS church organ: sustained plateau and a measurable natural release. With a quiet level,
        // separate phrases across long rests to verify that each onset gets to the built-in output.
        let fixedTrack: [UInt8] = [0, 0xc0, 19, 0, 0x90, 60, 96, 0x82, 0x68, 60, 0,
                                   0x84, 0x58, 67, 81, 0x83, 0x00, 67, 0, 0x84, 0x40, 0xff, 0x2f, 0]
        let variableTempo: [UInt8] = [0, 0xff, 0x51, 3, 0x07, 0xa1, 0x20, 0x83, 0x60, 0xff, 0x51, 3, 0x0f, 0x42, 0x40,
                                      0x83, 0x60, 0xff, 0x51, 3, 0x07, 0xa1, 0x20, 0, 0xff, 0x2f, 0]
        func writeMIDI(_ name: String, _ tracks: [[UInt8]]) throws -> FileEntry {
            let url = out.appendingPathComponent(name + ".mid")
            try midiFile(tracks).write(to: url)
            return FileEntry(path: url.path)
        }
        let fixed = try writeMIDI("fixed", [fixedTrack])
        let variable = try writeMIDI("variable", [variableTempo, fixedTrack])
        let long = try writeMIDI("long_gate", [[0, 0xc0, 19, 0, 0x90, 60, 96, 0x8b, 0x20, 60, 0,
                                               0x83, 0x60, 67, 81, 0x83, 0x60, 67, 0, 0x83, 0x60, 0xff, 0x2f, 0]])
        let engine = AudioPreviewEngine()
        engine.volume = 0.10
        let capture = DeviceCapture()
        let rate = try #require(engine.installDevicePCMTap { pcm, _ in capture.append(pcm) }).sampleRate
        defer { engine.stopPlayback(); engine.removeDevicePCMTap() }
        func frames(_ seconds: Double) -> Int { Int(seconds * rate) }
        func waitCaptured(_ frame: Int) async throws {
            try await waitForMIDI { capture.count.load(ordering: .acquiring) >= frame }
        }
        var cursor = 0
        // Report sustained runs above threshold, not individual sample zero crossings.
        func measure(_ tag: String) throws -> [(start: Double, end: Double)] {
            let channel = capture.snapshot()[0]
            let samples = Array(channel[cursor...])
            cursor = channel.count
            try samples.withUnsafeBytes { Data($0) }.write(to: out.appendingPathComponent(tag + ".f32le"))
            let window = frames(0.004)
            var result: [(Double, Double)] = []
            var start: Int?
            for i in stride(from: 0, to: samples.count - window, by: window) {
                let energy = samples[i..<(i + window)].reduce(0.0) { $0 + Double($1 * $1) } / Double(window)
                if energy > 0.000_000_25 {
                    if start == nil { start = i }
                } else if let first = start {
                    result.append((Double(first) / rate, Double(i) / rate))
                    start = nil
                }
            }
            if let start { result.append((Double(start) / rate, Double(samples.count) / rate)) }
            // Ignore one or two sub-threshold bins around the threshold crossing of a decay.
            result = result.reduce(into: []) { merged, run in
                if let last = merged.last, run.0 - last.1 <= 0.0081 {
                    merged[merged.count - 1].1 = run.1
                } else {
                    merged.append(run)
                }
            }
            // No sustained signal remains in the final 100ms of any take.
            #expect(samples.suffix(frames(0.1)).allSatisfy { abs($0) < 0.000_1 })
            print("[DEVICE MIDI] \(tag), \(rate) Hz, \(samples.count) frames, runs=\(result)")
            return result
        }
        try await waitCaptured(frames(0.15))
        var plainGates: [Double] = []
        for (entry, sync, expectedGap, total, tag) in [
            (fixed, false, 1.0, 2.0, "fixed-original"), (fixed, true, 0.5, 1.0, "fixed-sync"),
            (variable, false, 1.5, 2.5, "variable-original"), (variable, true, 0.75, 1.25, "variable-sync")
        ] {
            engine.tempoConfig = .init(isEnabled: sync, targetBPM: 240)
            engine.preview(entry: entry, autoPlay: true)
            try await waitForMIDI { engine.isPlaying }
            #expect(abs(engine.playbackProgress.duration - total) < 1e-10)
            // Long takes can outlast the polling helper's deadline; wait until near the end first.
            try await Task.sleep(for: .seconds(total * 0.7))
            try await waitForMIDI { !engine.isPlaying }
            try await waitCaptured(capture.count.load(ordering: .acquiring) + frames(0.25))
            let runs = try measure(tag)
            try #require(runs.count == 2)
            #expect(abs((runs[1].start - runs[0].start) - expectedGap) < 0.020)
            let widths = runs.map { $0.end - $0.start }
            if sync {
                #expect(abs(plainGates[0] - widths[0] - 0.1875) < 0.024)
                #expect(abs(plainGates[1] - widths[1] - 0.2000) < 0.024)
            } else {
                plainGates = widths
            }
        }
        engine.tempoConfig = .init(isEnabled: false, targetBPM: 240)
        engine.preview(entry: long, autoPlay: true)
        try await waitForMIDI { engine.playbackProgress.currentTime >= 0.25 && engine.isPlaying }
        let before = engine.playbackProgress
        engine.tempoConfig = .init(isEnabled: true, targetBPM: 240)
        #expect(abs(engine.playbackProgress.currentTime * 2 - before.currentTime) < 0.02)
        try await waitForMIDI { engine.playbackProgress.currentTime >= 0.35 }
        engine.tempoConfig = .init(isEnabled: true, targetBPM: 60)
        try await waitForMIDI { engine.playbackProgress.currentTime >= 1.9 }
        engine.tempoConfig = .init(isEnabled: false, targetBPM: 60)
        try await waitForMIDI { !engine.isPlaying }
        try await waitCaptured(capture.count.load(ordering: .acquiring) + frames(0.25))
        let live = try measure("live-retime")
        try #require(live.count == 2)
        #expect(live[0].end - live[0].start > 1.45) // one sustained first note; no re-attack/dip on any edit

        engine.tempoConfig = .init(isEnabled: true, targetBPM: 240)
        engine.loopEnabled = true
        engine.preview(entry: fixed, autoPlay: true)
        try await waitForMIDI { engine.isPlaying }
        try await Task.sleep(for: .milliseconds(1120))
        engine.loopEnabled = false
        try await waitForMIDI { !engine.isPlaying }
        try await waitCaptured(capture.count.load(ordering: .acquiring) + frames(0.25))
        let loop = try measure("loop-two-passes")
        try #require(loop.count == 4)
        #expect(abs(loop[2].start - loop[0].start - 1) < 0.02)

        engine.preview(entry: long, autoPlay: false)
        try await waitForMIDI { engine.playbackProgress.duration == 1.5 }
        engine.seek(normalizedProgress: 0.72) // into the sustained second note
        try await waitForMIDI { engine.isPlaying && engine.playbackProgress.currentTime >= 1.12 }
        engine.stopPlayback()
        for _ in 0..<20 {
            engine.preview(entry: variable, autoPlay: true)
            engine.stopPlayback()
        }
        try await waitCaptured(capture.count.load(ordering: .acquiring) + frames(0.40))
        #expect(!engine.isPlaying)
        try #require(measure("seek-cut-rapid-stop").count == 1)
    }
    #endif

    @Test("Cancelled cold loads, cache hits and queued seeks do not re-start stopped playback")
    func cancelledRequests() async throws {
        try await fixture { dir in
            let old = try write(dir.appendingPathComponent("Old_Loop_120BPM.wav"), rate: 48000, frames: 192005, smooth: true)
            let new = try write(dir.appendingPathComponent("New.wav"), rate: 48000, frames: 44105)
            let engine = AudioPreviewEngine(manualSampleRate: 48000)
            defer { engine.stopPlayback() }
            engine.volume = 1
            engine.tempoConfig = .init(isEnabled: true, targetBPM: 128)
            for _ in 0..<24 {
                engine.preview(entry: old, autoPlay: true)
                engine.seek(normalizedProgress: 0.86)
                engine.stopPlayback()
            }
            engine.preview(entry: new, autoPlay: true)
            try await waitFor { engine.isPlaying && engine.cachedPCMCount > 0 }
            try compareWholeOutput(engine, try reference(new.url, rate: 48000), at: 48000)
            for _ in 0..<24 {
                engine.preview(entry: new, autoPlay: true)
                engine.stopPlayback()
            }
            try await Task.sleep(for: .milliseconds(40))
            #expect(!engine.isPlaying)
            let pcm = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!, frameCapacity: 1024)!
            // No stale voice may become audible. A voice that started before Stop but before our
            // first output block has no render-thread history/tail and must be superseded as well.
            try render(engine, pcm, 1024)
            #expect(UnsafeBufferPointer(start: pcm.floatChannelData![0], count: 1024).allSatisfy { $0 == 0 })
        }
    }
}
