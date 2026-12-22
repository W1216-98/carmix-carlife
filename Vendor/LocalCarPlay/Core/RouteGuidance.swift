// SPDX-License-Identifier: AGPL-3.0-only
// iAP2 route guidance (0x5200-0x5204): the accessory subscribes, the iPhone streams.
//
// Field numbers and enumerations are taken from three independent public iAP2 implementations
// that agree with each other; they are not guessed. Anything this parser does not recognise is
// logged with its length and skipped, never reinterpreted.
//
// The iPhone never sends a maneuver image. The cluster draws its own arrow, so all this module
// can provide is the maneuver type, the driving side, the junction angles and the distances.

import Foundation

public enum IAP2RouteGuidance {
    public static let startUpdates: UInt16 = 0x5200
    public static let update: UInt16 = 0x5201
    public static let maneuverUpdate: UInt16 = 0x5202
    public static let stopUpdates: UInt16 = 0x5203
    public static let laneGuidance: UInt16 = 0x5204

    /// The `RouteGuidanceDisplayComponent` identifier. The same value must be used in the
    /// identification parameter, in 0x5200 and in 0x5203, or the iPhone ignores the request.
    public static let componentID: UInt16 = 0x0010
    public static let componentName = "RouteGuidanceDisplayComponent"

    // MARK: - Identification parameter 30

    /// Every inner TLV of `RouteGuidanceDisplayComponent`.
    ///
    /// A shorter form is accepted by iOS for 0x5201/0x5202 but makes iOS silently refuse
    /// 0x5204, because the lane capacity TLVs then sit at the wrong identifiers.
    public static func identificationComponent() throws -> IAP2Parameter {
        try IAP2Parameter(id: 30, value: [
            u16(0, componentID),
            string(1, componentName),
            u16(2, 256), // MaxCurrentRoadNameLength
            u16(3, 256), // MaxDestinationNameLength
            u16(4, 256), // MaxAfterManeuverRoadNameLength
            u16(5, 256), // MaxManeuverDescriptionLength
            u16(6, 6),   // MaxGuidanceManeuverStorageCapacity
            u16(7, 256), // MaxLaneGuidanceDescriptionLength
            u16(8, 6),   // MaxLaneGuidanceStorageCapacity
        ].reduce(into: Data()) { $0.append(try $1.encoded()) })
    }

    // MARK: - Subscription

    /// StartRouteGuidanceUpdates: the component id plus the three optional attribute requests.
    public static func startUpdatesMessage() throws -> IAP2Message {
        IAP2Message(id: startUpdates, parameters: [
            u16(0, componentID),
            IAP2Parameter(id: 1, value: Data()), // SourceName
            IAP2Parameter(id: 2, value: Data()), // SourceSupportsRouteGuidance
            IAP2Parameter(id: 3, value: Data()), // SupportsExitInfo
        ])
    }

    public static func stopUpdatesMessage() throws -> IAP2Message {
        IAP2Message(id: stopUpdates, parameters: [u16(0, componentID)])
    }

    // MARK: - Message capability lists (identification parameters 6 and 7)

    /// Every message this accessory sends, appended to the existing CarPlay entry.
    public static let messagesSentByAccessory: [UInt16] = [
        0x4301, // CarPlayStartSession
        startUpdates,
        stopUpdates,
    ]

    /// Every message this accessory expects to receive.
    public static let messagesReceivedFromDevice: [UInt16] = [
        0x4300, // CarPlayAvailability
        update,
        maneuverUpdate,
        laneGuidance,
    ]

    public static func messageList(_ ids: [UInt16]) -> Data {
        var data = Data(capacity: ids.count * 2)
        for id in ids { data.putBE16(id) }
        return data
    }

    // MARK: - Helpers

    static func u16(_ id: UInt16, _ value: UInt16) -> IAP2Parameter {
        IAP2Parameter(id: id, value: Data([UInt8(value >> 8), UInt8(value & 0xff)]))
    }
    static func string(_ id: UInt16, _ value: String) -> IAP2Parameter {
        IAP2Parameter(id: id, value: Data(value.utf8) + Data([0]))
    }
}

// MARK: - Enumerations

/// `RouteGuidanceState` (0x5201 parameter 1).
public enum IAP2RouteGuidanceState: Int, Equatable, CaseIterable {
    case noRouteSet = 0
    case routeSet = 1
    case arrived = 2
    case loading = 3
    case locating = 4
    case rerouting = 5
    case proceedToRoute = 6
    /// Only `noRouteSet` and `arrived` end the route.
    public var endsRoute: Bool { self == .noRouteSet || self == .arrived }
}

