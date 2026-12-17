import CoreAudio
import Foundation

struct SoundRouteRetry {
    enum Decision: Equatable {
        case scheduled(attempt: Int, delayMS: Int)
        case exhausted
        case blocked
    }

    private static let delaysMS = [500, 1_000, 2_000]
    // Give a delayed launch time to finish before starting a fresh session.
    private static let recoveryDelaysMS = [2_000, 5_000, 10_000]
    private var deadline: DispatchTime?
    private var retryNumber = 0
    private var blocked = false
    private var serviceRestarted = false
    private(set) var waitingForDefault = false

    var isPending: Bool { deadline != nil }

    init(serviceRestarted: Bool = false) {
        self.serviceRestarted = serviceRestarted
    }

    /// Zero is the initial attempt. Other reconciles may run while the retry is waiting.
    func attempt(at now: DispatchTime) -> Int? {
        guard !blocked, deadline.map({ now >= $0 }) ?? true else { return nil }
        return retryNumber
    }

    mutating func recordFailure(_ error: Error, at now: DispatchTime) -> Decision {
        deadline = nil
        if case .defaultOutputUnavailable = error as? SoundSession.Problem { waitingForDefault = true }
        guard Self.isTransient(error, serviceRestarted: serviceRestarted) else {
            blocked = true
            return .blocked
        }
        let delays: [Int]
        if case .recoveryTimeout = error as? SoundSession.Problem { delays = Self.recoveryDelaysMS }
        else { delays = Self.delaysMS }
        guard retryNumber < delays.count else {
            blocked = true
            return .exhausted
        }
        let delay = delays[retryNumber]
        retryNumber += 1
        deadline = now + .milliseconds(delay)
        return .scheduled(attempt: retryNumber, delayMS: delay)
    }

    static func isTransient(_ error: Error, serviceRestarted: Bool = false) -> Bool {
        if let problem = error as? SoundSession.Problem {
            switch problem {
            case .protection(let cause): return isTransient(cause, serviceRestarted: serviceRestarted)
            case .gainTable(let status): return isDeviceUnavailable(status)
            case .missingOutput, .defaultOutputUnavailable, .processesUnavailable, .recoveryTimeout: return true
            case .missingDriver, .volumeControl, .switchFailed, .stoppedRendering, .rateChange, .callLane:
                return serviceRestarted
            case .handsFreeOutput, .watchdog, .loginGuard, .changedOutput: return false
            }
        }
        switch error as? TapChain.BuildError {
        case .tap(noErr): return true
        case .tap(let status), .aggregate(let status), .start(let status):
            return isDeviceUnavailable(status)
        case .deviceUnavailable, .noRender: return true
        default: return false
        }
    }

    private static func isDeviceUnavailable(_ status: OSStatus) -> Bool {
        switch status {
        case kAudioHardwareBadObjectError, kAudioHardwareBadDeviceError,
             kAudioHardwareNotReadyError, kAudioHardwareNotRunningError: return true
        default: return false
        }
    }
}
