import Foundation

public struct TouchPoint: Equatable, Sendable {
    public var x: Float
    public var y: Float

    public init(x: Float, y: Float) {
        self.x = x
        self.y = y
    }
}

public enum TouchContactState: Int32, Equatable, Sendable {
    case notTracking = 0
    case startInRange = 1
    case hoverInRange = 2
    case makeTouch = 3
    case touching = 4
    case breakTouch = 5
    case lingerInRange = 6
    case outOfRange = 7

    public var isActiveSurfaceContact: Bool {
        self == .makeTouch || self == .touching
    }
}

public struct TouchContact: Equatable, Sendable {
    public let identifier: Int32
    public let state: TouchContactState
    public let normalizedPosition: TouchPoint
    public let size: Float
    public let majorAxis: Float
    public let minorAxis: Float

    public init(
        identifier: Int32,
        state: TouchContactState,
        normalizedPosition: TouchPoint,
        size: Float = 1.0,
        majorAxis: Float = 10.0,
        minorAxis: Float = 8.0
    ) {
        self.identifier = identifier
        self.state = state
        self.normalizedPosition = normalizedPosition
        self.size = size
        self.majorAxis = majorAxis
        self.minorAxis = minorAxis
    }
}

public struct TouchFrame: Equatable, Sendable {
    public let deviceID: UInt64
    public let timestamp: TimeInterval
    public let contacts: [TouchContact]
    public let isMouseButtonPressed: Bool

    public init(
        deviceID: UInt64 = 0,
        timestamp: TimeInterval,
        contacts: [TouchContact],
        isMouseButtonPressed: Bool = false
    ) {
        self.deviceID = deviceID
        self.timestamp = timestamp
        self.contacts = contacts
        self.isMouseButtonPressed = isMouseButtonPressed
    }
}