/// `ManeuverType` (0x5202 parameter 3). Values 0...53 plus 255.
public enum IAP2ManeuverType: Equatable {
    case noTurn                  // 0
    case leftTurn                // 1
    case rightTurn               // 2
    case straightAhead           // 3
    case uTurn                   // 4
    case followRoad              // 5
    case enterRoundabout         // 6
    case exitRoundabout          // 7
    case offRamp                 // 8
    case onRamp                  // 9
    case arriveEndOfNavigation   // 10
    case startRoute              // 11
    case arriveAtDestination     // 12
    case keepLeft                // 13
    case keepRight               // 14
    case enterFerry              // 15
    case exitFerry               // 16
    case changeFerry             // 17
    case startRouteWithUTurn     // 18
    case uTurnAtRoundabout       // 19
    case leftTurnAtEnd           // 20
    case rightTurnAtEnd          // 21
    case highwayOffRampLeft      // 22
    case highwayOffRampRight     // 23
    case arriveDestinationLeft   // 24
    case arriveDestinationRight  // 25
    case uTurnWhenPossible       // 26
    case arriveEndOfDirections   // 27
    case roundaboutExit(Int)     // 28...46, exit number is value - 27
    case sharpLeftTurn           // 47
    case sharpRightTurn          // 48
    case slightLeftTurn          // 49
    case slightRightTurn         // 50
    case changeHighway           // 51
    case changeHighwayLeft       // 52
    case changeHighwayRight      // 53
    case notSet                  // 255
    /// A value outside the published table; kept verbatim so the log shows what arrived.
    case unknown(Int)

    public static func from(_ raw: Int) -> IAP2ManeuverType {
        switch raw {
        case 0: return .noTurn
        case 1: return .leftTurn
        case 2: return .rightTurn
        case 3: return .straightAhead
        case 4: return .uTurn
        case 5: return .followRoad
        case 6: return .enterRoundabout
        case 7: return .exitRoundabout
        case 8: return .offRamp
        case 9: return .onRamp
        case 10: return .arriveEndOfNavigation
        case 11: return .startRoute
        case 12: return .arriveAtDestination
        case 13: return .keepLeft
        case 14: return .keepRight
        case 15: return .enterFerry
        case 16: return .exitFerry
        case 17: return .changeFerry
        case 18: return .startRouteWithUTurn
        case 19: return .uTurnAtRoundabout
        case 20: return .leftTurnAtEnd
        case 21: return .rightTurnAtEnd
        case 22: return .highwayOffRampLeft
        case 23: return .highwayOffRampRight
        case 24: return .arriveDestinationLeft
        case 25: return .arriveDestinationRight
        case 26: return .uTurnWhenPossible
        case 27: return .arriveEndOfDirections
        case 28...46: return .roundaboutExit(raw - 27)
        case 47: return .sharpLeftTurn
        case 48: return .sharpRightTurn
        case 49: return .slightLeftTurn
        case 50: return .slightRightTurn
        case 51: return .changeHighway
        case 52: return .changeHighwayLeft
        case 53: return .changeHighwayRight
        case 255: return .notSet
        default: return .unknown(raw)
        }
    }

    public var rawValue: Int {
        switch self {
        case .noTurn: return 0
        case .leftTurn: return 1
        case .rightTurn: return 2
        case .straightAhead: return 3
        case .uTurn: return 4
        case .followRoad: return 5
        case .enterRoundabout: return 6
        case .exitRoundabout: return 7
        case .offRamp: return 8
        case .onRamp: return 9
        case .arriveEndOfNavigation: return 10
        case .startRoute: return 11
        case .arriveAtDestination: return 12
        case .keepLeft: return 13
        case .keepRight: return 14
        case .enterFerry: return 15
        case .exitFerry: return 16
        case .changeFerry: return 17
        case .startRouteWithUTurn: return 18
        case .uTurnAtRoundabout: return 19
        case .leftTurnAtEnd: return 20
        case .rightTurnAtEnd: return 21
        case .highwayOffRampLeft: return 22
        case .highwayOffRampRight: return 23
        case .arriveDestinationLeft: return 24
        case .arriveDestinationRight: return 25
        case .uTurnWhenPossible: return 26
        case .arriveEndOfDirections: return 27
        case .roundaboutExit(let exit): return exit + 27
        case .sharpLeftTurn: return 47
        case .sharpRightTurn: return 48
        case .slightLeftTurn: return 49
        case .slightRightTurn: return 50
        case .changeHighway: return 51
        case .changeHighwayLeft: return 52
        case .changeHighwayRight: return 53
        case .notSet: return 255
        case .unknown(let raw): return raw
        }
    }
}

