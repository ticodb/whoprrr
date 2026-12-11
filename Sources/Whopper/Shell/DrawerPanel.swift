import AppKit
import Combine
import SwiftUI
import WindowCore

/// The status item opens a non-activating panel with a single owner for its frame.
@MainActor
final class DrawerPanel: NSPanel {
    struct Placement {
        let topRight: CGPoint
        let visible: CGRect

        var sectionSize: CGSize {
            CGSize(width: min(720, visible.width), height: min(720, visible.height - 70))
        }
    }

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var placement: Placement?
    var visiblePlacement: Placement? { isVisible && dismissal == nil && !handingOff ? placement : nil }
    var sectionSize: CGSize { placement?.sectionSize ?? CGSize(width: 720, height: 720) }
    private var overviewSize: CGSize?
    private var resize = DrawerFrameTransition()
    private var dismissal: UUID?
    private var handingOff = false
    private var wasOnScreen = false
    private var mouseMonitors: [Any] = []
    private var trialBadge: AnyCancellable?
    private let badgeView = TrialStatusBadge(frame: .zero)
    private var dismissalObservers: [(NotificationCenter, NSObjectProtocol)] = []

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isOpaque = false
        isMovable = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        level = .popUpMenu
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        animationBehavior = .none
        title = AppInfo.name
        // Beta 20's MenuBarExtra saved its item under this name.
        statusItem.autosaveName = "Item-0"
        // The item is restored when the user relaunches the app after removing it.
        statusItem.behavior = [.removalAllowed, .terminationOnRemoval]
        statusItem.isVisible = true
        if let button = statusItem.button {
            button.image = MenuBarIcon.statusImage
            button.setAccessibilityRole(.button)
            button.setAccessibilityLabel(AppInfo.name)
            button.setAccessibilityTitle(AppInfo.name)
            button.target = self
            button.action = #selector(toggle)
            badgeView.translatesAutoresizingMaskIntoConstraints = false
            badgeView.setAccessibilityElement(false)
            badgeView.isHidden = true
            button.addSubview(badgeView)
            NSLayoutConstraint.activate([
                badgeView.widthAnchor.constraint(equalToConstant: 11),
                badgeView.heightAnchor.constraint(equalToConstant: 11),
                badgeView.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -2),
                badgeView.topAnchor.constraint(equalTo: button.topAnchor, constant: 1),
            ])
        }
        trialBadge = LicenseController.shared.$trialStatus.map { $0?.badge }.removeDuplicates().sink { [weak self] badge in
            guard let self, let button = self.statusItem.button else { return }
            self.badgeView.value = badge ?? ""
            self.badgeView.isHidden = badge == nil
            let description = badge.map { value -> String in
                if value == "!" { return "Free trial ends within an hour" }
                return "\(value) \(value == "1" ? "day" : "days") left in your free trial"
            }
            button.setAccessibilityLabel([AppInfo.name, description].compactMap { $0 }.joined(separator: ", "))
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    @objc private func toggle() {
        guard !handingOff else { return }
        if isVisible { dismiss() }
        else { present() }
    }

    func present() {
        if LicenseController.shared.canRun, SetupController.shared.hasPermissionAssistant {
            SetupController.shared.showPermissionAssistant()
            return
        }
        guard !handingOff, let button = statusItem.button, let statusWindow = button.window,
              let screen = statusWindow.screen ?? NSScreen.main else { return }
        if isVisible {
            AudioModel.logger.notice("audio drawer action=focus")
            if dismissal != nil {
                Shared.permissions.refresh(.drawerOpened)
                dismissal = nil
                fadeIn()
            }
            makeKeyAndOrderFront(nil)
            return
        }

        AudioModel.logger.notice("audio drawer action=open")
        Shared.permissions.refresh(.drawerOpened)
        let statusRect = statusWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame
        let topLeft = CGPoint(x: statusRect.minX, y: min(statusRect.minY - 4, visible.maxY - 2))
        let nav = Shared.nav
        let overviewWidth = overviewSize?.width ?? 400
        placement = Placement(topRight: CGPoint(x: min(topLeft.x + overviewWidth, visible.maxX), y: topLeft.y),
                              visible: visible)
        let host = NSHostingView(rootView: Shared.wrap(QuickRoot()))
        let size = host.fittingSize
        let anchored = Placement(topRight: CGPoint(x: min(topLeft.x + (nav.drawerPage == nil ? size.width : overviewWidth), visible.maxX),
                                                    y: topLeft.y), visible: visible)
        placement = anchored
        if nav.drawerPage == nil { overviewSize = size }
        host.sizingOptions = []
        contentView = host
        setFrame(PanelPlacement.frame(anchoredAt: anchored.topRight, size: size, visible: visible), display: true)
        nav.drawerOpen = true
        alphaValue = 0
        statusItem.button?.highlight(true)
        makeKeyAndOrderFront(nil)
        displayIfNeeded()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.visiblePlacement != nil else { return }
            self.fadeIn()
            Shared.backups.beginEditingVisit()
        }
        monitorDismissal()
    }

    private func isStatusItemClick(_ event: NSEvent) -> Bool {
        guard let button = statusItem.button, let window = button.window else { return false }
        let buttonFrame = window.convertToScreen(button.convert(button.bounds, to: nil))
        let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
        return event.window === window || buttonFrame.contains(point)
    }

    private func monitorDismissal() {
        let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let local = NSEvent.addLocalMonitorForEvents(matching: mouseDown, handler: { [weak self] event in
            guard let self, event.window !== self, event.window?.sheetParent !== self,
                  !(event.window is NSPanel), !self.isStatusItemClick(event) else { return event }
            self.dismissIfUncovered()
            return event
        }) {
            mouseMonitors.append(local)
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mouseDown, handler: { [weak self] event in
            guard let self, !self.isStatusItemClick(event) else { return }
            self.dismissIfUncovered()
        }) {
            mouseMonitors.append(global)
        }

        observeDismissal(NSWindow.didBecomeKeyNotification, on: .default) { [weak self] notification in
            guard let self, let window = notification.object as? NSWindow, window !== self,
                  window.sheetParent !== self, NSApp.modalWindow === window else { return }
            self.dismissIfUncovered(animated: false)
        }
        // Mission Control can occlude a menu-level window without changing its Space or key status.
        wasOnScreen = occlusionState.contains(.visible)
        observeDismissal(NSWindow.didChangeOcclusionStateNotification, on: .default) { [weak self] notification in
            guard let self, notification.object as? NSWindow === self else { return }
            let wasOnScreen = self.wasOnScreen
            self.wasOnScreen = self.occlusionState.contains(.visible)
            let keyWindow = NSApp.keyWindow
            if wasOnScreen, !self.wasOnScreen, keyWindow === self || !(keyWindow is NSPanel) {
                self.dismissIfUncovered(animated: false)
            }
        }
        observeDismissal(NSApplication.didResignActiveNotification, on: .default) { [weak self] _ in
            self?.dismissIfUncovered()
        }
        let workspace = NSWorkspace.shared.notificationCenter
        observeDismissal(NSWorkspace.activeSpaceDidChangeNotification, on: workspace) { [weak self] _ in
            self?.dismissIfUncovered(animated: false)
        }
        observeDismissal(NSWorkspace.didActivateApplicationNotification, on: workspace) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app != NSRunningApplication.current else { return }
            self?.dismissIfUncovered()
        }
    }

    private func observeDismissal(_ name: Notification.Name, on center: NotificationCenter,
                                  _ handler: @escaping @MainActor (Notification) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { notification in
            MainActor.assumeIsolated { handler(notification) }
        }
        dismissalObservers.append((center, token))
    }

    private func stopMonitoringDismissal() {
        mouseMonitors.forEach(NSEvent.removeMonitor)
        mouseMonitors.removeAll()
        for (center, token) in dismissalObservers { center.removeObserver(token) }
        dismissalObservers.removeAll()
    }

    private func dismissIfUncovered(animated: Bool = true) {
        guard visiblePlacement != nil, attachedSheet == nil else { return }
        dismiss(animated: animated)
    }

    private func fadeIn() {
        statusItem.button?.highlight(true)
        NSAnimationContext.runAnimationGroup { context in
            Motion.quick.configure(context)
            animator().alphaValue = 1
        }
    }

    override func becomeKey() {
        super.becomeKey()
        Task { await LicenseController.shared.checkPausedTrial() }
    }

    override func resignKey() {
        super.resignKey()
        // The new key window is available after AppKit finishes transferring focus.
        DispatchQueue.main.async { [weak self] in
            guard let self, let keyWindow = NSApp.keyWindow, keyWindow !== self else { return }
            if NSApp.modalWindow === keyWindow {
                self.dismissIfUncovered(animated: false)
            } else if !(keyWindow is NSPanel) {
                self.dismissIfUncovered()
            }
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if Shared.nav.drawerPage != nil { Shared.closeDrawerSection() }
        else { dismiss() }
    }

    func dismiss(animated: Bool = true, endsVisit: Bool = true) {
        guard isVisible, !handingOff else { return }
        if dismissal == nil { AudioModel.logger.notice("audio drawer action=close") }
        guard animated else { finishDismissal(endsVisit: endsVisit); return }
        guard dismissal == nil else { return }
        let id = UUID()
        dismissal = id
        statusItem.button?.highlight(false)
        NSAnimationContext.runAnimationGroup { context in
            Motion.shortExit.configure(context)
            animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.dismissal == id else { return }
                self.finishDismissal(endsVisit: endsVisit)
            }
        }
    }

    func beginHandoff() {
        AudioModel.logger.notice("audio drawer action=handoff")
        handingOff = true
        stopMonitoringDismissal()
        ignoresMouseEvents = true
        Shared.nav.drawerOpen = false
    }

    func endHandoff() {
        finishDismissal(endsVisit: false)
        ignoresMouseEvents = false
        handingOff = false
    }

    private func finishDismissal(endsVisit: Bool) {
        stopMonitoringDismissal()
        orderOut(nil)
        statusItem.button?.highlight(false)
        contentView = nil
        placement = nil
        resize = DrawerFrameTransition()
        dismissal = nil
        Shared.nav.drawerOpen = false
        if endsVisit, !Shared.nav.windowOpen {
            Shared.saveBar.noteLeaving()
            Shared.backups.endEditingVisit()
        }
    }

    func resizeForSection(_ size: CGSize) { fit(size, motion: .standard) }

    func resizeForOverview() {
        if let overviewSize { fit(overviewSize, motion: .standard) }
    }

    func measureOverview(_ size: CGSize) {
        guard size.width > 0, size.height > 0, size != overviewSize else { return }
        overviewSize = size
        // Geometry callbacks can run during layout. Coalesce measurements against the latest size.
        DispatchQueue.main.async { [weak self] in
            guard let self, Shared.nav.drawerPage == nil, self.resize.pending == nil, let size = self.overviewSize else { return }
            self.fit(size, motion: .quick)
        }
    }

    private func fit(_ size: CGSize, motion: Motion) {
        guard let placement = visiblePlacement,
              let change = resize.begin(from: frame, size: size, corner: placement.topRight, visible: placement.visible) else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            resize.finish(change)
            setFrame(change.frame, display: true)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            motion.configure(context)
            animator().setFrame(change.frame, display: true)
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.resize.finish(change) else { return }
                if Shared.nav.drawerPage == nil, let overviewSize = self.overviewSize, overviewSize != size {
                    self.fit(overviewSize, motion: .quick)
                }
            }
        }
    }
}

/// Keeps callbacks from a superseded resize from committing anything after a reversal.
struct DrawerFrameTransition {
    struct Change: Equatable {
        let id = UUID()
        let frame: CGRect
    }

    private(set) var pending: Change?

    mutating func begin(from frame: CGRect, size: CGSize, corner: CGPoint, visible: CGRect) -> Change? {
        guard let target = PanelPlacement.drawerFrame(current: pending?.frame ?? frame, size: size,
                                                       anchoredAt: corner, visible: visible) else { return nil }
        let change = Change(frame: target)
        pending = change
        return change
    }

    @discardableResult
    mutating func finish(_ change: Change) -> Bool {
        guard pending == change else { return false }
        pending = nil
        return true
    }
}


/// Part of the status button visually. The button still owns input and accessibility.
private final class TrialStatusBadge: NSView {
    var value = "" { didSet { needsDisplay = true } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0.35, green: 0.18, blue: 0.72, alpha: 1).setFill()
        NSBezierPath(ovalIn: bounds).fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .bold),
            .foregroundColor: NSColor.white,
        ]
        let text = NSAttributedString(string: value, attributes: attributes)
        let size = text.size()
        text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
    }
}
