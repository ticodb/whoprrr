import AppKit
import WhopperKit

@MainActor
public final class WindowManager {
    public enum Outcome: Equatable { case done, noAccess, noWindow, notResizable, fullScreen, failed, limited, pending }

    public var settings = WindowSettings() { didSet { if settings != oldValue { registerHotKeys() } } }
    public private(set) var registrations: [WindowAction: HotKeyCenter.Registration] = [:]
    private var tokens: [UInt32] = []
    private struct Entry {
        let window: ManagedWindow
        let original: CGRect
        var snapped: CGRect?
        var target: CGRect?
    }
    private var history: [Entry] = []
    private var pending: [(window: ManagedWindow, task: Task<Void, Never>)] = []
    private let hotkeys: HotKeyCenter
    private var snapper: DragSnapper?
    public private(set) var running = false
    public var onRegistrations: (([WindowAction: HotKeyCenter.Registration]) -> Void)?

    public var onOutcome: ((Outcome, String?) -> Void)?
    var trusted = { AXWindow.isTrusted }
    var focused: () -> ManagedWindow? = { AXWindow.focused() }
    var displays = ScreenMap.current

    public init(hotkeys: HotKeyCenter = .shared) { self.hotkeys = hotkeys }

    // MARK: Lifecycle

    public func start() {
        running = true
        registerHotKeys()
        updateSnapper()
    }

    public func stop() {
        running = false
        pending.forEach { $0.task.cancel() }
        pending.removeAll()
        tokens.forEach(hotkeys.unregister); tokens = []
        registrations = [:]
        snapper?.stop(); snapper = nil
    }

    public func apply(settings s: WindowSettings) {
        settings = s
        if running { updateSnapper() }
    }

    private func updateSnapper() {
        if settings.snapByDrag {
            if snapper == nil { snapper = DragSnapper(manager: self) }
            snapper?.start()
        } else { snapper?.stop(); snapper = nil }
    }

    private func registerHotKeys() {
        guard running else { return }
        tokens.forEach(hotkeys.unregister); tokens = []
        var result: [WindowAction: HotKeyCenter.Registration] = [:]
        let clash = settings.conflicts()
        for a in WindowAction.allCases {
            guard let s = settings.shortcut(for: a), !clash.contains(a) else { continue }
            let r = hotkeys.register(s) { [weak self] in
                MainActor.assumeIsolated { () -> Void in self?.perform(a) }
            }
            if let t = r.token { tokens.append(t) }
            result[a] = r.result
        }
        registrations = result
        onRegistrations?(result)
    }

    // MARK: Acting on windows

    @discardableResult
    public func perform(_ action: WindowAction, on window: AXWindow? = nil) -> Outcome {
        perform(action, resolve: { (window as ManagedWindow?) ?? focused() })
    }

    /// A missing previous app must never fall back to moving the panel itself.
    @discardableResult
    public func perform(_ action: WindowAction, in app: NSRunningApplication?) -> Outcome {
        perform(action, resolve: { AXWindow.focused(of: app) })
    }

    @discardableResult
    private func report(_ result: Outcome, _ window: ManagedWindow? = nil) -> Outcome {
        onOutcome?(result, window?.appName)
        return result
    }

