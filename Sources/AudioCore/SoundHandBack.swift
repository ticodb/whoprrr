import Foundation

struct SoundHandBack {
    enum Hold: String {
        case notNeeded = "not-needed"
        case confirmed
        case unconfirmed
        case unavailable
    }

    enum Action: Equatable {
        case waitForHold
        case prime
        case switchOutput(hold: Hold, timedOut: Bool)
    }

    let device: AudioDeviceInfo
    let reason: String
    let deadline: DispatchTime?
    let failure: String?

    init(device: AudioDeviceInfo, reason: String, failure: String? = nil, needsPriming: Bool = true,
         now: DispatchTime = .now()) {
        self.device = device
        self.reason = reason
        self.failure = failure
        deadline = needsPriming && !SoundPhysicalRoutes.canPrearm(device) ? now + .seconds(2) : nil
    }

    func action(now: DispatchTime, standardReady: Bool, arm: () -> Hold) -> Action {
        if SoundPhysicalRoutes.canPrearm(device) {
            let hold = arm()
            return hold == .unconfirmed ? .waitForHold : .switchOutput(hold: hold, timedOut: false)
        }
        if let deadline, now >= deadline { return .switchOutput(hold: .unavailable, timedOut: true) }
        return standardReady || deadline == nil ? .switchOutput(hold: .unavailable, timedOut: false) : .prime
    }
}