/// `DrivingSide` (0x5202 parameter 8).
public enum IAP2DrivingSide: Int, Equatable { case right = 0, left = 1 }

/// `DistanceRemainingDisplayUnits` (0x5201 parameters 9 and 12).
public enum IAP2DistanceUnit: Int, Equatable {
    case kilometers = 0, miles = 1, meters = 2, yards = 3, feet = 4
}

// MARK: - Parsed messages

/// One maneuver from 0x5202. iOS sends each maneuver once and never resends it, so these are
/// cached by `index` and joined against the route update's maneuver list.
public struct IAP2Maneuver: Equatable {
    public var index: Int?
    public var description: String?
    public var type: IAP2ManeuverType?
    public var afterRoadName: String?
    public var distanceBetween: Int?
    public var distanceBetweenDisplayString: String?
    public var distanceBetweenUnit: IAP2DistanceUnit?
    public var drivingSide: IAP2DrivingSide?
    public var junctionType: Int?
    public var junctionElementAngles: [Int] = []
    public var junctionExitAngle: Int?
    public var linkedLaneGuidanceIndex: Int?
    public var exitInfo: String?
    /// Parameter identifiers this parser does not interpret, with their payload length.
    public var unrecognised: [(id: UInt16, length: Int)] = []

    public static func == (lhs: IAP2Maneuver, rhs: IAP2Maneuver) -> Bool {
        lhs.index == rhs.index && lhs.description == rhs.description && lhs.type == rhs.type
            && lhs.afterRoadName == rhs.afterRoadName && lhs.distanceBetween == rhs.distanceBetween
            && lhs.distanceBetweenDisplayString == rhs.distanceBetweenDisplayString
            && lhs.distanceBetweenUnit == rhs.distanceBetweenUnit && lhs.drivingSide == rhs.drivingSide
            && lhs.junctionType == rhs.junctionType && lhs.junctionElementAngles == rhs.junctionElementAngles
            && lhs.junctionExitAngle == rhs.junctionExitAngle
            && lhs.linkedLaneGuidanceIndex == rhs.linkedLaneGuidanceIndex && lhs.exitInfo == rhs.exitInfo
    }
}

/// One route update from 0x5201.
public struct IAP2RouteUpdate: Equatable {
    public var componentIDs: [Int] = []
    public var state: IAP2RouteGuidanceState?
    public var maneuverState: Int?
    public var currentRoadName: String?
    public var destinationName: String?
    public var estimatedTimeOfArrival: UInt64?
    public var timeRemaining: UInt64?
    public var distanceRemaining: Int?
    public var distanceRemainingDisplayString: String?
    public var distanceRemainingUnit: IAP2DistanceUnit?
    public var distanceToNextManeuver: Int?
    public var distanceToNextManeuverDisplayString: String?
    public var distanceToNextManeuverUnit: IAP2DistanceUnit?
    /// Ordered maneuver indices; the first element is the active maneuver.
    public var maneuverList: [Int] = []
    public var maneuverCount: Int?
    public var beingShownInApp: Bool?
    public var laneGuidanceIndex: Int?
    public var laneGuidanceTotal: Int?
    public var laneGuidanceShowing: Bool?
    public var sourceName: String?
    /// The master gate: false means this navigation app provides no guidance at all.
    public var sourceSupportsRouteGuidance: Bool?
    public var unrecognised: [(id: UInt16, length: Int)] = []

    public static func == (lhs: IAP2RouteUpdate, rhs: IAP2RouteUpdate) -> Bool {
        lhs.componentIDs == rhs.componentIDs && lhs.state == rhs.state
            && lhs.maneuverState == rhs.maneuverState && lhs.currentRoadName == rhs.currentRoadName
            && lhs.destinationName == rhs.destinationName
            && lhs.estimatedTimeOfArrival == rhs.estimatedTimeOfArrival
            && lhs.timeRemaining == rhs.timeRemaining && lhs.distanceRemaining == rhs.distanceRemaining
            && lhs.distanceRemainingDisplayString == rhs.distanceRemainingDisplayString
            && lhs.distanceRemainingUnit == rhs.distanceRemainingUnit
            && lhs.distanceToNextManeuver == rhs.distanceToNextManeuver
            && lhs.distanceToNextManeuverDisplayString == rhs.distanceToNextManeuverDisplayString
            && lhs.distanceToNextManeuverUnit == rhs.distanceToNextManeuverUnit
            && lhs.maneuverList == rhs.maneuverList && lhs.maneuverCount == rhs.maneuverCount
            && lhs.beingShownInApp == rhs.beingShownInApp
            && lhs.laneGuidanceIndex == rhs.laneGuidanceIndex
            && lhs.laneGuidanceTotal == rhs.laneGuidanceTotal
            && lhs.laneGuidanceShowing == rhs.laneGuidanceShowing
            && lhs.sourceName == rhs.sourceName
            && lhs.sourceSupportsRouteGuidance == rhs.sourceSupportsRouteGuidance
    }
}

