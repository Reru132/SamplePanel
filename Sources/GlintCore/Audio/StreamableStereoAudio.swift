import Foundation
import Synchronization

/// Immutable PCM chunks published to the audio reader; the owning stream keeps them alive.
private final class StereoChunk {
    let start: Int
    let count: Int
    let left: [Float]
    let right: [Float]
    let next = Atomic<UnsafeRawPointer?>(nil)

    init(start: Int, left: [Float], right: [Float]) {
        self.start = start
        self.count = min(left.count, right.count)
        self.left = left
        self.right = right
    }
}

/// One producer and one audio consumer. This storage is never shared with the cache or reused
/// by a new voice: seeking/restarting a long file creates a new stream and read cursor.
final class RollingStereoPCM: @unchecked Sendable {
    let capacity: Int
    let timelineOffset: Int
    let sampleRate: Double
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private let written = Atomic<Int>(0)
    private let consumed = Atomic<Int>(0)
    private let firstEnd = Atomic<Int>(0)
    private let stopped = Atomic<Bool>(false)
    // Control/producer-only condition variable; NEVER acquired by the real-time audio reader or `finishVoice()`.
    private let producerWait = NSCondition()

    init(capacity: Int, timelineOffset: Int, sampleRate: Double = 48_000) {
        self.capacity = capacity
        self.timelineOffset = timelineOffset
        self.sampleRate = max(8_000, sampleRate)
        left = .allocate(capacity: capacity)
        right = .allocate(capacity: capacity)
        left.initialize(repeating: 0, count: capacity)
        right.initialize(repeating: 0, count: capacity)
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    var produced: Int { written.load(ordering: .acquiring) }
    var bufferedFrames: Int { produced - consumed.load(ordering: .acquiring) }
    func hasConsumedPast(_ frame: Int) -> Bool { consumed.load(ordering: .acquiring) > frame }

    func readyToResume(at frame: Int, cycleStart: Int, minimum: Int) -> Bool {
        let available = produced
        let end = endOfCycle(start: cycleStart)
        return available - frame >= minimum || available >= end
    }

    private func endOfCycle(start: Int) -> Int {
        let first = firstEnd.load(ordering: .acquiring)
        return first == 0 ? Int.max : (start == 0 ? first : start + first + timelineOffset)
    }

    // Called only before this ring has been published to its single render consumer.
    func initialMagnitude() -> Float {
        guard produced > 0 else { return 0 }
        return max(abs(left[0]), abs(right[0]))
    }
    var durationFrames: Int? {
        let end = firstEnd.load(ordering: .acquiring)
        return end > 0 ? end + timelineOffset : nil
    }
    var isStopped: Bool { stopped.load(ordering: .acquiring) }
    func finishVoice() { stopped.store(true, ordering: .releasing) }

    /// Safe to call from any non-RT control or main thread to wake a waiting background producer immediately.
    func wakeProducer() {
        producerWait.lock()
        producerWait.broadcast()
        producerWait.unlock()
    }

    /// Waits off the audio thread when priming the next loop pass while Loop is currently off.
    /// Wakes immediately in 0 ms when Loop toggles on or playback stops, avoiding 40 Hz polling.
    func waitForLoopOrStop(passStart: Int, preroll: Int, keepGoing: () -> Bool, shouldContinueLoop: () -> Bool) -> Bool {
        while produced - passStart >= preroll && !shouldContinueLoop() && !hasConsumedPast(passStart) {
            guard keepGoing(), !isStopped else { return false }
            producerWait.lock()
            if keepGoing() && !isStopped && !shouldContinueLoop() && !hasConsumedPast(passStart) {
                producerWait.wait(until: Date(timeIntervalSinceNow: 0.25))
            }
            producerWait.unlock()
        }
        return keepGoing() && !isStopped
    }

    func completeFirstPass() {
        firstEnd.store(produced, ordering: .releasing)
    }

    /// Backpressure runs only on the background producer for a playing long file, never on IO/UI.
    /// Uses playback-rate-paced `NSCondition` waits (~4 Hz) with 0 ms instant wakeup on cancel/stop.
    func append(left inputL: UnsafeBufferPointer<Float>, right inputR: UnsafeBufferPointer<Float>, keepGoing: () -> Bool) -> Bool {
        let count = min(inputL.count, inputR.count)
        guard count > 0, let lBase = inputL.baseAddress, let rBase = inputR.baseAddress else { return true }
        var offset = 0
        var head = written.load(ordering: .relaxed)
        while offset < count {
            guard !isStopped, keepGoing() else { return false }
            let tail = consumed.load(ordering: .acquiring)
            let index = head % capacity
            let take = min(count - offset, capacity - index, capacity - (head - tail))
            if take == 0 {
                let targetFree = min(count - offset, max(1024, capacity / 4))
                let waitSec = min(0.25, max(0.04, Double(targetFree) / sampleRate))
                producerWait.lock()
                if !isStopped && keepGoing() && (head - consumed.load(ordering: .acquiring)) >= capacity {
                    producerWait.wait(until: Date(timeIntervalSinceNow: waitSec))
                }
                producerWait.unlock()
                continue
            }
            left.advanced(by: index).update(from: lBase + offset, count: take)
            right.advanced(by: index).update(from: rBase + offset, count: take)
            head += take
            offset += take
            written.store(head, ordering: .releasing)
        }
        return true
    }

    func append(left inputL: [Float], right inputR: [Float], keepGoing: () -> Bool) -> Bool {
        inputL.withUnsafeBufferPointer { lBuf in
            inputR.withUnsafeBufferPointer { rBuf in
                append(left: lBuf, right: rBuf, keepGoing: keepGoing)
            }
        }
    }

    func read(start: Int, cycleStart: Int, count: Int, left dstL: UnsafeMutablePointer<Float>,
              right dstR: UnsafeMutablePointer<Float>) -> (Int, Bool, Int) {
        let available = written.load(ordering: .acquiring)
        let end = endOfCycle(start: cycleStart)
        let copied = max(0, min(count, min(available, end) - start))
        var offset = 0
        while offset < copied {
            let index = (start + offset) % capacity
            let take = min(copied - offset, capacity - index)
            dstL.advanced(by: offset).update(from: left + index, count: take)
            dstR.advanced(by: offset).update(from: right + index, count: take)
            offset += take
        }
        // Release only after the reader has finished touching the ring slots.
        if copied > 0 { consumed.store(start + copied, ordering: .releasing) }
        return (copied, start + copied == end, available)
    }
}

/// Stereo Float32 for preview: retain immutable chunks for short/cacheable assets, or keep a
/// bounded read-ahead window for long assets. Only the producer and non-RT snapshots take a lock.
public final class StreamableStereoAudio: @unchecked Sendable {
    public let sampleRate: Double
    public let totalEstimatedFrames: Int
    public let metadata: AudioMetadata
    public let cacheKey: FileCacheKey
    let rolling: RollingStereoPCM?
    let previewGain = Atomic<Float>(1)
    let measuredLoudnessGain = Atomic<Float>(1)
    let hasFinalLoudnessMeasurement = Atomic<Bool>(false)
    private let appendLock = NSLock()
    private var chunks: [StereoChunk] = []
    private let firstChunk = Atomic<UnsafeRawPointer?>(nil)
    // Extent and EOF are one publication. ~extent denotes a clean end of the retained stream.
    private let extent = Atomic<Int>(0)

