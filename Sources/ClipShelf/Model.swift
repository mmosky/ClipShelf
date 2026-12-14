import AppKit
import SwiftUI
import LocalAuthentication
import CryptoKit

enum Page { case locked, history, settings }
enum UnlockRoute { case login, enableTouch, touch, recover, disableTouch }

@MainActor
final class Shelf: ObservableObject {
    private let clipboard: ClipboardClient
    private let keys: KeyStore
    init(clipboard: ClipboardClient = .system, keys: KeyStore = .login) {
        self.clipboard = clipboard
        self.keys = keys
    }
    @Published var page: Page = .locked
    @Published var fresh = false
    @Published var busy = false
    @Published private(set) var touchEnabled = false
    @Published private(set) var touchAvailable = false
    private var authentication: LAContext?
    @Published private(set) var clips: [Clip] = [] {
        didSet { filteredClips = nil }
    }
    // Selection, focus and hover changes must not rescan the entire searchable history.
    private var filteredClips: [Clip]?
    private(set) var thumbnails = ThumbnailCache()
    @Published var query = "" { didSet { if oldValue != query { firstMatch() } } }
    @Published var filter: Kind? { didSet { firstMatch() } }
    @Published var onlyPinned = false { didSet { firstMatch() } }
    @Published var selection: UUID?
    @Published var message = ""
    @Published var appearance = PanelAppearance(preference: UserDefaults.standard.string(forKey: PanelAppearance.key)) {
        didSet {
            UserDefaults.standard.set(appearance.rawValue, forKey: PanelAppearance.key)
            applyAppearance()
        }
    }
    func applyAppearance() {
        // nil removes the app override so windows follow live system appearance changes.
        NSApp.appearance = appearance.overrideName.flatMap { NSAppearance(named: $0) }
    }
    @Published private(set) var retention = Retention(
        preference: UserDefaults.standard.object(forKey: Retention.key) as? Int
    )
    private var nextCleanup = Date.distantPast
    @Published var backgroundOpacity = PanelLayout.opacity(
        UserDefaults.standard.object(forKey: PanelLayout.opacityKey) as? Double
    ) {
        didSet { UserDefaults.standard.set(backgroundOpacity, forKey: PanelLayout.opacityKey) }
    }
    @Published private(set) var capacityBlocked = false {
        didSet { if oldValue != capacityBlocked { changed?() } }
    }
    var capacityHint: String {
        retention == .forever
            ? "请删除部分记录，或调整保留期限。"
            : "请取消部分置顶或删除记录。"
    }
    @Published var autoPaste = !UserDefaults.standard.bool(forKey: "copyOnly") {
        didSet { UserDefaults.standard.set(!autoPaste, forKey: "copyOnly") }
    }
    @Published private(set) var mayPostEvents = false
    var primaryAction: ShelfAction { ShelfAction(autoPaste: autoPaste) }
    var needsPasteAccess: Bool { autoPaste && !mayPostEvents }

    @discardableResult
    func refreshPasteAccess() -> Bool {
        let allowed = CGPreflightPostEventAccess()
        if mayPostEvents != allowed { mayPostEvents = allowed }
        return allowed
    }

    func requestPasteAccess() {
        guard !refreshPasteAccess() else { return }
        if CGRequestPostEventAccess() { refreshPasteAccess() }
    }
    @Published var permission = NSPasteboard.AccessBehavior.default
    @Published var shortcut = Shortcut.read()
    @Published var shortcutOK = true
    @Published var recording = false
    @Published var focus = 0
    @Published var confirmClear = false

    var deliver: ((Clip,Bool) -> Void)?
    var changed: (() -> Void)?
    var authenticationFinished: (() -> Void)?
    var assign: ((Shortcut) -> Bool)?
    private var vault: Vault?
    private var epoch = UUID()
    private var folder: URL?
    private let ocr = DispatchQueue(label: "local.clipshelf.vision", qos: .utility)
    private var jobs: [UUID:DispatchWorkItem] = [:]
    private var seen = 0
    var unlocked: Bool { vault != nil }
    var visible: [Clip] {
        if let filteredClips { return filteredClips }
        if query.isEmpty && filter == nil && !onlyPinned { return clips }
        let words = query.split(whereSeparator: { $0.isWhitespace })
        let matches = clips.filter { (filter == nil || filter == $0.body.kind) && (!onlyPinned || $0.pinned) && $0.matches(words) }
        filteredClips = matches
        return matches
    }
    var current: Clip? { clips.first { $0.id == selection } }
    var clipboardRevision: Int { clipboard.changeCount() }

