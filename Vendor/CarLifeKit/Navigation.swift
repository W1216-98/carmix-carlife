// CarLife navigation messages the phone sends to the head unit.
//
// Source: Baidu's official `.proto` files and the official 174-page integration guide
// (enumeration tables on pp.151-154). Every field is `required` in proto2, so a message that
// omits one fails `IsInitialized()` on the head unit and is dropped without a diagnostic.

import Foundation

/// `action` of NAVI_NEXT_TURN_INFO and NAVI_ASSITANTGUIDE_INFO (guide table 13.1-2).
public enum CarLifeNaviAction: Int, Equatable, CaseIterable {
    case invalid = 0
    case show = 1
    case update = 2
    case hide = 3
}

/// `nextTurn` of NAVI_NEXT_TURN_INFO (guide table 13.1-3).
///
/// The table is 1-based: `0` is not a valid turn kind, and the head unit picks its arrow from
/// this value. Only the kinds a phone realistically reports are named; every other documented
/// value is preserved as `other` so an unknown code is never silently rewritten.
public enum CarLifeTurnKind: Equatable {
    case front            // 0x01 straight
    case rightFront       // 0x02
    case right            // 0x03
    case rightBack        // 0x04
    case back             // 0x05 U-turn
    case leftBack         // 0x06
    case left             // 0x07
    case leftFront        // 0x08
    case ring             // 0x09 roundabout
    case leftSide         // 0x0B two-way fork, left
    case rightSide        // 0x0C two-way fork, right
    case branchLeft       // 0x14 three-way fork, left
    case branchRight      // 0x15 three-way fork, right
    case branchCenter     // 0x16 three-way fork, center
    case dest             // 0x18 destination / route end
    case inFerry          // 0x1D
    case outFerry         // 0x1E
    case tollGate         // 0x1F
    /// Any other documented value (0x0A, 0x0D...0x13, 0x17, 0x19...0x1C, 0x20...0x4C).
    /// The raw code is kept so the log shows what the head unit actually received.
    case other(Int)

    public static func from(code: Int) -> CarLifeTurnKind? {
        guard (1...0x4C).contains(code) else { return nil }
        switch code {
        case 0x01: return .front
        case 0x02: return .rightFront
        case 0x03: return .right
        case 0x04: return .rightBack
        case 0x05: return .back
        case 0x06: return .leftBack
        case 0x07: return .left
        case 0x08: return .leftFront
        case 0x09: return .ring
        case 0x0B: return .leftSide
        case 0x0C: return .rightSide
        case 0x14: return .branchLeft
        case 0x15: return .branchRight
        case 0x16: return .branchCenter
        case 0x18: return .dest
        case 0x1D: return .inFerry
        case 0x1E: return .outFerry
        case 0x1F: return .tollGate
        default: return .other(code)
        }
    }

    public var code: Int {
        switch self {
        case .front: return 0x01
        case .rightFront: return 0x02
        case .right: return 0x03
        case .rightBack: return 0x04
        case .back: return 0x05
        case .leftBack: return 0x06
        case .left: return 0x07
        case .leftFront: return 0x08
        case .ring: return 0x09
        case .leftSide: return 0x0B
        case .rightSide: return 0x0C
        case .branchLeft: return 0x14
        case .branchRight: return 0x15
        case .branchCenter: return 0x16
        case .dest: return 0x18
        case .inFerry: return 0x1D
        case .outFerry: return 0x1E
        case .tollGate: return 0x1F
        case .other(let code): return code
        }
    }

    public var name: String {
        switch self {
        case .front: return "直行"
        case .rightFront: return "右前方"
        case .right: return "右转"
        case .rightBack: return "右后方"
        case .back: return "掉头"
        case .leftBack: return "左后方"
        case .left: return "左转"
        case .leftFront: return "左前方"
        case .ring: return "环岛"
        case .leftSide: return "左侧岔路"
        case .rightSide: return "右侧岔路"
        case .branchLeft: return "三岔左"
        case .branchRight: return "三岔右"
        case .branchCenter: return "三岔中"
        case .dest: return "终点"
        case .inFerry: return "进渡口"
        case .outFerry: return "出渡口"
        case .tollGate: return "收费站"
        case .other(let code): return "其他(0x\(String(code, radix: 16)))"
        }
    }
}