    private func perform(_ action: WindowAction, resolve: () -> ManagedWindow?,
                         drop: (screen: ScreenRect, original: CGRect)? = nil) -> Outcome {
        guard trusted() else { return report(.noAccess) }
        guard let win = resolve(), let cur = win.frame else { return report(.noWindow) }
        cancelCheck(for: win)
        if win.isFullScreen { return report(.fullScreen, win) }
        guard win.canResize || action == .nextDisplay || action == .previousDisplay else {
            return report(.notResizable, win)
        }
        let screens = displays()
        guard var screen = drop?.screen ?? ScreenMap.best(for: cur, in: screens) else { return report(.failed, win) }
        let previous = history.last { $0.window.matches(win) }
        let snap = previous.flatMap { $0.snapped == cur ? $0 : nil }
        let target: CGRect?
        switch action {
        case .restore:
            guard let previous else { return report(.noWindow, win) }
            target = previous.original
            screen = ScreenMap.best(for: previous.original, in: screens) ?? screen
        case .nextDisplay, .previousDisplay:
            guard screens.count > 1, let idx = screens.firstIndex(of: screen) else { return report(.done, win) }
            let next = screens[(idx + (action == .nextDisplay ? 1 : screens.count - 1)) % screens.count]
            target = WindowGeometry.move(cur, from: screen.visible, to: next.visible)
            screen = next
        default:
            // Cycle from the requested tile even when the app rounded it to a character boundary.
            let eff = settings.cycleHalves && drop == nil
                ? WindowGeometry.cycled(action, current: snap?.target ?? cur, visible: screen.visible, gap: settings.gap) : action
            target = frame(for: eff, on: screen, current: cur)
        }
        guard let target else { return report(.failed, win) }
        let original = drop?.original ?? (action.isSnap ? snap?.original : nil) ?? cur
        guard win.setFrame(target) else { return report(trusted() ? .failed : .noAccess, win) }
        let actual = win.frame
        if action != .restore {
            history.removeAll { $0.window.matches(win) }
            history.append(Entry(window: win, original: original, snapped: action.isSnap ? actual : nil,
                                 target: action.isSnap ? target : nil))
            if history.count > 60 { history.removeFirst() }
        }
        if let actual, WindowGeometry.near(actual, target, 1) {
            return finish(win, action: action, actual: actual, target: target, visible: screen.visible)
        }
        // AX can acknowledge the request before the app applies it. Let it settle without blocking
        // the event loop. New commands, a drag or shutdown supersede this check.
        let task = Task { [weak self] in
            let delays = [80, 120, 180]
            for (index, delay) in delays.enumerated() {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                let read = win.frame
                if index < delays.count - 1, read.map({ WindowGeometry.near($0, target, 1) }) != true { continue }
                self.pending.removeAll { $0.window.matches(win) }
                guard let read else { self.report(self.trusted() ? .failed : .noAccess, win); return }
                self.finish(win, action: action, actual: read, target: target, visible: screen.visible)
                return
            }
        }
        pending.append((win, task))
        return .pending
    }

    func cancelCheck(for window: ManagedWindow) {
        pending.removeAll { item in
            guard item.window.matches(window) else { return false }
            item.task.cancel()
            return true
        }
    }

    @discardableResult
    private func finish(_ win: ManagedWindow, action: WindowAction, actual: CGRect, target: CGRect, visible: CGRect) -> Outcome {
        // Allow about a column and a row for apps that resize on a character grid.
        let tolerance = CGSize(width: 12, height: 22)
        let oversized = actual.width > target.width + tolerance.width || actual.height > target.height + tolerance.height
        var landed = actual
        if oversized {
            let origin = WindowGeometry.anchoredOrigin(size: actual.size, target: target, visible: visible)
            if origin != actual.origin {
                guard !win.isFullScreen, win.move(to: origin) else { return report(trusted() ? .failed : .noAccess, win) }
                landed.origin = origin
            }
        } else if abs(actual.minX - target.minX) > tolerance.width || abs(actual.minY - target.minY) > tolerance.height {
            return report(.failed, win)
        }
        if action == .restore {
            history.removeAll { $0.window.matches(win) }
        } else if action.isSnap, let index = history.lastIndex(where: { $0.window.matches(win) }) {
            history[index].snapped = landed
        }
        let limited = oversized || target.width - actual.width > tolerance.width
            || target.height - actual.height > tolerance.height
        return report(limited ? .limited : .done, win)
    }

    func frame(for action: WindowAction, on screen: ScreenRect, current: CGRect) -> CGRect? {
        WindowGeometry.frame(for: action, visible: screen.visible, current: current, gap: settings.gap)
    }

    func drop(_ window: ManagedWindow, action: WindowAction, screen: ScreenRect, original: CGRect) {
        _ = perform(action, resolve: { window }, drop: (screen, original))
    }

    /// Called once, after a move (not a resize) has been confirmed. Keep the mouse-down
    /// frame for comparison and return the original frame to carry through a second snap.
    func beginDrag(_ window: ManagedWindow, start: CGRect, down: CGPoint, cursor: CGPoint) -> CGRect {
        cancelCheck(for: window)
        guard let entry = history.last(where: { $0.window.matches(window) }),
              entry.snapped == start, start.width > 0 else { return start }
        if settings.restoreOnDrag, window.canResize, start.size != entry.original.size {
            let fraction = min(1, max(0, (down.x - start.minX) / start.width))
            let origin = CGPoint(x: cursor.x - fraction * entry.original.width, y: cursor.y - (down.y - start.minY))
            if !window.setFrame(CGRect(origin: origin, size: entry.original.size)) {
                report(trusted() ? .failed : .noAccess, window)
            }
        }
        return entry.original
    }
}

private extension WindowAction {
    var isSnap: Bool {
        switch self {
        case .center, .larger, .smaller, .nextDisplay, .previousDisplay, .restore: false
        default: true
        }
    }
}
