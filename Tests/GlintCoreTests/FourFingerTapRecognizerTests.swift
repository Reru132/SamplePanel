import Testing
import Foundation
import AppKit
@testable import GlintCore

@Suite("FourFingerTapRecognizer & Allowlist Tests")
struct FourFingerTapRecognizerTests {
    private func makeFingers(
        count: Int,
        state: TouchContactState = .touching,
        offsetX: Float = 0,
        offsetY: Float = 0,
        size: Float = 1.0,
        majorAxis: Float = 10.0
    ) -> [TouchContact] {
        (0..<count).map { i in
            TouchContact(
                identifier: Int32(i + 1),
                state: state,
                normalizedPosition: TouchPoint(x: 0.2 + Float(i) * 0.18 + offsetX, y: 0.5 + offsetY),
                size: size,
                majorAxis: majorAxis
            )
        }
    }

    @Test("Clean simultaneous 4-finger tap is recognized immediately on lift")
    func cleanFourFingerTap() {
        let recognizer = FourFingerTapRecognizer()
        #expect(recognizer.process(frame: TouchFrame(timestamp: 1.000, contacts: makeFingers(count: 4, state: .makeTouch))) == .none)
        #expect(recognizer.process(frame: TouchFrame(timestamp: 1.040, contacts: makeFingers(count: 4, state: .touching, offsetX: 0.005))) == .none)
        let event = recognizer.process(frame: TouchFrame(timestamp: 1.080, contacts: []))
        if case .recognized(_, let duration, let disp) = event {
            #expect(duration > 0.07 && duration < 0.09)
            #expect(disp < 0.01)
        } else {
            Issue.record("Expected recognized, got \(event)")
        }
    }

    @Test("Natural human skewed landing and lifting across 4 fingers is recognized")
    func skewedLandingAndLifting() {
        let recognizer = FourFingerTapRecognizer()
        #expect(recognizer.process(frame: TouchFrame(timestamp: 2.000, contacts: makeFingers(count: 1, state: .makeTouch))) == .none)
        #expect(recognizer.process(frame: TouchFrame(timestamp: 2.015, contacts: makeFingers(count: 2, state: .touching))) == .none)
        #expect(recognizer.process(frame: TouchFrame(timestamp: 2.032, contacts: makeFingers(count: 4, state: .touching))) == .none)
        #expect(recognizer.process(frame: TouchFrame(timestamp: 2.090, contacts: makeFingers(count: 3, state: .touching))) == .none)
        #expect(recognizer.process(frame: TouchFrame(timestamp: 2.110, contacts: makeFingers(count: 1, state: .touching))) == .none)
        let event = recognizer.process(frame: TouchFrame(timestamp: 2.125, contacts: []))
        if case .recognized = event {
            // Expected
        } else {
            Issue.record("Expected recognized for natural skewed tap, got \(event)")
        }
    }

    @Test("3-finger tap is rejected")
    func rejectsThreeFingerTap() {
        let recognizer = FourFingerTapRecognizer()
        _ = recognizer.process(frame: TouchFrame(timestamp: 1.0, contacts: makeFingers(count: 3, state: .makeTouch)))
        let event = recognizer.process(frame: TouchFrame(timestamp: 1.06, contacts: []))
        #expect(event == .rejected(reason: .insufficientFingers))
    }

    @Test("5-finger pinch or tap is rejected")
    func rejectsFiveFingers() {
        let recognizer = FourFingerTapRecognizer()
        _ = recognizer.process(frame: TouchFrame(timestamp: 1.0, contacts: makeFingers(count: 4, state: .makeTouch)))
        _ = recognizer.process(frame: TouchFrame(timestamp: 1.02, contacts: makeFingers(count: 5, state: .touching)))
        let event = recognizer.process(frame: TouchFrame(timestamp: 1.08, contacts: []))
        #expect(event == .rejected(reason: .tooManyFingers))
    }

    @Test("4-finger swipe (Mission Control / Spaces) is rejected due to movement")
    func rejectsFourFingerSwipe() {
        let recognizer = FourFingerTapRecognizer()
        _ = recognizer.process(frame: TouchFrame(timestamp: 1.00, contacts: makeFingers(count: 4, state: .makeTouch)))
        _ = recognizer.process(frame: TouchFrame(timestamp: 1.04, contacts: makeFingers(count: 4, state: .touching, offsetX: 0.09)))
        let event = recognizer.process(frame: TouchFrame(timestamp: 1.09, contacts: []))
        #expect(event == .rejected(reason: .excessiveMovement))
    }

