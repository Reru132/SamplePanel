import Foundation
import OSLog

public enum BackgroundAnalysisPhase: Equatable, Sendable {
    case idle
    case paused
    case scanningMetadata
    case extractingEmbeddings
    case analyzingMusicalProperties
    case storageError
    case waitingForRetry

    public var displayLabel: String {
        switch self {
        case .idle: return "Idle"
        case .paused: return "Paused"
        case .scanningMetadata: return "Reading Metadata…"
        case .extractingEmbeddings: return "Indexing Audio Features…"
        case .analyzingMusicalProperties: return "Analyzing BPM, Key & Root…"
        case .storageError: return "Analysis storage unavailable"
        case .waitingForRetry: return "Some files are pending · retry on next library update or inspection"
        }
    }
}

/// Event-driven, single background worker. Header metadata comes first, then a bounded
/// batch of single-decode feature and/or DSP jobs. Committed file signatures survive cancellation.
public final class BackgroundAnalysisCoordinator: @unchecked Sendable {
    public static let metadataDidUpdateNotification = Notification.Name("GlintMetadataDidUpdate")
    public static let progressDidChangeNotification = Notification.Name("GlintAnalysisProgressDidChange")
    public static let updatedPathsUserInfoKey = "updatedPaths"
    private static let logger = Logger(subsystem: "Glint", category: "Analysis")

    private let searchIndex: SQLiteSearchIndex
    private let settingsStore: SettingsStore
    private let activeLibraryIDsProvider: @Sendable () -> Set<UUID>

    private let lock = NSLock()
    private var workerTask: Task<Void, Never>?
    private var needsAnotherPass = false
    private var isPausedByUser = false
    private var isInteractiveBusy = false
    private var isPanelVisible = false
    private var currentPhaseValue: BackgroundAnalysisPhase = .idle
    private var isStopped = false
    private var activeScanCount = 0
    private var scheduleAfterScans = false

    public init(
        searchIndex: SQLiteSearchIndex,
        settingsStore: SettingsStore,
        activeLibraryIDsProvider: @escaping @Sendable () -> Set<UUID>
    ) {
        self.searchIndex = searchIndex
        self.settingsStore = settingsStore
        self.activeLibraryIDsProvider = activeLibraryIDsProvider
    }

    deinit { stop() }

    public var currentPhase: BackgroundAnalysisPhase { lock.withLock { currentPhaseValue } }
    private var paused: Bool { isPausedByUser || !settingsStore.settings.backgroundAnalysisEnabled }
    public var isPaused: Bool { lock.withLock { paused } }

    public func setInteractiveActivityBusy(_ busy: Bool) {
        lock.withLock { isInteractiveBusy = busy }
    }

    public func setPanelVisible(_ visible: Bool) {
        lock.withLock { isPanelVisible = visible }
    }

    public func setPaused(_ paused: Bool) {
        let didTransition = lock.withLock {
            guard !isStopped, isPausedByUser != paused else { return false }
            isPausedByUser = paused
            if paused {
                workerTask?.cancel()
                currentPhaseValue = .paused
            }
            return true
        }
        guard didTransition else { return }
        if paused { postProgressChanged() }
        else { scheduleAnalysis() }
    }

    public func stop() {
        lock.withLock {
            isStopped = true
            workerTask?.cancel()
            currentPhaseValue = .idle
        }
    }

    /// Progressive scans make rows visible before the scan finishes. Keep the heavy analysis
    /// worker from competing with that scan; scan completion schedules the deferred pass.
    public func beginLibraryScan() {
        lock.withLock {
            activeScanCount += 1
            if workerTask != nil { scheduleAfterScans = true }
            workerTask?.cancel()
        }
    }

    public func endLibraryScan() {
        let shouldSchedule = lock.withLock {
            if activeScanCount > 0 { activeScanCount -= 1 }
            guard activeScanCount == 0, scheduleAfterScans else { return false }
            scheduleAfterScans = false
            return true
        }
        if shouldSchedule { scheduleAnalysis() }
    }

