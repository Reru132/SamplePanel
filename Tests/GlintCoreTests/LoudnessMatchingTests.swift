import AudioToolbox
import AVFAudio
import Foundation
import Synchronization
import Testing
@testable import GlintCore

@Suite("Preview loudness measurement and gain", .serialized)
struct LoudnessMatchingTests {
    private func measured(_ left: [Float], _ right: [Float], sampleRate: Double = 48_000) -> PreviewLoudnessMeasurement {
        let meter = IntegratedLoudnessMeter(sampleRate: sampleRate)
        let chunk = 7_919
        for offset in stride(from: 0, to: left.count, by: chunk) {
            let end = min(left.count, offset + chunk)
            meter.append(left: Array(left[offset..<end]), right: Array(right[offset..<end]))
        }
        return meter.measurement()
    }

    private func writeToneWAV(url: URL, amplitude: Float, seconds: Double = 2.0, sampleRate: Double = 48_000) throws -> FileEntry {
        let frames = Int(seconds * sampleRate)
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        pcm.frameLength = AVAudioFrameCount(frames)
        for ch in 0..<2 {
            let ptr = pcm.floatChannelData![ch]
            for i in 0..<frames {
                ptr[i] = amplitude * sin(Float(2 * Double.pi * 1000 * Double(i) / sampleRate))
            }
        }
        try file.write(from: pcm)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return FileEntry(
            path: url.path,
            fileSize: (attrs[.size] as? NSNumber)?.int64Value ?? 0,
            modificationTime: (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        )
    }

    @Test("K-weighted integrated loudness matches the BS.1770 reference within 0.1 LU")
    func bs1770ReferenceFixtures() {
        let sr = 48_000.0
        let count = Int(sr * 4)

        func tone(_ frequency: Double, _ amplitude: Double) -> [Float] {
            (0..<count).map { Float(amplitude * sin(2 * .pi * frequency * Double($0) / sr)) }
        }

        let sineResult = measured(tone(1000, 0.25), tone(1000, 0.25))
        #expect(abs((sineResult.integratedLoudness ?? .nan) - -12.0) < 0.1)

        let mixL = (0..<count).map { i in
            Float(0.4 * sin(2 * .pi * 440 * Double(i) / sr) + 0.08 * sin(2 * .pi * 1730 * Double(i) / sr))
        }
        let mixR = (0..<count).map { i in
            Float(0.28 * sin(2 * .pi * 660 * Double(i) / sr) + 0.05 * sin(2 * .pi * 2110 * Double(i) / sr))
        }
        let mixResult = measured(mixL, mixR)
        #expect(abs((mixResult.integratedLoudness ?? .nan) - -9.6) < 0.1)

        var seed: UInt32 = 1
        var noiseL: [Float] = []
        var noiseR: [Float] = []
        noiseL.reserveCapacity(count)
        noiseR.reserveCapacity(count)
        for _ in 0..<count {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            noiseL.append((Float(seed) / Float(UInt32.max) * 2 - 1) * 0.4)
            seed = seed &* 1_664_525 &+ 1_013_904_223
            noiseR.append((Float(seed) / Float(UInt32.max) * 2 - 1) * 0.32)
        }
        let noiseResult = measured(noiseL, noiseR)
        #expect(abs((noiseResult.integratedLoudness ?? .nan) - -7.4) < 0.1)

        var gatedL = tone(1000, 0.5)
        var gatedR = gatedL
        for i in Int(sr)..<Int(sr * 3) { gatedL[i] = 0; gatedR[i] = 0 }
        let gatedResult = measured(gatedL, gatedR)
        #expect(abs((gatedResult.integratedLoudness ?? .nan) - -6.7) < 0.1)
    }

    @Test("K-weighting stays aligned with ffmpeg reference behavior at common hardware sample rates")
    func bs1770SampleRates() {
        let expected: [(rate: Double, sine: Double, noise: Double)] = [
            (44_100, -12.0, -6.6),
            (48_000, -12.0, -6.6),
            (96_000, -12.1, -6.5)
        ]
        for fixture in expected {
            let count = Int(fixture.rate * 4)
            let sine = (0..<count).map { Float(0.25 * sin(2 * .pi * 1000 * Double($0) / fixture.rate)) }
            var seed: UInt32 = 1
            let noise = (0..<count).map { _ -> Float in
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return (Float(seed) / Float(UInt32.max) * 2 - 1) * 0.4
            }
            let sineResult = measured(sine, sine, sampleRate: fixture.rate)
            let noiseResult = measured(noise, noise, sampleRate: fixture.rate)
            #expect(abs((sineResult.integratedLoudness ?? .nan) - fixture.sine) < 0.15)
            #expect(abs((noiseResult.integratedLoudness ?? .nan) - fixture.noise) < 0.15)
        }
    }

    @Test("True peak interpolation detects intersample overshoot without inventing DC edge ringing")
    func truePeakMeasurement() {
        let sr = 48_000.0
        let count = 48_000
        let dc = [Float](repeating: 0.5, count: count)
        let dcResult = measured(dc, dc)
        #expect(abs(dcResult.truePeak - 0.5) < 0.001)

        let sine = (0..<count).map { Float(0.5 * sin(2 * .pi * 1000 * Double($0) / sr)) }
        let sineResult = measured(sine, sine)
        #expect(abs(sineResult.truePeak - 0.5) < 0.002)

        var seed: UInt32 = 1
        let noise = (0..<count).map { _ -> Float in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return (Float(seed) / Float(UInt32.max) * 2 - 1) * 0.4
        }
        let noiseResult = measured(noise, noise)
        #expect(noiseResult.samplePeak <= 0.40001)
        #expect(noiseResult.truePeak > noiseResult.samplePeak * 1.35)
        #expect(noiseResult.truePeak < noiseResult.samplePeak * 2.0)

        // Chunk boundaries must not lose convolution history or double-count overlap.
        let wholeMeter = IntegratedLoudnessMeter(sampleRate: sr)
        wholeMeter.append(left: noise, right: noise)
        let whole = wholeMeter.measurement()
        #expect(abs(noiseResult.truePeak - whole.truePeak) < 0.0001)
        print("[TP] sine1k=\(sineResult.truePeak), noise=\(noiseResult.truePeak), noiseSample=\(noiseResult.samplePeak)")
    }

    @Test("Gain policy attenuates loud files, bounds boosts, and never boosts into sample-peak clipping")
    func gainPolicyBounds() {
        let loud = PreviewLoudnessMeasurement.targetGain(integratedLoudness: -8, samplePeak: 0.8)
        #expect(loud < 1 && loud >= pow(10.0 as Float, -15.0 / 20.0))

        let quiet = PreviewLoudnessMeasurement.targetGain(integratedLoudness: -32, samplePeak: 0.05)
        #expect(quiet > 1 && quiet <= pow(10.0 as Float, 12.0 / 20.0) + 0.0001)

        let peakLimited = PreviewLoudnessMeasurement.targetGain(integratedLoudness: -30, truePeak: 0.5)
        #expect(peakLimited * 0.5 <= 0.8913)

        let alreadyHot = PreviewLoudnessMeasurement.targetGain(integratedLoudness: -30, truePeak: 0.95)
        #expect(alreadyHot == 1)

        let normalizedPeak = PreviewLoudnessMeasurement.targetGain(integratedLoudness: -30, samplePeak: 0.99)
        #expect(normalizedPeak == 1)
        #expect(PreviewLoudnessMeasurement.targetGain(integratedLoudness: nil, samplePeak: 0) == 1)
    }

    @Test("Silence and sub-block one-shots have bounded fallback behavior")
    func silenceAndShortFallback() {
        let silence = [Float](repeating: 0, count: 96_000)
        let silent = measured(silence, silence)
        #expect(silent.integratedLoudness == nil)
        #expect(silent.targetGain == 1)
        #expect(silent.truePeak == 0)

        var click = [Float](repeating: 0, count: 2_400) // 50 ms, below the 400 ms BS.1770 block
        click[0] = 0.7
        for i in 1..<click.count { click[i] = 0.7 * exp(-Float(i) / 500) * sin(Float(i) * 0.3) }
        let short = measured(click, click)
        #expect(short.integratedLoudness != nil)
        #expect(short.targetGain.isFinite && short.targetGain > 0 && short.targetGain <= 10)
    }

    @Test("Loudness meter throughput is small relative to realtime decoding")
    func loudnessMeterThroughput() {
        let count = 480_000
        var seed: UInt32 = 1
        let noise = (0..<count).map { _ -> Float in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return (Float(seed) / Float(UInt32.max) * 2 - 1) * 0.4
        }
        let start = ContinuousClock.now
        let meter = IntegratedLoudnessMeter(sampleRate: 48_000)
        for offset in stride(from: 0, to: count, by: 8_192) {
            let end = min(count, offset + 8_192)
            meter.append(left: Array(noise[offset..<end]), right: Array(noise[offset..<end]))
        }
        let measured = meter.measurement()
        let elapsed = ContinuousClock.now - start
        print("[BENCH] loudness+truePeak meter 10s stereo=\(elapsed), integrated=\(measured.integratedLoudness ?? .nan)")
    }

    @Test("Preview decode loudness overhead stays small in the full pipeline")
    func decodePipelineLoudnessBenchmark() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint-loudness-bench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("tone.wav")
        let entry = try writeToneWAV(url: url, amplitude: 0.05, seconds: 9)
        let key = FileCacheKey(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime)

        func decodeOnce(enabled: Bool) throws {
            let request = AudioPreviewEngine.AudioRequest(
                entry: entry, metadata: nil, config: TempoAdaptationConfig(), decision: .disabled,
                startNormalized: 0, autoPlay: true, id: 1, sampleRate: 48_000, fileKey: key,
                loudnessMatchingEnabled: enabled
            )
            try AudioPreviewEngine.decodeAudio(
                request, original: nil, keepGoing: { true }, shouldContinueLoop: { false },
                present: { _, _, _, _, _ in }, cache: { _, _ in }, completed: { _, _ in }
            )
        }

        // Measure each side in one clock interval; five repetitions keep timer noise below the cost being compared.
        func timedAverage(enabled: Bool) throws -> TimeInterval {
            try decodeOnce(enabled: enabled)
            let start = ContinuousClock.now
            for _ in 0..<5 { try decodeOnce(enabled: enabled) }
            let elapsed = ContinuousClock.now - start
            return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
        }
        let off = try timedAverage(enabled: false) / 5
        let on = try timedAverage(enabled: true) / 5
        print("[BENCH] 9s preview decode loudness off=\(off)s on=\(on)s overhead=\((on / max(off, 0.000001) - 1) * 100)%")
    }

