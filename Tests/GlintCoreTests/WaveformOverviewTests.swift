import AVFAudio
import Foundation
import Testing
@testable import GlintCore

@Suite("Source waveform overview")
struct WaveformOverviewTests {
    private let rate = 48_000

    @Test("Sequential bins keep long-file transients, a chunk boundary and the last frame")
    func longExactOverview() async throws {
        try await fixture { url in
            // Includes the former 2048-frame cutoff, a decode boundary, and a non-divisible tail.
            let frames = 1_440_019
            let impulses = [(100 * 6_000 + 2_048, 0, Float(-0.93)), (16_384, 1, 0.7), (frames - 1, 1, 0.61)]
            try write(url, frames: frames, impulses: impulses)
            let key = FileCacheKey(path: url.path, fileSize: 1, mtime: 1)
            let generator = WaveformGenerator()
            let wave = try #require(generator.generateWaveform(for: url, cacheKey: key))
            #expect(wave.peaks.enumerated().filter { $0.element > 0 }.map(\.offset) == [2, 100, 239])
            #expect(abs(wave.peaks[100] - 0.93) < 0.000001)
            #expect(abs(wave.peaks[239] - 0.61) < 0.000001)
            #expect(wave.duration == Double(frames) / 48_000)

            let engine = AudioPreviewEngine(manualSampleRate: 48_000)
            defer { engine.stopPlayback() }
            engine.preview(entry: FileEntry(path: url.path), autoPlay: false)
            let displayed = try await waitForWave(engine, url: url)
            #expect(displayed == wave)
        }
    }

    @Test("Short multichannel overview reports source channels, even after resample and PCM cache hit")
    func sourceNotDownmixed() async throws {
        try await fixture { url in
            try write(url, frames: 48_000, channels: 4, impulses: [(12_800, 3, 0.88)])
            let generator = WaveformGenerator()
            let expected = try #require(generator.generateWaveform(for: url, cacheKey: FileCacheKey(path: url.path, fileSize: 1, mtime: 1)))
            #expect(expected.peaks[64] > 0.87)
            #expect(expected.peaks.filter { $0 > 0 }.count == 1)
            let engine = AudioPreviewEngine(manualSampleRate: 44_100)
            defer { engine.stopPlayback() }
            let entry = FileEntry(path: url.path)
            for _ in 0..<2 {
                engine.preview(entry: entry, autoPlay: true)
                let displayed = try await waitForWave(engine, url: url)
                #expect(displayed.peaks == expected.peaks)
            }
        }
    }

    @Test("Tempo Sync and its stretched cache keep source peaks on the preview time axis")
    func sourceCoordinatesUnderSync() async throws {
        try await fixture { base in
            let url = base.deletingLastPathComponent().appendingPathComponent("Percussion_Loop_120BPM.wav")
            try write(url, frames: 48_000, impulses: [(12_800, 0, -0.88), (47_999, 1, 0.76)])
            let key = FileCacheKey(path: url.path, fileSize: 1, mtime: 1)
            let expected = try #require(WaveformGenerator().generateWaveform(for: url, cacheKey: key))
            let engine = AudioPreviewEngine(manualSampleRate: 48_000)
            defer { engine.stopPlayback() }
            engine.tempoConfig = .init(isEnabled: true, targetBPM: 150)
            let entry = FileEntry(path: url.path)
            for _ in 0..<2 {
                engine.preview(entry: entry, autoPlay: true)
                let shown = try await waitForWave(engine, url: url)
                for _ in 0..<400 where !engine.isPlaying || engine.cachedStretchedPCMBytes == 0 {
                    try await Task.sleep(for: .milliseconds(5))
                }
                #expect(shown.peaks == expected.peaks)
                #expect(expected.duration == 1)
                #expect(shown.duration == 0.8)
                #expect(engine.snapshot.tempoState == .adapted(sourceBPM: 120, targetBPM: 150, rate: 1.25))
                #expect(engine.cachedStretchedPCMBytes > 0)
                #expect(engine.isPlaying)
                engine.stopPlayback()
            }
        }
    }

    @Test("Cache includes normalized bin count and does not store an interrupted scan")
    func cacheAndCancellation() async throws {
        try await fixture { url in
            try write(url, frames: 1_003, impulses: [(1_002, 0, 0.9)])
            let key = FileCacheKey(path: url.path, fileSize: 1, mtime: 1)
            let generator = WaveformGenerator()
            var checks = 0
            let result = generator.generateWaveform(for: url, cacheKey: key, binCount: 240) {
                checks += 1
                return checks >= 3 // after the single chunk, just before cache publication
            }
            #expect(result == nil)
            #expect(generator.cachedWaveform(for: key) == nil)
            let fine = try #require(generator.generateWaveform(for: url, cacheKey: key, binCount: 240))
            let coarse = try #require(generator.generateWaveform(for: url, cacheKey: key, binCount: 3))
            #expect(fine.peaks.count == 240 && coarse.peaks.count == 16)
            #expect(fine.peaks[239] == coarse.peaks[15] && fine.peaks[239] > 0.89)
            #expect(generator.cachedWaveform(for: key, binCount: 16) == coarse)
            #expect(generator.cachedWaveform(for: key) == fine)
        }
    }

    @Test("A file shortened during decoding cannot publish or cache partial peaks")
    func truncatedDuringRead() async throws {
        try await fixture { url in
            try write(url, frames: 144_000, impulses: [(15, 0, 0.9)])
            let generator = WaveformGenerator()
            let key = FileCacheKey(path: url.path, fileSize: 1, mtime: 1)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            var checks = 0
            var truncateError: Error?
            let result = generator.generateWaveform(for: url, cacheKey: key) {
                checks += 1
                if checks == 3 {
                    do { try handle.truncate(atOffset: 50_000) } catch { truncateError = error }
                }
                return false
            }
            #expect(checks >= 3 && truncateError == nil)
            #expect(result == nil)
            #expect(generator.cachedWaveform(for: key) == nil)
        }
    }

    private func fixture(_ run: (URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await run(root.appendingPathComponent("source.wav"))
    }

    private func write(_ url: URL, frames: Int, channels: Int = 2, impulses: [(Int, Int, Float)]) throws {
        let tag = channels == 4 ? kAudioChannelLayoutTag_Quadraphonic : kAudioChannelLayoutTag_Stereo
        let layout = try #require(AVAudioChannelLayout(layoutTag: tag))
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channelLayout: layout)
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384))
        let samples = try #require(buffer.floatChannelData)
        for start in stride(from: 0, to: frames, by: Int(buffer.frameCapacity)) {
            let count = min(Int(buffer.frameCapacity), frames - start)
            buffer.frameLength = AVAudioFrameCount(count)
            for channel in 0..<channels { samples[channel].update(repeating: 0, count: count) }
            for (index, channel, value) in impulses where (start..<(start + count)).contains(index) {
                samples[channel][index - start] = value
            }
            try file.write(from: buffer)
        }
    }

    private func waitForWave(_ engine: AudioPreviewEngine, url: URL) async throws -> WaveformData {
        for _ in 0..<400 {
            if case .audio(let entry, _, let wave?) = engine.snapshot.content, entry.path == url.path { return wave }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw CocoaError(.fileReadUnknown)
    }
}
