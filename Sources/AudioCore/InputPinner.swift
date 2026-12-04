import Foundation
import os

/// "This microphone, always." Pure decision logic plus a runner that applies it.
public struct InputPinPolicy: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// Device UIDs in priority order; the first one that is connected wins.
    public var preferredUIDs: [String]
    public init(enabled: Bool = false, preferredUIDs: [String] = []) {
        self.enabled = enabled; self.preferredUIDs = preferredUIDs
    }
}

public enum InputPinDecision: Equatable, Sendable {
    case leave
    case set(uid: String)
}

public enum InputPinLogic {
    /// Returns the device to switch to, or `.leave` when nothing should change.
    public static func decide(policy: InputPinPolicy, devices: [AudioDeviceInfo], currentUID: String?) -> InputPinDecision {
        guard let want = preferredDevice(policy: policy, devices: devices) else { return .leave }
        return want.uid == currentUID ? .leave : .set(uid: want.uid)
    }

    public static func preferredDevice(policy: InputPinPolicy, devices: [AudioDeviceInfo]) -> AudioDeviceInfo? {
        guard policy.enabled else { return nil }
        for uid in policy.preferredUIDs {
            if let device = devices.first(where: { $0.uid == uid && $0.hasInput }) { return device }
        }
        return nil
    }
}

/// Keeps the default input on the preferred device. Re-applies when macOS (or a Bluetooth headset
/// connecting) changes it. If something else keeps stealing the input back, it backs off rather
/// than fight forever, and says so in `status`.
public final class InputPinner: @unchecked Sendable {
    public struct Status: Equatable, Sendable {
        public var activeUID: String?
        public var preferredConnected: Bool
        public var backedOff: Bool
        public var corrections: Int
    }

    private let system: AudioSystem
    private let clock: @Sendable () -> Date
    private let lock = NSLock()
    private var policy = InputPinPolicy()
    private var observing = false
    private var cancel: (@Sendable () -> Void)?
    private var preferredInput: AudioDeviceInfo?
    private var recent: [Date] = []
    private var backoffUntil: Date?
    private var corrections = 0
    // Only this queue touches ownership; a manual change should never be undone on pause.
    private var previousInput: String?
    private var pinnedInput: String?
    private var generation = 0
    private let work = DispatchQueue(label: "gg.tico.whopper.pinner")
    public var onStatus: (@Sendable (Status) -> Void)?

    /// More than this many corrections inside `window` seconds means another process is fighting us.
    static let maxCorrections = 4
    static let window: TimeInterval = 5
    static let backoff: TimeInterval = 20

    public init(system: AudioSystem, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.system = system; self.clock = clock
    }

    public func start(policy: InputPinPolicy) {
        lock.lock()
        if self.policy != policy || !observing { generation &+= 1 }
        self.policy = policy
        observing = true
        let startedGeneration = generation
        lock.unlock()
        work.async { [weak self] in
            guard let self, self.isCurrent(startedGeneration) else { return }
            if self.cancel == nil {
                self.cancel = self.system.observeInputRouting(on: self.work) { [weak self] changedInput in
                    guard let self else { return }
                    if changedInput { self.restoreBluetoothDefault() }
                    self.reconcileOnQueue()
                }
            }
            self.reconcileOnQueue()
        }
    }

    public func update(policy: InputPinPolicy) { start(policy: policy) }

    public func stop(restoreDefault: Bool = false) {
        lock.lock()
        policy = InputPinPolicy()
        observing = false
        generation &+= 1
        let stoppedGeneration = generation
        lock.unlock()
        work.async { [weak self] in
            guard let self, self.isCurrent(stoppedGeneration) else { return }
            self.cancel?()
            self.cancel = nil
            self.preferredInput = nil
            if restoreDefault { self.restoreOwnedDefault() }
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return self.generation == generation
    }

    private func restoreBluetoothDefault() {
        lock.lock(); let p = policy; lock.unlock()
        let now = clock()
        guard p.enabled, let preferredInput, p.preferredUIDs.contains(preferredInput.uid),
              backoffUntil.map({ $0 <= now }) ?? true else { return }
        recent = recent.filter { now.timeIntervalSince($0) < Self.window }
        guard recent.count < Self.maxCorrections,
              let previous = system.restorePinnedInputIfUsingBluetoothOutput(preferredInput) else { return }
        recordCorrection(at: now)
        rememberPin(from: previous, to: preferredInput.uid)
        MixerTrace.logger.notice("input pin restored fast input=\(preferredInput.name, privacy: .public) previous=Bluetooth output")
    }

    private func recordCorrection(at time: Date) {
        recent.append(time)
        corrections += 1
    }

    private func rememberPin(from current: String?, to uid: String) {
        if current != pinnedInput { previousInput = current }
        pinnedInput = uid
    }

    private func restoreOwnedDefault() {
        defer { previousInput = nil; pinnedInput = nil }
        guard let pinnedInput, system.defaultInputUID() == pinnedInput else { return }
        let candidates = system.devices().filter(WhopperMic.canUseSource)
        if let previousInput, candidates.contains(where: { $0.uid == previousInput }),
           system.setDefaultInput(uid: previousInput) { return }
        guard pinnedInput == WhopperMic.uid else { return }
        let ordered = candidates.filter { $0.transport == .builtIn } + candidates.filter { $0.transport != .builtIn }
        for device in ordered where system.defaultInputUID() == pinnedInput {
            if system.setDefaultInput(uid: device.uid) { return }
        }
    }

    /// One pass: read the world, decide, apply. Exposed for tests.
    public func reconcile() {
        work.sync { reconcileOnQueue() }
    }

    private func reconcileOnQueue() {
        lock.lock(); let p = policy; lock.unlock()
        let now = clock()
        let devices = system.devices()
        let current = system.defaultInputUID()
        preferredInput = InputPinLogic.preferredDevice(policy: p, devices: devices)
        var backedOff = backoffUntil.map({ $0 > now }) ?? false
        if !backedOff, let preferredInput, preferredInput.uid != current {
            recent = recent.filter { now.timeIntervalSince($0) < Self.window }
            if recent.count >= Self.maxCorrections {
                backoffUntil = now.addingTimeInterval(Self.backoff)
                recent = []
                backedOff = true
            } else {
                recordCorrection(at: now)
                if system.setDefaultInput(uid: preferredInput.uid) { rememberPin(from: current, to: preferredInput.uid) }
            }
        }
        onStatus?(Status(activeUID: system.defaultInputUID(), preferredConnected: preferredInput != nil,
                         backedOff: backedOff, corrections: corrections))
    }
}