/// `assistantType` of NAVI_ASSITANTGUIDE_INFO (guide table 13.1-5).
public enum CarLifeAssistantType: Int, Equatable, CaseIterable {
    case invalid = 0
    case trafficSign = 1
    case speedCamera = 2
    case trafficLightCamera = 3
    case violationCamera = 4
    case intervalCamera = 5
}

/// `moduleID` of the CARLIFE_DATA_SUBSCRIBE family (guide pp.103-104).
public enum CarLifeDataModule: Int, Equatable, CaseIterable {
    case turnByTurn = 0
    case assistantGuide = 1
}

/// `moduleID`/`statusID` of MODULE_STATUS. The navigation module id is fixed by Baidu's model.
public enum CarLifeModuleStatus {
    public static let navigationModuleID = 2
    public static let idle = 0
    public static let start = 1
    public static let stop = 2
}

public enum CarLifeNavigationError: Error, Equatable {
    case invalidTurnKind(Int)
    case invalidAction(Int)
    case negativeDistance
    case roadNameTooLong(Int)
    case negativeSpeed
}

extension CarLifeTurnKind {
    /// Maps Apple's iAP2 `ManeuverType` (0x5202 parameter 3) onto a CarLife turn kind.
    ///
    /// The iPhone never sends a maneuver image, so the head unit draws its own arrow from
    /// CarLife's `nextTurn`. A type with no unambiguous CarLife equivalent returns nil: a wrong
    /// arrow is worse than no arrow, and the caller then shows nothing rather than guessing.
    ///
    /// `leftHandTraffic` is Apple's driving side (0x5202 parameter 8); it decides which way a
    /// U-turn hook points.
    public static func fromAppleManeuver(
        _ rawType: Int,
        leftHandTraffic: Bool
    ) -> CarLifeTurnKind? {
        switch rawType {
        case 0, 3, 5, 11:                       // noTurn, straightAhead, followRoad, startRoute
            return .front
        case 1, 20:                             // leftTurn, leftTurnAtEnd
            return .left
        case 2, 21:                             // rightTurn, rightTurnAtEnd
            return .right
        case 13, 22, 49, 52:                    // keepLeft, highwayOffRampLeft, slightLeft, changeHighwayLeft
            return .leftFront
        case 14, 23, 50, 53:                    // keepRight, highwayOffRampRight, slightRight, changeHighwayRight
            return .rightFront
        case 47:                                 // sharpLeftTurn
            return .leftBack
        case 48:                                 // sharpRightTurn
            return .rightBack
        case 4, 18, 19, 26:                     // uTurn, startRouteWithUTurn, uTurnAtRoundabout, uTurnWhenPossible
            // CarLife has one U-turn kind; the traffic side is what orients the hook.
            return leftHandTraffic ? .leftBack : .rightBack
        case 6, 7, 28...46:                     // enterRoundabout, exitRoundabout, roundaboutExit 1...19
            return .ring
        case 10, 12, 24, 25, 27:                // arrive end/at destination and its left/right variants
            return .dest
        case 15:                                 // enterFerry
            return .inFerry
        case 16:                                 // exitFerry
            return .outFerry
        case 8, 9, 17, 51:                      // offRamp, onRamp, changeFerry, changeHighway
            return nil
        case 255:                                // notSet
            return nil
        default:
            return nil
        }
    }
}

/// One turn-by-turn guidance point, validated before it is encoded.
public struct CarLifeNextTurnInfo: Equatable {
    public static let maxRoadNameBytes = 256

    public var action: CarLifeNaviAction
    public var turn: CarLifeTurnKind
    public var roadName: String
    /// Metres to the guidance point.
    public var totalDistance: Int
    /// Metres still to drive.
    public var remainDistance: Int
    /// Seconds to the guidance point.
    public var time: Int