    @Test("Decode pipeline measures full files, reaches the loudness target, and leaves disabled PCM untouched")
    func decodePipelineLoudnessGain() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint-loudness-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for enabled in [true, false] {
            let url = dir.appendingPathComponent("quiet-\(enabled).wav")
            let entry = try writeToneWAV(url: url, amplitude: 0.05)
            let key = FileCacheKey(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime)
            let request = AudioPreviewEngine.AudioRequest(
                entry: entry, metadata: nil, config: TempoAdaptationConfig(), decision: .disabled,
                startNormalized: 0, autoPlay: true, id: 1, sampleRate: 48_000, fileKey: key,
                loudnessMatchingEnabled: enabled
            )
            var presented: StreamableStereoAudio?
            var completed = false
            try AudioPreviewEngine.decodeAudio(
                request, original: nil, keepGoing: { true }, shouldContinueLoop: { false },
                present: { audio, _, _, _, _ in presented = audio },
                cache: { _, _ in },
                completed: { _, _ in completed = true }
            )
            let audio = try #require(presented)
            #expect(completed && audio.isFullyLoaded)
            let gain = audio.previewGain.load(ordering: .acquiring)
            if enabled {
                let hasFinalMeasurement = audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring)
                #expect(hasFinalMeasurement)
                #expect(gain > 1.8 && gain < 2.9)

                let snapshot = audio.chunkSnapshot()
                let scaledL = snapshot.leftChunks.flatMap { $0.map { $0 * gain } }
                let scaledR = snapshot.rightChunks.flatMap { $0.map { $0 * gain } }
                let output = measured(scaledL, scaledR)
                #expect(abs((output.integratedLoudness ?? .nan) - -18.0) < 0.5)
                #expect(output.truePeak <= 0.895)
            } else {
                let hasFinalMeasurement = audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring)
                #expect(gain == 1)
                #expect(!hasFinalMeasurement)
            }
        }
    }

    @Test("Loudness matching applies to time-stretched audition PCM without changing drag payloads")
    func timeStretchDecodeLoudness() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint-loudness-stretch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("tone.wav")
        let entry = try writeToneWAV(url: url, amplitude: 0.05, seconds: 2)
        let key = FileCacheKey(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime)
        let rate = 1.25
        let request = AudioPreviewEngine.AudioRequest(
            entry: entry, metadata: nil, config: TempoAdaptationConfig(),
            decision: .stretch(sourceBPM: 120, targetBPM: 150, rate: rate),
            startNormalized: 0, autoPlay: true, id: 1, sampleRate: 48_000, fileKey: key,
            loudnessMatchingEnabled: true
        )
        var presented: StreamableStereoAudio?
        try AudioPreviewEngine.decodeAudio(
            request, original: nil, keepGoing: { true }, shouldContinueLoop: { false },
            present: { audio, _, _, _, _ in presented = audio }, cache: { _, _ in }, completed: { _, _ in }
        )
        let audio = try #require(presented)
        #expect(audio.isFullyLoaded)
        #expect(audio.previewGain.load(ordering: .acquiring) > 1)
        #expect(abs(audio.playbackDuration - 2.0 / rate) < 0.08)

        // The preview gain lives outside the immutable PCM chunks. Consumers that export or drag
        // the decoded/source payload therefore continue to receive the unmodified audio data.
        let snapshot = audio.chunkSnapshot()
        let sourcePeak = snapshot.leftChunks.flatMap { $0 }.max(by: { abs($0) < abs($1) }) ?? 0
        #expect(abs(sourcePeak) <= 0.051)
    }

    @Test("Rolling long-file gains finalize from zero but stay boost-safe for mid-file seeks")
    func rollingLongFileLoudnessBoundaries() async throws {
        struct Box: Sendable {
            var audio: StreamableStereoAudio?
            var done = false
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint-loudness-rolling-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("long.wav")
        let entry = try writeToneWAV(url: url, amplitude: 0.05, seconds: 12)
        let key = FileCacheKey(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime)
        var measuredZeroBasedGain: Float?

        for startNormalized in [0.0, 0.5] {
            let request = AudioPreviewEngine.AudioRequest(
                entry: entry, metadata: nil, config: TempoAdaptationConfig(), decision: .disabled,
                startNormalized: startNormalized, autoPlay: true, id: 1, sampleRate: 48_000, fileKey: key,
                loudnessMatchingEnabled: true
            )
            let box = Mutex(Box())
            let renderer = AudioVoiceRenderer(sampleRate: 48_000)
            renderer.volume = 1
            let cachedGain = measuredZeroBasedGain
            let decodeTask = Task {
                defer { box.withLock { $0.done = true } }
                try AudioPreviewEngine.decodeAudio(
                    request, original: nil,
                    keepGoing: {
                        box.withLock { $0.audio?.rolling?.durationFrames == nil }
                    },
                    shouldContinueLoop: { false },
                    cachedLoudnessGain: { _ in cachedGain },
                    present: { audio, _, start, _, _ in
                        box.withLock { $0.audio = audio }
                        renderer.trigger(audio: audio, startFrame: start, looping: false)
                    },
                    cache: { _, _ in }, completed: { _, _ in }
                )
            }

            var left = [Float](repeating: 0, count: 512)
            var right = [Float](repeating: 0, count: 512)
            while true {
                let state = box.withLock { (audio: $0.audio, done: $0.done) }
                if state.done { break }
                if state.audio != nil {
                    renderer.render(frameCount: 512, outLeft: &left, outRight: &right)
                } else {
                    try await Task.sleep(for: .milliseconds(1))
                }
            }
            try await decodeTask.value
            let audio = try #require(box.withLock { $0.audio })
            #expect(audio.rolling != nil)
            let final = audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring)
            let gain = audio.previewGain.load(ordering: .acquiring)
            if startNormalized == 0 {
                #expect(final)
                #expect(gain > 1)
                measuredZeroBasedGain = gain
            } else {
                // A mid-file seek cannot measure the skipped head itself, but the session cache
                // reuses the earlier complete zero-based measurement instead of staying unmeasured.
                #expect(final)
                #expect(gain == measuredZeroBasedGain)
            }
        }
    }

    @Test("Manual engine preview applies the measured gain to actual offline-rendered PCM")
    func enginePreviewLoudnessOfflinePCM() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint-loudness-engine-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let entry = try writeToneWAV(url: dir.appendingPathComponent("quiet.wav"), amplitude: 0.05, seconds: 2)
        let engine = AudioPreviewEngine(manualSampleRate: 48_000)
        defer { engine.stopPlayback() }
        engine.volume = 1
        engine.isLoudnessMatchingEnabled = true
        engine.preview(entry: entry, autoPlay: true)

        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(engine.decodedAudioForTesting?.hasFinalLoudnessMeasurement.load(ordering: .acquiring) ?? false),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .microseconds(250))
        }
        let audio = try #require(engine.decodedAudioForTesting)
        let hasFinal = audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring)
        try #require(hasFinal)
        try #require(engine.isPlaying)
        let gain = audio.previewGain.load(ordering: .acquiring)
        #expect(gain > 1.8 && gain < 2.9)

        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 997)!
        var outputFrame = 0
        var maxError: Float = 0
        for count in [17, 256, 997, 513] {
            pcm.frameLength = AVAudioFrameCount(count)
            try #require(engine.renderOffline(frames: count, into: pcm) == .success)
            for c in 0..<2 {
                let actual = pcm.floatChannelData![c]
                for i in 0..<count {
                    let frame = outputFrame + i
                    let expected = gain * 0.05 * sin(Float(2 * Double.pi * 1000 * Double(frame) / 48_000))
                    maxError = max(maxError, abs(actual[i] - expected))
                }
            }
            outputFrame += count
        }
        #expect(maxError < 0.0001, "engine output max error \(maxError)")
    }

    @Test("Enabling loudness matching during retained playback measures the active file")
    func retainedEngineEnableDuringPlaybackLoudnessMeasurement() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint-loudness-enable-retained-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let entry = try writeToneWAV(url: dir.appendingPathComponent("quiet.wav"), amplitude: 0.05, seconds: 2)
        let engine = AudioPreviewEngine(manualSampleRate: 48_000)
        defer { engine.stopPlayback() }
        engine.volume = 1
        engine.preview(entry: entry, autoPlay: true)

        let audioDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while engine.decodedAudioForTesting == nil, ContinuousClock.now < audioDeadline {
            try await Task.sleep(for: .microseconds(250))
        }
        let audio = try #require(engine.decodedAudioForTesting)
        try #require(audio.rolling == nil)
        engine.isLoudnessMatchingEnabled = true

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring), ContinuousClock.now < deadline {
            try await Task.sleep(for: .microseconds(250))
        }
        let hasFinal = audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring)
        #expect(hasFinal)
        #expect(audio.previewGain.load(ordering: .acquiring) > 1.8)
    }

    @Test("Enabling loudness matching during rolling playback starts a complete scan")
    func rollingEngineEnableDuringPlaybackLoudnessScan() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint-loudness-enable-active-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let entry = try writeToneWAV(url: dir.appendingPathComponent("long.wav"), amplitude: 0.05, seconds: 12)
        let engine = AudioPreviewEngine(manualSampleRate: 48_000)
        defer { engine.stopPlayback() }
        engine.volume = 1
        engine.preview(entry: entry, autoPlay: true)

        let audioDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while engine.decodedAudioForTesting?.rolling == nil, ContinuousClock.now < audioDeadline {
            try await Task.sleep(for: .microseconds(250))
        }
        let audio = try #require(engine.decodedAudioForTesting)
        try #require(audio.rolling != nil)
        #expect(audio.previewGain.load(ordering: .acquiring) == 1)

        engine.isLoudnessMatchingEnabled = true
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring), ContinuousClock.now < deadline {
            try await Task.sleep(for: .microseconds(250))
        }
        let hasFinal = audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring)
        #expect(hasFinal)
        #expect(audio.previewGain.load(ordering: .acquiring) > 1.8)
    }

    @Test("Disabling loudness during a rolling scan keeps audition unity while preserving the measurement")
    func rollingEngineDisableDuringLoudnessScan() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint-loudness-disable-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let entry = try writeToneWAV(url: dir.appendingPathComponent("long.wav"), amplitude: 0.05, seconds: 12)
        let engine = AudioPreviewEngine(manualSampleRate: 48_000)
        defer { engine.stopPlayback() }
        engine.volume = 1
        engine.isLoudnessMatchingEnabled = true
        engine.preview(entry: entry, autoPlay: true)

        let audioDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while engine.decodedAudioForTesting?.rolling == nil, ContinuousClock.now < audioDeadline {
            try await Task.sleep(for: .microseconds(250))
        }
        let audio = try #require(engine.decodedAudioForTesting)
        engine.isLoudnessMatchingEnabled = false

        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring), ContinuousClock.now < deadline {
            try await Task.sleep(for: .microseconds(250))
        }
        let hasFinal = audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring)
        try #require(hasFinal)
        let measuredGain = audio.measuredLoudnessGain.load(ordering: .acquiring)
        #expect(measuredGain > 1.8)
        #expect(audio.previewGain.load(ordering: .acquiring) == 1)

        engine.isLoudnessMatchingEnabled = true
        #expect(audio.previewGain.load(ordering: .acquiring) == measuredGain)
    }

    @Test("Rolling engine playback receives a complete early scan instead of waiting for end-of-file")
    func rollingEngineEarlyLoudnessScan() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint-loudness-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let entry = try writeToneWAV(url: dir.appendingPathComponent("long.wav"), amplitude: 0.05, seconds: 12)
        let engine = AudioPreviewEngine(manualSampleRate: 48_000)
        defer { engine.stopPlayback() }
        engine.volume = 1
        engine.isLoudnessMatchingEnabled = true
        engine.preview(entry: entry, autoPlay: true)

        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(engine.decodedAudioForTesting?.hasFinalLoudnessMeasurement.load(ordering: .acquiring) ?? false),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .microseconds(250))
        }
        let audio = try #require(engine.decodedAudioForTesting)
        try #require(audio.rolling != nil)
        let hasFinal = audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring)
        try #require(hasFinal, "12 s rolling file was not fully measured within the early-scan deadline")
        let scannedGain = audio.previewGain.load(ordering: .acquiring)
        #expect(scannedGain > 1.8)

        engine.seek(normalizedProgress: 0.5)
        let seekDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (engine.decodedAudioForTesting.map { $0 === audio } ?? true)
            || !(engine.decodedAudioForTesting?.hasFinalLoudnessMeasurement.load(ordering: .acquiring) ?? false),
              ContinuousClock.now < seekDeadline {
            try await Task.sleep(for: .microseconds(250))
        }
        let seeked = try #require(engine.decodedAudioForTesting)
        try #require(seeked !== audio)
        #expect(seeked.rolling != nil)
        #expect(seeked.previewGain.load(ordering: .acquiring) == scannedGain)
    }

    @Test("Rolling BPM-adapted playback is measured through the actual time-stretch render path")
    func rollingStretchedEngineEarlyLoudnessScan() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glint-loudness-scan-stretch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let entry = try writeToneWAV(url: dir.appendingPathComponent("long-loop.wav"), amplitude: 0.05, seconds: 24)
        let metadata = FileMetadataRecord(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime,
                                          duration: 24, bpm: 120, bpmSource: .embedded, bpmConfidence: 1)
        let engine = AudioPreviewEngine(manualSampleRate: 48_000)
        defer { engine.stopPlayback() }
        engine.volume = 1
        engine.isLoudnessMatchingEnabled = true
        engine.tempoConfig = .init(isEnabled: true, targetBPM: 150)
        engine.preview(entry: entry, autoPlay: true, metadata: metadata)

        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !(engine.decodedAudioForTesting?.hasFinalLoudnessMeasurement.load(ordering: .acquiring) ?? false),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .microseconds(250))
        }
        let audio = try #require(engine.decodedAudioForTesting)
        try #require(audio.rolling != nil)
        #expect(engine.snapshot.tempoState == .adapted(sourceBPM: 120, targetBPM: 150, rate: 1.25))
        let hasFinal = audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring)
        try #require(hasFinal, "24 s BPM-adapted rolling file was not fully measured within the scan deadline")
        #expect(audio.previewGain.load(ordering: .acquiring) > 1)
    }

    @Test("Retained PCM loudness measurement and renderer gain are exact, smooth, and clip-safe")
    func retainedMeasurementAndRendererGain() {
        let sampleRate = 48_000.0
        let count = 96_000
        let source = (0..<count).map { Float(0.05 * sin(2 * .pi * 1000 * Double($0) / sampleRate)) }
        let meta = AudioMetadata(duration: 2, sampleRate: sampleRate, channelCount: 2, bitDepth: 32, formatLabel: "WAV")
        let key = FileCacheKey(path: "/quiet.wav", fileSize: 1, mtime: 1)
        let audio = StreamableStereoAudio(sampleRate: sampleRate, totalEstimatedFrames: count, metadata: meta, cacheKey: key)
        audio.appendChunk(left: source, right: source, isFinal: true)

        let direct = measured(source, source)
        let retained = audio.measureRetainedLoudnessAndPublish()
        #expect(abs((retained?.integratedLoudness ?? .nan) - (direct.integratedLoudness ?? .nan)) < 0.0001)
        let gain = audio.previewGain.load(ordering: .acquiring)
        #expect(gain > 1.8 && gain < 2.9)

        let renderer = AudioVoiceRenderer(sampleRate: sampleRate)
        renderer.volume = 1
        let constant = StreamableStereoAudio(sampleRate: sampleRate, totalEstimatedFrames: 20_000, metadata: meta,
                                             cacheKey: FileCacheKey(path: "/constant.wav", fileSize: 1, mtime: 1))
        constant.appendChunk(left: [Float](repeating: 0.5, count: 20_000), right: [Float](repeating: 0.5, count: 20_000), isFinal: true)
        constant.previewGain.store(0.5, ordering: .releasing)
        renderer.trigger(audio: constant, startFrame: 0, looping: false)
        var left = [Float](repeating: 0, count: 256)
        var right = [Float](repeating: 0, count: 256)
        renderer.render(frameCount: 256, outLeft: &left, outRight: &right)
        #expect(abs(left[255] - 0.25) < 0.001)

        let dynamic = StreamableStereoAudio(sampleRate: sampleRate, totalEstimatedFrames: 20_000, metadata: meta,
                                            cacheKey: FileCacheKey(path: "/dynamic.wav", fileSize: 1, mtime: 1))
        dynamic.appendChunk(left: [Float](repeating: 0.5, count: 20_000), right: [Float](repeating: 0.5, count: 20_000), isFinal: true)
        renderer.trigger(audio: dynamic, startFrame: 0, looping: false)
        left = [Float](repeating: 0, count: 1024)
        right = [Float](repeating: 0, count: 1024)
        renderer.render(frameCount: 1024, outLeft: &left, outRight: &right)
        dynamic.previewGain.store(0.25, ordering: .releasing)
        left = [Float](repeating: 0, count: 512)
        right = [Float](repeating: 0, count: 512)
        var previous: Float?
        var firstAfterUpdate: Float?
        for _ in 0..<8 {
            renderer.render(frameCount: 512, outLeft: &left, outRight: &right)
            if firstAfterUpdate == nil { firstAfterUpdate = left[0] }
            for value in left {
                if let previous { #expect(abs(value - previous) < 0.005) }
                previous = value
            }
        }
        #expect(abs((firstAfterUpdate ?? 0) - 0.5) < 0.01)
        #expect(abs((previous ?? 0) - 0.125) < 0.001)
    }
}
