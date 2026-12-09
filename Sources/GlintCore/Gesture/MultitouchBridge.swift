import Foundation
import Darwin
import AppKit
import IOKit
import OSLog
import Synchronization

public enum MultitouchStatus: Equatable, Sendable {
    case stopped
    case standby(deviceCount: Int)
    case active(deviceCount: Int)
    case noDevicesFound
    case frameworkUnavailable(String)
    case deviceUnavailable(String)

    public var summary: String {
        switch self {
        case .stopped: return "Stopped"
        case .standby(let count): return count == 1 ? "Standby (1 trackpad, low CPU)" : "Standby (\(count) trackpads, low CPU)"
        case .active(let count): return count == 1 ? "Active (1 trackpad)" : "Active (\(count) trackpads)"
        case .noDevicesFound: return "No multitouch trackpad detected"
        case .frameworkUnavailable(let reason), .deviceUnavailable(let reason): return "Unavailable: \(reason)"
        }
    }
}

// MARK: - Observed macOS 27 arm64 ABI (see docs/copyright-provenance.md)

typealias MTDeviceRef = UnsafeMutableRawPointer
typealias MTContactCallback = @convention(c) (MTDeviceRef?, UnsafeRawPointer?, Int32, Double, Int32) -> Void

// Instance functions are used only by the main-actor device lifecycle. Closures also
// let tests exercise real routing and cleanup with a controllable driver.
struct MultitouchAPI {
    let createList: () -> CFArray?
    let register: (MTDeviceRef, MTContactCallback) -> UInt32
    let unregister: (MTDeviceRef, MTContactCallback) -> UInt32
    let start: (MTDeviceRef) -> Int32
    let stop: (MTDeviceRef) -> Int32

    @MainActor static let system: Result<Self, Error> = load()

    private static func load() -> Result<Self, Error> {
        func unavailable(_ reason: String) -> Result<Self, Error> {
            .failure(NSError(domain: "Glint.Multitouch", code: 1, userInfo: [NSLocalizedDescriptionKey: reason]))
        }
        #if arch(arm64)
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            return unavailable(dlerror().map { String(cString: $0) } ?? "MultitouchSupport could not be loaded")
        }
        func resolve<T>(_ name: String, _: T.Type) -> T? {
            dlsym(handle, name).map { unsafeBitCast($0, to: T.self) }
        }
        typealias List = @convention(c) () -> Unmanaged<CFArray>?
        typealias Registration = @convention(c) (MTDeviceRef, MTContactCallback) -> UInt32
        typealias Start = @convention(c) (MTDeviceRef, Int32) -> Int32
        typealias Stop = @convention(c) (MTDeviceRef) -> Int32
        guard let list = resolve("MTDeviceCreateList", List.self),
              let register = resolve("MTRegisterContactFrameCallback", Registration.self),
              let unregister = resolve("MTUnregisterContactFrameCallback", Registration.self),
              let start = resolve("MTDeviceStart", Start.self),
              let stop = resolve("MTDeviceStop", Stop.self) else {
            dlclose(handle)
            return unavailable("Required MultitouchSupport symbols missing")
        }
        // One successful dlopen for the process. Never unload while the OS may call us.
        return .success(Self(createList: { list()?.takeRetainedValue() }, register: register,
                             unregister: unregister, start: { start($0, 0) }, stop: stop))
        #else
        return unavailable("MultitouchSupport ABI is only verified on Apple Silicon")
        #endif
    }
}

private enum ContactRecord {
    // MTGetPathFrame, not a Swift/C struct overlay. The dispatcher reserves 32 records.
    static let stride = 96
    static let maxCount: Int32 = 32

    static func read(_ bytes: UnsafeRawPointer, index: Int) -> TouchContact {
        let record = bytes.advanced(by: index * stride)
        let state = TouchContactState(rawValue: record.loadUnaligned(fromByteOffset: 20, as: Int32.self))
        let x = record.loadUnaligned(fromByteOffset: 32, as: Float.self)
        let y = record.loadUnaligned(fromByteOffset: 36, as: Float.self)
        let size = record.loadUnaligned(fromByteOffset: 48, as: Float.self)
        let major = record.loadUnaligned(fromByteOffset: 60, as: Float.self)
        let minor = record.loadUnaligned(fromByteOffset: 64, as: Float.self)
        guard let state, !state.isActiveSurfaceContact || (x.isFinite && y.isFinite && size.isFinite && major.isFinite && minor.isFinite) else {
            // Reject this gesture rather than interpreting an invalid record as a lift.
            return TouchContact(identifier: 0, state: .touching, normalizedPosition: TouchPoint(x: 0, y: 0), size: .infinity)
        }
        return TouchContact(identifier: record.loadUnaligned(fromByteOffset: 16, as: Int32.self), state: state,
                            normalizedPosition: TouchPoint(x: x, y: y), size: size, majorAxis: major, minorAxis: minor)
    }
}

