import Foundation
import Synchronization

public enum FourFingerTapEvent: Equatable, Sendable {
    case none
    case recognized(timestamp: TimeInterval, duration: TimeInterval, maxDisplacement: Float)
    case rejected(reason: RejectionReason)

    public enum RejectionReason: String, Equatable, Sendable {
        case tooManyFingers
        case excessiveMovement
        case durationTooLong
        case durationTooShort
        case mouseButtonPressed
        case palmDetected
        case cooldown
        case insufficientFingers
    }
}

/// Pure, deterministic state machine recognizing light capacitive 4-finger taps
/// without requiring physical click or Force Click.
/// Uses Swift 6.4 `InlineArray` + `Mutex` (zero heap allocations and zero UB on 120 Hz MultitouchSupport callbacks).
public final class FourFingerTapRecognizer: Sendable {
    private struct TouchSlot: Sendable {
        var id: Int32 = 0
        var x: Float = 0
        var y: Float = 0
    }

    private struct InitialTouchSlots: Sendable {
        private var slots = InlineArray<8, TouchSlot>(repeating: TouchSlot())
        private var count = 0

        mutating func removeAll() { count = 0 }

        @inline(__always)
        func position(for id: Int32) -> (x: Float, y: Float)? {
            for i in 0..<count where slots[i].id == id {
                return (slots[i].x, slots[i].y)
            }
            return nil
        }

        @inline(__always)
        mutating func insert(id: Int32, pos: TouchPoint) {
            guard count < 8 else { return }
            slots[count] = TouchSlot(id: id, x: pos.x, y: pos.y)
            count += 1
        }
    }

    private struct DeviceGestureState: Sendable {
        var inProgress = false
        var firstTouchTimestamp: TimeInterval = 0
        var peakFingerCount = 0
        var initialPositions = InitialTouchSlots()
        var maxDisplacementSq: Float = 0
        var rejectionReason: FourFingerTapEvent.RejectionReason?
    }

    private struct State: Sendable {
        static let maxTrackedDevices = 8
        var config: FourFingerTapConfig
        var devices: [(id: UInt64, state: DeviceGestureState)] = []
        var lastRecognizedTimestamp: TimeInterval = -.infinity

        init(config: FourFingerTapConfig) {
            self.config = config
            self.devices.reserveCapacity(4)
        }

        @inline(__always)
        func indexForDevice(_ deviceID: UInt64) -> Int? {
            for i in devices.indices where devices[i].id == deviceID { return i }
            return nil
        }

        mutating func ensureDeviceIndex(_ deviceID: UInt64) -> Int {
            if let existing = indexForDevice(deviceID) { return existing }
            if devices.count >= Self.maxTrackedDevices,
               let idleIdx = devices.firstIndex(where: { !$0.state.inProgress }) {
                devices[idleIdx] = (deviceID, DeviceGestureState())
                return idleIdx
            }
            let idx = devices.count
            devices.append((deviceID, DeviceGestureState()))
            return idx
        }

        mutating func finalizeLift(index: Int, timestamp: TimeInterval) -> FourFingerTapEvent {
            let duration = timestamp - devices[index].state.firstTouchTimestamp
            let peak = devices[index].state.peakFingerCount
            let displacement = sqrtf(devices[index].state.maxDisplacementSq)
            let priorRejection = devices[index].state.rejectionReason

            devices[index].state = DeviceGestureState()

            if let priorRejection { return .rejected(reason: priorRejection) }
            if peak < 4 { return .rejected(reason: .insufficientFingers) }
            if peak > 4 { return .rejected(reason: .tooManyFingers) }
            if duration < config.minTapDuration { return .rejected(reason: .durationTooShort) }
            if duration > config.maxTapDuration { return .rejected(reason: .durationTooLong) }
            if displacement > config.maxNormalizedMovement { return .rejected(reason: .excessiveMovement) }
            if timestamp - lastRecognizedTimestamp < config.cooldownDuration { return .rejected(reason: .cooldown) }

            lastRecognizedTimestamp = timestamp
            return .recognized(timestamp: timestamp, duration: duration, maxDisplacement: displacement)
        }
    }

    private let state: Mutex<State>

    public init(config: FourFingerTapConfig = FourFingerTapConfig()) {
        self.state = Mutex(State(config: config))
    }

