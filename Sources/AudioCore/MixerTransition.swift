import Foundation

struct MixerRoute: Equatable {
    let uid: String
    let deviceID: UInt32
    let rate: Double
    let verified: Bool
    let plan: MixTapPlan

    func rebuildReason(after previous: Self?, restart: Bool, retry: Bool, layoutFailed: Bool) -> String? {
        if restart { return "capture restart" }
        guard let previous else { return "initial build" }
        if uid != previous.uid || deviceID != previous.deviceID { return "output changed" }
        if rate != previous.rate { return "sample rate changed" }
        if verified != previous.verified { return "capture permission verified" }
        if plan != previous.plan { return "audio processes changed" }
        if layoutFailed { return "IO layout failed" }
        if retry { return "retry mixer routing" }
        return nil
    }
}

/// Keep explicit mutes on their own streams. A single shared stream can safely
/// play the remaining apps at the quietest of their requested gains.
struct MixerFallback: Equatable {
    let separate: MixTapPlan
    let sharedGain: Float

    init(plan: MixTapPlan, mix: MixSettings) {
        separate = MixTapPlan(apps: plan.apps.filter { mix.apps[$0.id]?.gain == 0 })
        sharedGain = plan.apps.compactMap { mix.apps[$0.id]?.gain }.filter { $0 > 0 }.min() ?? 1
    }
}

struct MixerHoldWindow {
    enum Action: Equatable { case wait, release, expire }

    let started: DispatchTime
    var deadline: DispatchTime { started + .milliseconds(1500) }

    func action(now: DispatchTime, enabled: Bool, rendering: Bool) -> Action {
        if !enabled || rendering { return .release }
        return now >= deadline ? .expire : .wait
    }
}