/// The HID thread never retains the monitor or holds a lock across Apple lifecycle calls.
private final class FrameReceiver: Sendable {
    @MainActor weak var monitor: MultitouchMonitor?
    let recognizer: FourFingerTapRecognizer
    let isMouseButtonPressed: @Sendable () -> Bool

    init(config: FourFingerTapConfig, isMouseButtonPressed: @escaping @Sendable () -> Bool) {
        recognizer = FourFingerTapRecognizer(config: config)
        self.isMouseButtonPressed = isMouseButtonPressed
    }

    func recognizes(device: UInt, buffer: UnsafeRawPointer?, count: Int32, timestamp: Double) -> Bool {
        guard count >= 0, count <= ContactRecord.maxCount, timestamp.isFinite, count == 0 || buffer != nil else {
            recognizer.reset()
            return false
        }
        let event = recognizer.processContacts(deviceID: UInt64(device), timestamp: timestamp, count: Int(count),
            contactAt: { ContactRecord.read(buffer!, index: $0) }, // Called only for a positive, validated count.
            isMouseButtonPressed: isMouseButtonPressed)
        if case .recognized = event { return true }
        return false
    }
}

private struct FrameRoute {
    var receiver: FrameReceiver?
    var activeDevices: Set<UInt> = []
    var epoch: UInt64 = 0
}

private let frameRoute = Mutex(FrameRoute())

private let mtFrameCallback: MTContactCallback = { device, buffer, count, timestamp, _ in
    guard let device else { return }
    let id = UInt(bitPattern: device)
    // Disarming waits for any frame currently being processed, and clears partial gestures.
    let delivery: (FrameReceiver, UInt64)? = frameRoute.withLock { route in
        guard route.activeDevices.contains(id), let receiver = route.receiver,
              receiver.recognizes(device: id, buffer: buffer, count: count, timestamp: timestamp) else { return nil }
        return (receiver, route.epoch)
    }
    if let (receiver, epoch) = delivery {
        DispatchQueue.main.async {
            guard frameRoute.withLock({ $0.epoch == epoch && $0.receiver === receiver }) else { return }
            receiver.monitor?.onFourFingerTap?()
        }
    }
}

// MARK: - Device ownership

@MainActor
private final class DeviceSession {
    private enum StreamState { case standby, active, uncertain }
    private struct Device {
        let ref: MTDeviceRef
        var stream = StreamState.standby
    }

    private let api: MultitouchAPI
    private var list: CFArray?
    private var devices: [Device] = []
    private static let log = Logger(subsystem: "GlintCore", category: "Multitouch")

    init(api: MultitouchAPI) { self.api = api }

    var activeIDs: Set<UInt> {
        Set(devices.lazy.filter { $0.stream == .active }.map { UInt(bitPattern: $0.ref) })
    }

    func attach() -> MultitouchStatus {
        precondition(list == nil && devices.isEmpty)
        guard let list = api.createList(), CFArrayGetCount(list) > 0 else { return .noDevicesFound }
        var seen = Set<UInt>()
        for i in 0..<CFArrayGetCount(list) {
            guard let ptr = CFArrayGetValueAtIndex(list, i), seen.insert(UInt(bitPattern: ptr)).inserted else { continue }
            let ref = UnsafeMutableRawPointer(mutating: ptr)
            let result = api.register(ref, mtFrameCallback)
            guard result == 1 else {
                Self.log.error("Trackpad callback registration failed: \(result, privacy: .public)")
                continue
            }
            devices.append(Device(ref: ref))
        }
        guard !devices.isEmpty else { return .deviceUnavailable("Could not register trackpad callbacks") }
        self.list = list
        return .standby(deviceCount: devices.count)
    }