    /// Keep ownership of a cancelled worker until it has committed its completed batch and exited.
    public func scheduleAnalysis() {
        let phaseChanged = lock.withLock {
            guard !isStopped else { return false }
            guard !paused else {
                let changed = currentPhaseValue != .paused
                currentPhaseValue = .paused
                return changed
            }
            guard activeScanCount == 0 else {
                scheduleAfterScans = true
                return false
            }
            if workerTask != nil {
                needsAnotherPass = true
            } else {
                needsAnotherPass = false
                workerTask = Task.detached(priority: .background) { [weak self] in await self?.runWorker() }
            }
            return false
        }
        if phaseChanged { postProgressChanged() }
    }

    public func handleVolumeUnmounted() {
        lock.withLock { workerTask?.cancel() }
        scheduleAnalysis()
    }

    private func runWorker() async {
        let terminalPhase = await runPass(includeEmbeddings: true, includeMusical: true)
        let restart = lock.withLock {
            currentPhaseValue = isStopped ? .idle : (paused ? .paused : terminalPhase)
            workerTask = nil
            return needsAnotherPass && !isStopped && !paused
        }
        postProgressChanged()
        if restart { scheduleAnalysis() }
    }

    /// A deterministic pass for tests without installing a background worker.
    func runFullPassSynchronously(includeEmbeddings: Bool = true, includeMusical: Bool = true) async {
        setPhase(await runPass(includeEmbeddings: includeEmbeddings, includeMusical: includeMusical))
    }

    private func runPass(includeEmbeddings: Bool, includeMusical: Bool) async -> BackgroundAnalysisPhase {
        let libraries = activeLibraryIDsProvider().sorted { $0.uuidString < $1.uuidString }
        guard !libraries.isEmpty else { return .idle }
        var waitingForRetry = false
        do {
            for library in libraries {
                var cursor: Int64 = 0
                while shouldContinue() {
                    let metaLimit = lock.withLock { isPanelVisible ? 64 : 192 }
                    let jobs = try await searchIndex.metadataJobs(activeLibraryIDs: [library], after: cursor, limit: metaLimit)
                    guard let last = jobs.last else { break }
                    cursor = last.id
                    setPhase(.scanningMetadata)
                    var records: [FileMetadataRecord] = []
                    for job in jobs {
                        guard shouldContinue() else { break }
                        if FileManager.default.fileExists(atPath: job.entry.path) {
                            records.append(MetadataExtractor.extractFastMetadata(for: job.entry))
                        } else {
                            waitingForRetry = true
                        }
                    }
                    if !records.isEmpty {
                        try await searchIndex.upsertMetadata(records)
                        postMetadataUpdated(paths: records.map(\.path))
                        postProgressChanged()
                    }
                    await Task.yield()
                }
            }

            // One warm model across batches and roots, released when the pass drains.
            var session: AudioFeatureExtractor.BatchSession?
            for library in libraries {
                var cursor: Int64 = 0
                while shouldContinue() {
                    let jobs = try await searchIndex.audioJobs(activeLibraryIDs: [library], after: cursor, limit: 16,
                                                               embeddings: includeEmbeddings, musical: includeMusical)
                    guard let last = jobs.last else { break }
                    cursor = last.id
                    let batchNeedsEmbedding = jobs.contains(where: \.needsEmbedding)
                    if !batchNeedsEmbedding {
                        // Drop warm CoreML FeaturePrint immediately when only DSP musical jobs remain.
                        session = nil
                    }
                    setPhase(batchNeedsEmbedding ? .extractingEmbeddings : .analyzingMusicalProperties)
                    var embeddings: [EmbeddingWriteRecord] = []
                    var musical: [MusicalAnalysisCommitRecord] = []
                    for job in jobs {
                        guard shouldContinue() else { break }
                        if job.needsEmbedding, session == nil { session = AudioFeatureExtractor.BatchSession() }
                        var didWork = false
                        do {
                            let result = try await Self.analyze(job, session: session)
                            didWork = result.didWork
                            waitingForRetry = waitingForRetry || (job.needsEmbedding && result.embedding == nil) ||
                                (job.needsMusical && result.musical == nil)
                            if let feature = result.embedding { embeddings.append(feature) }
                            if let properties = result.musical { musical.append(properties) }
                        } catch is CancellationError {
                            break
                        }
                        // Duty-cycle real DSP/ML work without sleeping on missing/offline files.
                        if didWork {
                            let delay = lock.withLock { isInteractiveBusy ? 35 : isPanelVisible ? 18 : 3 }
                            try? await Task.sleep(for: .milliseconds(delay))
                        }
                    }
                    try await commit(embeddings: embeddings, musical: musical)
                }
            }
            return waitingForRetry ? .waitingForRetry : .idle
        } catch {
            // Never claim progress on rollback. A later indexing/settings event can retry storage;
            // do not spin on a full/locked DB or mislabel good files as failed.
            Self.logger.error("Background analysis could not access the index: \(error.localizedDescription, privacy: .private)")
            return .storageError
        }
    }

