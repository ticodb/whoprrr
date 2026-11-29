import Foundation

struct MixerRoute: Equatable {
    let uid: String
    let deviceID: UInt32
    let rate: Double
    let verified: Bool
    let scopedOnly: Bool
    let plan: MixTapPlan

    func rebuildReason(after previous: Self?, restart: Bool, retry: Bool, layoutFailed: Bool) -> String? {
        if restart { return "capture restart" }
        guard let previous else { return "initial build" }
        if uid != previous.uid || deviceID != previous.deviceID { return "output changed" }
        if rate != previous.rate { return "sample rate changed" }
        if verified != previous.verified { return "capture permission verified" }
        if scopedOnly != previous.scopedOnly { return "output tap scope changed" }
        if plan != previous.plan { return "audio processes changed" }
        if layoutFailed { return "IO layout failed" }
        if retry { return "retry mixer routing" }
        return nil
    }

    func withPlan(_ plan: MixTapPlan) -> Self {
        Self(uid: uid, deviceID: deviceID, rate: rate, verified: verified, scopedOnly: scopedOnly, plan: plan)
    }

    func withOutput(uid: String, deviceID: UInt32, rate: Double) -> Self {
        Self(uid: uid, deviceID: deviceID, rate: rate, verified: verified, scopedOnly: scopedOnly, plan: plan)
    }

    /// Same device, rate and tap scope: a replacement can run beside this route.
    func differsOnlyInApps(from other: Self) -> Bool {
        uid == other.uid && deviceID == other.deviceID && rate == other.rate
            && verified == other.verified && scopedOnly == other.scopedOnly && plan != other.plan
    }

}

extension MixTapPlan {
    func protectionWhenReplacing(_ previous: MixTapPlan, mix: MixSettings) -> Set<UInt32> {
        Set((adjusted(by: mix).apps + previous.adjusted(by: mix).apps).flatMap(\.processes))
    }

    func unprotected(_ adjusted: MixTapPlan, fallback: MixerFallback?, mix: MixSettings) -> MixTapPlan {
        MixTapPlan(apps: adjusted.withoutEmptyTaps.apps.filter { app in
            let routed = apps.first(where: { $0.id == app.id })?.processes ?? []
            let missing = Set(app.processes).subtracting(routed)
            guard !missing.isEmpty else { return false }
            let gain = mix.apps[app.id]?.gain ?? 1
            guard let fallback, fallback.sharedGain <= gain else { return true }
            // The fallback ceiling only applies to the shared stream. A process in another
            // dedicated stream still needs protection if that stream is louder.
            return apps.contains { other in
                other.id != app.id && (mix.apps[other.id]?.gain ?? 1) > gain
                    && !missing.isDisjoint(with: other.processes)
            }
        })
    }

    func buildWithoutEmptyTapsOnFailure<T>(_ build: (MixTapPlan) throws -> T) throws -> (T, droppedEmptyTaps: Bool) {
        do { return (try build(self), false) }
        catch {
            let live = withoutEmptyTaps
            guard live != self, !(error is CancellationError) else { throw error }
            return (try build(live), true)
        }
    }
}

enum MixerBuildPath: Equatable {
    case full, fallback, exhausted

    init(sameRoute: Bool, ioFailed: Bool, restart: Bool, usingFallback: Bool, canReduce: Bool) {
        if !sameRoute || !ioFailed || restart { self = .full }
        else if !usingFallback && canReduce { self = .fallback }
        else { self = .exhausted }
    }
}

/// Keep explicit mutes on their own streams. A single shared stream can safely
/// play the remaining apps at the quietest of their requested gains.
struct MixerFallback: Equatable {
    let separate: MixTapPlan
    let sharedGain: Float

    init(plan: MixTapPlan, mix: MixSettings) {
        // Apps that are only waiting to be opened must not quieten everything else.
        let running = plan.apps.filter { !$0.processes.isEmpty }
        separate = MixTapPlan(apps: running.filter { mix.apps[$0.id]?.gain == 0 })
        sharedGain = running.compactMap { mix.apps[$0.id]?.gain }.filter { $0 > 0 }.min() ?? 1
    }
}

/// Whether a newly built route has proved itself. A tapped route can sit idle, with no IO at all, until something plays,
/// so silence is only a failure when an app is playing and still nothing comes through.
enum MixerReadiness: Equatable {
    case ready, wait, idle, failed

    init(rendered: Bool, deadlinePassed: Bool, anyAppPlaying: Bool) {
        if rendered { self = .ready }
        else if !deadlinePassed { self = .wait }
        else { self = anyAppPlaying ? .failed : .idle }
    }
}

/// A cancelled build may finish allocating taps, but it cannot start reading them.
final class MixerBuildCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }

    func start(_ body: () throws -> Void) throws {
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            try body()
        }
    }
}

enum MixerIOHealth {
    static func fresh(_ timestamp: UInt64, now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        timestamp != 0 && now >= timestamp && now - timestamp < 350_000_000
    }
}