    func setListening(_ enabled: Bool, previousStatus: MultitouchStatus) -> MultitouchStatus {
        guard !devices.isEmpty else { return previousStatus }
        for i in devices.indices {
            if enabled {
                if devices[i].stream == .active { continue }
                // Never start again on a handle whose previous stop/start did not complete.
                guard stopDevice(at: i) else { continue }
                let result = api.start(devices[i].ref)
                devices[i].stream = result == 0 ? .active : .uncertain
                if result != 0 {
                    Self.log.error("Trackpad start failed: \(result, privacy: .public)")
                    _ = stopDevice(at: i)
                }
            } else {
                _ = stopDevice(at: i)
            }
        }
        if enabled {
            let active = devices.count(where: { $0.stream == .active })
            return active > 0 ? .active(deviceCount: active) : .deviceUnavailable("Could not start any trackpad")
        }
        if devices.contains(where: { $0.stream != .standby }) { return .deviceUnavailable("Could not pause all trackpads") }
        return .standby(deviceCount: devices.count)
    }

    func detach() -> Bool {
        var remaining: [Device] = []
        for i in devices.indices {
            guard stopDevice(at: i) else { remaining.append(devices[i]); continue }
            let result = api.unregister(devices[i].ref, mtFrameCallback)
            if result != 1 {
                Self.log.error("Trackpad callback removal failed: \(result, privacy: .public)")
                remaining.append(devices[i])
            }
        }
        devices = remaining
        // A device ref is borrowed from this list. Keep it through successful stop AND removal.
        if devices.isEmpty { list = nil }
        return devices.isEmpty
    }

    private func stopDevice(at index: Int) -> Bool {
        guard devices[index].stream != .standby else { return true }
        let result = api.stop(devices[index].ref)
        devices[index].stream = result == 0 ? .standby : .uncertain
        if result != 0 { Self.log.error("Trackpad stop failed: \(result, privacy: .public)") }
        return result == 0
    }
}

private func drainIOIterator(_ iterator: io_iterator_t) {
    while true {
        let service = IOIteratorNext(iterator)
        guard service != 0 else { return }
        IOObjectRelease(service)
    }
}

private let ioHotPlugCallback: IOServiceMatchingCallback = { refcon, iterator in
    guard let refcon else { return }
    let token = UInt(bitPattern: refcon)
    MainActor.assumeIsolated { MultitouchMonitor.handleHotPlug(token: token, iterator: iterator) }
}

/// AppKit owns the lifecycle on the main actor; only the bounded frame receiver runs on HID threads.
@MainActor
public final class MultitouchMonitor {
    // At most one owner of the five-symbol callback route. A failed cleanup at deinit
    // leaves a device session here, without a monitor or UI closure, until a retry succeeds.
    private static var orphanedSession: DeviceSession?
    private static var nextObserverToken: UInt = 0
    private let receiver: FrameReceiver
    private let loadAPI: () -> Result<MultitouchAPI, Error>
    private let observesSystemEvents: Bool
    private var session: DeviceSession?
    private var running = false
    private var detachPending = false
    private var listeningDesired = true
    private var wakeObserver: NSObjectProtocol?
    private var notificationPort: IONotificationPortRef?
    private var observerToken: UInt = 0
    private var addedIterator: io_iterator_t = 0
    private var removedIterator: io_iterator_t = 0
    private var pendingRestart: Task<Void, Never>?

    public var onFourFingerTap: (@MainActor @Sendable () -> Void)?
    public private(set) var status: MultitouchStatus = .stopped

    public convenience init(config: FourFingerTapConfig = FourFingerTapConfig()) {
        self.init(config: config, observesSystemEvents: true, isMouseButtonPressed: { NSEvent.pressedMouseButtons != 0 },
                  loadAPI: { MultitouchAPI.system })
    }

    init(config: FourFingerTapConfig = FourFingerTapConfig(), observesSystemEvents: Bool = false,
         isMouseButtonPressed: @escaping @Sendable () -> Bool = { false }, loadAPI: @escaping () -> Result<MultitouchAPI, Error>) {
        self.loadAPI = loadAPI
        self.observesSystemEvents = observesSystemEvents
        receiver = FrameReceiver(config: config, isMouseButtonPressed: isMouseButtonPressed)
        receiver.monitor = self
    }

    isolated deinit {
        stop()
        if let session {
            Self.orphanedSession = session
            releaseRoute()
        }
    }

