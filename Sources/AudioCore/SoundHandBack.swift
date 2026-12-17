import Foundation

struct SoundHandBack {
    static let standardPlaybackReason = "standard playback selected"

    enum Hold: String {
        case notNeeded = "not-needed"
        case transition
        case standard
        case limited
        case pending
        case failed
    }

    enum Action: Equatable {
        case prime
        case waitForHold
        case keepSound
        case verifyVolume
        case switchOutput(hold: Hold)
    }

    let device: AudioDeviceInfo
    let reason: String
    let deadline: DispatchTime
    let failure: String?
    let needsPriming: Bool
    var isStandardPlayback: Bool { reason == Self.standardPlaybackReason }

    init(device: AudioDeviceInfo, reason: String, failure: String? = nil, needsPriming: Bool = true,
         now: DispatchTime = .now(), deadline: DispatchTime? = nil) {
        self.device = device
        self.reason = reason
        self.failure = failure
        self.needsPriming = needsPriming && reason != Self.standardPlaybackReason
        self.deadline = deadline ?? now + .seconds(2)
    }

    func action(now: DispatchTime, standardReady: Bool, rendererHealthy: Bool,
                arm: () -> Hold) -> Action {
        if isStandardPlayback {
            // Physical mixer IO may never start while Sound owns the default.
            guard now < deadline else { return .keepSound }
            switch arm() {
            case .transition: return .switchOutput(hold: .transition)
            case .notNeeded: return .switchOutput(hold: .notNeeded)
            case .pending: return .waitForHold
            case .failed, .standard, .limited: return .keepSound
            }
        }

        let needsMixer = needsPriming && !standardReady
        if needsMixer && rendererHealthy { return .prime }
        // Arm while the standard mixer is still priming.
        let hold = arm()
        if needsMixer && now < deadline { return .prime }
        if hold == .transition || hold == .notNeeded { return .switchOutput(hold: hold) }
        if hold == .pending && now < deadline { return .waitForHold }
        return standardReady ? .switchOutput(hold: .standard) : .verifyVolume
    }

    /// macOS can change the default before our listener runs. Arm before
    /// attempting a reclaim or allowing the standard mixer to take over.
    static func protectExternalChange(to current: String?, soundUID: String, arm: () -> Hold) -> Hold? {
        guard let current, current != soundUID else { return nil }
        return arm()
    }

    static func standardCovers(held: Set<UInt32>, routed: Set<UInt32>, outputMatches: Bool,
                               rendering: Bool) -> Bool {
        rendering && outputMatches && held.isSubset(of: routed)
    }
}
