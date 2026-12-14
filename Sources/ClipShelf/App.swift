import AppKit
import SwiftUI
import Carbon

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main
@MainActor
final class ClipApp: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    let m = Shelf()
    private let panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 810, height: 554),
                                styleMask: [.borderless, .fullSizeContentView], backing: .buffered, defer: false)
    private let hot = HotKey()
    private var item: NSStatusItem!
    private var timer: Timer?
    private var monitor: Any?
    private var target: NSRunningApplication?
    private var pendingPaste: Task<Void, Never>?
    private var notice: NSPanel?
    private var closing = false
    private var positioning = false
    private var presentation = PanelPresentation()

    static func main() {
        let app = NSApplication.shared
        let delegate = ClipApp()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let id = Bundle.main.bundleIdentifier, let other = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            other.activate()
            NSApp.terminate(nil)
            return
        }
        m.applyAppearance()
        configurePanel()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        editMenu()
        m.changed = { [weak self] in self?.status() }
        m.authenticationFinished = { [weak self] in self?.checkPanelFocus() }
        m.deliver = { [weak self] in self?.use($0, copyOnly: $1) }
        m.assign = { [weak self] in self?.hot.set($0) ?? false }
        hot.action = { [weak self] in self?.toggle() }
        m.shortcutOK = hot.set(m.shortcut)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            self?.handle(e) == true ? nil : e
        }
        let center = NSWorkspace.shared.notificationCenter
        // Keep the unlocked session alive across system transitions. Only conceal the UI.
        center.addObserver(self, selector: #selector(concealPanel), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(concealPanel), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(spaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(concealPanel),
            name: .init("com.apple.screenIsLocked"), object: nil)
        m.start()
        status()
        if m.fresh || !m.busy || !m.shortcutOK { show() }
        let timer = Timer(timeInterval: 0.42, target: self, selector: #selector(poll), userInfo: nil, repeats: true)
        timer.tolerance = 0.075
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show(); return true
    }
    private func configurePanel() {
        panel.isFloatingPanel = false
        panel.level = .normal
        panel.title = "ClipShelf"
        panel.hidesOnDeactivate = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.isMovable = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.delegate = self
        let host = NSHostingView(rootView: ShelfView(m: m))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: panel.frame.size)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
    }
    private func editMenu() {
        let bar = NSMenu()
        let app = NSMenuItem()
        bar.addItem(app)
        let menu = NSMenu()
        menu.addItem(withTitle: "退出 ClipShelf", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        app.submenu = menu
        let edit = NSMenuItem()
        bar.addItem(edit)
        let actions = NSMenu(title: "编辑")
        for (title,action,key) in [("撤销","undo:","z"),("剪切","cut:","x"),("拷贝","copy:","c"),("粘贴","paste:","v"),("全选","selectAll:","a")] {
            actions.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        edit.submenu = actions
        NSApp.mainMenu = bar
    }
    private func status() {
        let symbol = !m.unlocked ? "lock.doc" : m.capacityBlocked ? "exclamationmark.triangle" : "list.clipboard"
        item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "ClipShelf")
        let state = !m.unlocked ? " · 等待解锁" : m.capacityBlocked ? " · 历史空间不足" : ""
        item.button?.toolTip = "ClipShelf" + state + "   " + (m.shortcutOK ? m.shortcut.label : "快捷键冲突")
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ label: String,_ selector: Selector) {
            menu.addItem(withTitle: label, action: selector, keyEquivalent: "").target = self
        }
        let suffix = m.shortcutOK ? m.shortcut.label : "快捷键冲突"
        add((m.unlocked ? "剪贴板历史    " : "解锁并继续记录    ") + suffix, #selector(openPanel))
        // Menu tracking can change which app AppKit reports by the time the action fires.
        menu.items.first?.representedObject = externalApp
        if m.unlocked {
            add("暂停并锁定", #selector(pause))
            menu.addItem(.separator())
            add("设置…", #selector(settings))
        }
        menu.addItem(.separator())
        add("退出 ClipShelf", #selector(quit))
    }
    @objc private func poll() { m.tick() }
    @objc private func pause() { cancelDelivery(); m.pauseAndLock(); hide(restore: false) }
    @objc private func openPanel(_ sender: NSMenuItem) {
        show(menuTarget: sender.representedObject as? NSRunningApplication)
    }
    @objc private func settings() { show(); if m.unlocked { m.page = .settings } }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func concealPanel() {
        cancelDelivery()
        if presentation.id != nil { hide(restore: false) }
    }
    @objc private func spaceChanged() {
        // Moving between Spaces can leave the same app active.
        if !panel.isOnActiveSpace { checkPanelFocus() }
    }
    private func toggle() {
        if panel.isVisible && panel.isKeyWindow { hide(restore:true) } else { show() }
    }
    private func positionKey(_ screen: NSScreen) -> String {
        let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        return "panelPosition." + (id?.stringValue ?? "main")
    }
    func windowDidMove(_ notification: Notification) {
        guard panel.isVisible, !positioning, !closing, let screen = panel.screen else { return }
        let location = PanelLayout.position(of: panel.frame, in: screen.visibleFrame)
        UserDefaults.standard.set(location, forKey: positionKey(screen))
    }
    private var externalApp: NSRunningApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication, app != .current,
              !app.isTerminated, app.activationPolicy != .prohibited else { return nil }
        return app
    }
    private func show(menuTarget: NSRunningApplication? = nil) {
        cancelDelivery()
        presentation.begin()
        if let source = externalApp ?? menuTarget { target = source }
        else if !panel.isVisible { target = nil }
        if m.unlocked { m.showHistory(); m.tick(); m.firstMatch() } else { m.focus += 1 }
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let saved = UserDefaults.standard.array(forKey: positionKey(screen)) as? [Double]
            positioning = true
            panel.setFrame(PanelLayout.frame(in: screen.visibleFrame, position: saved), display: true)
            positioning = false
        }
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }
    private func hide(restore: Bool) {
        guard !closing else { return }
        closing = true
        presentation.end()
        if m.busy && !m.unlocked { m.cancelPendingUnlock() }
        m.recording = false
        panel.orderOut(nil)
        if m.page == .locked { m.focus += 1 }
        m.query = ""
        let front = NSWorkspace.shared.frontmostApplication
        if restore, let target, !target.isTerminated, front == nil || front == .current {
            NSApp.yieldActivation(to: target)
            if !target.activate(from: .current, options: []) {
                target.activate(options: [])
            }
        }
        target = nil
        closing = false
    }
    func windowDidResignKey(_ notification: Notification) {
        checkPanelFocus()
    }
    func applicationDidResignActive(_ notification: Notification) {
        checkPanelFocus()
    }
    func windowDidEndSheet(_ notification: Notification) {
        checkPanelFocus()
    }
    private func checkPanelFocus() {
        guard let id = presentation.id else { return }
        // Let AppKit finish handing key status to a sheet or back to the panel.
        // hidesOnDeactivate can already have made isVisible false. Explicitly
        // order out this presentation so reactivation won't bring it back.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let dialog = self.panel.attachedSheet != nil || NSApp.modalWindow != nil
                || NSApp.keyWindow?.parent === self.panel
            let active = NSApp.isActive && self.panel.isOnActiveSpace
            if self.presentation.shouldDismiss(id, active: active, key: self.panel.isKeyWindow,
                                               dialog: dialog, authenticating: self.m.busy) {
                self.hide(restore: false)
            }
        }
    }
    private func use(_ clip: Clip, copyOnly: Bool) {
        guard panel.isVisible, let count = m.copy(clip.body) else { return }
        let app = target
        let action = ShelfAction(autoPaste: m.autoPaste, copyOnly: copyOnly)
        cancelDelivery()
        hide(restore: true)
        guard action == .paste else { return }
        guard m.refreshPasteAccess() else { report(.needsPermission); return }
        guard let app, !app.isTerminated else { report(.manual); return }
        pendingPaste = Task { [weak self] in
            guard let self else { return }
            let result = await PasteDelivery.run(changeCount: count, snapshot: {
                let front = NSWorkspace.shared.frontmostApplication
                let focus: PasteDelivery.Focus = app.isTerminated ? .elsewhere :
                    .resolve(front: front, sender: .current, destination: app, active: app.isActive)
                let flags = CGEventSource.flagsState(.combinedSessionState)
                return .init(focus: focus,
                             modifiersHeld: !flags.intersection([.maskControl, .maskAlternate, .maskShift, .maskCommand]).isEmpty,
                             changeCount: self.m.clipboardRevision,
                             valid: self.m.unlocked && !self.panel.isVisible && self.m.autoPaste)
            }, authorized: { self.m.refreshPasteAccess() },
               post: { PasteDelivery.postCommandV() })
            guard !Task.isCancelled else { return }
            self.pendingPaste = nil
            self.report(result)
        }
    }
    private func cancelDelivery() {
        pendingPaste?.cancel()
        pendingPaste = nil
        notice?.orderOut(nil)
        notice = nil
    }
    private func report(_ result: PasteDelivery.Outcome) {
        let message: String
        switch result {
        case .posted, .cancelled: return
        case .manual: message = "已复制，请在目标位置按 ⌘V"
        case .needsPermission: message = "已复制，请按 ⌘V · 自动粘贴需要辅助功能权限"
        }
        guard let screen = panel.screen ?? NSScreen.main else { return }
        let host = NSHostingView(rootView: Text(message).font(.body.weight(.medium))
            .padding(.horizontal, 18).padding(.vertical, 10).background(.background, in: Capsule()))
        let size = host.fittingSize
        let area = screen.visibleFrame
        let frame = NSRect(x: area.midX - size.width / 2, y: area.maxY - size.height - 24,
                           width: size.width, height: size.height)
        let note = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered, defer: false)
        note.isOpaque = false
        note.backgroundColor = .clear
        note.ignoresMouseEvents = true
        note.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        note.level = .floating
        note.hidesOnDeactivate = false
        note.contentView = host
        notice = note
        note.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self, weak note] in
            guard let self, let note, self.notice === note else { return }
            note.orderOut(nil)
            self.notice = nil
        }
    }
    private func handle(_ event: NSEvent) -> Bool {
        guard panel.isKeyWindow, panel.attachedSheet == nil, !m.confirmClear else { return false }
        let code = Int(event.keyCode)
        if (panel.firstResponder as? NSTextView)?.hasMarkedText() == true { return false }
        if m.recording {
            if code == kVK_Escape { m.recording = false; m.message = "" }
            else if let keys = Shortcut.record(event) { m.setShortcut(keys) }
            else { m.message = "请按至少两个修饰键和一个字母、数字、空格或 F 键。" }
            return true
        }
        if code == kVK_Escape {
            if m.page == .settings { m.showHistory() }
            else { hide(restore:true) }
            return true
        }
        guard m.page == .history else { return false }
        let flags = event.modifierFlags.intersection([.control,.option,.command,.shift])
        if flags == .command {
            if code == kVK_ANSI_Comma { m.page = .settings; return true }
            if let number = Int(event.charactersIgnoringModifiers ?? ""), number >= 1, number <= min(m.visible.count,9) {
                use(m.visible[number-1],copyOnly:false); return true
            }
            if let clip = m.current {
                switch code {
                case kVK_ANSI_P: m.pin(clip); return true
                case kVK_Delete: m.delete(clip); return true
                case kVK_ANSI_C:
                    if let editor = panel.firstResponder as? NSTextView, editor.selectedRange().length > 0 { return false }
                    use(clip,copyOnly:true); return true
                default: break
                }
            }
        }
        if flags.isEmpty {
            switch code {
            case kVK_UpArrow: m.move(-1); return true
            case kVK_DownArrow: m.move(1); return true
            case kVK_Return,kVK_ANSI_KeypadEnter:
                if let clip = m.current { use(clip,copyOnly:false) }
                return true
            default: break
            }
        }
        return false
    }
}