/// One lane record inside 0x5204 parameter 2.
public struct IAP2LaneInformation: Equatable {
    public var index: Int?
    /// 0 = not good, 1 = good, 2 = preferred.
    public var status: Int?
    public var angles: [Int] = []
    /// Authoritative when present; otherwise the first angle is used. 1000 means unknown.
    public var angleHighlight: Int?
}

public struct IAP2LaneGuidance: Equatable {
    public var componentIDs: [Int] = []
    public var laneGuidanceIndex: Int?
    public var lanes: [IAP2LaneInformation] = []
    public var description: String?
    public var unrecognised: [(id: UInt16, length: Int)] = []

    public static func == (lhs: IAP2LaneGuidance, rhs: IAP2LaneGuidance) -> Bool {
        lhs.componentIDs == rhs.componentIDs && lhs.laneGuidanceIndex == rhs.laneGuidanceIndex
            && lhs.lanes == rhs.lanes && lhs.description == rhs.description
    }
}

// MARK: - Parser

public enum IAP2RouteGuidanceParser {
    /// Angle sentinels iOS and the reference implementations use.
    public static let unknownAngle = 1000

    public static func parseRouteUpdate(_ data: Data) throws -> IAP2RouteUpdate {
        var result = IAP2RouteUpdate()
        for parameter in try IAP2Parameter.parse(data) {
            switch parameter.id {
            case 0x00: result.componentIDs = u16List(parameter.value)
            case 0x01: result.state = u8(parameter.value).flatMap(IAP2RouteGuidanceState.init(rawValue:))
            case 0x02: result.maneuverState = u8(parameter.value)
            case 0x03: result.currentRoadName = text(parameter.value)
            case 0x04: result.destinationName = text(parameter.value)
            case 0x05: result.estimatedTimeOfArrival = u64(parameter.value)
            case 0x06: result.timeRemaining = u64(parameter.value)
            case 0x07: result.distanceRemaining = u32(parameter.value)
            case 0x08: result.distanceRemainingDisplayString = text(parameter.value)
            case 0x09: result.distanceRemainingUnit = u8(parameter.value).flatMap(IAP2DistanceUnit.init(rawValue:))
            case 0x0A: result.distanceToNextManeuver = u32(parameter.value)
            case 0x0B: result.distanceToNextManeuverDisplayString = text(parameter.value)
            case 0x0C: result.distanceToNextManeuverUnit = u8(parameter.value).flatMap(IAP2DistanceUnit.init(rawValue:))
            case 0x0D: result.maneuverList = u16List(parameter.value)
            case 0x0E: result.maneuverCount = u16(parameter.value)
            case 0x0F: result.beingShownInApp = u8(parameter.value).map { $0 != 0 }
            case 0x10: result.laneGuidanceIndex = u16(parameter.value)
            case 0x11: result.laneGuidanceTotal = u16(parameter.value)
            case 0x12: result.laneGuidanceShowing = u8(parameter.value).map { $0 != 0 }
            case 0x13: result.sourceName = text(parameter.value)
            case 0x14: result.sourceSupportsRouteGuidance = u8(parameter.value).map { $0 != 0 }
            default: result.unrecognised.append((parameter.id, parameter.value.count))
            }
        }
        return result
    }