    /// An explicit inspector request retries failures without discarding valid cached results.
    public func analyzeFileOnDemand(
        _ entry: FileEntry, includeEmbedding: Bool = true, includeMusical: Bool = true
    ) async -> FileMetadataRecord {
        let cached = await searchIndex.metadata(forPath: entry.path)
        let current = cached.flatMap { $0.matchesFile(entry) ? $0 : nil }
        let meta = current ?? MetadataExtractor.extractFastMetadata(for: entry)
        do {
            try Task.checkCancellation()
            if current == nil, FileManager.default.fileExists(atPath: entry.path) {
                try await searchIndex.upsertMetadata([meta])
                postMetadataUpdated(paths: [entry.path])
                postProgressChanged()
            }
            let featureStatus = await searchIndex.embeddingStatus(for: entry)
            var source = entry
            source.metadata = meta
            let needsMusicalOnDemand = includeMusical && meta.needsOnDemandMusicalAnalysis(category: entry.category)
            let job = SQLiteSearchIndex.AnalysisJob(
                id: 0, entry: source,
                needsEmbedding: includeEmbedding && entry.isPreviewableAudio && (featureStatus == .pending || featureStatus == .failed),
                needsMusical: needsMusicalOnDemand
            )
            let result = try await Self.analyze(job, session: nil)
            try await commit(embeddings: result.embedding.map { [$0] } ?? [], musical: result.musical.map { [$0] } ?? [])
        } catch is CancellationError {
            return meta
        } catch {
            Self.logger.error("On-demand analysis could not write the index: \(error.localizedDescription, privacy: .private)")
        }
        return await searchIndex.metadata(forPath: entry.path).flatMap { $0.matchesFile(entry) ? $0 : nil } ?? meta
    }

