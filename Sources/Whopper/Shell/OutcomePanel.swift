import AppKit

/// Brief, replaceable feedback for actions taken while another app has focus.
@MainActor
final class OutcomePanel: NSObject {
    private var outcomePanel: NSPanel?
    private var outcomeTimer: Task<Void, Never>?
    private var action: (() -> Void)?

    @objc private func performAction() {
        let run = action
        dismiss()
        run?()
    }

    func show(_ message: String, action: (title: String, run: () -> Void)? = nil) {
        dismiss()
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main else { return }
        let label = NSTextField(wrappingLabelWithString: message)
        label.textColor = .labelColor
        label.font = .systemFont(ofSize: 13)
        label.preferredMaxLayoutWidth = 300
        let size = label.fittingSize
        let width = min(max(size.width, 156), 300)
        let button = action.map { NSButton(title: $0.title, target: self, action: #selector(performAction)) }
        button?.sizeToFit()
        let extra = (button?.frame.height ?? 0) + (button == nil ? 0 : 8)
        let height = size.height + 24 + extra
        let frame = NSRect(x: screen.visibleFrame.maxX - width - 44, y: screen.visibleFrame.minY + 26,
                           width: width + 24, height: height)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = button == nil
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        content.layer?.cornerRadius = 10
        label.frame = NSRect(x: 12, y: 12 + extra, width: width, height: size.height)
        if let button {
            button.setFrameOrigin(NSPoint(x: 12, y: 12))
            content.addSubview(button)
            self.action = action?.run
        }
        content.addSubview(label)
        panel.contentView = content
        panel.orderFrontRegardless()
        outcomePanel = panel
        NSAccessibility.post(element: content, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        outcomeTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            self?.dismiss()
        }
    }

    func dismiss() {
        action = nil
        outcomeTimer?.cancel()
        outcomeTimer = nil
        outcomePanel?.orderOut(nil)
        outcomePanel = nil
    }
}
