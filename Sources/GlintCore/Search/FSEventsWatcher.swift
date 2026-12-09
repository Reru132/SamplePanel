import CoreServices
import Foundation
import Synchronization

public struct FileSystemChangeBatch: Sendable {
    // Higher values subsume weaker evidence when multiple flags/batches describe one path.
    enum Observation: Int, Sendable { case contentOnly, file, unknown }
    private(set) var observations: [String: Observation]
    public var paths: [String] { Array(observations.keys) }
    public private(set) var requiresFullRescan: Bool

    public init(paths: [String], requiresFullRescan: Bool) {
        self.init(observations: paths.reduce(into: [:]) { $0[$1] = .unknown }, requiresFullRescan: requiresFullRescan)
    }

    init(observations: [String: Observation], requiresFullRescan: Bool) {
        self.observations = observations
        self.requiresFullRescan = requiresFullRescan
    }

    mutating func merge(_ other: Self) {
        if requiresFullRescan { return }
        observations.merge(other.observations) { $0.rawValue > $1.rawValue ? $0 : $1 }
        // Bound retained path strings if a disk is busy while an initial scan drains.
        if other.requiresFullRescan || observations.count > 4096 {
            self = Self(paths: [], requiresFullRescan: true)
        }
    }
}

/// Event-driven FSEvents file watcher with zero polling overhead and retain-counted callback lifetime safety.
public final class FSEventsWatcher: @unchecked Sendable {
    private static let sharedQueue = DispatchQueue(label: "com.glint.fsevents", qos: .utility)

    /// Retained by `FSEventStreamContext.retain`/`release` so in-flight callbacks on `sharedQueue`
    /// can never dereference a deallocated `FSEventsWatcher` (eliminating `deinit` use-after-free).
    private final class CallbackBox: Sendable {
        let onChanges: @Sendable (FileSystemChangeBatch) -> Void
        let cancelled = Mutex<Bool>(false)

        init(onChanges: @escaping @Sendable (FileSystemChangeBatch) -> Void) {
            self.onChanges = onChanges
        }
    }

    private let rootPath: String
    private let latency: CFTimeInterval
    private let onChanges: @Sendable (FileSystemChangeBatch) -> Void

    private let lock = NSLock()
    private var streamRef: FSEventStreamRef?
    private var callbackBox: CallbackBox?

    public init(
        path: String,
        latency: CFTimeInterval = 0.25,
        onChanges: @escaping @Sendable (FileSystemChangeBatch) -> Void
    ) {
        self.rootPath = (path as NSString).standardizingPath
        self.latency = latency
        self.onChanges = onChanges
    }

    deinit {
        stop()
    }

    public func start() {
        lock.lock()
        defer { lock.unlock() }
        guard streamRef == nil else { return }

        let box = CallbackBox(onChanges: onChanges)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(box).toOpaque(),
            retain: { ptr in
                guard let ptr else { return nil }
                _ = Unmanaged<CallbackBox>.fromOpaque(ptr).retain()
                return ptr
            },
            release: { ptr in
                guard let ptr else { return }
                Unmanaged<CallbackBox>.fromOpaque(ptr).release()
            },
            copyDescription: nil
        )

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagWatchRoot
        )

        let callback: FSEventStreamCallback = { _, clientCallBackInfo, numEvents, eventPaths, eventFlags, _ in
            guard let info = clientCallBackInfo else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(info).takeUnretainedValue()
            guard !box.cancelled.withLock({ $0 }) else { return }
            let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()

            var changed: [String: FileSystemChangeBatch.Observation] = [:]
            changed.reserveCapacity(numEvents)
            var needsFullRescan = false

            let rescanMask = FSEventStreamEventFlags(
                kFSEventStreamEventFlagMustScanSubDirs |
                kFSEventStreamEventFlagRootChanged |
                kFSEventStreamEventFlagKernelDropped |
                kFSEventStreamEventFlagUserDropped |
                kFSEventStreamEventFlagEventIdsWrapped |
                kFSEventStreamEventFlagMount |
                kFSEventStreamEventFlagUnmount
            )

            let isFile = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)
            let isDirOrLink = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemIsSymlink)
            // macOS routinely pairs `ItemModified` with `ItemInodeMetaMod` / `ItemXattrMod` / `ItemFinderInfoMod` on file saves.
            let contentTrigger = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemInodeMetaMod)
            let contentAllowed = isFile | contentTrigger | FSEventStreamEventFlags(
                kFSEventStreamEventFlagItemXattrMod |
                kFSEventStreamEventFlagItemFinderInfoMod |
                kFSEventStreamEventFlagItemChangeOwner
            )

            for i in 0..<numEvents {
                let flag = eventFlags[i]
                if (flag & rescanMask) != 0 {
                    needsFullRescan = true
                }
                if let rawPtr = CFArrayGetValueAtIndex(cfPaths, i) {
                    let cfStr = Unmanaged<CFString>.fromOpaque(rawPtr).takeUnretainedValue()
                    let path = LibraryFolder.indexPath(cfStr as String)
                    let kind: FileSystemChangeBatch.Observation
                    if (flag & isFile) != 0 && (flag & isDirOrLink) == 0 {
                        if (flag & contentTrigger) != 0 && (flag & ~contentAllowed) == 0 {
                            kind = .contentOnly
                        } else {
                            kind = .file
                        }
                    } else {
                        kind = .unknown
                    }

                    // Ignore regular non-music sidecar files (.DS_Store, .reapeaks, .asd, etc.).
                    if kind != .unknown {
                        let baseName: String
                        if let slash = path.lastIndex(of: "/") {
                            baseName = String(path[path.index(after: slash)...])
                        } else {
                            baseName = path
                        }
                        if baseName.hasPrefix(".") { continue }
                        let ext = FileEntry.extractLowercasedExtension(from: baseName)
                        if !MusicFileCategory.classify(lowercasedExtension: ext, isIRDirectory: false).isMusicProductionFile {
                            continue
                        }
                    }
                    if kind.rawValue >= (changed[path]?.rawValue ?? 0) { changed[path] = kind }
                }
            }

            if !changed.isEmpty || needsFullRescan {
                box.onChanges(FileSystemChangeBatch(observations: changed, requiresFullRescan: needsFullRescan))
            }
        }

        let pathsToWatch = [rootPath] as CFArray
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            flags
        ) else {
            return
        }

        FSEventStreamSetDispatchQueue(stream, Self.sharedQueue)
        if FSEventStreamStart(stream) {
            self.streamRef = stream
            self.callbackBox = box
        } else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    public func stop() {
        lock.lock()
        let stream = streamRef
        let box = callbackBox
        streamRef = nil
        callbackBox = nil
        lock.unlock()

        box?.cancelled.withLock { $0 = true }
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