    public init(
        action: CarLifeNaviAction,
        turn: CarLifeTurnKind,
        roadName: String,
        totalDistance: Int,
        remainDistance: Int,
        time: Int
    ) throws {
        guard (1...0x4C).contains(turn.code) else {
            throw CarLifeNavigationError.invalidTurnKind(turn.code)
        }
        guard totalDistance >= 0, remainDistance >= 0, time >= 0 else {
            throw CarLifeNavigationError.negativeDistance
        }
        guard roadName.utf8.count <= Self.maxRoadNameBytes else {
            throw CarLifeNavigationError.roadNameTooLong(roadName.utf8.count)
        }
        self.action = action
        self.turn = turn
        self.roadName = roadName
        self.totalDistance = totalDistance
        self.remainDistance = remainDistance
        self.time = time
    }

    /// CarlifeNaviNextTurnInfo: all six fields are `required`.
    public func encoded() -> Data {
        CarLifeProtoWriter()
            .number(1, Int64(action.rawValue))
            .number(2, Int64(turn.code))
            .text(3, roadName)
            .number(4, Int64(totalDistance))
            .number(5, Int64(remainDistance))
            .number(6, Int64(time))
            .build()
    }
}

/// CarlifeNaviAssitantGuideInfo: all six fields are `required`; `trafficSignType` is reserved.
public struct CarLifeAssistantGuideInfo: Equatable {
    public var action: CarLifeNaviAction
    public var type: CarLifeAssistantType
    public var totalDistance: Int
    public var remainDistance: Int
    /// Metres per second; only meaningful for `speedCamera`.
    public var cameraSpeed: Int

    public init(
        action: CarLifeNaviAction,
        type: CarLifeAssistantType,
        totalDistance: Int,
        remainDistance: Int,
        cameraSpeed: Int
    ) throws {
        guard totalDistance >= 0, remainDistance >= 0 else {
            throw CarLifeNavigationError.negativeDistance
        }
        guard cameraSpeed >= 0 else { throw CarLifeNavigationError.negativeSpeed }
        self.action = action
        self.type = type
        self.totalDistance = totalDistance
        self.remainDistance = remainDistance
        self.cameraSpeed = cameraSpeed
    }

    public func encoded() -> Data {
        CarLifeProtoWriter()
            .number(1, Int64(action.rawValue))
            .number(2, Int64(type.rawValue))
            // Reserved by the guide; the default is 0 and no table is published.
            .number(3, 0)
            .number(4, Int64(totalDistance))
            .number(5, Int64(remainDistance))
            .number(6, Int64(cameraSpeed))
            .build()
    }
}

/// CarlifeModuleStatusList for MODULE_STATUS.
public enum CarLifeModuleStatusEncoder {
    public static func navigation(status: Int) -> Data {
        let entry = CarLifeProtoWriter()
            .number(1, Int64(CarLifeModuleStatus.navigationModuleID))
            .number(2, Int64(status))
            .build()
        return CarLifeProtoWriter().number(1, 1).data(2, entry).build()
    }
}

/// CarlifeSubscribeMobileCarLifeInfoList: the head unit renders nothing unless `supportFlag`
/// is true for the module it asked about.
public enum CarLifeDataSubscriptionEncoder {
    public static func done(supporting modules: [CarLifeDataModule]) -> Data {
        var writer = CarLifeProtoWriter().number(1, Int64(modules.count))
        for module in modules {
            writer = writer.data(2, CarLifeProtoWriter()
                .number(1, Int64(module.rawValue))
                .number(2, 1) // bool true; proto2 bool is a varint
                .build())
        }
        return writer.build()
    }
}

/// Parses the head unit's CARLIFE_DATA_SUBSCRIBE / _START / _STOP payload.
public enum CarLifeDataSubscriptionParser {
    /// The HU-side list is wire-compatible with the subscribe list for field 1 and 2.
    public static func modules(_ data: Data) -> [CarLifeDataModule] {
        guard let proto = try? CarLifeProto.parse(data) else { return [] }
        var seen = Set<Int>()
        var result: [CarLifeDataModule] = []
        for entry in proto.messages(2) {
            guard let raw = entry.number(1), let id = Int(exactly: raw),
                  let module = CarLifeDataModule(rawValue: id), seen.insert(id).inserted else { continue }
            result.append(module)
        }
        return result
    }
}
