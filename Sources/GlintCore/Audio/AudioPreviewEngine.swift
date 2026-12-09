import Foundation
import AVFAudio
import Synchronization

public enum PreviewContent: Equatable, Sendable {
    case empty
    case audio(entry: FileEntry, metadata: AudioMetadata, waveform: WaveformData?)
    case midi(entry: FileEntry, data: MIDIFileData)
    case nonPlayable(entry: FileEntry, infoText: String)
    case error(entry: FileEntry, message: String)
}

public enum PreviewTempoState: Equatable, Sendable {
    case inactive
    case adapted(sourceBPM: Double, targetBPM: Double, rate: Double)
    case bypassed(sourceBPM: Double, targetBPM: Double)
    case ineligible(TempoIneligibilityReason)
}

public struct PlaybackProgress: Equatable, Sendable {
    public let isPlaying: Bool
    public let currentTime: TimeInterval
    public let duration: TimeInterval

    public init(isPlaying: Bool, currentTime: TimeInterval, duration: TimeInterval) {
        self.isPlaying = isPlaying
        self.currentTime = currentTime
        self.duration = duration
    }
}

public struct PreviewSnapshot: Equatable, Sendable {
    public let content: PreviewContent
    public let isPlaying: Bool
    public let currentTime: TimeInterval
    public let duration: TimeInterval
    public let activeFilePath: String?
    public let tempoState: PreviewTempoState

    public static let idle = PreviewSnapshot(
        content: .empty,
        isPlaying: false,
        currentTime: 0,
        duration: 0,
        activeFilePath: nil,
        tempoState: .inactive
    )

    public init(
        content: PreviewContent,
        isPlaying: Bool,
        currentTime: TimeInterval,
        duration: TimeInterval,
        activeFilePath: String?,
        tempoState: PreviewTempoState = .inactive
    ) {
        self.content = content
        self.isPlaying = isPlaying
        self.currentTime = currentTime
        self.duration = duration
        self.activeFilePath = activeFilePath
        self.tempoState = tempoState
    }
}

private struct StretchedCacheKey: Hashable, Sendable {
    let fileKey: FileCacheKey
    let sourceBPM: Double
    let targetBPM: Double
    let sampleRate: Double
}

private struct PreviewLoudnessCacheKey: Hashable, Sendable {
    let fileKey: FileCacheKey
    let sampleRate: Double
    let sourceBPM: Double?
    let targetBPM: Double?
}

/// Owns the CoreAudio `AVAudioEngine` graph, offline test rendering, hardware configuration recovery,
/// and three-stage idle sleep — keeping preview session orchestration free of audio graph plumbing.
private final class AudioOutputHost: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.glint.audio.engine", qos: .userInitiated)
    private let engine = AVAudioEngine()
    private let manualSampleRate: Double?
    private let renderer: AudioVoiceRenderer
    private let midiPlayer: MIDIPlayer
    private let sampleRateBox: Mutex<Double>
    private let runningFlag = Atomic<Bool>(false)
    private let midiReadyFlag = Atomic<Bool>(false)

    private var configured = false
    private var midiConnected = false
    private var sourceNode: AVAudioSourceNode?
    private var idlePauseWorkItem: DispatchWorkItem?
    private var idleStopWorkItem: DispatchWorkItem?
    private var idleTrimWorkItem: DispatchWorkItem?
    private var configChangeObserver: NSObjectProtocol?

    var canSleep: (@Sendable () -> Bool)?
    var onConfigurationReset: (@Sendable () -> Void)?

    var sampleRate: Double { sampleRateBox.withLock { $0 } }
    var isRunning: Bool { runningFlag.load(ordering: .acquiring) }
    var isMIDIReadyAndRunning: Bool { midiReadyFlag.load(ordering: .acquiring) }

    init(manualSampleRate: Double?, renderer: AudioVoiceRenderer, midiPlayer: MIDIPlayer) {
        self.manualSampleRate = manualSampleRate
        self.renderer = renderer
        self.midiPlayer = midiPlayer
        self.sampleRateBox = Mutex(manualSampleRate ?? 48_000)

        if manualSampleRate == nil {
            configChangeObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { [weak self] _ in
                self?.handleConfigurationChange()
            }
        }
    }

    deinit {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        idlePauseWorkItem?.cancel()
        idleStopWorkItem?.cancel()
        idleTrimWorkItem?.cancel()
        engine.stop()
    }

    @discardableResult
    func ensureRunningLocked(needsMIDI: Bool, volume: Float) -> Bool {
        cancelIdleWorkItemsLocked()

        if !configured {
            let rate: Double
            if let manualSampleRate {
                rate = manualSampleRate
            } else {
                let outputFormat = engine.outputNode.outputFormat(forBus: 0)
                rate = outputFormat.sampleRate > 0 ? outputFormat.sampleRate : 48_000
            }
            sampleRateBox.withLock { $0 = rate }
            renderer.setSampleRate(rate)
            renderer.volume = volume

            let renderFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
            let localRenderer = self.renderer
            let node = AVAudioSourceNode(format: renderFormat) { _, _, frameCount, audioBufferList -> OSStatus in
                let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
                guard abl.count >= 2,
                      let outL = abl[0].mData?.assumingMemoryBound(to: Float.self),
                      let outR = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                    return noErr
                }
                localRenderer.render(frameCount: Int(frameCount), outLeft: outL, outRight: outR)
                return noErr
            }
            self.sourceNode = node
            engine.attach(node)
            if manualSampleRate != nil {
                // Manual rendering must be enabled before touching the mixer/output nodes on
                // machines without a usable CoreAudio output device.
                do { try engine.enableManualRenderingMode(.offline, format: renderFormat, maximumFrameCount: 16384) }
                catch { engine.detach(node); sourceNode = nil; return false }
            }
            do { try engine.connectNode(node, to: engine.mainMixerNode, format: renderFormat) }
            catch {
                if manualSampleRate != nil { engine.disableManualRenderingMode() }
                engine.detach(node)
                sourceNode = nil
                return false
            }
            configured = true
        }

        if needsMIDI && !midiConnected {
            guard let instrument = midiPlayer.ensureInstrument() else { return false }
            if instrument.engine !== engine { engine.attach(instrument) }
            do { try engine.connectNode(instrument, to: engine.mainMixerNode, format: nil) }
            catch { engine.detach(instrument); return false }
            midiPlayer.volume = volume
            midiConnected = true
        }

        if !engine.isRunning {
            engine.prepare()
            try? engine.start()
        }
        let running = engine.isRunning
        runningFlag.store(running, ordering: .releasing)
        midiReadyFlag.store(running && midiConnected, ordering: .releasing)
        return running
    }

    func scheduleVisibleIdlePause(after seconds: TimeInterval) {
        queue.async { [weak self] in self?.scheduleVisibleIdlePauseLocked(after: seconds) }
    }

    func scheduleVisibleIdlePauseLocked(after seconds: TimeInterval) {
        scheduleIdleActionLocked(\.idlePauseWorkItem, after: seconds) { host in
            if host.engine.isRunning {
                host.engine.pause()
                host.runningFlag.store(false, ordering: .releasing)
                host.midiReadyFlag.store(false, ordering: .releasing)
            }
        }
    }

    func scheduleIdleSleep(
        pauseAfter: TimeInterval,
        stopAfter: TimeInterval,
        trimAfter: TimeInterval,
        onStop: @escaping @Sendable () -> Void,
        onTrim: @escaping @Sendable () -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.cancelIdleWorkItemsLocked()
            self.scheduleVisibleIdlePauseLocked(after: pauseAfter)
            self.scheduleIdleActionLocked(\.idleStopWorkItem, after: stopAfter) { host in
                if host.configured {
                    host.engine.stop()
                    host.runningFlag.store(false, ordering: .releasing)
                    host.midiReadyFlag.store(false, ordering: .releasing)
                    onStop()
                }
            }
            self.scheduleIdleActionLocked(\.idleTrimWorkItem, after: trimAfter) { _ in onTrim() }
        }
    }

    func renderOffline(frames: Int, into buffer: AVAudioPCMBuffer) throws -> AVAudioEngineManualRenderingStatus {
        try queue.sync { try engine.renderOffline(AVAudioFrameCount(frames), to: buffer) }
    }

    #if GLINT_UI_TEST_HOOKS
    func installDevicePCMTap(volume: Float, _ consume: @escaping @Sendable (AVReadOnlyAudioPCMBuffer, AVAudioTime) -> Void) -> AVAudioFormat? {
        queue.sync {
            guard ensureRunningLocked(needsMIDI: false, volume: volume), manualSampleRate == nil else { return nil }
            let mixer = engine.mainMixerNode
            let format = mixer.outputFormat(forBus: 0)
            guard format.channelCount == 2, format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else { return nil }
            do { try mixer.installAudioTap(onBus: 0, bufferSize: 1024, format: nil, tapProvider: consume) }
            catch { return nil }
            return format
        }
    }

    func removeDevicePCMTap() {
        queue.sync { engine.mainMixerNode.removeTap(onBus: 0) }
    }
    #endif

    private func cancelIdleWorkItemsLocked() {
        idlePauseWorkItem?.cancel(); idlePauseWorkItem = nil
        idleStopWorkItem?.cancel(); idleStopWorkItem = nil
        idleTrimWorkItem?.cancel(); idleTrimWorkItem = nil
    }

    private func scheduleIdleActionLocked(
        _ slot: ReferenceWritableKeyPath<AudioOutputHost, DispatchWorkItem?>,
        after seconds: TimeInterval,
        _ action: @escaping (AudioOutputHost) -> Void
    ) {
        self[keyPath: slot]?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.canSleep?() ?? true else { return }
            action(self)
        }
        self[keyPath: slot] = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func handleConfigurationChange() {
        runningFlag.store(false, ordering: .releasing)
        midiReadyFlag.store(false, ordering: .releasing)
        queue.async { [weak self] in
            guard let self else { return }
            self.engine.stop()
            if let node = self.sourceNode {
                self.engine.detach(node)
                self.sourceNode = nil
            }
            self.configured = false
            self.midiConnected = false
            self.runningFlag.store(false, ordering: .releasing)
            self.midiReadyFlag.store(false, ordering: .releasing)
            self.onConfigurationReset?()
        }
    }
}

