import AppKit
import Combine

/// Only observe launches while Windows and its keyboard shortcuts are both on.
/// Dismissals belong to this Mac, independent of recipes and shared settings.
@MainActor
final class WindowManagerNotice: ObservableObject {
    private static let known = [
        (id: "com.knollsoft.Rectangle", name: "Rectangle"),
        (id: "com.crowdcafe.windowmagnet", name: "Magnet")
    ]
    private let defaults: UserDefaults
    private let center: () -> NotificationCenter
    private let runningIDs: () -> [String]
    private var observation: AnyCancellable?
    private var selected: String?
    @Published private(set) var name: String?

    init(defaults: UserDefaults = .standard,
         center: @escaping () -> NotificationCenter = { NSWorkspace.shared.notificationCenter },
         runningIDs: @escaping () -> [String] = { NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier) }) {
        self.defaults = defaults
        self.center = center
        self.runningIDs = runningIDs
    }

    func update(enabled: Bool) {
        guard enabled else {
            observation = nil
            selected = nil
            name = nil
            return
        }
        guard observation == nil else { return }
        let notifications = center()
        observation = notifications.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .merge(with: notifications.publisher(for: NSWorkspace.didTerminateApplicationNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
        refresh()
    }

    private func refresh() {
        guard observation != nil else { return }
        let ids = runningIDs()
        let match = Self.known.first { ids.contains($0.id) && !defaults.bool(forKey: "windows.dismissed.\($0.id)") }
        selected = match?.id
        if name != match?.name { name = match?.name }
    }

    func dismiss() {
        guard let selected else { return }
        defaults.set(true, forKey: "windows.dismissed.\(selected)")
        refresh()
    }
}