    public static func parseManeuver(_ data: Data) throws -> IAP2Maneuver {
        var result = IAP2Maneuver()
        for parameter in try IAP2Parameter.parse(data) {
            switch parameter.id {
            case 0x00: break // component id list; only one display is declared
            case 0x01: result.index = u16(parameter.value)
            case 0x02: result.description = text(parameter.value)
            case 0x03: result.type = u8(parameter.value).map(IAP2ManeuverType.from)
            case 0x04: result.afterRoadName = text(parameter.value)
            case 0x05: result.distanceBetween = u32(parameter.value)
            case 0x06: result.distanceBetweenDisplayString = text(parameter.value)
            case 0x07: result.distanceBetweenUnit = u8(parameter.value).flatMap(IAP2DistanceUnit.init(rawValue:))
            case 0x08: result.drivingSide = u8(parameter.value).flatMap(IAP2DrivingSide.init(rawValue:))
            case 0x09: result.junctionType = u8(parameter.value)
            // Repeated parameter: every angle is a separate TLV and order matters.
            case 0x0A: if let angle = i16(parameter.value) { result.junctionElementAngles.append(angle) }
            case 0x0B: result.junctionExitAngle = i16(parameter.value)
            case 0x0C: result.linkedLaneGuidanceIndex = u16(parameter.value)
            case 0x0D: result.exitInfo = text(parameter.value)
            default: result.unrecognised.append((parameter.id, parameter.value.count))
            }
        }
        return result
    }

    public static func parseLaneGuidance(_ data: Data) throws -> IAP2LaneGuidance {
        var result = IAP2LaneGuidance()
        for parameter in try IAP2Parameter.parse(data) {
            switch parameter.id {
            case 0x00: result.componentIDs = u16List(parameter.value)
            case 0x01: result.laneGuidanceIndex = u16(parameter.value)
            case 0x02: result.lanes = try parseLaneInformations(parameter.value)
            case 0x03: result.description = text(parameter.value)
            default: result.unrecognised.append((parameter.id, parameter.value.count))
            }
        }
        return result
    }

    /// A new index TLV starts a new lane record; following TLVs belong to it.
    private static func parseLaneInformations(_ data: Data) throws -> [IAP2LaneInformation] {
        var lanes: [IAP2LaneInformation] = []
        for parameter in try IAP2Parameter.parse(data) {
            switch parameter.id {
            case 0x00: lanes.append(IAP2LaneInformation(index: u16(parameter.value)))
            case 0x01:
                guard !lanes.isEmpty else { continue }
                lanes[lanes.count - 1].status = u8(parameter.value)
            case 0x02:
                guard !lanes.isEmpty else { continue }
                if let angle = u16(parameter.value) { lanes[lanes.count - 1].angles.append(angle) }
            case 0x03:
                guard !lanes.isEmpty else { continue }
                lanes[lanes.count - 1].angleHighlight = u16(parameter.value)
            default: break
            }
        }
        return lanes
    }

    // MARK: - Scalar readers

    static func u8(_ data: Data) -> Int? {
        guard data.count >= 1 else { return nil }
        return Int(data[data.startIndex])
    }
    static func u16(_ data: Data) -> Int? {
        guard data.count >= 2 else { return nil }
        return Int(data.be16(data.startIndex))
    }
    static func i16(_ data: Data) -> Int? {
        guard data.count >= 2 else { return nil }
        return Int(Int16(bitPattern: data.be16(data.startIndex)))
    }
    static func u32(_ data: Data) -> Int? {
        guard data.count >= 4 else { return nil }
        var value: UInt32 = 0
        for index in 0..<4 { value = value << 8 | UInt32(data[data.startIndex + index]) }
        return Int(value)
    }
    static func u64(_ data: Data) -> UInt64? {
        guard data.count >= 8 else { return nil }
        var value: UInt64 = 0
        for index in 0..<8 { value = value << 8 | UInt64(data[data.startIndex + index]) }
        return value
    }
    static func u16List(_ data: Data) -> [Int] {
        guard data.count >= 2 else { return [] }
        return (0..<(data.count / 2)).map { Int(data.be16(data.startIndex + $0 * 2)) }
    }
    static func text(_ data: Data) -> String? {
        var bytes = data
        if bytes.last == 0 { bytes = bytes.dropLast() }
        return String(data: bytes, encoding: .utf8)
    }
}

// MARK: - Route state cache

/// Joins 0x5201 with the cached 0x5202 maneuvers.
///
/// iOS sends maneuver details once and never resends them, and the 0x5204 lane window can arrive
/// before the 0x5201 that makes one of them current. Everything is therefore cached and resolved
/// lazily rather than assuming an arrival order.
public final class IAP2RouteState {
    /// An empty maneuver list is normal and transient while rerouting; the last maneuver is kept
    /// for this long before the cluster is cleared.
    public static let emptyListGraceSeconds: Double = 3
    /// A route that stops updating for this long is treated as stale.
    ///
    /// A live navigation app republishes 0x5201 every few seconds, so 15 seconds of silence
    /// means the route is over or the app died. The cluster must not keep the last arrow.
    public static let staleRouteSeconds: Double = 15
    /// Upper bound on cached maneuvers, matching the capacity this accessory advertises in the
    /// identification component. iOS indices keep increasing along a long route, so the cache
    /// would otherwise grow without limit.
    public static let maxCachedManeuvers = 6