/// Unified low-latency Audio & MIDI preview engine featuring:
/// - Monotonic generation IDs preventing stale out-of-order playback under rapid hover scrubbing
/// - Continuous Core Audio decode and zero-copy rolling read-ahead with no arbitrary length limit
/// - Pitch-preserving BPM-adaptive audition via Apple `AUNewTimePitch` offline mode
/// - Bounded 48 MB original PCM LRU cache + 32 MB stretched PCM cache (evicted on idle hide)
/// - Pre-warming on panel open & automatic three-stage idle engine sleep when hidden
public final class AudioPreviewEngine: @unchecked Sendable {
    private enum ActiveMedia {
        case none
        case audio(stream: StreamableStereoAudio, sourceDuration: TimeInterval)
        case midi(score: MIDIPreviewScore, instrumentPrepared: Bool)

        var audioStream: StreamableStereoAudio? {
            if case .audio(let stream, _) = self { return stream }
            return nil
        }
        var sourceDuration: TimeInterval? {
            if case .audio(_, let dur) = self { return dur }
            return nil
        }
        var midiScore: MIDIPreviewScore? {
            if case .midi(let score, _) = self { return score }
            return nil
        }
    }

    private struct SessionState: ~Copyable {
        var currentRequestID: UInt64 = 0
        var playingRequestID: UInt64?
        var pendingStart = false
        var currentEntry: FileEntry?
        var currentEntryMetadata: FileMetadataRecord?
        var activeMedia: ActiveMedia = .none
        var currentContent: PreviewContent = .empty
        var currentTempoConfig = TempoAdaptationConfig()
        var currentTempoState: PreviewTempoState = .inactive
        var isLooping = false
        var volumeValue: Float = 0.85
        var loudnessMatchingEnabled = false
    }

    private let state = Mutex(SessionState())
    private let decodeQueue = DispatchQueue(label: "com.glint.audio.decode", qos: .userInteractive, attributes: .concurrent)
    // Bound file-waveform I/O/decoder work independently of preroll and normal audio requests.
    private let waveformQueue = DispatchQueue(label: "com.glint.audio.waveform", qos: .userInitiated)
    private let loudnessScanQueue = DispatchQueue(label: "com.glint.audio.loudness", qos: .utility)
    private let midiPlayer = MIDIPlayer()
    private let renderer: AudioVoiceRenderer
    private let host: AudioOutputHost
    private let waveformGenerator = WaveformGenerator(maxCachedWaveforms: 512)
    private let pcmCache = LRUCache<FileCacheKey, StreamableStereoAudio>(maxTotalCost: 48 * 1024 * 1024, maxCount: 256)
    private let stretchedPCMCache = LRUCache<StretchedCacheKey, StreamableStereoAudio>(maxTotalCost: 32 * 1024 * 1024, maxCount: 64)
    private let loudnessGainCache = LRUCache<PreviewLoudnessCacheKey, Float>(maxTotalCost: 1_024, maxCount: 1_024)
    private let midiCache = LRUCache<FileCacheKey, MIDIPreviewScore>(maxTotalCost: 8 * 1024 * 1024, maxCount: 256)

    public var onSnapshotChange: (@Sendable (PreviewSnapshot) -> Void)?

    public convenience init() { self.init(manualSampleRate: nil) }

    init(manualSampleRate: Double?) {
        let renderer = AudioVoiceRenderer(sampleRate: manualSampleRate ?? 48_000)
        self.renderer = renderer
        self.host = AudioOutputHost(manualSampleRate: manualSampleRate, renderer: renderer, midiPlayer: midiPlayer)

        self.renderer.onNaturalFinish = { [weak self] in
            self?.emitSnapshot()
            self?.scheduleVisibleIdlePause(after: 2.0)
        }
        self.midiPlayer.onPlaybackFinished = { [weak self] in
            self?.emitSnapshot()
            self?.scheduleVisibleIdlePause(after: 2.0)
        }
        self.host.canSleep = { [weak self] in
            guard let self else { return true }
            return self.state.withLock { !$0.pendingStart && !self.isPlaying }
        }
        self.host.onConfigurationReset = { [weak self] in
            guard let self else { return }
            self.state.withLock { s in
                if case .midi(let score, _) = s.activeMedia { s.activeMedia = .midi(score: score, instrumentPrepared: false) }
            }
            if self.isPlaying { self.stopPlayback() }
        }
    }

    deinit {
        renderer.stop(immediate: true)
        midiPlayer.stop()
    }

    // MARK: - Cache & Diagnostics

    public var cachedPCMBytes: Int { pcmCache.currentTotalCost }
    public var cachedPCMCount: Int { pcmCache.count }
    public var cachedStretchedPCMBytes: Int { stretchedPCMCache.currentTotalCost }
    public var currentGenerationID: UInt64 { state.withLock { $0.currentRequestID } }

    public var volume: Float {
        get { state.withLock { $0.volumeValue } }
        set {
            let clamped = min(max(newValue, 0), 1)
            state.withLock { $0.volumeValue = clamped }
            renderer.volume = clamped
            midiPlayer.volume = clamped
        }
    }

    /// When enabled, decoded preview audio carries a conservative BS.1770 loudness-match gain.
    /// The core default is off so device/offline PCM regression tests remain bit-exact; the app opts in.
    public var isLoudnessMatchingEnabled: Bool {
        get { state.withLock { $0.loudnessMatchingEnabled } }
        set {
            let (changed, activeAudio): (Bool, StreamableStereoAudio?) = state.withLock { s in
                let old = s.loudnessMatchingEnabled
                s.loudnessMatchingEnabled = newValue
                if !newValue { s.activeMedia.audioStream?.previewGain.store(1, ordering: .releasing) }
                return (old != newValue, s.activeMedia.audioStream)
            }
            // PCM objects carry their audition gain and must not leak across the toggle. The tiny
            // measurement cache is policy-neutral and is only consulted again while matching is on.
            if changed { pcmCache.removeAll(); stretchedPCMCache.removeAll() }
            if changed && newValue, let activeAudio {
                measureActiveAudioLoudness(activeAudio)
            }
        }
    }