    public convenience init(sampleRate: Double, totalEstimatedFrames: Int, metadata: AudioMetadata, cacheKey: FileCacheKey) {
        self.init(sampleRate: sampleRate, totalEstimatedFrames: totalEstimatedFrames, metadata: metadata, cacheKey: cacheKey, rolling: nil)
    }

    init(sampleRate: Double, totalEstimatedFrames: Int, metadata: AudioMetadata, cacheKey: FileCacheKey, rolling: RollingStereoPCM?) {
        self.sampleRate = sampleRate
        self.totalEstimatedFrames = max(0, totalEstimatedFrames)
        self.metadata = metadata
        self.cacheKey = cacheKey
        self.rolling = rolling
    }

    public var loadedFrames: Int {
        let value = extent.load(ordering: .acquiring)
        return rolling?.produced ?? (value < 0 ? ~value : value)
    }
    public var isFullyLoaded: Bool { extent.load(ordering: .acquiring) < 0 }
    public var approximateMemoryBytes: Int { (rolling?.capacity ?? loadedFrames) * 2 * MemoryLayout<Float>.stride }

    var playbackDuration: TimeInterval {
        if let count = rolling?.durationFrames { return Double(count) / sampleRate }
        return isFullyLoaded ? Double(loadedFrames) / sampleRate : metadata.duration
    }

