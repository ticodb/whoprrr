import AppKit
import Combine
import WhopperKit

/// Owns the app's permission refresh triggers and the timer shared by visible grant surfaces.
@MainActor
final class PermissionRefresh {
    enum Event: Equatable {
        case launch, activation, wake, drawerOpened, windowOpened, manual, visibleGrant
        case assistantRecheck(Permission)
    }

    enum Surface: Hashable {
        case assistant, setup
    }

    private let checker: any PermissionChecking
    private let interval: TimeInterval
    private var activation: AnyCancellable?
    private var wake: AnyCancellable?
    private var timer: Timer?
    private var visibleGrants: [Surface: () -> Set<Permission>] = [:]
    var onRefresh: ((Event, [Permission: PermissionStatus]) -> Void)?

    init(checker: any PermissionChecking, interval: TimeInterval = 0.65) {
        self.checker = checker
        self.interval = interval
    }

    func start(activationCenter: NotificationCenter = .default,
               wakeCenter: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        guard activation == nil else { return }
        activation = activationCenter.publisher(for: NSApplication.didBecomeActiveNotification).receive(on: RunLoop.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh(.activation) }
        }
        wake = wakeCenter.publisher(for: NSWorkspace.didWakeNotification).receive(on: RunLoop.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh(.wake) }
        }
        refresh(.launch)
    }

    /// Feature starts, failures and explicit checks read only the permissions they use.
    func check(_ permissions: Set<Permission>) -> [Permission: PermissionStatus] {
        Dictionary(uniqueKeysWithValues: permissions.map { ($0, checker.status($0)) })
    }

    func refresh(_ event: Event) {
        let permissions: Set<Permission>
        switch event {
        case .visibleGrant: permissions = Set(visibleGrants.values.flatMap { $0() })
        case .assistantRecheck(let grant): permissions = [grant]
        default: permissions = Set(Permission.allCases)
        }
        guard !permissions.isEmpty else { return }
        onRefresh?(event, check(permissions))
    }

    func setVisible(_ surface: Surface, grants: (() -> Set<Permission>)?) {
        visibleGrants[surface] = grants
        if visibleGrants.isEmpty {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { timer.invalidate(); return }
                    self.refresh(.visibleGrant)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }
}