    func start(at directory: URL? = nil) {
        do {
            let dir = try directory ?? Vault.location()
            folder = dir
            fresh = !Vault.exists(dir)
            refreshTouch()
            // Only initialize an empty vault automatically. Existing history always
            // waits for an explicit unlock, even with an already accessible keychain.
            if fresh { unlock(.login) }
        } catch { message = "无法访问应用支持目录，未记录任何内容。" }
    }
    func refreshTouch() {
        guard let folder else { return }
        touchAvailable = TouchUnlock.supported(LAContext())
        touchEnabled = TouchEnvelope.exists(folder) || UserDefaults.standard.bool(forKey: TouchUnlock.preference)
    }
    func unlock(_ route: UnlockRoute) {
        guard !busy else { return }
        guard let folder else { start(); return }
        guard route != .login || !touchEnabled else { return }
        guard route != .disableTouch || vault != nil else { return }
        guard route != .enableTouch || !touchEnabled || vault != nil else { return }
        let creating = fresh, generation = epoch
        let current = vault, keys = self.keys
        let context = LAContext()
        authentication = context
        busy = true
        message = ""
        Task { [weak self] in
            guard let self else { return }
            defer {
                context.invalidate()
                if self.authentication === context {
                    self.authentication = nil
                    self.busy = false
                    self.authenticationFinished?()
                }
            }
            do {
                // Recovery is always an explicit action. An unlocked login keychain
                // alone must not silently bypass the biometric flow in the app.
                if route == .recover {
                    guard try await context.evaluatePolicy(.deviceOwnerAuthentication,
                        localizedReason: "使用本机钥匙串恢复 ClipShelf 访问权限") else { throw TouchFailure.cancelled }
                }
                guard generation == self.epoch else { return }
                let result = try await Task.detached(priority: .userInitiated) {
                    let store: Vault
                    var enrollment: (TouchEnvelope, SymmetricKey)?
                    switch route {
                    case .touch:
                        store = try TouchUnlock.unlock(at: folder, context: context)
                    case .enableTouch:
                        guard TouchUnlock.supported(context) else { throw TouchFailure.unavailable }
                        store = try current ?? Vault.unlock(at: folder, keys: keys)
                        enrollment = try TouchUnlock.prepare(store, context: context)
                    case .disableTouch:
                        store = try Vault.unlock(at: folder, keys: keys)
                        guard store.key == current?.key else { throw TouchFailure.mismatch }
                    case .recover:
                        store = try Vault.unlock(at: folder, keys: keys)
                    case .login:
                        store = try creating ? Vault.create(at: folder, keys: keys) : Vault.unlock(at: folder, keys: keys)
                    }
                    let history = try current == nil ? store.load() : nil
                    return (store, history, enrollment)
                }.value
                guard generation == self.epoch else { return }
                let (store, history, enrollment) = result
                if let (envelope, proven) = enrollment {
                    try envelope.install(in: store, verifiedKey: proven)
                    UserDefaults.standard.set(true, forKey: TouchUnlock.preference)
                    self.touchEnabled = true
                } else if route == .disableTouch {
                    if TouchEnvelope.exists(folder) {
                        try FileManager.default.removeItem(at: TouchEnvelope.path(folder))
                    }
                    UserDefaults.standard.removeObject(forKey: TouchUnlock.preference)
                    self.touchEnabled = false
                }
                if let (clips, bad) = history {
                    self.fresh = false
                    self.vault = store
                    self.clips = clips
                    // Resume from here, never importing items copied during the pause.
                    self.seen = self.clipboard.changeCount()
                    self.showHistory()
                    self.cleanUp(in: store, now: .now)
                    if bad > 0 { self.message = "有 \(bad) 条记录未通过验证，已跳过并保留原文件。" }
                    self.changed?()
                }
            } catch {
                guard generation == self.epoch else { return }
                self.fresh = !Vault.exists(folder)
                self.refreshTouch()
                switch error {
                case VaultFailure.keychain:
                    self.message = "未获钥匙串授权或找不到原密钥。历史未更改。"
                case TouchFailure.unavailable:
                    self.message = "Touch ID 暂不可用，请检查指纹设置或键盘连接。"
                case _ as LAError, TouchFailure.cancelled:
                    self.message = "验证未完成。"
                default:
                    self.message = route == .touch || route == .enableTouch
                        ? "Touch ID 验证未完成。可重试或使用原钥匙串。"
                        : "无法验证加密库，未覆盖已有记录。"
                }
            }
        }
    }
    private func invalidateAuthentication() {
        epoch = UUID()
        authentication?.invalidate()
        authentication = nil
        busy = false
    }
    func cancelPendingUnlock() {
        guard !unlocked, busy else { return }
        invalidateAuthentication()
    }
    func pauseAndLock() {
        invalidateAuthentication()
        jobs.values.forEach { $0.cancel() }
        jobs.removeAll()
        thumbnails.clear()
        thumbnails = ThumbnailCache()
        vault = nil
        capacityBlocked = false
        clips = []
        selection = nil
        query = ""
        confirmClear = false
        recording = false
        message = ""
        page = .locked
        focus += 1
        changed?()
    }
    func showHistory() {
        recording = false
        message = ""
        page = unlocked ? .history : .locked
        query = ""
        onlyPinned = false
        filter = nil
        if autoPaste { refreshPasteAccess() }
        permission = clipboard.access()
        focus += 1
    }
    func firstMatch() {
        filteredClips = nil
        selection = visible.first?.id
    }
    func move(_ delta: Int) {
        let rows = visible
        guard !rows.isEmpty else { return }
        let i = rows.firstIndex { $0.id == selection } ?? 0
        selection = rows[max(0,min(rows.count - 1,i + delta))].id
    }
    func setShortcut(_ keys: Shortcut) {
        recording = false
        if shortcutOK && shortcut == keys { message = ""; return }
        if assign?(keys) == true {
            message = ""
            shortcutOK = true
            shortcut = keys
            if keys == .standard {
                UserDefaults.standard.removeObject(forKey: "shortcut")
            } else {
                UserDefaults.standard.set([Int(keys.code), Int(keys.mods)], forKey: "shortcut")
            }
            changed?()
        } else { message = "快捷键已被占用，请换一组。原快捷键保持不变。" }
    }
    func setRetention(_ value: Retention) {
        guard let vault, retention != value else { return }
        retention = value
        capacityBlocked = false
        UserDefaults.standard.set(value.rawValue, forKey: Retention.key)
        cleanUp(in: vault, now: .now)
    }
    private func cleanUp(in vault: Vault, now: Date) {
        nextCleanup = now.addingTimeInterval(60)
        let expired = retention.expired(in: clips, now: now)
        if !expired.isEmpty { remove(expired, from: vault) }
    }
    func tick() {
        guard let vault else { return }
        let now = Date()
        if now >= nextCleanup { cleanUp(in: vault, now: now) }
        let access = clipboard.access()
        if permission != access { permission = access }
        let count = clipboard.changeCount()
        guard count != seen else { return }
        seen = count
        // Avoid prompting on every change when macOS is set to Ask or Deny.
        guard access != .alwaysDeny && access != .ask else { return }
        let app = clipboard.source()
        let skip = ["com.agilebits.onepassword7","com.1password.1password","com.apple.Passwords","com.bitwarden.desktop"]
        if let bundle = app.id, skip.contains(bundle) { return }
        guard let body = clipboard.read(), count == clipboard.changeCount() else { return }
        do {
            let (clip,drop) = try Vault.plan(body, source: app.name ?? "未知来源", in: clips, retention: retention)
            try vault.write(clip)
            if capacityBlocked && !clips.contains(where: { $0.id == clip.id }) { capacityBlocked = false }
            clips.removeAll { $0.id == clip.id }
            clips.insert(clip, at: 0)
            clips.sort(by: Clip.ordered)
            if !drop.isEmpty { remove(drop, from: vault) }
            if selection == nil { firstMatch() }
            if case .image(let data,_) = body, clip.ocr.isEmpty { recognize(data, id: clip.id) }
        } catch VaultFailure.size { message = "单条内容超过 32 MB，未保存。" }
        catch VaultFailure.full { capacityBlocked = true }
        catch { message = "写入加密库失败，请检查磁盘空间和权限。" }
    }
    private func recognize(_ data: Data, id: UUID) {
        guard jobs[id] == nil else { return }
        let generation = epoch
        let work = DispatchWorkItem { [weak self] in
            let text = autoreleasepool { Imaging.recognize(data) }
            DispatchQueue.main.async {
                guard let self, self.epoch == generation, let vault = self.vault else { return }
                self.jobs[id] = nil
                guard !text.isEmpty, let idx = self.clips.firstIndex(where: { $0.id == id }) else { return }
                var clip = self.clips[idx]
                clip.ocr = text
                do {
                    try vault.write(clip)
                    self.clips[idx] = clip
                    if self.selection == nil { self.firstMatch() }
                } catch { self.message = "未能保存图片识别结果。" }
            }
        }
        jobs[id] = work
        ocr.async(execute: work)
    }
    func copy(_ body: Payload) -> Int? {
        guard unlocked else { return nil }
        if case .files(let paths) = body, !paths.allSatisfy({ FileManager.default.fileExists(atPath: $0) }) {
            message = "原文件已移动、删除或不可访问。"
            return nil
        }
        let ok = clipboard.write(body)
        seen = clipboard.changeCount()
        guard ok else { message = "无法写入剪贴板，请重试。"; return nil }
        return seen
    }
    func pin(_ clip: Clip) {
        guard let vault, let i = clips.firstIndex(where: { $0.id == clip.id }) else { return }
        var value = clips[i]
        value.pinned.toggle()
        do {
            try vault.write(value)
            clips[i] = value
            if !value.pinned && retention != .forever { capacityBlocked = false }
            clips.sort(by: Clip.ordered)
            if !visible.contains(where: { $0.id == selection }) { firstMatch() }
        } catch { message = "无法更新置顶状态。" }
    }
    private func remove(_ records: [Clip], from vault: Vault) {
        let removed = vault.deleteRecords(records)
        for id in removed {
            jobs.removeValue(forKey: id)?.cancel()
            thumbnails.discard(id)
        }
        clips.removeAll { removed.contains($0.id) }
        if !removed.isEmpty { capacityBlocked = false }
        if let selection, removed.contains(selection) { firstMatch() }
        if removed.count != records.count { message = "部分记录未能删除，请检查文件权限。" }
    }
    func delete(_ clip: Clip) {
        guard let vault else { return }
        remove([clip], from: vault)
    }
    func clear() {
        guard let vault else { return }
        remove(clips.filter { !$0.pinned }, from: vault)
    }
}