    public func updateConfig(_ config: FourFingerTapConfig) { receiver.recognizer.updateConfig(config) }

    public func start(initiallyActive: Bool = true) {
        if running { setActiveListening(initiallyActive); return }
        guard frameRoute.withLock({ $0.receiver == nil || $0.receiver === receiver }) else {
            status = .deviceUnavailable("Trackpad monitoring is already in use")
            return
        }
        if let orphan = Self.orphanedSession {
            guard orphan.detach() else { status = .deviceUnavailable("Previous trackpad cleanup failed"); return }
            Self.orphanedSession = nil
        }
        if session == nil {
            switch loadAPI() {
            case .success(let api): session = DeviceSession(api: api)
            case .failure(let error): status = .frameworkUnavailable(error.localizedDescription); return
            }
        }
        frameRoute.withLock { $0.receiver = receiver }
        running = true
        listeningDesired = initiallyActive
        if observesSystemEvents { startObservers() }
        restartDevices()
    }

    public func setActiveListening(_ enabled: Bool) {
        listeningDesired = enabled
        guard running, !detachPending, let session else { return }
        if !enabled { acceptFrames(from: []) }
        status = session.setListening(enabled, previousStatus: status)
        if enabled { acceptFrames(from: session.activeIDs) }
    }

    public func stop() {
        running = false
        stopObservers()
        acceptFrames(from: [])
        if let session, !session.detach() {
            status = .deviceUnavailable("Could not safely detach trackpads; retry")
            return
        }
        session = nil
        releaseRoute()
        status = .stopped
    }

    public func restartDevices() {
        guard running, let session else { return }
        pendingRestart?.cancel()
        pendingRestart = nil
        acceptFrames(from: [])
        detachPending = !session.detach()
        guard !detachPending else {
            status = .deviceUnavailable("Could not safely detach trackpads; retry")
            return
        }
        status = session.attach()
        if listeningDesired { setActiveListening(true) }
    }

    private func acceptFrames(from ids: Set<UInt>) {
        frameRoute.withLock { route in
            guard route.receiver === receiver, route.activeDevices != ids else { return }
            route.activeDevices = ids
            route.epoch &+= 1
            receiver.recognizer.reset()
        }
    }

    private func releaseRoute() {
        frameRoute.withLock { route in
            guard route.receiver === receiver else { return }
            route.receiver = nil
            route.epoch &+= 1
        }
    }

    private func scheduleRestart(after delay: Duration) {
        pendingRestart?.cancel()
        pendingRestart = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.restartDevices()
        }
    }

    private func startObservers() {
        Self.nextObserverToken += 1
        let token = Self.nextObserverToken
        observerToken = token
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.observerToken == token else { return }
                self.scheduleRestart(after: .milliseconds(800))
            }
        }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        notificationPort = port
        IONotificationPortSetDispatchQueue(port, DispatchQueue.main)
        // Opaque cookie only, not a pointer to a Swift object. Queued events after stop cannot dereference freed memory.
        let refcon = UnsafeMutableRawPointer(bitPattern: token)
        if IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, IOServiceMatching("AppleMultitouchDevice"),
                                           ioHotPlugCallback, refcon, &addedIterator) == KERN_SUCCESS { drainIOIterator(addedIterator) }
        if IOServiceAddMatchingNotification(port, kIOTerminatedNotification, IOServiceMatching("AppleMultitouchDevice"),
                                           ioHotPlugCallback, refcon, &removedIterator) == KERN_SUCCESS { drainIOIterator(removedIterator) }
    }

    fileprivate static func handleHotPlug(token: UInt, iterator: io_iterator_t) {
        let receiver = frameRoute.withLock(\.receiver)
        guard let monitor = receiver?.monitor, monitor.observerToken == token else { return }
        drainIOIterator(iterator)
        monitor.scheduleRestart(after: .milliseconds(400))
    }

    private func stopObservers() {
        observerToken = 0
        pendingRestart?.cancel()
        pendingRestart = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let notificationPort { IONotificationPortSetDispatchQueue(notificationPort, nil) }
        if addedIterator != 0 { IOObjectRelease(addedIterator); addedIterator = 0 }
        if removedIterator != 0 { IOObjectRelease(removedIterator); removedIterator = 0 }
        if let notificationPort { IONotificationPortDestroy(notificationPort); self.notificationPort = nil }
    }
}