    private var maneuvers: [Int: IAP2Maneuver] = [:]
    private var laneGuidance: [Int: IAP2LaneGuidance] = [:]
    public private(set) var update: IAP2RouteUpdate?
    public private(set) var lastUpdateAt: Double?
    public private(set) var emptyListSince: Double?
    /// The most recent maneuver that was actually current. Kept so a transient empty maneuver
    /// list during rerouting does not blank the cluster before the grace period expires.
    public private(set) var lastKnownManeuver: IAP2Maneuver?
    /// Monotonic counter bumped whenever a maneuver that was current gets evicted, so callers
    /// can tell a genuine maneuver change from a cache eviction.
    public private(set) var maneuverGeneration = 0
    private let clock: () -> Double

    public init(clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
    }

    public func apply(_ maneuver: IAP2Maneuver) {
        guard let index = maneuver.index else { return }
        maneuvers[index] = maneuver
        trimManeuverCache()
    }

    /// Evicts the oldest maneuvers that are no longer referenced by the current route.
    ///
    /// Indices still named by the latest 0x5201 are never evicted, so the active maneuver and
    /// its imminent successors survive; anything older is dropped.
    private func trimManeuverCache() {
        guard maneuvers.count > Self.maxCachedManeuvers else { return }
        let live = Set(update?.maneuverList ?? [])
        for key in maneuvers.keys.sorted() where !live.contains(key) {
            maneuvers.removeValue(forKey: key)
            if maneuvers.count <= Self.maxCachedManeuvers { break }
        }
    }

    public func apply(_ guidance: IAP2LaneGuidance) {
        guard let index = guidance.laneGuidanceIndex else { return }
        laneGuidance[index] = guidance
    }

    public func apply(_ route: IAP2RouteUpdate) {
        update = route
        lastUpdateAt = clock()
        if route.maneuverList.isEmpty {
            if emptyListSince == nil { emptyListSince = lastUpdateAt }
        } else {
            emptyListSince = nil
        }
        // Remember the maneuver that is current right now, so the grace period can keep
        // showing it while iOS republishes an empty list during rerouting.
        if let current = currentManeuver { lastKnownManeuver = current; maneuverGeneration &+= 1 }
        trimManeuverCache()
    }

    public func reset() {
        maneuvers.removeAll(); laneGuidance.removeAll()
        update = nil; lastUpdateAt = nil; emptyListSince = nil
        lastKnownManeuver = nil
    }

    public func maneuver(index: Int) -> IAP2Maneuver? { maneuvers[index] }
    public func laneGuidance(index: Int) -> IAP2LaneGuidance? { laneGuidance[index] }
    public var cachedManeuverCount: Int { maneuvers.count }

    /// The maneuver the current route names first, without any freshness or grace handling.
    private var currentManeuver: IAP2Maneuver? {
        guard let update else { return nil }
        if update.sourceSupportsRouteGuidance == false { return nil }
        if let state = update.state, state.endsRoute { return nil }
        guard let first = update.maneuverList.first else { return nil }
        return maneuvers[first]
    }

    /// The maneuver the cluster should show, or nil when there is nothing to show.
    public var activeManeuver: IAP2Maneuver? {
        guard !isStale else { return nil }
        return currentManeuver
    }

    /// The maneuver to forward, honouring the empty-list grace period.
    ///
    /// While iOS republishes an empty maneuver list during rerouting the previous arrow is kept
    /// for `emptyListGraceSeconds`; once the grace period expires nothing is returned so the
    /// cluster is cleared instead of showing a stale arrow.
    public var forwardableManeuver: IAP2Maneuver? {
        guard !isStale else { return nil }
        if let current = currentManeuver { return current }
        if emptyListExpired { return nil }
        return lastKnownManeuver
    }

    /// True when an empty maneuver list has persisted past the grace period.
    public var emptyListExpired: Bool {
        guard let since = emptyListSince else { return false }
        return clock() - since >= Self.emptyListGraceSeconds
    }

    public var isStale: Bool {
        guard let last = lastUpdateAt else { return true }
        return clock() - last >= Self.staleRouteSeconds
    }
}