    private static func analyze(_ job: SQLiteSearchIndex.AnalysisJob, session: AudioFeatureExtractor.BatchSession?) async throws
        -> (embedding: EmbeddingWriteRecord?, musical: MusicalAnalysisCommitRecord?, didWork: Bool) {
        let entry = job.entry
        guard job.needsEmbedding || job.needsMusical, FileManager.default.fileExists(atPath: entry.path) else {
            return (nil, nil, false)
        }
        let now = Date().timeIntervalSince1970
        let source = FileCacheKey(path: entry.path, fileSize: entry.fileSize, mtime: entry.modificationTime)
        func embeddingWrite(_ status: AnalysisStatus, _ feature: ExtractedAudioEmbedding? = nil) -> EmbeddingWriteRecord? {
            guard job.needsEmbedding else { return nil }
            return EmbeddingWriteRecord(path: source.path, fileSize: source.fileSize, mtime: source.mtime,
                                        modelVersion: FileMetadataRecord.currentEmbeddingModelVersion,
                                        dimensions: feature?.dimensions ?? 0, vectorFloat16Data: feature?.vectorFloat16Data ?? Data(),
                                        status: status, updatedAt: now)
        }
        func musicalWrite(_ result: MusicalAnalysisOutcome) -> MusicalAnalysisCommitRecord? {
            guard job.needsMusical else { return nil }
            return MusicalAnalysisCommitRecord(path: source.path, bpm: result.bpm, bpmConfidence: result.bpmConfidence,
                                               musicalKey: result.musicalKey, keyConfidence: result.keyConfidence,
                                               rootNote: result.rootNote, rootNoteConfidence: result.rootNoteConfidence,
                                               bpmConflictNote: result.bpmConflictNote,
                                               rejectsAnalyzedBPM: result.rejectsAnalyzedBPM, status: result.status,
                                               updatedAt: now, source: source)
        }
        let loaded: (samples: [Float], sampleRate: Double, fileDuration: TimeInterval)
        do {
            do {
                loaded = try AudioFeatureExtractor.loadRepresentativeMonoPCMWithDuration(from: entry.url)
            } catch where isTransientIO(error) {
                // At most one retry for transient I/O, not for a corrupt/unsupported format.
                try await Task.sleep(for: .milliseconds(50))
                loaded = try AudioFeatureExtractor.loadRepresentativeMonoPCMWithDuration(from: entry.url)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard !isTransientIO(error), FileManager.default.fileExists(atPath: entry.path) else { return (nil, nil, false) }
            if case FeatureExtractionError.emptyAudio = error {
                return (embeddingWrite(.notApplicable), musicalWrite(MusicalAnalysisOutcome(status: .notApplicable)), true)
            }
            return (embeddingWrite(.failed), musicalWrite(MusicalAnalysisOutcome(status: .failed)), true)
        }
        try Task.checkCancellation()
        // DSP and feature extraction are independent once PCM exists. Never fail DSP because ML failed.
        let musical = job.needsMusical ? musicalWrite(MusicalAnalyzer.analyze(
            monoSamples: loaded.samples, sampleRate: loaded.sampleRate, fileDuration: loaded.fileDuration, existingMetadata: entry.metadata
        )) : nil
        guard job.needsEmbedding else { return (nil, musical, true) }
        do {
            let feature = try await AudioFeatureExtractor.extractEmbedding(
                fromMonoSamples: loaded.samples, sampleRate: loaded.sampleRate, sourceLabel: entry.name, session: session
            )
            return (embeddingWrite(.done, feature), musical, true)
        } catch is CancellationError {
            return (nil, musical, true)
        } catch FeatureExtractionError.noFeaturesProduced {
            // The model can transiently yield nothing even for valid PCM. Keep the job retryable
            // after the bounded cold-start retries; the DSP result can still be committed.
            return (nil, musical, true)
        } catch FeatureExtractionError.unusableFeatures {
            return (embeddingWrite(.notApplicable), musical, true)
        } catch {
            // Empty-yield initialization retries are already bounded inside FeaturePrintExecutor.
            return (embeddingWrite(.failed), musical, true)
        }
    }

    private static func isTransientIO(_ error: Error) -> Bool {
        var underlying: NSError? = error as NSError
        // AVAudioFile can wrap a filesystem error in an audio-framework error.
        for _ in 0..<4 {
            guard let cause = underlying else { break }
            if cause.domain == NSPOSIXErrorDomain {
                return [EACCES, EPERM, EAGAIN, EBUSY, EINTR, EIO, ENOENT, ENODEV, ENXIO,
                        ESTALE, ETIMEDOUT, ENETDOWN, ENETUNREACH, ENOTCONN].contains(Int32(clamping: cause.code))
            }
            if cause.domain == NSCocoaErrorDomain &&
                [NSFileReadNoSuchFileError, NSFileReadNoPermissionError].contains(cause.code) { return true }
            underlying = cause.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    private func shouldContinue() -> Bool {
        !Task.isCancelled && lock.withLock { !isStopped && !paused }
    }

    private func setPhase(_ phase: BackgroundAnalysisPhase) {
        let changed = lock.withLock {
            guard !isStopped, !paused, !Task.isCancelled, currentPhaseValue != phase else { return false }
            currentPhaseValue = phase
            return true
        }
        if changed { postProgressChanged() }
    }

    private func commit(embeddings: [EmbeddingWriteRecord], musical: [MusicalAnalysisCommitRecord]) async throws {
        guard !embeddings.isEmpty || !musical.isEmpty else { return }
        try await searchIndex.commitAudioAnalysis(embeddings: embeddings, musical: musical)
        postMetadataUpdated(paths: musical.map(\.path))
        postProgressChanged()
    }

    private func postMetadataUpdated(paths: [String]) {
        guard !paths.isEmpty else { return }
        NotificationCenter.default.post(name: Self.metadataDidUpdateNotification, object: self,
                                        userInfo: [Self.updatedPathsUserInfoKey: paths])
    }

    private func postProgressChanged() {
        NotificationCenter.default.post(name: Self.progressDidChangeNotification, object: self)
    }
}