    @Test("Long hold or resting finger before adding 3 fingers is rejected")
    func rejectsLongDuration() {
        let recognizer = FourFingerTapRecognizer()
        _ = recognizer.process(frame: TouchFrame(timestamp: 1.00, contacts: makeFingers(count: 1, state: .makeTouch)))
        _ = recognizer.process(frame: TouchFrame(timestamp: 1.40, contacts: makeFingers(count: 4, state: .touching)))
        let event = recognizer.process(frame: TouchFrame(timestamp: 1.45, contacts: []))
        #expect(event == .rejected(reason: .durationTooLong))
    }

    @Test("Physical click during 4-finger contact is rejected")
    func rejectsMouseClick() {
        let recognizer = FourFingerTapRecognizer()
        _ = recognizer.process(frame: TouchFrame(timestamp: 1.00, contacts: makeFingers(count: 4, state: .makeTouch), isMouseButtonPressed: false))
        _ = recognizer.process(frame: TouchFrame(timestamp: 1.05, contacts: makeFingers(count: 4, state: .touching), isMouseButtonPressed: true))
        let event = recognizer.process(frame: TouchFrame(timestamp: 1.09, contacts: [], isMouseButtonPressed: false))
        #expect(event == .rejected(reason: .mouseButtonPressed))
    }

    @Test("Palm contact is rejected")
    func rejectsPalmContact() {
        let recognizer = FourFingerTapRecognizer()
        var fingers = makeFingers(count: 4, state: .makeTouch)
        fingers.append(TouchContact(identifier: 99, state: .touching, normalizedPosition: TouchPoint(x: 0.1, y: 0.1), size: 5.0, majorAxis: 34.0))
        _ = recognizer.process(frame: TouchFrame(timestamp: 1.00, contacts: fingers))
        let event = recognizer.process(frame: TouchFrame(timestamp: 1.06, contacts: []))
        #expect(event == .rejected(reason: .palmDetected))
    }

    @Test("Cooldown prevents accidental double-toggle bounce, then allows subsequent tap")
    func cooldownPreventsDoubleBounce() {
        let recognizer = FourFingerTapRecognizer()
        // First tap at t = 1.0..1.05
        _ = recognizer.process(frame: TouchFrame(timestamp: 1.00, contacts: makeFingers(count: 4, state: .makeTouch)))
        if case .recognized = recognizer.process(frame: TouchFrame(timestamp: 1.05, contacts: [])) {} else {
            Issue.record("First tap should be recognized")
        }

        // Immediate bounce 50ms later -> rejected by cooldown (180ms)
        _ = recognizer.process(frame: TouchFrame(timestamp: 1.10, contacts: makeFingers(count: 4, state: .makeTouch)))
        let bounce = recognizer.process(frame: TouchFrame(timestamp: 1.14, contacts: []))
        #expect(bounce == .rejected(reason: .cooldown))

        // Deliberate second tap after cooldown -> recognized
        _ = recognizer.process(frame: TouchFrame(timestamp: 1.35, contacts: makeFingers(count: 4, state: .makeTouch)))
        if case .recognized = recognizer.process(frame: TouchFrame(timestamp: 1.41, contacts: [])) {} else {
            Issue.record("Second tap after cooldown should be recognized")
        }
    }

    @Test("Allowlist default mode and global toggle work cleanly")
    func allowlistAndGlobalActivation() {
        var settings = AppSettings()
        #expect(settings.activationMode == .allowlist)
        #expect(!settings.shouldActivateForFrontmostApp(bundleIdentifier: "com.cockos.reaper"))

        settings.allowedApps.append(AllowedApp(bundleIdentifier: "com.cockos.reaper", displayName: "REAPER"))
        #expect(settings.shouldActivateForFrontmostApp(bundleIdentifier: "com.cockos.reaper"))
        #expect(settings.shouldActivateForFrontmostApp(bundleIdentifier: "COM.COCKOS.REAPER"))
        #expect(!settings.shouldActivateForFrontmostApp(bundleIdentifier: "com.apple.Safari"))

        settings.activationMode = .global
        #expect(settings.shouldActivateForFrontmostApp(bundleIdentifier: "com.apple.Safari"))
        #expect(settings.shouldActivateForFrontmostApp(bundleIdentifier: nil))
    }