    public func appendChunk(left: [Float], right: [Float], isFinal: Bool) {
        precondition(rolling == nil)
        appendLock.withLock {
            let start = extent.load(ordering: .relaxed)
            guard start >= 0 else { return }
            let count = min(left.count, right.count)
            if count > 0 {
                let chunk = StereoChunk(start: start, left: left, right: right)
                let previous = chunks.last
                chunks.append(chunk)
                let pointer = UnsafeRawPointer(Unmanaged.passUnretained(chunk).toOpaque())
                if let previous { previous.next.store(pointer, ordering: .releasing) }
                else { firstChunk.store(pointer, ordering: .releasing) }
            }
            let end = start + count
            extent.store(isFinal ? ~end : end, ordering: .releasing)
        }
    }

    public func markFinal() { appendChunk(left: [], right: [], isFinal: true) }

    /// Snapshots array references off the IO thread without copying their sample storage.
    public func chunkSnapshot() -> (leftChunks: [[Float]], rightChunks: [[Float]], totalFrames: Int) {
        appendLock.withLock {
            (chunks.map(\.left), chunks.map(\.right), rolling == nil ? loadedFrames : 0)
        }
    }

    @discardableResult
    func measureRetainedLoudness() -> PreviewLoudnessMeasurement? {
        guard rolling == nil, isFullyLoaded else { return nil }
        let snapshot = chunkSnapshot()
        let meter = IntegratedLoudnessMeter(sampleRate: sampleRate)
        for (left, right) in zip(snapshot.leftChunks, snapshot.rightChunks) {
            meter.append(left: left, right: right)
        }
        let measured = meter.measurement()
        guard measured.measuredFrames == snapshot.totalFrames else { return nil }
        return measured
    }

    @discardableResult
    func measureRetainedLoudnessAndPublish() -> PreviewLoudnessMeasurement? {
        guard let measured = measureRetainedLoudness() else { return nil }
        measuredLoudnessGain.store(measured.targetGain, ordering: .releasing)
        previewGain.store(measured.targetGain, ordering: .releasing)
        hasFinalLoudnessMeasurement.store(true, ordering: .releasing)
        return measured
    }

    func initialMagnitude() -> Float {
        if let rolling { return rolling.initialMagnitude() }
        var l: Float = 0, r: Float = 0
        var cursor: UnsafeRawPointer?
        _ = read(start: 0, cycleStart: 0, cursor: &cursor, count: 1, left: &l, right: &r)
        return max(abs(l), abs(r))
    }

    /// Only the owner of a rolling voice may read its ring. Retained chunks are immutable.
    /// The cursor keeps ordinary sequential reads O(1), including reads crossing chunk boundaries.
    func read(start: Int, cycleStart: Int, cursor: inout UnsafeRawPointer?, count: Int,
              left dstL: UnsafeMutablePointer<Float>, right dstR: UnsafeMutablePointer<Float>) -> (copied: Int, eof: Bool, loaded: Int) {
        if let rolling { return rolling.read(start: start, cycleStart: cycleStart, count: count, left: dstL, right: dstR) }
        let value = extent.load(ordering: .acquiring)
        let loaded = value < 0 ? ~value : value
        let available = min(count, loaded - start)
        var copied = 0
        var pointer = cursor ?? firstChunk.load(ordering: .acquiring)
        while copied < available, let raw = pointer {
            let chunk = Unmanaged<StereoChunk>.fromOpaque(raw).takeUnretainedValue()
            let position = start + copied
            let offset = position - chunk.start
            precondition(offset >= 0)
            if offset < chunk.count {
                let take = min(available - copied, chunk.count - offset)
                chunk.left.withUnsafeBufferPointer { dstL.advanced(by: copied).update(from: $0.baseAddress! + offset, count: take) }
                chunk.right.withUnsafeBufferPointer { dstR.advanced(by: copied).update(from: $0.baseAddress! + offset, count: take) }
                copied += take
                cursor = raw
            }
            pointer = chunk.next.load(ordering: .acquiring)
        }
        return (copied, value < 0 && start + copied >= loaded, loaded)
    }
}