    public func updateConfig(_ newConfig: FourFingerTapConfig) {
        state.withLock { $0.config = newConfig }
    }

    public func reset() {
        state.withLock { s in
            for i in s.devices.indices { s.devices[i].state = DeviceGestureState() }
            s.lastRecognizedTimestamp = -.infinity
        }
    }

    public func process(frame: TouchFrame) -> FourFingerTapEvent {
        let contacts = frame.contacts
        return processContacts(
            deviceID: frame.deviceID,
            timestamp: frame.timestamp,
            count: contacts.count,
            contactAt: { contacts[$0] },
            isMouseButtonPressed: { frame.isMouseButtonPressed }
        )
    }

    /// Zero-allocation frame processor invoked directly from MultitouchSupport C callbacks
    /// as well as unit-test `TouchFrame` wrappers.
    public func processContacts(
        deviceID: UInt64,
        timestamp: TimeInterval,
        count: Int,
        contactAt: (Int) -> TouchContact,
        isMouseButtonPressed: () -> Bool
    ) -> FourFingerTapEvent {
        state.withLock { s in
            if count == 0 {
                guard let idx = s.indexForDevice(deviceID), s.devices[idx].state.inProgress else { return .none }
                return s.finalizeLift(index: idx, timestamp: timestamp)
            }

            var activeCount = 0
            var validCount = 0
            var palmDetected = false
            let maxSize = s.config.maxFingerSize
            let maxAxis = s.config.maxMajorAxis

            for i in 0..<count {
                let c = contactAt(i)
                guard c.state.isActiveSurfaceContact else { continue }
                activeCount += 1
                if c.size > maxSize || c.majorAxis > maxAxis { palmDetected = true }
                else { validCount += 1 }
            }

            if activeCount == 0 {
                guard let idx = s.indexForDevice(deviceID), s.devices[idx].state.inProgress else { return .none }
                return s.finalizeLift(index: idx, timestamp: timestamp)
            }

            let devIdx = s.ensureDeviceIndex(deviceID)
            if !s.devices[devIdx].state.inProgress {
                s.devices[devIdx].state.inProgress = true
                s.devices[devIdx].state.firstTouchTimestamp = timestamp
                s.devices[devIdx].state.peakFingerCount = 0
                s.devices[devIdx].state.initialPositions.removeAll()
                s.devices[devIdx].state.maxDisplacementSq = 0
                s.devices[devIdx].state.rejectionReason = nil
            }

            if s.devices[devIdx].state.rejectionReason != nil { return .none }
            if palmDetected { s.devices[devIdx].state.rejectionReason = .palmDetected; return .none }
            if timestamp - s.devices[devIdx].state.firstTouchTimestamp > s.config.maxTapDuration {
                s.devices[devIdx].state.rejectionReason = .durationTooLong
                return .none
            }
            if validCount > s.devices[devIdx].state.peakFingerCount {
                s.devices[devIdx].state.peakFingerCount = validCount
            }
            if validCount > 4 { s.devices[devIdx].state.rejectionReason = .tooManyFingers; return .none }
            if s.devices[devIdx].state.peakFingerCount == 4 && isMouseButtonPressed() {
                s.devices[devIdx].state.rejectionReason = .mouseButtonPressed
                return .none
            }

            let maxMoveSq = s.config.maxNormalizedMovement * s.config.maxNormalizedMovement
            for i in 0..<count {
                let c = contactAt(i)
                guard c.state.isActiveSurfaceContact, c.size <= maxSize, c.majorAxis <= maxAxis else { continue }
                if let initial = s.devices[devIdx].state.initialPositions.position(for: c.identifier) {
                    let dx = c.normalizedPosition.x - initial.x
                    let dy = c.normalizedPosition.y - initial.y
                    let distSq = dx * dx + dy * dy
                    if distSq > s.devices[devIdx].state.maxDisplacementSq {
                        s.devices[devIdx].state.maxDisplacementSq = distSq
                    }
                    if distSq > maxMoveSq {
                        s.devices[devIdx].state.rejectionReason = .excessiveMovement
                        break
                    }
                } else {
                    s.devices[devIdx].state.initialPositions.insert(id: c.identifier, pos: c.normalizedPosition)
                }
            }
            return .none
        }
    }
}
