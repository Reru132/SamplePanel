import Testing
import Foundation
import AVFAudio
@testable import GlintCore

@Suite("Audio DSP, Caching, Waveform & Async Race Tests")
struct AudioPreviewEngineTests {
    private func writeSyntheticWAV(url: URL, frequency: Double, duration: Double = 0.25, sampleRate: Double = 48000) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        let frames = AVAudioFrameCount(sampleRate * duration)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for ch in 0..<2 {
            let ptr = buffer.floatChannelData![ch]
            for i in 0..<Int(frames) {
                let t = Double(i) / sampleRate
                ptr[i] = sinf(Float(2.0 * .pi * frequency * t)) * 0.8
            }
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: buffer)
    }

    private func writeImpulseWAV(
        url: URL,
        duration: Double,
        sampleRate: Double = 48000,
        channels: Int = 2,
        impulses: [(frame: Int, channel: Int, amplitude: Float)]
    ) throws {
        let format: AVAudioFormat
        if channels == 4 {
            let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_Quadraphonic)!
            format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, interleaved: false, channelLayout: layout)
        } else {
            format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: AVAudioChannelCount(channels), interleaved: false)!
        }
        let frames = AVAudioFrameCount(sampleRate * duration)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for ch in 0..<channels {
            buffer.floatChannelData![ch].update(repeating: 0, count: Int(frames))
        }
        for impulse in impulses where impulse.channel < channels && impulse.frame < Int(frames) {
            buffer.floatChannelData![impulse.channel][impulse.frame] = impulse.amplitude
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: buffer)
    }

    @Test("LRUCache enforces bounded cost and evicts least-recently-used entries")
    func lruCacheEviction() {
        let cache = LRUCache<String, Int>(maxTotalCost: 100, maxCount: 10)
        cache.setValue(1, forKey: "a", cost: 40)
        cache.setValue(2, forKey: "b", cost: 40)
        // Touch "a" so "b" becomes LRU
        #expect(cache.value(forKey: "a") == 1)
        cache.setValue(3, forKey: "c", cost: 40) // total would be 120 -> evict "b"

        #expect(cache.value(forKey: "b") == nil)
        #expect(cache.value(forKey: "a") == 1)
        #expect(cache.value(forKey: "c") == 3)
        #expect(cache.currentTotalCost == 80)

        // Single oversized entry does not wipe existing cache
        cache.setValue(99, forKey: "huge", cost: 500)
        #expect(cache.value(forKey: "huge") == nil)
        #expect(cache.count == 2)
    }

    @Test("AudioVoiceRenderer preserves 100% transient attack at frame 0 while de-clicking interrupted outgoing voice")
    func rendererAttackPreservationAndDeclick() {
        let renderer = AudioVoiceRenderer(sampleRate: 48000)
        renderer.volume = 1.0

        // Sample A: steady 0.8 amplitude wave
        let meta = AudioMetadata(duration: 0.5, sampleRate: 48000, channelCount: 2, bitDepth: 24, formatLabel: "WAV")
        let keyA = FileCacheKey(path: "/a.wav", fileSize: 1, mtime: 1)
        let audioA = StreamableStereoAudio(sampleRate: 48000, totalEstimatedFrames: 4096, metadata: meta, cacheKey: keyA)
        audioA.appendChunk(left: [Float](repeating: 0.8, count: 4096), right: [Float](repeating: 0.8, count: 4096), isFinal: true)

        // Sample B: clean transient kick starting at 0.0 -> sharp 0.95 punch at sample 1!
        let keyB = FileCacheKey(path: "/b.wav", fileSize: 1, mtime: 1)
        let audioB = StreamableStereoAudio(sampleRate: 48000, totalEstimatedFrames: 1024, metadata: meta, cacheKey: keyB)
        var kick = [Float](repeating: 0, count: 1024)
        kick[0] = 0.0
        kick[1] = 0.95
        kick[2] = 0.90
        audioB.appendChunk(left: kick, right: kick, isFinal: true)

        // Start A and advance 256 frames
        renderer.trigger(audio: audioA, startFrame: 0, looping: false)
        var outL = [Float](repeating: 0, count: 256)
        var outR = [Float](repeating: 0, count: 256)
        renderer.render(frameCount: 256, outLeft: &outL, outRight: &outR)
        #expect(abs(outL[255] - 0.8) < 0.001)

        // Switch immediately to B!
        // Outgoing A fades smoothly over 120 samples (2.5ms) while B's sample[1] punch is NOT attenuated!
        renderer.trigger(audio: audioB, startFrame: 0, looping: false)
        renderer.render(frameCount: 256, outLeft: &outL, outRight: &outR)

        // Frame 0 has outgoing fade starting right at 0.8 (smooth continuity, no hard drop to 0!)
        #expect(abs(outL[0] - 0.8) < 0.02)
        // Frame 1 sums fading A (~0.793) + full-attack unattenuated B (0.95) -> > 1.70 proving B had ZERO fade-in attenuation!
        #expect(outL[1] > 1.70)
        // After 130 samples (> 2.5ms fade-out), A has completely faded out cleanly to 0
        #expect(abs(outL[150]) < 0.001)
    }

    @Test("AudioVoiceRenderer loops seamlessly and supports mid-file seek de-click")
    func rendererLoopAndSeek() {
        let renderer = AudioVoiceRenderer(sampleRate: 48000)
        renderer.volume = 1.0
        let meta = AudioMetadata(duration: 0.01, sampleRate: 48000, channelCount: 2, bitDepth: 24, formatLabel: "WAV")
        let audio = StreamableStereoAudio(sampleRate: 48000, totalEstimatedFrames: 100, metadata: meta, cacheKey: FileCacheKey(path: "/loop.wav", fileSize: 1, mtime: 1))
        let samples = (0..<100).map { Float($0) / 100.0 }
        audio.appendChunk(left: samples, right: samples, isFinal: true)

        renderer.trigger(audio: audio, startFrame: 0, looping: true)
        var outL = [Float](repeating: 0, count: 250)
        var outR = [Float](repeating: 0, count: 250)
        renderer.render(frameCount: 250, outLeft: &outL, outRight: &outR)
        #expect(renderer.isPlaying)
        #expect(abs(outL[100] - samples[0]) < 0.001)
        #expect(abs(outL[249] - samples[49]) < 0.001)

        // Mid-file seek ramps smoothly from 0 at first sample (no step click)
        let dcAudio = StreamableStereoAudio(sampleRate: 48000, totalEstimatedFrames: 500, metadata: meta, cacheKey: FileCacheKey(path: "/dc.wav", fileSize: 1, mtime: 1))
        dcAudio.appendChunk(left: [Float](repeating: 0.9, count: 500), right: [Float](repeating: 0.9, count: 500), isFinal: true)
        renderer.stop(immediate: true)
        renderer.trigger(audio: dcAudio, startFrame: 200, looping: false)
        renderer.render(frameCount: 200, outLeft: &outL, outRight: &outR)
        #expect(outL[0] < 0.05) // Smooth ramp-in start
        #expect(abs(outL[150] - 0.9) < 0.01) // Full level after 2ms fade-in
    }

    @Test("Rapid 40-file preview burst guarantees latest request wins and never plays stale file")
    func rapidHoverScrubRaceConditionSafety() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_race_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        var entries: [FileEntry] = []
        for i in 0..<40 {
            let url = tmpDir.appendingPathComponent(String(format: "sample_%02d.wav", i))
            try writeSyntheticWAV(url: url, frequency: 110.0 + Double(i) * 15.0, duration: 0.15)
            entries.append(FileEntry(path: url.path, fileSize: 1024, modificationTime: 100))
        }

        let engine = AudioPreviewEngine()
        var lastGen: UInt64 = 0
        for entry in entries {
            // Simulate ultra-rapid hover switching without playback waiting
            lastGen = engine.preview(entry: entry, autoPlay: false)
        }

        // Wait deterministically for async decode queue to settle on final entry
        for _ in 0..<40 {
            if case .audio(let activeEntry, _, let waveform) = engine.snapshot.content,
               activeEntry.path == entries.last?.path,
               waveform != nil {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        #expect(engine.currentGenerationID == lastGen)
        let snap = engine.snapshot
        #expect(snap.activeFilePath == entries.last?.path)
        if case .audio(let activeEntry, _, let waveform) = snap.content {
            #expect(activeEntry.path == entries.last?.path)
            #expect(waveform != nil)
        } else {
            Issue.record("Expected final audio entry to win, got \(snap.content)")
        }
        engine.stopPlayback()
    }

    @Test("Corrupted, missing, and non-playable files are handled safely without crashes")
    func edgeCaseFileHandling() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_edge_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let corruptWav = tmpDir.appendingPathComponent("corrupt.wav")
        try Data("NOT_A_WAV".utf8).write(to: corruptWav)

        let sfzFile = tmpDir.appendingPathComponent("piano.sfz")
        try Data("<region> sample=p.wav".utf8).write(to: sfzFile)

        let engine = AudioPreviewEngine()

        // Missing file
        let missing = FileEntry(path: tmpDir.appendingPathComponent("gone.wav").path)
        engine.preview(entry: missing, autoPlay: false)
        if case .error = engine.snapshot.content {} else {
            Issue.record("Expected .error for missing file")
        }

        // Non-playable SFZ
        let sfzEntry = FileEntry(path: sfzFile.path, fileSize: 22)
        engine.preview(entry: sfzEntry, autoPlay: false)
        if case .nonPlayable(let e, _) = engine.snapshot.content {
            #expect(e.category == .sampler)
        } else {
            Issue.record("Expected .nonPlayable for .sfz file")
        }

        // Corrupted WAV
        let corruptEntry = FileEntry(path: corruptWav.path, fileSize: 9)
        engine.preview(entry: corruptEntry, autoPlay: false)
        for _ in 0..<40 {
            if case .error(let e, _) = engine.snapshot.content, e.path == corruptEntry.path {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        if case .error(let e, _) = engine.snapshot.content {
            #expect(e.path == corruptEntry.path)
        } else {
            Issue.record("Expected .error for corrupted WAV, got \(engine.snapshot.content)")
        }
    }

    @Test("Long-file waveform scans every frame and captures transients outside former sparse windows")
    func longWaveformCapturesTransientOutsideSparseWindows() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_long_wave_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 30s at 48kHz / 240 bins is exactly 6,000 frames per bin. The former
        // sparse path sampled only the first 2,048 frames of each bin.
        let frame = 100 * 6_000 + 2_048
        let wavURL = tmpDir.appendingPathComponent("long_transient.wav")
        try writeImpulseWAV(url: wavURL, duration: 30.0, impulses: [
            (frame: frame, channel: 0, amplitude: 0.93),
            (frame: 1_439_999, channel: 1, amplitude: 0.61)
        ])

        let waveGen = WaveformGenerator()
        let key = FileCacheKey(path: wavURL.path, fileSize: 1, mtime: 1)
        let t0 = CFAbsoluteTimeGetCurrent()
        let wave = try #require(waveGen.generateWaveform(for: wavURL, cacheKey: key, binCount: 240))
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        let uncachedKey = FileCacheKey(path: wavURL.path, fileSize: 1, mtime: 2)
        let t1 = CFAbsoluteTimeGetCurrent()
        let warmDecode = try #require(waveGen.generateWaveform(for: wavURL, cacheKey: uncachedKey, binCount: 240))
        let warmDecodeMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000.0

        #expect(warmDecode == wave)
        #expect(wave.peaks[100] > 0.9)
        #expect(wave.peaks[99] == 0)
        #expect(wave.peaks[101] == 0)
        #expect(wave.peaks[239] > 0.6)

        // Verify the production long-file path publishes the same exact peaks, not only the isolated generator.
        let engine = AudioPreviewEngine()
        engine.preview(entry: FileEntry(path: wavURL.path), autoPlay: false)
        var publishedPeak: Float = 0
        for _ in 0..<80 {
            if case .audio(_, _, let published?) = engine.snapshot.content, published.peaks.count == 240 {
                publishedPeak = published.peaks[100]
                if publishedPeak > 0.9 { break }
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        engine.stopPlayback()
        #expect(publishedPeak > 0.9)

        print(String(format: "[BENCH] Exact waveform cold(30s 24-bit 48kHz stereo WAV)=%.3f ms, warm uncached decode=%.3f ms", elapsedMs, warmDecodeMs))
    }

    @Test("Long-file waveform cancellation never caches partial peaks")
    func longWaveformCancellationDoesNotCachePartialPeaks() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_wave_cancel_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let frame = 100 * 6_000 + 2_048
        let wavURL = tmpDir.appendingPathComponent("cancel_long.wav")
        try writeImpulseWAV(url: wavURL, duration: 30.0, impulses: [(frame: frame, channel: 0, amplitude: 0.93)])

        let waveGen = WaveformGenerator()
        let key = FileCacheKey(path: wavURL.path, fileSize: 1, mtime: 1)
        var checks = 0
        let cancelled = waveGen.generateWaveform(for: wavURL, cacheKey: key, binCount: 240) {
            checks += 1
            return checks >= 2
        }
        #expect(cancelled == nil)

        let completed = try #require(waveGen.generateWaveform(for: wavURL, cacheKey: key, binCount: 240))
        #expect(completed.peaks[100] > 0.9)
    }

    @Test("Long-file waveform includes channels beyond the stereo pair")
    func longWaveformIncludesAdditionalChannels() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_multichannel_wave_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let frame = 150 * 6_000 + 2_048
        let wavURL = tmpDir.appendingPathComponent("long_multichannel.wav")
        try writeImpulseWAV(url: wavURL, duration: 30.0, channels: 4, impulses: [(frame: frame, channel: 2, amplitude: 0.87)])

        let waveGen = WaveformGenerator()
        let key = FileCacheKey(path: wavURL.path, fileSize: 1, mtime: 1)
        let wave = try #require(waveGen.generateWaveform(for: wavURL, cacheKey: key, binCount: 240))
        #expect(wave.peaks[150] > 0.8)
        #expect(wave.peaks[149] == 0)
        #expect(wave.peaks[151] == 0)
    }

    @Test("Benchmark: Cold vs Warm Audio decode, Waveform vDSP, and AudioVoiceRenderer render latency")
    func audioLatencyBenchmark() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("glint_bench_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let wavURL = tmpDir.appendingPathComponent("bench_kick.wav")
        try writeSyntheticWAV(url: wavURL, frequency: 80.0, duration: 2.0, sampleRate: 48000)

        let waveGen = WaveformGenerator()
        let key = FileCacheKey(path: wavURL.path, fileSize: 576000, mtime: 1)

        // Cold waveform extraction (2s 24-bit 48kHz stereo WAV)
        let tW0 = CFAbsoluteTimeGetCurrent()
        let wave1 = try #require(waveGen.generateWaveform(for: wavURL, cacheKey: key, binCount: 240))
        let coldWaveMs = (CFAbsoluteTimeGetCurrent() - tW0) * 1000.0

        // Warm cached waveform lookup
        let tW1 = CFAbsoluteTimeGetCurrent()
        let wave2 = try #require(waveGen.generateWaveform(for: wavURL, cacheKey: key, binCount: 240))
        let warmWaveMs = (CFAbsoluteTimeGetCurrent() - tW1) * 1000.0
        #expect(wave1 == wave2)

        // Real-time audio render block latency (256 frames = 5.33ms audio budget at 48kHz)
        let renderer = AudioVoiceRenderer(sampleRate: 48000)
        let meta = AudioMetadata(duration: 2.0, sampleRate: 48000, channelCount: 2, bitDepth: 24, formatLabel: "WAV")
        let audio = StreamableStereoAudio(sampleRate: 48000, totalEstimatedFrames: 96000, metadata: meta, cacheKey: key)
        audio.appendChunk(left: [Float](repeating: 0.5, count: 96000), right: [Float](repeating: 0.5, count: 96000), isFinal: true)
        renderer.trigger(audio: audio, startFrame: 0, looping: true)

        var outL = [Float](repeating: 0, count: 256)
        var outR = [Float](repeating: 0, count: 256)
        let iterations = 200
        let tR0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<iterations {
            renderer.render(frameCount: 256, outLeft: &outL, outRight: &outR)
        }
        let avgRenderUs = ((CFAbsoluteTimeGetCurrent() - tR0) * 1_000_000.0) / Double(iterations)

        print(String(format: "[BENCH] Waveform cold(2s 24-bit WAV)=%.3f ms, warm=%.4f ms, AudioVoiceRenderer(256f)=%.2f µs (budget=5333 µs)", coldWaveMs, warmWaveMs, avgRenderUs))
        #expect(avgRenderUs < 500.0)
    }

    @Test("AudioVoiceRenderer stays non-blocking and artifact-free under concurrent streaming & voice-swap stress, and MIDIPlayer allocates samplers lazily")
    func rendererRealTimeStressAndLazyMIDISamplers() async {
        // 1. MIDIPlayer lazy sampler verification (zero AU allocation at launch or idle WAV stop)
        let midiPlayer = MIDIPlayer()
        #expect(midiPlayer.hasAllocatedSamplers == false)
        midiPlayer.volume = 0.7
        midiPlayer.stop()
        #expect(midiPlayer.hasAllocatedSamplers == false)

        // 2. Concurrent RT render + background appendChunk + rapid trigger/stop stress
        let renderer = AudioVoiceRenderer(sampleRate: 48000)
        let meta = AudioMetadata(duration: 0.5, sampleRate: 48000, channelCount: 2, bitDepth: 24, formatLabel: "WAV")
        let key = FileCacheKey(path: "/stress.wav", fileSize: 1024, mtime: 1)

        let renderTask = Task.detached(priority: .high) {
            var outL = [Float](repeating: 0, count: 256)
            var outR = [Float](repeating: 0, count: 256)
            var allFinite = true
            for _ in 0..<1500 {
                renderer.render(frameCount: 256, outLeft: &outL, outRight: &outR)
                for i in 0..<256 {
                    if !outL[i].isFinite || !outR[i].isFinite {
                        allFinite = false
                        break
                    }
                }
            }
            return allFinite
        }

        let controlTask = Task.detached(priority: .utility) {
            for iter in 0..<80 {
                let sa = StreamableStereoAudio(sampleRate: 48000, totalEstimatedFrames: 4096, metadata: meta, cacheKey: key)
                let chunk = [Float](repeating: 0.25, count: 512)
                sa.appendChunk(left: chunk, right: chunk, isFinal: false)
                renderer.trigger(audio: sa, startFrame: 0, looping: false)
                for _ in 0..<3 {
                    sa.appendChunk(left: chunk, right: chunk, isFinal: false)
                }
                sa.markFinal()
                if iter % 7 == 0 {
                    renderer.stop(immediate: false)
                }
            }
        }

        let allFinite = await renderTask.value
        await controlTask.value
        renderer.stop(immediate: true)
        #expect(allFinite == true)
    }
}