    @Test("Zero-allocation fast path skips mouse-button IPC during 1-3 finger use and handles 6,000 frames in milliseconds")
    func zeroAllocFastPathAndNoMouseIPCOnNormalTrackpadUse() {
        let recognizer = FourFingerTapRecognizer()
        var mouseIPCCount = 0

        let t0 = CFAbsoluteTimeGetCurrent()
        // Simulate 6,000 frames (~50 seconds @ 120Hz) of 1-finger cursor motion and 2-finger scrolling
        for i in 0..<6000 {
            let ts = Double(i) / 120.0
            let phase = i % 200
            if phase < 180 {
                let x = 0.2 + Float(phase) * 0.003
                let c0 = TouchContact(identifier: 1, state: .touching, normalizedPosition: TouchPoint(x: x, y: 0.5))
                let c1 = TouchContact(identifier: 2, state: .touching, normalizedPosition: TouchPoint(x: x + 0.1, y: 0.5))
                _ = recognizer.processContacts(
                    deviceID: 1,
                    timestamp: ts,
                    count: 2,
                    contactAt: { $0 == 0 ? c0 : c1 },
                    isMouseButtonPressed: {
                        mouseIPCCount += 1
                        return false
                    }
                )
            } else {
                _ = recognizer.processContacts(
                    deviceID: 1,
                    timestamp: ts,
                    count: 0,
                    contactAt: { _ in fatalError() },
                    isMouseButtonPressed: {
                        mouseIPCCount += 1
                        return false
                    }
                )
            }
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        print(String(format: "[BENCH] 6,000 trackpad frames (50s @120Hz) fast-path: %.3f ms (%.4f%% CPU equivalent), mouseIPCCount=%d", elapsedMs, (elapsedMs / 50_000.0) * 100.0, mouseIPCCount))

        #expect(mouseIPCCount == 0)
        #expect(elapsedMs < 50.0)
    }
}

// Fakes the five ABI calls, not the frame receiver. CFArray alone owns the device tokens.
@MainActor
private final class TrackpadDriverFixture {
    private final class DeviceToken: NSObject {}
    private final class WeakToken {
        weak var object: DeviceToken?
        init(_ object: DeviceToken) { self.object = object }
    }

    let count: Int
    private var tokens: [WeakToken] = []
    private var addresses: [UInt] = []
    private var callback: MTContactCallback?
    var liveCount: Int { tokens.count(where: { $0.object != nil }) }
    var calls: [String] = []
    var failRegistration: Set<Int> = []
    var failStart: Set<Int> = []
    var failStop: Set<Int> = []
    var failRemoval: Set<Int> = []
    var callbackDuringTransitions = false

    init(count: Int = 1) { self.count = count }

    func monitor(mousePressed: Bool = false, observesSystemEvents: Bool = false) -> MultitouchMonitor {
        MultitouchMonitor(observesSystemEvents: observesSystemEvents, isMouseButtonPressed: { mousePressed }) { [self] in
            .success(MultitouchAPI(createList: { self.enumerate() }, register: { ref, callback in
                let i = self.record("register", ref)
                self.callback = callback
                return self.failRegistration.contains(i) ? 0 : 1
            }, unregister: { ref, _ in
                let i = self.record("unregister", ref)
                return self.failRemoval.contains(i) ? 0 : 1
            }, start: { ref in
                let i = self.record("start", ref)
                self.simulateDriverWait(ref)
                return self.failStart.contains(i) ? -1 : 0
            }, stop: { ref in
                let i = self.record("stop", ref)
                self.simulateDriverWait(ref)
                return self.failStop.contains(i) ? -2 : 0
            }))
        }
    }

    private func enumerate() -> CFArray? {
        calls.append("enumerate")
        let devices = (0..<count).map { _ in DeviceToken() }
        tokens = devices.map(WeakToken.init)
        var pointers: [UnsafeRawPointer?] = devices.map { UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque()) }
        addresses = pointers.map { UInt(bitPattern: $0) }
        var callbacks = kCFTypeArrayCallBacks
        return withExtendedLifetime(devices) {
            pointers.withUnsafeMutableBufferPointer { CFArrayCreate(nil, $0.baseAddress, $0.count, &callbacks) }
        }
    }

    private func record(_ operation: String, _ device: MTDeviceRef) -> Int {
        let index = addresses.firstIndex(of: UInt(bitPattern: device))!
        #expect(tokens[index].object != nil, "Driver called after device ownership was released")
        calls.append("\(operation) \(index)")
        return index
    }

