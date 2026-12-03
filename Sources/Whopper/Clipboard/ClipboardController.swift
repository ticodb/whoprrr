import SwiftUI
import AppKit
import ClipboardCore
import WhopperKit

@MainActor
final class ClipboardController: ObservableObject {
    private let settingsStore = JSONStore<ClipboardSettings>(name: "clipboard")
    private var store: ClipStore?
    private var watcher: PasteboardWatcher?
    private var hotkeyToken: UInt32?
    private var panel: PickerPanel?
    private var pasteTarget: NSRunningApplication?
    private var outcomePanel: NSPanel?
    private var outcomeTimer: Task<Void, Never>?

    var pickerDestination: String {
        if settings.autoPaste, let name = pasteTarget?.localizedName { return "Paste into \(name)" }
        return "Copy to clipboard"
    }
    private(set) var active = false

    private var reloadingBackup = false
    @Published var settings: ClipboardSettings {
        didSet {
            guard settings != oldValue else { return }
            if !reloadingBackup { settingsStore.save(settings) }
            if active { registerHotkey() }
        }
    }
    @Published private(set) var itemCount = 0
    @Published private(set) var hotkeyInUse = false
    @Published private(set) var lastNotice: String?

    init() { settings = settingsStore.load(default: ClipboardSettings()) }

    /// False when macOS 15.4+ may prompt every time we read the pasteboard.
    @Published private(set) var pasteboardAlwaysAllowed = false

    func updatePastePermission(_ status: PermissionStatus?) {
        guard let status else { return }
        let allowed = status == .granted
        if pasteboardAlwaysAllowed != allowed { pasteboardAlwaysAllowed = allowed }
    }

    func reloadAfterBackup() {
        reloadingBackup = true
        defer { reloadingBackup = false }
        settings = settingsStore.load(default: ClipboardSettings())
    }

    func setActive(_ on: Bool) {
        guard on != active else { return }
        active = on
        if on {
            updatePastePermission(Shared.permissions.check([.paste])[.paste])
            do {
                let s = try ClipStore(directory: ClipStore.defaultDirectory())
                store = s
                let w = PasteboardWatcher(store: s, settings: { [weak self] in self?.settings ?? ClipboardSettings() })
                w.onCapture = { [weak self] in self?.refreshCount() }
                w.start(); watcher = w
                registerHotkey(); refreshCount()
            } catch { lastNotice = "Could not open the history database: \(error)"; active = false }
        } else {
            watcher?.stop(); watcher = nil
            if let t = hotkeyToken { HotKeyCenter.shared.unregister(t); hotkeyToken = nil }
            panel?.close(); panel = nil; store = nil
        }
    }

    private func refreshCount() { itemCount = store?.count() ?? 0 }

    private func registerHotkey() {
        if let t = hotkeyToken { HotKeyCenter.shared.unregister(t); hotkeyToken = nil }
        let r = HotKeyCenter.shared.register(settings.hotkey) { [weak self] in MainActor.assumeIsolated { self?.togglePicker() } }
        hotkeyToken = r.token; hotkeyInUse = r.result != .ok
    }

    func togglePicker() {
        guard let store else { return }
        if let p = panel, p.isVisible { p.close(); return }
        dismissPasteOutcome()
        let front = NSWorkspace.shared.frontmostApplication
        pasteTarget = front.flatMap { $0.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : $0 }
        let p = PickerPanel(store: store, controller: self)
        panel = p
        p.present()
    }

    // MARK: Used by the picker

    /// Puts the item on the pasteboard and, when allowed, pastes it into the app that was in front.
    func choose(_ item: ClipItem, plain: Bool) {
        guard let store, let payload = store.payload(item.id) else { return }
        let count = Paster.write(payload, imagesDir: store.imagesDir, plain: plain || settings.plainTextByDefault && payload.kind == .text)
        watcher?.ignore(changeCount: count)
        store.markUsed(item.id)
        let target = pasteTarget
        pasteTarget = nil
        lastNotice = nil
        panel?.close()
        guard settings.autoPaste else { reportPasteOutcome("Copied to clipboard."); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.active, self.settings.autoPaste else { return }
            guard NSPasteboard.general.changeCount == count else {
                self.reportPasteOutcome("Paste canceled. The clipboard changed.")
                return
            }
            guard let target, !target.isTerminated,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else {
                let name = target?.localizedName ?? "The destination"
                self.reportPasteOutcome("Copied to clipboard. \(name) was no longer active.")
                return
            }
            switch Paster.postPaste(to: target.processIdentifier) {
            case .pasted: self.reportPasteOutcome("Sent paste to \(target.localizedName ?? "the active app").")
            case .copiedOnly(let why): self.reportPasteOutcome("Copied to clipboard. " + why)
            }
        }
    }

    private func reportPasteOutcome(_ message: String) {
        lastNotice = message
        dismissPasteOutcome()
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main else { return }
        let label = NSTextField(wrappingLabelWithString: message)
        label.textColor = .labelColor
        label.font = .systemFont(ofSize: 13)
        label.preferredMaxLayoutWidth = 300
        let size = label.fittingSize
        let width = min(max(size.width, 156), 300)
        let height = size.height + 24
        let frame = NSRect(x: screen.visibleFrame.maxX - width - 44, y: screen.visibleFrame.minY + 26,
                           width: width + 24, height: height)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        content.layer?.cornerRadius = 10
        label.frame = content.bounds.insetBy(dx: 12, dy: 12)
        content.addSubview(label)
        panel.contentView = content
        panel.orderFrontRegardless()
        outcomePanel = panel
        NSAccessibility.post(element: content, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        outcomeTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            self?.dismissPasteOutcome()
        }
    }

    private func dismissPasteOutcome() {
        outcomeTimer?.cancel()
        outcomeTimer = nil
        outcomePanel?.orderOut(nil)
        outcomePanel = nil
    }

    func addSnippet(title: String, text: String) { _ = store?.addSnippet(title: title, text: text); refreshCount() }
    func clearHistory() { store?.clearUnpinned(); refreshCount() }
}
