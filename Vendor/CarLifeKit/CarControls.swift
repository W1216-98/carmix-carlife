import Foundation

enum CarLifeLateralKeyMode: String, CaseIterable { case tracks, focus }

/// UI-independent routing, so left/right track changes are tested separately from menu movement.
enum CarLifeControlAction: String, CaseIterable {
    case home, back, select, knobPrevious, knobNext, previous, playPause, next, siri
    var isMedia: Bool { self == .previous || self == .next || self == .playPause }
}

struct CarLifeKeyRouter {
    private var lastMedia: CarLifeControlAction?
    private var lastMediaTime = -Double.infinity
    let repeatGuardSeconds: Double = 0.18

    static func mapped(_ key: CarLifeKey, lateral: CarLifeLateralKeyMode) -> CarLifeControlAction {
        switch key {
        case .home: return .home
        case .back: return .back
        case .select: return .select
        case .knobLeft: return lateral == .tracks ? .previous : .knobPrevious
        case .knobRight: return lateral == .tracks ? .next : .knobNext
        case .knobUp: return .knobPrevious
        case .knobDown: return .knobNext
        case .previous: return .previous
        case .next: return .next
        case .playPause: return .playPause
        case .voice: return .siri
        }
    }
    mutating func route(_ key: CarLifeKey, lateral: CarLifeLateralKeyMode, at time: Double) -> CarLifeControlAction? {
        guard time.isFinite else { return nil }
        let action = Self.mapped(key, lateral: lateral)
        if action.isMedia {
            let elapsed = time - lastMediaTime
            if action == lastMedia, elapsed >= 0, elapsed < repeatGuardSeconds { return nil }
            lastMedia = action; lastMediaTime = time
        }
        return action
    }
    mutating func reset() { lastMedia = nil; lastMediaTime = -Double.infinity }
}