    private func simulateDriverWait(_ device: MTDeviceRef) {
        guard callbackDuringTransitions, let callback else { return }
        let bits = UInt(bitPattern: device)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            callback(MTDeviceRef(bitPattern: bits), nil, 0, 0, 0)
            finished.signal()
        }
        #expect(finished.wait(timeout: .now() + 1) == .success, "The driver must be able to drain HID callbacks during stop")
    }

    func frame(_ contacts: Int32, time: Double, device index: Int = 0, state: Int32 = 4,
               dx: Float = 0, dy: Float = 0, size: Float = 1, major: Float = 10, minor: Float = 8,
               noBuffer: Bool = false) {
        let device = MTDeviceRef(bitPattern: addresses.indices.contains(index) ? addresses[index] : 1)
        guard (1...32).contains(contacts), !noBuffer else {
            callback?(device, nil, contacts, time, 0)
            return
        }
        // Deliberately unaligned. Literal ABI offsets make this fixture independent of product decoding.
        withUnsafeTemporaryAllocation(byteCount: Int(contacts) * 96 + 1, alignment: 8) { storage in
            let base = storage.baseAddress!.advanced(by: 1)
            base.initializeMemory(as: UInt8.self, repeating: 0, count: Int(contacts) * 96)
            func store<T>(_ value: T, at offset: Int) {
                withUnsafeBytes(of: value) { base.advanced(by: offset).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            }
            for i in 0..<Int(contacts) {
                let offset = i * 96
                store(Int32(101 + i), at: offset + 16)
                store(state, at: offset + 20)
                store(0.15 + Float(i) * 0.16 + dx, at: offset + 32)
                store(0.4 + dy, at: offset + 36)
                store(size, at: offset + 48)
                store(major, at: offset + 60)
                store(minor, at: offset + 64)
            }
            callback?(device, UnsafeRawPointer(base), contacts, time, 0)
        }
    }

    func tap(time: Double = 1, device: Int = 0) {
        frame(4, time: time, device: device, state: 3)
        frame(4, time: time + 0.04, device: device)
        frame(0, time: time + 0.08, device: device)
    }
}

@MainActor
@Suite("Multitouch ABI and device lifecycle", .serialized)
struct MultitouchBridgeTests {
    private func drainMainQueue() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    @Test func decodingAndDispatchThroughABICallback() async {
        let driver = TrackpadDriverFixture()
        let monitor = driver.monitor()
        defer { monitor.stop() }
        var taps = 0
        monitor.onFourFingerTap = { taps += 1 }
        monitor.start(initiallyActive: false)
        #expect(monitor.status == .standby(deviceCount: 1))
        driver.tap(time: 1) // no route while in standby
        monitor.setActiveListening(true)
        driver.tap(time: 2, device: -1) // not an accepted device
        driver.tap(time: 3)
        driver.frame(1, time: 4, state: 3)
        driver.frame(2, time: 4.017)
        driver.frame(4, time: 4.034)
        driver.frame(3, time: 4.06)
        driver.frame(4, time: 4.09, state: 5) // explicit breakTouch, not a zero-length frame
        await drainMainQueue()
        #expect(taps == 2)

        for (i, invalid) in [Int32(-1), 33, .max, 4].enumerated() {
            let time = Double(i + 5)
            driver.frame(4, time: time)
            driver.frame(invalid, time: time + 0.04, noBuffer: true)
            driver.frame(0, time: time + 0.08)
        }
        driver.frame(4, time: 9)
        driver.frame(0, time: .nan)
        driver.frame(0, time: 9.08)
        driver.frame(3, time: 10)
        driver.frame(0, time: 10.08)
        driver.frame(4, time: 11)
        driver.frame(5, time: 11.04)
        driver.frame(0, time: 11.08)
        driver.frame(4, time: 12)
        driver.frame(4, time: 12.04, dy: 0.2)
        driver.frame(0, time: 12.08)
        driver.frame(4, time: 13)
        driver.frame(4, time: 13.04, size: 100)
        driver.frame(0, time: 13.08)
        driver.frame(4, time: 14)
        driver.frame(4, time: 14.04, major: 100)
        driver.frame(0, time: 14.08)
        driver.frame(4, time: 15)
        driver.frame(4, time: 15.04, minor: .nan)
        driver.frame(0, time: 15.08)
        driver.frame(4, time: 16)
        driver.frame(4, time: 16.04, state: 99)
        driver.frame(0, time: 16.08)
        await drainMainQueue()
        #expect(taps == 2)
    }

    @Test func queuedTapsDoNotCrossPauseRestartOrDeinit() async {
        let driver = TrackpadDriverFixture()
        var monitor: MultitouchMonitor? = driver.monitor()
        var taps = 0
        monitor?.onFourFingerTap = { taps += 1 }
        monitor?.start()
        driver.tap(time: 1)
        monitor?.setActiveListening(false)
        driver.tap(time: 2)
        monitor?.setActiveListening(true)
        driver.tap(time: 3)
        monitor?.restartDevices()
        driver.frame(4, time: 4) // partial gesture is cleared on pause and lift after resume cannot trigger
        monitor?.setActiveListening(false)
        monitor?.setActiveListening(true)
        driver.frame(0, time: 4.08)
        await drainMainQueue()
        #expect(taps == 0)
        driver.tap(time: 5)
        await drainMainQueue()
        #expect(taps == 1)
        driver.tap(time: 6)
        monitor = nil
        driver.tap(time: 7)
        await drainMainQueue()
        #expect(taps == 1)
        #expect(driver.liveCount == 0)

        let click = driver.monitor(mousePressed: true)
        click.onFourFingerTap = { taps += 1 }
        click.start()
        driver.tap(time: 8)
        await drainMainQueue()
        #expect(taps == 1)
    }

