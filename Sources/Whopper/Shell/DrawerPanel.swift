import AppKit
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
    private var mouseMonitor: Any?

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
        statusItem.autosaveName = "Whoprrr"
        statusItem.behavior = [.removalAllowed, .terminationOnRemoval]
        if let button = statusItem.button {
            button.image = MenuBarIcon.statusImage
            button.setAccessibilityLabel(AppInfo.name)
            button.setAccessibilityTitle(AppInfo.name)
            button.target = self
            button.action = #selector(toggle)
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    @objc private func toggle() {
        guard !handingOff else { return }
        if visiblePlacement != nil { dismiss() }
        else { present() }
    }

    func present() {
        guard !handingOff, let button = statusItem.button, let statusWindow = button.window,
              let screen = statusWindow.screen ?? NSScreen.main else { return }
        if isVisible {
            if dismissal != nil {
                dismissal = nil
                fadeIn()
            }
            makeKeyAndOrderFront(nil)
            return
        }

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
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.visiblePlacement != nil, self.attachedSheet == nil else { return event }
            if event.window !== self && event.window !== statusWindow && !(event.window is NSPanel) {
                self.dismiss()
            }
            return event
        }
    }

    private func fadeIn() {
        statusItem.button?.highlight(true)
        NSAnimationContext.runAnimationGroup { context in
            Motion.quick.configure(context)
            animator().alphaValue = 1
        }
    }

    override func resignKey() {
        super.resignKey()
        // Attached sheets take key status while the panel remains open.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isKeyWindow, self.attachedSheet == nil, self.visiblePlacement != nil else { return }
            self.dismiss()
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if Shared.nav.drawerPage != nil { Shared.closeDrawerSection() }
        else { dismiss() }
    }

    func dismiss(animated: Bool = true, endsVisit: Bool = true) {
        guard isVisible, !handingOff else { return }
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
        handingOff = true
        ignoresMouseEvents = true
        Shared.nav.drawerOpen = false
    }

    func endHandoff() {
        finishDismissal(endsVisit: false)
        ignoresMouseEvents = false
        handingOff = false
    }

    private func finishDismissal(endsVisit: Bool) {
        orderOut(nil)
        statusItem.button?.highlight(false)
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor); self.mouseMonitor = nil }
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