    private func measureActiveAudioLoudness(_ audio: StreamableStereoAudio) {
        if audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring) {
            audio.previewGain.store(audio.measuredLoudnessGain.load(ordering: .acquiring), ordering: .releasing)
            return
        }
        let context: (request: AudioRequest, decision: TempoAdaptationDecision)? = state.withLock { s in
            guard s.activeMedia.audioStream === audio, let entry = s.currentEntry else { return nil }
            let decision: TempoAdaptationDecision
            if case .adapted(let sourceBPM, let targetBPM, let rate) = s.currentTempoState {
                decision = .stretch(sourceBPM: sourceBPM, targetBPM: targetBPM, rate: rate)
            } else {
                decision = .disabled
            }
            let requestID = s.playingRequestID ?? s.currentRequestID
            let request = AudioRequest(entry: entry, metadata: s.currentEntryMetadata,
                                       config: s.currentTempoConfig, decision: decision,
                                       startNormalized: 0, autoPlay: true, id: requestID,
                                       sampleRate: audio.sampleRate, fileKey: audio.cacheKey,
                                       loudnessMatchingEnabled: true)
            return (request, decision)
        }
        guard let context else { return }
        let key = loudnessKey(fileKey: audio.cacheKey, sampleRate: audio.sampleRate, decision: context.decision)
        if let cachedGain = loudnessGainCache.value(forKey: key) {
            audio.measuredLoudnessGain.store(cachedGain, ordering: .releasing)
            audio.previewGain.store(cachedGain, ordering: .releasing)
            audio.hasFinalLoudnessMeasurement.store(true, ordering: .releasing)
            return
        }
        if audio.rolling != nil {
            startRollingLoudnessScan(for: context.request, decision: context.decision, audio: audio)
        } else {
            waveformQueue.async { [weak self, weak audio] in
                guard let self, let audio,
                      let measured = audio.measureRetainedLoudness() else { return }
                self.acceptRetainedLoudnessMeasurement(measured, for: audio, key: key)
            }
        }
    }

    private func acceptRetainedLoudnessMeasurement(
        _ measured: PreviewLoudnessMeasurement, for audio: StreamableStereoAudio,
        key: PreviewLoudnessCacheKey
    ) {
        let target = measured.targetGain
        audio.measuredLoudnessGain.store(target, ordering: .releasing)
        audio.hasFinalLoudnessMeasurement.store(true, ordering: .releasing)
        loudnessGainCache.setValue(target, forKey: key, cost: 1)
        applyPreviewGainIfLoudnessEnabled(target, for: audio)
    }

    private func applyPreviewGainIfLoudnessEnabled(_ gain: Float, for audio: StreamableStereoAudio) {
        state.withLock { s in
            guard s.loudnessMatchingEnabled else { return }
            audio.previewGain.store(gain, ordering: .releasing)
        }
    }

    public var loopEnabled: Bool {
        get { state.withLock { $0.isLooping } }
        set {
            let rollingToWake: RollingStereoPCM? = state.withLock { s in
                s.isLooping = newValue
                renderer.setLooping(newValue)
                return newValue ? s.activeMedia.audioStream?.rolling : nil
            }
            rollingToWake?.wakeProducer()
            midiPlayer.setLooping(newValue)
        }
    }

    /// Audio swaps to the newly adapted PCM at the relative playhead only when effective stretch parameters
    /// actually change. MIDI adjusts the slope of its running source-time clock without restarting.
    public var tempoConfig: TempoAdaptationConfig {
        get { state.withLock { $0.currentTempoConfig } }
        set {
            let normalized = TempoAdaptationConfig(isEnabled: newValue.isEnabled, targetBPM: newValue.targetBPM)

            enum TempoAction {
                case noop
                case midiRate(Double?)
                case emitOnly(warmStretcher: Bool)
                case retriggerAudio(entry: FileEntry, meta: FileMetadataRecord?, autoPlay: Bool, progress: Double, requestID: UInt64, rollingToWake: RollingStereoPCM?, warmStretcher: Bool)
            }

            let action: TempoAction = state.withLock { s in
                let old = s.currentTempoConfig
                guard old != normalized else { return .noop }
                s.currentTempoConfig = normalized
                let warm = normalized.isEnabled && !old.isEnabled
                let entry = s.currentEntry

                if entry?.isPreviewableMIDI == true {
                    var newRate: Double?
                    if let score = s.activeMedia.midiScore, case .midi(let displayed, _) = s.currentContent, displayed.path == entry?.path {
                        let timing = MIDIPreviewTiming(data: score.data, config: normalized)
                        newRate = timing.rate
                        s.currentTempoState = timing.tempoState
                    }
                    return .midiRate(newRate)
                }

                let meta = s.currentEntryMetadata
                let audio = s.activeMedia.audioStream
                let sourceDuration = s.activeMedia.sourceDuration
                let wasPlaying = s.pendingStart || renderer.isPlaying

                if let entry, entry.isPreviewableAudio, !s.pendingStart, let sourceDuration {
                    let newDecision = TempoAdaptationPolicy.evaluate(
                        entry: entry, metadata: meta, config: normalized, overrideDuration: sourceDuration
                    )
                    let oldStretch: (Double, Double)? = {
                        if case .adapted(let src, let tgt, _) = s.currentTempoState { return (src, tgt) }
                        return nil
                    }()
                    let newStretch = newDecision.stretchParameters.map { ($0.sourceBPM, $0.targetBPM) }
                    if oldStretch?.0 == newStretch?.0 && oldStretch?.1 == newStretch?.1 {
                        s.currentTempoState = newDecision.previewTempoState
                        return .emitOnly(warmStretcher: warm)
                    }
                }

                let progress = s.pendingStart ? 0 : (audio.map { renderer.currentTimeSeconds / max(0.05, $0.playbackDuration) } ?? 0)
                if let entry, entry.isPreviewableAudio {
                    s.currentRequestID &+= 1
                    s.pendingStart = wasPlaying
                    return .retriggerAudio(
                        entry: entry, meta: meta, autoPlay: wasPlaying,
                        progress: (progress > 0.01 && progress < 0.96) ? progress : 0,
                        requestID: s.currentRequestID, rollingToWake: audio?.rolling, warmStretcher: warm
                    )
                } else {
                    s.currentTempoState = normalized.isEnabled && entry != nil ? .ineligible(.notAudio) : .inactive
                    return .emitOnly(warmStretcher: warm)
                }
            }

            switch consume action {
            case .noop:
                return
            case .midiRate(let rate):
                if let rate { midiPlayer.setRate(rate) }
                emitSnapshot()
            case .emitOnly(let warm):
                if warm { AudioTimeStretcher.warmUp() }
                emitSnapshot()
            case .retriggerAudio(let entry, let meta, let autoPlay, let progress, let requestID, let rolling, let warm):
                rolling?.wakeProducer()
                if warm { AudioTimeStretcher.warmUp() }
                handleAudioPreview(entry: entry, metadata: meta, config: normalized, autoPlay: autoPlay,
                                   startNormalized: progress, requestID: requestID)
            }
        }
    }

    public var isPlaying: Bool { renderer.isPlaying || midiPlayer.isPlaying }
    public var activeFilePath: String? { state.withLock { $0.currentEntry?.path } }
    public var playbackProgress: PlaybackProgress { state.withLock { progressLocked($0) } }

    private func progressLocked(_ s: borrowing SessionState) -> PlaybackProgress {
        switch s.activeMedia {
        case .audio(let audio, _):
            let playing = renderer.isPlaying
            return PlaybackProgress(isPlaying: playing, currentTime: playing ? renderer.currentTimeSeconds : 0,
                                    duration: audio.playbackDuration)
        case .midi(let score, _):
            return midiPlayer.progress(timing: MIDIPreviewTiming(data: score.data, config: s.currentTempoConfig))
        case .none:
            let storedDuration: TimeInterval
            if case .audio(_, let metadata, _) = s.currentContent { storedDuration = metadata.duration }
            else { storedDuration = 0 }
            return PlaybackProgress(isPlaying: false, currentTime: 0, duration: storedDuration)
        }
    }

    public var snapshot: PreviewSnapshot {
        state.withLock { s in
            let progress = progressLocked(s)
            return PreviewSnapshot(
                content: s.currentContent, isPlaying: progress.isPlaying,
                currentTime: progress.currentTime, duration: progress.duration,
                activeFilePath: s.currentEntry?.path, tempoState: s.currentTempoState
            )
        }
    }

    /// Updates cached metadata for the currently displayed/auditioned entry (e.g. when background DSP finishes).
    public func updateActiveMetadata(_ metadata: FileMetadataRecord) {
        state.withLock { s in
            guard let entry = s.currentEntry, metadata.matchesFile(entry) else { return }
            s.currentEntryMetadata = metadata
        }
    }

    // MARK: - Engine Lifecycle (Pre-warm on Show / Three-Stage Idle Sleep on Hide)

    public func warmUp() {
        if tempoConfig.isEnabled { AudioTimeStretcher.warmUp() }
        let vol = volume
        host.queue.async { [weak self] in
            guard let self else { return }
            self.host.ensureRunningLocked(needsMIDI: false, volume: vol)
            self.host.scheduleVisibleIdlePauseLocked(after: 2.0)
        }
    }

    public func scheduleIdleSleep(
        after pauseAfter: TimeInterval = 0.35,
        stopAfter: TimeInterval = 12.0,
        trimAfter: TimeInterval = 60.0
    ) {
        stopPlayback()
        host.scheduleIdleSleep(
            pauseAfter: pauseAfter, stopAfter: stopAfter, trimAfter: trimAfter,
            onStop: { [weak self] in self?.stretchedPCMCache.removeAll() },
            onTrim: { [weak self] in
                self?.pcmCache.trim(toCost: 8 * 1024 * 1024)
                self?.midiCache.trim(toCost: 2 * 1024 * 1024)
            }
        )
    }

    private func scheduleVisibleIdlePause(after seconds: TimeInterval) {
        host.scheduleVisibleIdlePause(after: seconds)
    }

    // Test PCM comes from the same mixer/source callback as device playback, not decoded buffers.
    func renderOffline(frames: Int, into buffer: AVAudioPCMBuffer) throws -> AVAudioEngineManualRenderingStatus {
        try host.renderOffline(frames: frames, into: buffer)
    }

    #if GLINT_UI_TEST_HOOKS
    public func installDevicePCMTap(_ consume: @escaping @Sendable (AVReadOnlyAudioPCMBuffer, AVAudioTime) -> Void) -> AVAudioFormat? {
        host.installDevicePCMTap(volume: volume, consume)
    }

    public func removeDevicePCMTap() { host.removeDevicePCMTap() }
    #endif

    var playbackUnderruns: Int { renderer.underrunCount }
    var decodedAudioForTesting: StreamableStereoAudio? { state.withLock { $0.activeMedia.audioStream } }

    // MARK: - Preview Requests (Generation-Guarded)

    @discardableResult
    public func preview(entry: FileEntry, autoPlay: Bool, metadata: FileMetadataRecord? = nil) -> UInt64 {
        let effectiveMeta = metadata ?? entry.metadata
        let (requestID, config, prevRolling): (UInt64, TempoAdaptationConfig, RollingStereoPCM?) = state.withLock { s in
            let prev = s.activeMedia.audioStream?.rolling
            s.currentRequestID &+= 1
            let id = s.currentRequestID
            s.currentEntry = entry
            s.currentEntryMetadata = effectiveMeta
            s.pendingStart = autoPlay && (entry.isPreviewableAudio || entry.isPreviewableMIDI)
            if !autoPlay || !entry.isPreviewableAudio {
                s.playingRequestID = nil
                renderer.stop()
            }
            midiPlayer.stop()
            if entry.isPreviewableMIDI { s.currentTempoState = .inactive }
            return (id, s.currentTempoConfig, prev)
        }
        prevRolling?.wakeProducer()

        guard FileManager.default.fileExists(atPath: entry.path) else {
            commitError(entry: entry, message: "File not found (moved or disconnected).", requestID: requestID)
            return requestID
        }

        if entry.isPreviewableAudio {
            handleAudioPreview(entry: entry, metadata: effectiveMeta, config: config, autoPlay: autoPlay,
                               startNormalized: 0.0, requestID: requestID)
        } else if entry.isPreviewableMIDI {
            handleMIDIPreview(entry: entry, autoPlay: autoPlay, requestID: requestID)
        } else {
            state.withLock { s in
                if s.currentRequestID == requestID {
                    s.currentTempoState = config.isEnabled ? .ineligible(.notAudio) : .inactive
                }
            }
            handleNonPlayablePreview(entry: entry, requestID: requestID)
        }
        return requestID
    }

    public func togglePlayPause(for selectedEntry: FileEntry?) {
        let target: (entry: FileEntry, meta: FileMetadataRecord?)? = state.withLock { s in
            if s.pendingStart || isPlaying { return nil }
            guard let entry = selectedEntry ?? s.currentEntry else { return nil }
            let meta = (selectedEntry == nil || selectedEntry?.path == s.currentEntry?.path)
                ? s.currentEntryMetadata : selectedEntry?.metadata
            return (entry, meta)
        }
        if let target {
            preview(entry: target.entry, autoPlay: true, metadata: target.meta)
        } else if state.withLock({ $0.pendingStart || isPlaying }) {
            stopPlayback()
        }
    }

    public func stopPlayback() {
        let rollingToWake: RollingStereoPCM? = state.withLock { s in
            s.currentRequestID &+= 1
            s.playingRequestID = nil
            s.pendingStart = false
            let rolling = s.activeMedia.audioStream?.rolling
            if rolling != nil { s.activeMedia = .none }
            renderer.stop()
            midiPlayer.stop()
            return rolling
        }
        rollingToWake?.finishVoice()
        rollingToWake?.wakeProducer()
        emitSnapshot()
        scheduleVisibleIdlePause(after: 2.0)
    }

    public func seek(normalizedProgress: Double) {
        guard normalizedProgress.isFinite else { return }
        let progress = min(max(normalizedProgress, 0), 1)

        enum SeekAction: ~Copyable {
            case ignore
            case handledSync(scheduleIdleIfStopped: Bool)
            case audioSlow(entry: FileEntry, meta: FileMetadataRecord?, config: TempoAdaptationConfig, requestID: UInt64, rolling: RollingStereoPCM?)
            case midiWarm(score: MIDIPreviewScore, entry: FileEntry, requestID: UInt64, rolling: RollingStereoPCM?)
            case midiCold(entry: FileEntry, requestID: UInt64, rolling: RollingStereoPCM?)
        }

        let action: SeekAction = state.withLock { s in
            guard let entry = s.currentEntry, entry.isPreviewableAudio || entry.isPreviewableMIDI else { return .ignore }
            s.currentRequestID &+= 1
            let request = s.currentRequestID

            // O(1) audio scrub fast path: already-loaded in-memory PCM with running engine skips engineQueue hops.
            if entry.isPreviewableAudio,
               case .audio(let audio, _) = s.activeMedia,
               audio.rolling == nil, audio.isFullyLoaded, audio.loadedFrames > 0,
               audio.sampleRate == host.sampleRate,
               case .audio(let displayed, _, _) = s.currentContent, displayed.path == entry.path,
               host.isRunning {
                let start = Self.frame(for: progress, total: audio.loadedFrames)
                renderer.trigger(audio: audio, startFrame: start, looping: s.isLooping)
                s.playingRequestID = request
                s.pendingStart = false
                return .handledSync(scheduleIdleIfStopped: false)
            }

            // A small, warm MIDI score can be chased without a queue hop.
            if entry.isPreviewableMIDI,
               case .midi(let score, true) = s.activeMedia,
               !score.prefersAsyncSeek,
               case .midi(let displayed, _) = s.currentContent, displayed.path == entry.path,
               host.isMIDIReadyAndRunning {
                let timing = MIDIPreviewTiming(data: score.data, config: s.currentTempoConfig)
                midiPlayer.play(score, from: score.data.duration * progress, rate: timing.rate, looping: s.isLooping)
                s.pendingStart = false
                return .handledSync(scheduleIdleIfStopped: !midiPlayer.isPlaying)
            }

            let rolling = s.activeMedia.audioStream?.rolling
            s.pendingStart = true
            if entry.isPreviewableAudio {
                return .audioSlow(entry: entry, meta: s.currentEntryMetadata, config: s.currentTempoConfig, requestID: request, rolling: rolling)
            }
            if case .midi(let score, _) = s.activeMedia,
               case .midi(let displayed, _) = s.currentContent, displayed.path == entry.path {
                return .midiWarm(score: score, entry: entry, requestID: request, rolling: rolling)
            }
            return .midiCold(entry: entry, requestID: request, rolling: rolling)
        }

        switch consume action {
        case .ignore:
            return
        case .handledSync(let scheduleIdle):
            emitSnapshot()
            if scheduleIdle { scheduleVisibleIdlePause(after: 2.0) }
        case .audioSlow(let entry, let meta, let config, let requestID, let rolling):
            rolling?.wakeProducer()
            handleAudioPreview(entry: entry, metadata: meta, config: config, autoPlay: true, startNormalized: progress, requestID: requestID)
        case .midiWarm(let score, let entry, let requestID, let rolling):
            rolling?.wakeProducer()
            startMIDI(score, entry: entry, startNormalized: progress, requestID: requestID)
        case .midiCold(let entry, let requestID, let rolling):
            rolling?.wakeProducer()
            handleMIDIPreview(entry: entry, autoPlay: true, requestID: requestID, startNormalized: progress)
        }
    }

    public func handleVolumeUnmounted(volumePath: String?) {
        guard let activePath = state.withLock({ $0.currentEntry?.path }) else { return }
        if let volumePath, activePath == volumePath || activePath.hasPrefix(volumePath + "/") {
            stopPlayback()
        } else if !FileManager.default.fileExists(atPath: activePath) {
            stopPlayback()
        }
    }

    // MARK: - Audio Decode / BPM Adaptation

    private static let originalCacheLimit = 4 * 1024 * 1024
    private static let stretchCacheLimit = 6 * 1024 * 1024

    struct AudioRequest: Sendable {
        let entry: FileEntry
        let metadata: FileMetadataRecord?
        let config: TempoAdaptationConfig
        let decision: TempoAdaptationDecision
        let startNormalized: Double
        let autoPlay: Bool
        let id: UInt64
        let sampleRate: Double
        let fileKey: FileCacheKey
        let loudnessMatchingEnabled: Bool
    }

    private func handleAudioPreview(entry: FileEntry, metadata: FileMetadataRecord?, config: TempoAdaptationConfig,
                                    autoPlay: Bool, startNormalized: Double, requestID: UInt64) {
        let vol = volume
        host.queue.async { [weak self] in
            guard let self, self.isCurrent(requestID) else { return }
            if autoPlay && !self.host.ensureRunningLocked(needsMIDI: false, volume: vol) {
                self.commitError(entry: entry, message: "Could not start audio output.", requestID: requestID)
                return
            }
            guard self.isCurrent(requestID) else { return }
            let sampleRate = self.host.sampleRate
            let key = FileCacheKey(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime)
            let original = self.pcmCache.value(forKey: key).flatMap { $0.sampleRate == sampleRate ? $0 : nil }
            let decision = TempoAdaptationPolicy.evaluate(entry: entry, metadata: metadata, config: config,
                                                          overrideDuration: original?.metadata.duration)
            let loudnessEnabled = self.isLoudnessMatchingEnabled
            let loudnessKey = self.loudnessKey(fileKey: key, sampleRate: sampleRate, decision: decision)
            let cachedLoudnessGain = loudnessEnabled ? self.loudnessGainCache.value(forKey: loudnessKey) : nil
            let req = AudioRequest(entry: entry, metadata: metadata, config: config, decision: decision,
                                   startNormalized: startNormalized, autoPlay: autoPlay, id: requestID,
                                   sampleRate: sampleRate, fileKey: key,
                                   loudnessMatchingEnabled: loudnessEnabled)
            let stretchKey = self.stretchKey(for: req, decision: decision)
            let hit = stretchKey.map { self.stretchedPCMCache.value(forKey: $0) } ?? original
            let wave = self.waveformGenerator.cachedWaveform(for: key)
            if let hit {
                if req.loudnessMatchingEnabled && !hit.hasFinalLoudnessMeasurement.load(ordering: .acquiring) {
                    if let cachedLoudnessGain {
                        hit.measuredLoudnessGain.store(cachedLoudnessGain, ordering: .releasing)
                        self.applyPreviewGainIfLoudnessEnabled(cachedLoudnessGain, for: hit)
                        hit.hasFinalLoudnessMeasurement.store(true, ordering: .releasing)
                    } else {
                        self.waveformQueue.async { [weak self, weak hit] in
                            guard let self, let hit,
                                  let measured = hit.measureRetainedLoudness() else { return }
                            self.acceptRetainedLoudnessMeasurement(measured, for: hit, key: loudnessKey)
                        }
                    }
                }
                let start = Self.frame(for: startNormalized, total: hit.loadedFrames)
                let sourceDur = original?.metadata.duration ?? metadata?.duration ?? (hit.playbackDuration * (decision.stretchParameters?.rate ?? 1.0))
                if self.publishAudio(hit, sourceDuration: sourceDur, wave: wave, state: decision.previewTempoState, start: start, request: req),
                   wave == nil {
                    if Self.canReuseSourcePCM(hit, decision: decision) {
                        self.decodeQueue.async { [weak self, weak hit] in
                            if let hit { self?.finishPCMOverview(for: hit) }
                        }
                    } else {
                        self.enqueueFileOverview(for: hit, entry: entry)
                    }
                }
                return
            }
            self.decodeQueue.async { [weak self] in
                let keepGoing = { [weak self] in self?.canProduce(requestID) ?? false }
                guard keepGoing() else { return }
                do {
                    try Self.decodeAudio(req, original: original, keepGoing: keepGoing,
                        shouldContinueLoop: { [weak self] in self?.loopEnabled ?? false },
                        cachedLoudnessGain: { [weak self] finalDecision in
                            guard let self, req.loudnessMatchingEnabled else { return nil }
                            return self.loudnessGainCache.value(
                                forKey: self.loudnessKey(fileKey: key, sampleRate: sampleRate, decision: finalDecision)
                            )
                        },
                        loudnessGainApplicationEnabled: { [weak self] in self?.isLoudnessMatchingEnabled ?? false },
                        present: { [weak self] audio, finalDecision, start, isLong, sourceDuration in
                            guard let self else { return }
                            let published = self.publishAudio(audio, sourceDuration: sourceDuration, wave: wave,
                                                              state: finalDecision.previewTempoState, start: start, request: req)
                            if published, isLong {
                                self.startRollingLoudnessScan(for: req, decision: finalDecision, audio: audio)
                            }
                            if published, wave == nil, isLong || !Self.canReuseSourcePCM(audio, decision: finalDecision) {
                                self.enqueueFileOverview(for: audio, entry: entry)
                            }
                        },
                        cache: { [weak self] audio, finalDecision in
                            guard let self else { return }
                            if req.loudnessMatchingEnabled,
                               audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring) {
                                self.loudnessGainCache.setValue(
                                    audio.measuredLoudnessGain.load(ordering: .acquiring),
                                    forKey: self.loudnessKey(fileKey: key, sampleRate: sampleRate, decision: finalDecision),
                                    cost: 1
                                )
                            }
                            if audio.rolling == nil {
                                let bytes = audio.approximateMemoryBytes
                                if let key = self.stretchKey(for: req, decision: finalDecision) {
                                    if bytes <= Self.stretchCacheLimit { self.stretchedPCMCache.setValue(audio, forKey: key, cost: bytes) }
                                } else if bytes <= Self.originalCacheLimit {
                                    self.pcmCache.setValue(audio, forKey: req.fileKey, cost: bytes)
                                }
                            }
                        },
                        completed: { [weak self] audio, finalDecision in
                            guard let self else { return }
                            if self.isLoudnessMatchingEnabled,
                               !audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring) {
                                waveformQueue.async { [weak self, weak audio] in
                                    guard let self, self.isLoudnessMatchingEnabled,
                                          let audio, let measured = audio.measureRetainedLoudness() else { return }
                                    self.acceptRetainedLoudnessMeasurement(
                                        measured, for: audio,
                                        key: self.loudnessKey(fileKey: key, sampleRate: sampleRate, decision: finalDecision)
                                    )
                                }
                            }
                            if wave == nil, Self.canReuseSourcePCM(audio, decision: finalDecision) {
                                self.finishPCMOverview(for: audio)
                            }
                        })
                } catch AudioTimeStretchError.cancelled {
                    return
                } catch {
                    self?.commitError(entry: entry, message: "Could not decode or render audio file.", requestID: requestID)
                }
            }
        }
    }

    static func decodeAudio(
        _ request: AudioRequest, original: StreamableStereoAudio?, keepGoing: @escaping () -> Bool, shouldContinueLoop: @escaping () -> Bool,
        cachedLoudnessGain: (TempoAdaptationDecision) -> Float? = { _ in nil },
        loudnessGainApplicationEnabled: () -> Bool = { true },
        present: @escaping (StreamableStereoAudio, TempoAdaptationDecision, Int, Bool, TimeInterval) -> Void,
        cache: (StreamableStereoAudio, TempoAdaptationDecision) -> Void, completed: (StreamableStereoAudio, TempoAdaptationDecision) -> Void
    ) throws {
        let sampleRate = request.sampleRate
        let preroll = max(1, Int(sampleRate * 0.5))
        let block = max(8192, Int(sampleRate))
        let open = { try StereoFileDecoder(url: request.entry.url, sampleRate: sampleRate, maxReadFrames: block) }
        // Reusing native-rate original PCM gives the same AU input and exact output length as disk.
        let memory = original.flatMap { $0.metadata.sampleRate == sampleRate ? $0 : nil }
        let decoder = try memory == nil ? open() : nil
        let sourceMeta = memory?.metadata ?? decoder!.metadata
        // Re-evaluate whenever duration was unknown at initial request time (handles both stretched & initially-ineligible cases).
        let decision = (request.config.isEnabled && request.metadata?.duration == nil && original == nil)
            ? TempoAdaptationPolicy.evaluate(entry: request.entry, metadata: request.metadata,
                                             config: request.config, overrideDuration: sourceMeta.duration)
            : request.decision
        if !decision.willStretch, let original {
            present(original, decision, frame(for: request.startNormalized, total: original.loadedFrames), false, sourceMeta.duration)
            completed(original, decision)
            return
        }
        let rate = decision.stretchParameters?.rate
        let duration = sourceMeta.duration / (rate ?? 1)
        let metadata = AudioMetadata(
            duration: duration, sampleRate: sourceMeta.sampleRate, channelCount: sourceMeta.channelCount,
            bitDepth: sourceMeta.bitDepth, formatLabel: sourceMeta.formatLabel
        )
        let estimate = max(1, Int((duration * sampleRate).rounded()))
        let desiredStart = frame(for: request.startNormalized, total: estimate)
        let retainLimit = rate == nil ? originalCacheLimit : stretchCacheLimit
        let isLong = estimate > retainLimit / (MemoryLayout<Float>.stride * 2)
        let rolling = isLong && request.autoPlay
            ? RollingStereoPCM(capacity: max(preroll * 4, block + preroll), timelineOffset: desiredStart, sampleRate: sampleRate) : nil
        let audio = StreamableStereoAudio(sampleRate: sampleRate, totalEstimatedFrames: estimate,
                                          metadata: metadata, cacheKey: request.fileKey, rolling: rolling)
        let cachedFinalLoudnessGain = cachedLoudnessGain(decision)
        if let cachedFinalLoudnessGain {
            audio.measuredLoudnessGain.store(cachedFinalLoudnessGain, ordering: .releasing)
            if loudnessGainApplicationEnabled() {
                audio.previewGain.store(cachedFinalLoudnessGain, ordering: .releasing)
            }
            audio.hasFinalLoudnessMeasurement.store(true, ordering: .releasing)
        }
        if isLong && !request.autoPlay {
            present(audio, decision, 0, true, sourceMeta.duration)
            return
        }
        var published = false
        var pass = 0
        var skip = rolling == nil ? 0 : desiredStart
        let loudnessMeter = request.loudnessMatchingEnabled && cachedFinalLoudnessGain == nil
            ? IntegratedLoudnessMeter(sampleRate: sampleRate) : nil
        var loudnessFrames = 0
        var nextPartialLoudnessUpdate = preroll
        let loudnessUpdateStride = max(1, Int((sampleRate * 0.1).rounded()))

        func publishLoudnessGain(final: Bool) {
            guard let loudnessMeter else { return }
            if !final && audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring) { return }
            let measured = loudnessMeter.measurement()
            var target = measured.targetGain
            // A partial file cannot yet prove that a boost is peak-safe. Loud portions can still
            // be attenuated immediately; boosts wait for the complete first pass and measured peak.
            if !final { target = min(target, 1) }
            audio.measuredLoudnessGain.store(target, ordering: .releasing)
            if final { audio.hasFinalLoudnessMeasurement.store(true, ordering: .releasing) }
            if loudnessGainApplicationEnabled() {
                audio.previewGain.store(target, ordering: .releasing)
            }
        }

        func recordLoudness(left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>) {
            guard pass == 0, loudnessMeter != nil else { return }
            loudnessMeter?.append(left: left, right: right)
            loudnessFrames += min(left.count, right.count)
            guard loudnessFrames >= nextPartialLoudnessUpdate else { return }
            publishLoudnessGain(final: false)
            // Recomputing gated loudness scans accumulated blocks; geometric throttling keeps
            // long rolling files O(n) overall while still converging early in playback.
            nextPartialLoudnessUpdate = max(nextPartialLoudnessUpdate * 2, loudnessFrames + loudnessUpdateStride)
        }

        while keepGoing() && rolling?.isStopped != true {
            let passStart = rolling?.produced ?? 0

            func maybePresent() {
                let start = rolling == nil ? desiredStart : 0
                if request.autoPlay && !published && audio.loadedFrames - start >= preroll {
                    published = true
                    present(audio, decision, start, isLong, sourceMeta.duration)
                }
            }

            func sendRolling(left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>) throws {
                guard let rolling, keepGoing(), !rolling.isStopped else { throw AudioTimeStretchError.cancelled }
                let count = min(left.count, right.count)
                let drop = min(count, skip)
                skip -= drop
                let rem = count - drop
                if rem == 0 { return }
                if pass > 0 {
                    guard rolling.waitForLoopOrStop(
                        passStart: passStart, preroll: preroll,
                        keepGoing: keepGoing, shouldContinueLoop: shouldContinueLoop
                    ) else { throw AudioTimeStretchError.cancelled }
                }
                let lSlice = UnsafeBufferPointer(start: left.baseAddress!.advanced(by: drop), count: rem)
                let rSlice = UnsafeBufferPointer(start: right.baseAddress!.advanced(by: drop), count: rem)
                guard rolling.append(left: lSlice, right: rSlice, keepGoing: keepGoing) else {
                    throw AudioTimeStretchError.cancelled
                }
                recordLoudness(left: lSlice, right: rSlice)
                maybePresent()
            }

            let sendArrays: ([Float], [Float], Bool) throws -> Void = { left, right, _ in
                guard keepGoing(), rolling?.isStopped != true else { throw AudioTimeStretchError.cancelled }
                if rolling != nil {
                    try left.withUnsafeBufferPointer { lBuf in
                        try right.withUnsafeBufferPointer { rBuf in
                            try sendRolling(left: lBuf, right: rBuf)
                        }
                    }
                } else {
                    left.withUnsafeBufferPointer { lBuf in
                        right.withUnsafeBufferPointer { rBuf in
                            recordLoudness(left: lBuf, right: rBuf)
                        }
                    }
                    audio.appendChunk(left: left, right: right, isFinal: false)
                    maybePresent()
                }
            }

            if let rate, let memory {
                try AudioTimeStretcher.streamStretchedStereo(from: memory, rate: rate,
                    isCancelled: { !keepGoing() || rolling?.isStopped == true }, onChunk: sendArrays)
            } else {
                let input = try (pass == 0 ? decoder : nil) ?? open()
                if let rate {
                    try AudioTimeStretcher.streamStretchedStereo(decoder: input, rate: rate,
                        isCancelled: { !keepGoing() || rolling?.isStopped == true }, onChunk: sendArrays)
                } else {
                    if skip > 0 && sourceMeta.sampleRate == sampleRate { try input.seekNative(to: skip); skip = 0 }
                    var want = preroll
                    while keepGoing() && rolling?.isStopped != true {
                        let pcm = try input.read(upTo: want)
                        let count = Int(pcm.frameLength)
                        if count == 0 { break }
                        let channels = pcm.floatChannelData!
                        let lBuf = UnsafeBufferPointer(start: channels[0], count: count)
                        let rBuf = UnsafeBufferPointer(start: channels[1], count: count)
                        if rolling != nil {
                            try sendRolling(left: lBuf, right: rBuf)
                        } else {
                            recordLoudness(left: lBuf, right: rBuf)
                            audio.appendChunk(left: Array(lBuf), right: Array(rBuf), isFinal: false)
                            maybePresent()
                        }
                        want = block
                    }
                }
            }
            guard keepGoing(), rolling?.isStopped != true else { return }
            guard audio.loadedFrames > passStart else { throw StereoFileDecoder.DecodeError.invalidFormat }
            if let rolling {
                if pass == 0 {
                    rolling.completeFirstPass()
                    // A rolling decode that began mid-file has not measured the skipped head. Its
                    // attenuation is still useful, but boosts/final reuse wait for a full zero-based pass.
                    publishLoudnessGain(final: desiredStart == 0)
                    cache(audio, decision)
                    if !published { published = true; present(audio, decision, 0, isLong, sourceMeta.duration) }
                }
                pass += 1
            } else {
                audio.markFinal()
                publishLoudnessGain(final: true)
                cache(audio, decision)
                if !published { present(audio, decision, frame(for: request.startNormalized, total: audio.loadedFrames), false, sourceMeta.duration) }
                completed(audio, decision)
                return
            }
        }
    }

    /// Rolling playback is deliberately playback-paced, so measuring it alone would withhold
    /// safe boosts until the end of a long first audition. A utility-thread second pass measures
    /// the complete signal quickly; the tiny session cache
    /// makes that one-time scan reusable by later seeks. Stretched files are measured after an
    /// independent render through the same Apple time/pitch path rather than approximated from source.
    private func startRollingLoudnessScan(for request: AudioRequest, decision: TempoAdaptationDecision, audio: StreamableStereoAudio) {
        guard request.loudnessMatchingEnabled, audio.rolling != nil,
              !audio.hasFinalLoudnessMeasurement.load(ordering: .acquiring) else { return }
        loudnessScanQueue.async { [weak self, weak audio] in
            guard let self, let audio, let rolling = audio.rolling else { return }
            do {
                let scanFrames = max(8192, Int(request.sampleRate))
                let scanner = try StereoFileDecoder(url: request.entry.url, sampleRate: request.sampleRate,
                                                    maxReadFrames: scanFrames)
                let meter = IntegratedLoudnessMeter(sampleRate: request.sampleRate)
                var reachedEOF = false
                if let stretch = decision.stretchParameters {
                    try AudioTimeStretcher.streamStretchedStereo(
                        decoder: scanner, rate: stretch.rate,
                        isCancelled: { !self.canProduce(request.id) || rolling.isStopped }
                    ) { left, right, isFinal in
                        meter.append(left: left, right: right)
                        if isFinal { reachedEOF = true }
                    }
                } else {
                    while self.canProduce(request.id), !rolling.isStopped {
                        let pcm = try scanner.read(upTo: scanFrames)
                        let count = Int(pcm.frameLength)
                        if count == 0 { reachedEOF = true; break }
                        let channels = pcm.floatChannelData!
                        meter.append(left: UnsafeBufferPointer(start: channels[0], count: count),
                                     right: UnsafeBufferPointer(start: channels[1], count: count))
                    }
                }
                guard reachedEOF else { return }
                let measured = meter.measurement()
                guard measured.measuredFrames > 0 else { return }
                audio.measuredLoudnessGain.store(measured.targetGain, ordering: .releasing)
                audio.hasFinalLoudnessMeasurement.store(true, ordering: .releasing)
                self.applyPreviewGainIfLoudnessEnabled(measured.targetGain, for: audio)
                self.loudnessGainCache.setValue(
                    measured.targetGain,
                    forKey: self.loudnessKey(fileKey: request.fileKey, sampleRate: request.sampleRate, decision: decision),
                    cost: 1
                )
            } catch {
                // Preview remains usable with the rolling pass's conservative partial measurement.
            }
        }
    }

    private static func frame(for progress: Double, total: Int) -> Int {
        min(max(0, total - 1), Int(Double(total) * progress))
    }

    private func canProduce(_ request: UInt64) -> Bool {
        state.withLock { request == $0.currentRequestID || request == $0.playingRequestID }
    }

    @discardableResult
    private func publishAudio(_ audio: StreamableStereoAudio, sourceDuration: TimeInterval, wave: WaveformData?,
                              state tempoState: PreviewTempoState, start: Int, request: AudioRequest) -> Bool {
        let wave = wave.map { WaveformData(peaks: $0.peaks, duration: audio.playbackDuration) }
        let result: (committed: Bool, prevRolling: RollingStereoPCM?) = state.withLock { s in
            guard s.currentRequestID == request.id else { return (false, nil) }
            let prev = s.activeMedia.audioStream?.rolling
            s.activeMedia = .audio(stream: audio, sourceDuration: sourceDuration)
            s.currentTempoState = tempoState
            s.currentContent = .audio(entry: request.entry, metadata: audio.metadata, waveform: wave)
            s.pendingStart = false
            if request.autoPlay {
                renderer.trigger(audio: audio, startFrame: start, looping: s.isLooping)
                s.playingRequestID = request.id
            }
            return (true, prev)
        }
        if let prev = result.prevRolling, prev !== audio.rolling {
            prev.finishVoice()
            prev.wakeProducer()
        }
        if result.committed { emitSnapshot() }
        return result.committed
    }

    private static func canReuseSourcePCM(_ audio: StreamableStereoAudio, decision: TempoAdaptationDecision) -> Bool {
        // Only an untransformed stereo decode has the same peaks as the file. The waveform is
        // in source coordinates even when preview tempo or the output device's rate changes.
        !decision.willStretch && audio.rolling == nil && audio.metadata.channelCount == 2
            && audio.sampleRate == audio.metadata.sampleRate
    }

    private func enqueueFileOverview(for audio: StreamableStereoAudio, entry: FileEntry) {
        waveformQueue.async { [weak self, weak audio] in
            guard let self, let audio else { return }
            if let wave = self.waveformGenerator.generateWaveform(for: entry.url, cacheKey: audio.cacheKey,
                                                                   isCancelled: { !self.wantsWaveform(for: audio) }) {
                self.attachWaveform(wave, to: audio)
            }
        }
    }

    private func finishPCMOverview(for audio: StreamableStereoAudio) {
        guard audio.isFullyLoaded, wantsWaveform(for: audio) else { return }
        let cached = waveformGenerator.cachedWaveform(for: audio.cacheKey)
        let wave = cached ?? waveformGenerator.compute(from: audio, duration: audio.playbackDuration)
        if cached == nil { waveformGenerator.store(wave, for: audio.cacheKey) }
        attachWaveform(wave, to: audio)
    }

    private static func wantsWaveform(for audio: StreamableStereoAudio, in s: borrowing SessionState) -> Bool {
        // A warm seek can change the transport generation without changing the overview's owner.
        guard s.activeMedia.audioStream === audio, let entry = s.currentEntry,
              case .audio(_, _, nil) = s.currentContent else { return false }
        let key = audio.cacheKey
        return entry.path == key.path && entry.fileSize == key.fileSize && entry.modificationTime == key.mtime
    }

    private func wantsWaveform(for audio: StreamableStereoAudio) -> Bool {
        state.withLock { Self.wantsWaveform(for: audio, in: $0) }
    }

    private func loudnessKey(fileKey: FileCacheKey, sampleRate: Double, decision: TempoAdaptationDecision) -> PreviewLoudnessCacheKey {
        let stretch = decision.stretchParameters
        return PreviewLoudnessCacheKey(fileKey: fileKey, sampleRate: sampleRate,
                                       sourceBPM: stretch?.sourceBPM, targetBPM: stretch?.targetBPM)
    }

    private func stretchKey(for request: AudioRequest, decision: TempoAdaptationDecision) -> StretchedCacheKey? {
        guard let params = decision.stretchParameters else { return nil }
        return StretchedCacheKey(fileKey: request.fileKey, sourceBPM: params.sourceBPM,
                                 targetBPM: params.targetBPM, sampleRate: request.sampleRate)
    }

    // MARK: - MIDI Preview Pipeline

    private func handleMIDIPreview(entry: FileEntry, autoPlay: Bool, requestID: UInt64, startNormalized: Double = 0) {
        let key = FileCacheKey(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime)
        if let cached = midiCache.value(forKey: key) {
            commitMIDI(entry: entry, data: cached, autoPlay: autoPlay, requestID: requestID, startNormalized: startNormalized)
            return
        }

        decodeQueue.async { [weak self] in
            guard let self, self.isCurrent(requestID) else { return }
            do {
                let parsed = try MIDIFileParser.parse(url: entry.url)
                guard self.isCurrent(requestID) else { return }
                let score = MIDIPreviewScore(data: parsed)
                self.midiCache.setValue(score, forKey: key, cost: score.cacheCost)
                self.commitMIDI(entry: entry, data: score, autoPlay: autoPlay, requestID: requestID, startNormalized: startNormalized)
            } catch {
                self.commitError(entry: entry, message: "Could not parse MIDI file.", requestID: requestID)
            }
        }
    }

    private func commitMIDI(entry: FileEntry, data score: MIDIPreviewScore, autoPlay: Bool, requestID: UInt64, startNormalized: Double) {
        let committed = state.withLock { s -> Bool in
            guard s.currentRequestID == requestID else { return false }
            s.activeMedia = .midi(score: score, instrumentPrepared: false)
            s.currentContent = .midi(entry: entry, data: score.data)
            s.currentTempoState = MIDIPreviewTiming(data: score.data, config: s.currentTempoConfig).tempoState
            return true
        }
        guard committed else { return }
        if autoPlay {
            startMIDI(score, entry: entry, startNormalized: startNormalized, requestID: requestID)
        } else {
            emitSnapshot()
        }
    }

    private func startMIDI(_ score: MIDIPreviewScore, entry: FileEntry, startNormalized: Double, requestID: UInt64,
                           prepared: MIDIPlayer.PreparedStart? = nil) {
        let offset = score.data.duration * startNormalized
        if score.prefersAsyncSeek, offset > 0, offset < score.data.duration, prepared == nil {
            decodeQueue.async { [weak self] in
                guard let self, self.isCurrent(requestID),
                      let ready = MIDIPlayer.prepareSeek(score, offset: offset, isCancelled: { !self.isCurrent(requestID) })
                else { return }
                self.startMIDI(score, entry: entry, startNormalized: startNormalized, requestID: requestID, prepared: ready)
            }
            return
        }
        let vol = volume
        host.queue.async { [weak self] in
            guard let self, self.isCurrent(requestID) else { return }
            guard self.host.ensureRunningLocked(needsMIDI: true, volume: vol) else {
                self.commitError(entry: entry, message: "Could not start audio output.", requestID: requestID)
                return
            }
            guard self.isCurrent(requestID) else { return }
            let committed = self.state.withLock { s -> Bool in
                guard s.currentRequestID == requestID else { return false }
                let timing = MIDIPreviewTiming(data: score.data, config: s.currentTempoConfig)
                self.midiPlayer.play(score, from: offset, rate: timing.rate, looping: s.isLooping, prepared: prepared)
                s.activeMedia = .midi(score: score, instrumentPrepared: true)
                s.pendingStart = false
                return true
            }
            if committed {
                self.emitSnapshot()
                if !self.midiPlayer.isPlaying { self.host.scheduleVisibleIdlePauseLocked(after: 2.0) }
            }
        }
    }

    private func handleNonPlayablePreview(entry: FileEntry, requestID: UInt64) {
        let sizeStr = ByteCountFormatter.string(fromByteCount: entry.fileSize, countStyle: .file)
        let ext = entry.fileExtension.uppercased()
        let info = "\(entry.category.displayName)\(ext.isEmpty ? "" : " (\(ext))") · \(sizeStr)"
        let committed = state.withLock { s -> Bool in
            guard s.currentRequestID == requestID else { return false }
            s.activeMedia = .none
            s.currentContent = .nonPlayable(entry: entry, infoText: info)
            return true
        }
        if committed { emitSnapshot() }
    }

    private func attachWaveform(_ wave: WaveformData, to audio: StreamableStereoAudio) {
        let committed = state.withLock { s -> Bool in
            guard Self.wantsWaveform(for: audio, in: s), let entry = s.currentEntry else { return false }
            s.currentContent = .audio(entry: entry, metadata: audio.metadata,
                                      waveform: WaveformData(peaks: wave.peaks, duration: audio.playbackDuration))
            return true
        }
        if committed { emitSnapshot() }
    }

    private func commitError(entry: FileEntry, message: String, requestID: UInt64) {
        let result: (committed: Bool, rolling: RollingStereoPCM?) = state.withLock { s in
            guard s.currentRequestID == requestID else { return (false, nil) }
            let rolling = s.activeMedia.audioStream?.rolling
            s.playingRequestID = nil
            s.pendingStart = false
            renderer.stop()
            midiPlayer.stop()
            s.activeMedia = .none
            if entry.isPreviewableMIDI { s.currentTempoState = .inactive }
            s.currentContent = .error(entry: entry, message: message)
            return (true, rolling)
        }
        guard result.committed else { return }
        result.rolling?.finishVoice()
        result.rolling?.wakeProducer()
        emitSnapshot()
        scheduleVisibleIdlePause(after: 2.0)
    }

    private func isCurrent(_ requestID: UInt64) -> Bool {
        state.withLock { $0.currentRequestID == requestID }
    }

    private func emitSnapshot() {
        guard onSnapshotChange != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onSnapshotChange?(self.snapshot)
        }
    }
}
