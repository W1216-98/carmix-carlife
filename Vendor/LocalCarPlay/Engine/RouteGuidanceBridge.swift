// SPDX-License-Identifier: AGPL-3.0-only
// Turns iAP2 route guidance into the CarLife turn-by-turn messages the head unit shows on
// the instrument cluster.
//
// Apple never sends a maneuver image, so the head unit draws its own arrow from CarLife's
// `nextTurn` code. The mapping below is deliberately conservative: an Apple maneuver type that
// has no unambiguous CarLife equivalent is not forwarded, because a wrong arrow is worse than
// no arrow.

import Foundation
#if canImport(CarLifeNavi)
import CarLifeNavi
#endif

public enum RouteGuidanceBridge {
    /// A real route activates the MD navigation module; maneuver delivery is a later step.
    public static func navigationIsActive(from state: IAP2RouteState) -> Bool {
        guard !state.isStale, let update = state.update,
              update.sourceSupportsRouteGuidance != false,
              let phase = update.state else { return false }
        return !phase.endsRoute
    }
    /// Apple maneuver types that map cleanly onto a CarLife turn kind.
    ///
    /// `drivingSide` is Apple's left/right traffic side. For a U-turn it decides which way the
    /// hook points, so it is honoured rather than ignored.
    public static func turnKind(
        for type: IAP2ManeuverType,
        drivingSide: IAP2DrivingSide?
    ) -> CarLifeTurnKind? {
        // The mapping table lives in CarLifeKit so it is covered by the host test suite.
        CarLifeTurnKind.fromAppleManeuver(type.rawValue, leftHandTraffic: drivingSide == .left)
    }

    /// Builds the CarLife guidance point for the currently active maneuver.
    ///
    /// Returns nil when there is nothing the cluster should show: no route, the route ended,
    /// the route went stale, the source app provides no guidance, or the maneuver type has no
    /// safe mapping.
    public static func nextTurn(from state: IAP2RouteState) -> CarLifeNextTurnInfo? {
        guard let update = state.update else { return nil }
        // A route that stopped updating must not leave the last arrow on the cluster forever.
        guard !state.isStale else { return nil }
        // A navigation app that does not opt in reports this as false; that is not an error.
        guard update.sourceSupportsRouteGuidance != false else { return nil }
        guard let guidanceState = update.state, !guidanceState.endsRoute else { return nil }
        // Honours the empty-list grace period so a reroute does not blank the cluster.
        guard let maneuver = state.forwardableManeuver else { return nil }
        guard let kind = turnKind(for: maneuver.type ?? .notSet, drivingSide: maneuver.drivingSide) else {
            return nil
        }
        let distance = update.distanceToNextManeuver ?? maneuver.distanceBetween ?? 0
        // CarLife totalDistance is to the next maneuver, not to the destination.
        let total = max(distance, maneuver.distanceBetween ?? distance)
        let road = [maneuver.afterRoadName, update.currentRoadName].compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
        // `time` is seconds; iOS only publishes a time-to-destination, so it is not the
        // time to the next maneuver and is left at zero rather than invented.
        return try? CarLifeNextTurnInfo(
            action: .update,
            turn: kind,
            roadName: road,
            totalDistance: max(0, total),
            remainDistance: max(0, distance),
            time: 0
        )
    }

    /// The CarLife hide message that clears the cluster card.
    public static func hide() -> CarLifeNextTurnInfo? {
        try? CarLifeNextTurnInfo(
            action: .hide, turn: .dest, roadName: "",
            totalDistance: 0, remainDistance: 0, time: 0
        )
    }

    /// Why `nextTurn(from:)` produced nothing, so a silent cluster can be diagnosed on the car.
    public enum Refusal: Equatable {
        case noRouteYet
        case staleRoute
        case sourceProvidesNoGuidance
        case routeEnded
        case noManeuverYet
        case emptyListPastGrace
        case unmappedManeuverType(Int)
        case rejectedByEncoder
    }

    /// Classifies why nothing is being forwarded, or nil when `nextTurn(from:)` would succeed.
    ///
    /// This mirrors `nextTurn(from:)` step for step so the reason reported is always the reason
    /// that actually blocked the message.
    public static func refusal(for state: IAP2RouteState) -> Refusal? {
        guard let update = state.update else { return .noRouteYet }
        guard !state.isStale else { return .staleRoute }
        guard update.sourceSupportsRouteGuidance != false else { return .sourceProvidesNoGuidance }
        guard let guidanceState = update.state, !guidanceState.endsRoute else { return .routeEnded }
        guard let maneuver = state.forwardableManeuver else {
            return state.emptyListExpired ? .emptyListPastGrace : .noManeuverYet
        }
        let type = maneuver.type ?? .notSet
        guard turnKind(for: type, drivingSide: maneuver.drivingSide) != nil else {
            return .unmappedManeuverType(type.rawValue)
        }
        return nextTurn(from: state) == nil ? .rejectedByEncoder : nil
    }
}
