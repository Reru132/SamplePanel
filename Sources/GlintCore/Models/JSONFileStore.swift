import Foundation

/// Generic thread-safe atomic JSON file store shared by `SettingsStore` and `BrowserStateStore`.
/// Serializes disk writes through `ioLock` and always writes the latest in-memory snapshot so an
/// older async/deferred flush can never overwrite a newer update.
internal final class JSONFileStore<Value: Codable & Equatable & Sendable>: @unchecked Sendable {
    private let fileURL: URL
    private let prettyPrinted: Bool
    private let lock = NSLock()
    private let ioLock = NSLock()
    private let persistQueue: DispatchQueue
    private var cached: Value
    private var pendingWorkItem: DispatchWorkItem?
    private var hasUnsavedChanges = false

    init(fileURL: URL, queueLabel: String, prettyPrinted: Bool = false, defaultValue: () -> Value) {
        self.fileURL = fileURL
        self.prettyPrinted = prettyPrinted
        self.persistQueue = DispatchQueue(label: queueLabel, qos: .utility)
        self.cached = Self.loadFromDisk(url: fileURL) ?? defaultValue()
    }

    deinit {
        flush()
    }

    var value: Value {
        lock.withLock { cached }
    }

    /// Mutates the in-memory value without persisting (e.g. startup canonical path resolution).
    func mutateInMemory(_ transform: (inout Value) -> Void) {
        lock.withLock { transform(&cached) }
    }

    /// Updates value and persists synchronously when changed or pending deferred writes exist.
    /// Returns `true` if the value changed.
    @discardableResult
    func updateSync(_ transform: (inout Value) -> Void) -> Bool {
        let (changed, needsWrite): (Bool, Bool) = lock.withLock {
            let previous = cached
            transform(&cached)
            let didChange = cached != previous
            let write = didChange || hasUnsavedChanges
            pendingWorkItem?.cancel()
            pendingWorkItem = nil
            hasUnsavedChanges = false
            return (didChange, write)
        }
        if needsWrite {
            persistLatestSynchronously()
        }
        return changed
    }

    /// Updates in-memory value immediately and persists asynchronously off the caller's thread.
    func updateAsync(_ transform: (inout Value) -> Void) {
        let needsWrite: Bool = lock.withLock {
            let previous = cached
            transform(&cached)
            let write = (cached != previous) || hasUnsavedChanges
            pendingWorkItem?.cancel()
            pendingWorkItem = nil
            if write { hasUnsavedChanges = true }
            return write
        }
        guard needsWrite else { return }
        persistQueue.async { [weak self] in
            self?.flush()
        }
    }

    /// Updates in-memory value immediately and coalesces atomic disk persistence off the caller's thread.
    func updateDeferred(_ transform: (inout Value) -> Void, debounceSeconds: TimeInterval = 0.25) {
        let item: DispatchWorkItem? = lock.withLock {
            let previous = cached
            transform(&cached)
            guard cached != previous else { return nil }
            hasUnsavedChanges = true
            pendingWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.flush() }
            pendingWorkItem = work
            return work
        }
        if let item {
            persistQueue.asyncAfter(deadline: .now() + debounceSeconds, execute: item)
        }
    }

    /// Synchronously writes any pending async/deferred changes to disk.
    func flush() {
        let shouldWrite: Bool = lock.withLock {
            pendingWorkItem?.cancel()
            pendingWorkItem = nil
            guard hasUnsavedChanges else { return false }
            hasUnsavedChanges = false
            return true
        }
        if shouldWrite {
            persistLatestSynchronously()
        }
    }

    private func persistLatestSynchronously() {
        ioLock.withLock {
            let snapshot = lock.withLock { cached }
            let dir = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            if prettyPrinted {
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            }
            if let data = try? encoder.encode(snapshot) {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    private static func loadFromDisk(url: URL) -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }
}