    @Test func failedDeviceIsNotCountedAndUncertainTeardownKeepsOwnership() {
        let driver = TrackpadDriverFixture(count: 3)
        driver.callbackDuringTransitions = true
        driver.failRegistration = [0]
        driver.failStart = [1]
        let monitor = driver.monitor()
        defer { monitor.stop() }
        monitor.start()
        #expect(monitor.status == .active(deviceCount: 1))
        #expect(driver.calls == ["enumerate", "register 0", "register 1", "register 2", "start 1", "stop 1", "start 2"])
        driver.failStop = [2]
        monitor.setActiveListening(false)
        guard case .deviceUnavailable = monitor.status else { Issue.record("Failed stop reported as standby"); return }
        driver.failRemoval = [1]
        monitor.restartDevices()
        guard case .deviceUnavailable = monitor.status else { Issue.record("Unsafe re-enumeration"); return }
        #expect(driver.calls.suffix(2) == ["unregister 1", "stop 2"])
        #expect(driver.liveCount == 3)
        #expect(driver.calls.count(where: { $0 == "enumerate" }) == 1)
        driver.failStop = []
        driver.failRemoval = []
        monitor.restartDevices()
        #expect(monitor.status == .standby(deviceCount: 2))
        monitor.stop()
        #expect(monitor.status == .stopped && driver.liveCount == 0)
        #expect(!driver.calls.contains("unregister 0"))
    }

    @Test func deinitRetainsFailedRemovalAndNextOwnerRetries() {
        let driver = TrackpadDriverFixture()
        var monitor: MultitouchMonitor? = driver.monitor()
        monitor?.start()
        #expect(monitor?.status == .active(deviceCount: 1))
        let next = driver.monitor()
        defer {
            // A failing assertion should not leave the process-wide route quarantined for later tests.
            driver.failRemoval = []
            next.start(initiallyActive: false)
            next.stop()
        }
        next.start()
        guard case .deviceUnavailable = next.status else { Issue.record("Two owners of one callback"); return }
        driver.failRemoval = [0]
        // Release may otherwise end the local's lifetime before this fault has been installed.
        withExtendedLifetime(monitor) {}
        monitor = nil
        #expect(driver.liveCount == 1 && driver.calls.last == "unregister 0")
        next.start()
        guard case .deviceUnavailable = next.status else { Issue.record("Reopened before callback removal"); return }
        #expect(driver.calls.count(where: { $0 == "enumerate" }) == 1)
        driver.failRemoval = []
        next.start()
        #expect(next.status == .active(deviceCount: 1))
        next.stop()
        #expect(driver.liveCount == 0 && next.status == .stopped)
    }

    @Test func wakeDebounceReenumeratesButDoesNotSurviveStop() async throws {
        let driver = TrackpadDriverFixture()
        let monitor = driver.monitor(observesSystemEvents: true)
        defer { monitor.stop() }
        monitor.start(initiallyActive: false)
        let notifications = NSWorkspace.shared.notificationCenter
        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        // Drive the OS notification handler, not a physical sleep/wake.
        for _ in 0..<100 where driver.calls.count(where: { $0 == "enumerate" }) < 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(driver.calls.count(where: { $0 == "enumerate" }) == 2)
        #expect(monitor.status == .standby(deviceCount: 1))
        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        monitor.stop()
        monitor.start(initiallyActive: false)
        try await Task.sleep(for: .milliseconds(900))
        #expect(driver.calls.count(where: { $0 == "enumerate" }) == 3)
    }

    @Test func unavailableFrameworkAndNoDevicesDoNotClaimActive() {
        let missing = MultitouchMonitor(loadAPI: { .failure(NSError(domain: "test", code: 1)) })
        missing.start()
        guard case .frameworkUnavailable = missing.status else { Issue.record("Missing API not reported"); return }
        let empty = TrackpadDriverFixture(count: 0).monitor()
        empty.start()
        #expect(empty.status == .noDevicesFound)
        empty.stop()
        #expect(empty.status == .stopped)
    }
}
