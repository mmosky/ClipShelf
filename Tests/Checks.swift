import Foundation
import AppKit
import CryptoKit
import Carbon

@main
enum Checks {
    @MainActor static func main() async throws {
        var checks = 0
        func check(_ good: Bool, _ message: String) {
            if !good { print("FAIL:",message); exit(1) }
            checks += 1
        }
        func rejects(_ name: String, _ action: () throws -> Void) {
            do { try action(); check(false,name) } catch { check(true,name) }
        }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory:true)
        defer { try? fm.removeItem(at: dir) }
        var contents: [String: SymmetricKey] = [:]
        let keys = KeyStore(insert:{ account, key in
            guard contents[account] == nil else { throw VaultFailure.keychain }
            contents[account] = key
        },load:{ account in
            guard let key = contents[account] else { throw VaultFailure.keychain }
            return key
        })
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let unavailable = KeyStore(insert:{_,_ in throw VaultFailure.keychain},load:{_ in throw VaultFailure.keychain})
        rejects("no insecure fallback") { _ = try Vault.create(at: dir,keys:unavailable) }
        check(!Vault.exists(dir), "keychain failure creates no vault")
        let db = try Vault.create(at: dir,keys:keys)
        check(db.key.bitCount == 256 && contents.count == 1,"random vault key")
        rejects("no reinitialization") { _ = try Vault.create(at: dir, keys: keys) }
        rejects("missing key") { _ = try Vault.unlock(at: dir,keys:unavailable) }
        contents[db.account] = SymmetricKey(size:.bits256)
        rejects("wrong key") { _ = try Vault.unlock(at: dir,keys:keys) }
        contents[db.account] = db.key
        let db2 = try Vault.unlock(at: dir,keys:keys)
        let example = "TOP_SECRET_c81ef7_绝密文本"
        let img = try Data(contentsOf: URL(fileURLWithPath: ".build/ClipShelf.iconset/icon_32x32.png"))
        let values: [Payload] = [.text(example), .image(img,"public.png"), .files(["/example/PrivateFile.txt","/文档/收据.pdf"])]
        let clips = values.map { Clip(source:"PrivateTestSource", body:$0, ocr:"OCR_RESULT_ONLY") }
        for clip in clips {
            try db.write(clip)
            check(try db2.read(clip.id) == clip, "decrypt")
        }
        let storage = try fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil)
        check(storage.count == 4, "only header and three blobs")
        for file in storage {
            let data = try Data(contentsOf:file)
            for str in [example,"PrivateTestSource","PrivateFile","OCR_RESULT_ONLY"] {
                check(data.range(of:Data(str.utf8)) == nil && data.range(of:Data(str.utf16.bigEndianBytes)) == nil, "no plaintext")
            }
            check(data.range(of:db.key.withUnsafeBytes { Data($0) }) == nil,"no raw key on disk")
            check(data.range(of:img) == nil,"no image in clear")
            check((try fm.attributesOfItem(atPath:file.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600,"mode")
        }
        let first = dir.appendingPathComponent(clips[0].id.uuidString+".clip")
        let blob = try Data(contentsOf:first)
        try db.write(clips[0])
        check(try Data(contentsOf:first) != blob, "fresh nonces")
        let swapped = dir.appendingPathComponent(clips[1].id.uuidString+".clip")
        try blob.write(to:swapped)
        rejects("name substitution") { _ = try db.read(clips[1].id) }
        var broken = blob
        broken[14] ^= 4
        try broken.write(to:first)
        rejects("tamper") { _ = try db.read(clips[0].id) }
        let (good, bad, _) = try db.load()
        check(bad == 2 && good.count == 1, "isolate damage")
        // Substitute a disposable software P-256 key only for the hardware operation.
        // Exercise the actual ECDH, HKDF, AES-GCM, serialization and v1 header checks.
        let device = P256.KeyAgreement.PrivateKey()
        let fakeHandle = Data("simulated-enclave-reference".utf8)
        let envelope = try TouchEnvelope.wrap(db, deviceKey: fakeHandle, publicKey: device.publicKey)
        func recover(_ e: TouchEnvelope, _ account: String) throws -> SymmetricKey {
            try e.unwrap(account: account) { try device.sharedSecretFromKeyAgreement(with: $0) }
        }
        let before = try Data(contentsOf: dir.appendingPathComponent("vault.v1"))
        rejects("cancel enrollment") { _ = try envelope.unwrap(account: db.account) { _ in throw TouchFailure.cancelled } }
        rejects("reject unproven key") { try envelope.install(in: db, verifiedKey: SymmetricKey(size: .bits256)) }
        check(!TouchEnvelope.exists(dir), "no partial enrollment")
        try envelope.install(in: db, verifiedKey: recover(envelope, db.account))
        let bytes = try Data(contentsOf: TouchEnvelope.path(dir))
        check(bytes.range(of: db.key.withUnsafeBytes { Data($0) }) == nil, "wrapped key only")
        check(bytes.range(of: device.rawRepresentation) == nil, "no private key")
        let disk = try TouchEnvelope.read(dir)
        let unlocked = try Vault.unlock(at: dir, loadKey: { try recover(disk, $0) })
        check(try unlocked.read(clips[2].id) == clips[2], "existing encrypted history readable")
        check(try Data(contentsOf: dir.appendingPathComponent("vault.v1")) == before, "existing v1 header untouched")
        rejects("wrong vault binding") { _ = try recover(disk, "other-vault") }
        rejects("wrong device") {
            _ = try disk.unwrap(account: db.account) { try P256.KeyAgreement.PrivateKey().sharedSecretFromKeyAgreement(with: $0) }
        }
        var changed = disk.sealed
        changed[15] ^= 1
        rejects("wrapped key tampering") {
            _ = try recover(TouchEnvelope(deviceKey: disk.deviceKey, peer: disk.peer, sealed: changed), db.account)
        }
        rejects("tampered handle") {
            _ = try recover(TouchEnvelope(deviceKey: Data([1]), peer: disk.peer, sealed: disk.sealed), db.account)
        }
        rejects("cancel unlock does not fall back") {
            _ = try Vault.unlock(at: dir, loadKey: { _ in throw TouchFailure.cancelled })
        }
        check(try Vault.unlock(at: dir, keys: keys).key == db.key, "original recovery key retained")
        try db.delete(clips[2].id)
        check(try db.load().0.isEmpty, "remove")
        // Simulate expiry on an unlocked v1 store, including the exact boundary.
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let day: TimeInterval = 86_400
        let old = Clip(date: now - 30 * day, source: "Fixture", body: values[0])
        let recent = Clip(date: now - 30 * day + 1, source: "Fixture", body: values[1])
        let saved = Clip(date: now - 400 * day, pinned: true, source: "Fixture", body: values[2])
        let history = [saved, recent, old]
        check(Retention(preference: nil) == .month && Retention(preference: 99) == .month, "default retention")
        check(Retention(preference: 0) == .forever, "persisted never is not the default")
        for policy in Retention.allCases {
            check(Retention(preference: policy.rawValue) == policy, "retention round trip")
            let due = policy.expired(in: history, now: now)
            check(!due.contains(saved), "pins never expire")
            if policy != .forever {
                let boundary = old.date + Double(policy.rawValue) * day
                check(policy.expired(in: [old], now: boundary - 1).isEmpty, "before expiry")
                check(policy.expired(in: [old], now: boundary) == [old], "on expiry")
            } else {
                check(policy.expired(in: history, now: now + 1000 * day).isEmpty, "no age eviction")
            }
        }
        for record in history { try db.write(record) }
        let loaded = try db2.load().0
        let due = Retention.month.expired(in: loaded, now: now)
        check(due == [old], "only expired unpinned records")
        check(db.deleteRecords(due) == [old.id], "remove ciphertext")
        let remaining = try db2.load()
        check(remaining.0 == [saved, recent] && remaining.1 == 2, "retain recent, pinned and unreadable blobs")
        check(Retention.week.expired(in: remaining.0, now: now) == [recent], "shorter retention")
        check(db.deleteRecords([old, recent]) == [recent.id], "partial deletion never hides failures")
        let refreshed = Vault.capture(values[0], source: "Again", in: [old])
        check(refreshed.id == old.id && Retention.month.expired(in: [refreshed], now: .now).isEmpty, "copy refreshes age")
        check(clips[0].matches(["secret","绝密","PrivateTest"]), "source and text search")
        check(clips[1].matches(["ocr_result"]), "image search")
        check(clips[2].matches(["收据","PrivateFile"]), "file search")
        check(!clips[2].matches(["12345"]), "unmatched")
        var pinned = clips[0]
        pinned.pinned = true
        let dedup = Vault.capture(values[0],source:"Again",in:[pinned])
        check(dedup.pinned && dedup.id == pinned.id, "dedup preserves pin")
        check(Imaging.thumbnail(img,maxSide:16)?.width == 16,"image thumbnail")
        let cache = ThumbnailCache()
        cache[old.id, ThumbnailCache.small] = Imaging.thumbnail(img, maxSide: 16)
        cache[old.id, ThumbnailCache.large] = Imaging.thumbnail(img, maxSide: 32)
        check(cache[old.id, ThumbnailCache.small]?.width == 16, "separate thumbnail sizes")
        check(cache[old.id, ThumbnailCache.large]?.width == 32, "reusable larger preview")
        cache.discard(old.id)
        check(cache[old.id, ThumbnailCache.large] == nil && cache[old.id, ThumbnailCache.small] == nil, "discard deleted preview")
        cache[saved.id, ThumbnailCache.small] = Imaging.thumbnail(img, maxSide: 16)
        cache.clear()
        check(cache[saved.id, ThumbnailCache.small] == nil, "clear previews when locking")
        check(!PasteboardIO.allowed(["public.text","org.nspasteboard.ConcealedType"]), "concealed")
        check(!PasteboardIO.allowed(["org.nspasteboard.TransientType"]), "transient")
        check(Shortcut.standard.label == "⌃⇧V", "default keys")
        check(PanelAppearance(preference: nil).overrideName == nil, "follow system by default")
        check(PanelAppearance(preference: "dark").overrideName == .darkAqua, "force dark")
        check(PanelAppearance(preference: "light").overrideName == .aqua, "force light")
        check(PanelAppearance(preference: "system").overrideName == nil, "remove override")
        check(PanelAppearance(preference: "unknown") == .system, "recover invalid appearance")
        check(PanelLayout.opacity(nil) == 0.90, "default opacity")
        check(PanelLayout.opacity(.nan) == 0.90, "invalid setting uses the legible default")
        check(PanelLayout.opacity(0.45) == 0.45, "custom opacity")
        check(PanelLayout.opacity(-1) == 0.2 && PanelLayout.opacity(2) == 1, "opacity range")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let copied = calendar.date(from: DateComponents(year: 2026, month: 11, day: 9, hour: 8, minute: 3, second: 57))!
        func label(after seconds: TimeInterval) -> String {
            PanelLayout.timeLabel(copied, now: copied.addingTimeInterval(seconds), calendar: calendar)
        }
        check(label(after: 1) == "08:03", "fixed time, no seconds")
        check(label(after: 4) == label(after: 5400), "time label never counts up")
        check(label(after: 86400) == "11月9日", "older record shows calendar date")
        check(label(after: 86400 * 60) == "2026年11月9日", "older year is explicit")
        let screen = CGRect(x: -1600, y: 30, width: 1600, height: 900)
        let center = PanelLayout.frame(in: screen, position: nil)
        check(center.midX == screen.midX && center.midY == screen.midY, "center first opening")
        let moved = center.offsetBy(dx: 167, dy: -96)
        let stored = PanelLayout.position(of: moved, in: screen)
        check(PanelLayout.frame(in: screen, position: stored) == moved, "restore dragged position")
        let smaller = CGRect(x: 0, y: 0, width: 800, height: 540)
        check(smaller.contains(PanelLayout.frame(in: smaller, position: stored)), "smaller display")
        check(screen.contains(PanelLayout.frame(in: screen, position: [-0.3, 1.6])), "clamp to visible frame")
        // Focus dismissal does not depend on which page the panel presents.
        var presentation = PanelPresentation()
        presentation.begin()
        let opening = presentation.id!
        func dismiss(active: Bool = true, key: Bool = false, dialog: Bool = false,
                     authenticating: Bool = false) -> Bool {
            presentation.shouldDismiss(opening, active: active, key: key, dialog: dialog,
                                       authenticating: authenticating)
        }
        check(dismiss(), "key loss within the app dismisses the panel")
        check(dismiss(active: false, key: true), "deactivation while key bookkeeping lags")
        check(dismiss(active: false), "app switch while panel is already hidden by AppKit")
        check(!dismiss(key: true), "regaining focus before the check preserves the panel")
        check(!dismiss(dialog: true), "an attached confirmation takes temporary focus")
        check(!dismiss(active: false, authenticating: true), "do not cancel system authentication")
        check(dismiss(active: false), "recheck after the system prompt closes")
        presentation.end()
        check(!dismiss(), "an explicit close consumes any pending blur")
        presentation.begin()
        check(!dismiss(active: false), "late callback cannot close a newer presentation")
        check(presentation.shouldDismiss(presentation.id!, active: true, key: false,
                                         dialog: false, authenticating: false), "new opening handles its own blur")
        // Private, in-memory items. No interaction with the general clipboard.
        let a = NSPasteboardItem(), b = NSPasteboardItem()
        a.setString(example, forType:.string)
        check(PasteboardIO.decode([a]) == .text(example),"read text")
        b.setData(img, forType:.png)
        check(PasteboardIO.decode([b]) == values[1],"read image")
        a.setString("file:///tmp/a%20b.txt", forType:.fileURL)
        b.setString("file:///tmp/abc.png", forType:.fileURL)
        check(PasteboardIO.decode([a,b]) == .files(["/tmp/a b.txt","/tmp/abc.png"]),"multi file before preview")
        b.setData(Data(),forType:.init("org.nspasteboard.ConcealedType"))
        check(PasteboardIO.decode([a,b]) == nil,"marked multi-item")
        check(ShelfAction(autoPaste: true).rawValue == "粘贴", "enabled primary action")
        check(ShelfAction(autoPaste: false).rawValue == "复制", "disabled primary action")
        check(ShelfAction(autoPaste: true, copyOnly: true) == .copy, "explicit copy bypasses paste")
        await checkPasteDelivery(check)
        // Drive end-to-end pause, unlock and capture with a private test source.
        let sessionDir = dir.appendingPathComponent("session", isDirectory: true)
        var sequence = 0, reads = 0
        let board = ClipboardClient(
            changeCount: { sequence }, access: { .alwaysAllow }, source: { (nil, "Fixture") },
            read: { reads += 1; return .text("entry-\(sequence)") }, write: { _ in false }
        )
        @MainActor func waitForUnlock(_ shelf: Shelf) async throws {
            for _ in 0..<500 where shelf.busy { try await Task.sleep(nanoseconds: 10_000_000) }
            check(!shelf.busy && shelf.unlocked, "explicit unlock completes")
        }
        let session = Shelf(clipboard: board, keys: keys)
        session.start(at: sessionDir)
        try await waitForUnlock(session)
        sequence = 1
        session.tick()
        check(session.current?.body == .text("entry-1"), "first capture")
        check(session.copy(.text("failed")) == nil, "failed clipboard write cannot schedule paste")
        session.query = "entry"
        session.pauseAndLock()
        check(!session.unlocked && session.page == .locked && session.visible.isEmpty && session.query.isEmpty,
              "manual pause releases history and locks")
        sequence = 2
        session.tick()
        check(reads == 1, "no clipboard reads while paused")
        session.unlock(.login)
        session.cancelPendingUnlock()
        await Task.yield()
        check(!session.busy && !session.unlocked, "cancelled unlock stays paused")
        session.unlock(.login)
        try await waitForUnlock(session)
        session.tick()
        check(reads == 1 && session.clips.count == 1, "skip content copied while paused")
        sequence = 3
        session.tick()
        check(reads == 2 && session.clips.first?.body == .text("entry-3"), "unlock resumes without a second switch")
        let restarted = Shelf(clipboard: board, keys: keys)
        restarted.start(at: sessionDir)
        restarted.tick()
        check(!restarted.busy && !restarted.unlocked && reads == 2, "restart requires an explicit unlock")
        restarted.unlock(.login)
        try await waitForUnlock(restarted)
        check(restarted.clips.count == 2 && !restarted.clips.contains { $0.body == .text("entry-2") },
              "pause gap survives encrypted reload")
        var output = board
        var written: [Payload] = []
        output.write = { written.append($0); sequence += 1; return true }
        let delivery = Shelf(clipboard: output, keys: keys)
        delivery.start(at: sessionDir)
        check(delivery.copy(.text("locked")) == nil && written.isEmpty, "locked shelf cannot copy or paste")
        delivery.unlock(.login)
        try await waitForUnlock(delivery)
        for payload in [values[0], values[1], .files([first.path])] {
            let revision = delivery.copy(payload)
            check(revision == sequence && revision == delivery.clipboardRevision && written.last == payload,
                  "successful clipboard write carries exact generation and type")
        }
        delivery.tick()
        check(reads == 2, "never re-record the payload being pasted")
        let blocked = Shelf(clipboard: board, keys: unavailable)
        blocked.start(at: sessionDir)
        blocked.unlock(.login)
        for _ in 0..<500 where blocked.busy { try await Task.sleep(nanoseconds: 10_000_000) }
        check(!blocked.busy && !blocked.unlocked && !blocked.message.isEmpty, "key failure stays paused")
        let fullDir = dir.appendingPathComponent("full", isDirectory: true)
        let fullVault = try Vault.create(at: fullDir, keys: keys)
        for index in 0..<300 {
            try fullVault.write(Clip(pinned: index == 0, source: "Fixture", body: .text("entry-test-\(index)")))
        }
        func diskBytes() throws -> Int {
            let files = try fm.contentsOfDirectory(at: fullDir, includingPropertiesForKeys: [.fileSizeKey])
            return try files.filter { $0.pathExtension == "clip" }.reduce(0) {
                $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            }
        }
        let priorRetention = UserDefaults.standard.object(forKey: Retention.key)
        defer { UserDefaults.standard.set(priorRetention, forKey: Retention.key) }
        UserDefaults.standard.set(Retention.month.rawValue, forKey: Retention.key)
        var fixture = board
        var payload = Payload.text("new entry")
        fixture.read = { payload }
        let full = Shelf(clipboard: fixture, keys: keys)
        full.start(at: fullDir)
        full.unlock(.login)
        try await waitForUnlock(full)
        check(try full.historyBytes == diskBytes(), "loaded bytes match encrypted files")
        sequence += 1
        full.tick()
        check(full.clips.count == 301 && !full.captureFailed, "finite retention keeps 301 records")
        full.setRetention(.forever)
        sequence += 1
        full.tick()
        check(try full.clips.count == 301 && full.historyBytes == diskBytes(), "duplicate replaces its byte count")
        full.pin(full.clips[1])
        check(try full.historyBytes == diskBytes(), "pin updates bytes")
        // Use text to avoid triggering Vision on synthetic image data.
        for i in 0..<7 {
            payload = .text(String(repeating: String(i), count: 37 * 1024 * 1024))
            sequence += 1
            full.tick()
        }
        check(try full.clips.count == 308 && full.historyBytes > 256 * 1024 * 1024
              && full.historyBytes == diskBytes(), "keep large records above former item and total limits")
        full.setRetention(.month)
        payload = .text("after policy change")
        sequence += 1
        full.tick()
        check(full.clips.count == 309 && !full.captureFailed, "no capacity eviction on finite retention")
        full.pauseAndLock()
        check(full.historyBytes == 0, "locking resets usage")
        full.unlock(.login)
        try await waitForUnlock(full)
        check(try full.clips.count == 309 && full.historyBytes == diskBytes(), "large records reload with exact sizes")
        full.delete(full.clips.last!)
        check(try full.clips.count == 308 && full.historyBytes == diskBytes(), "delete subtracts encrypted bytes")
        full.clear()
        check(try full.clips.count == 2 && full.historyBytes == diskBytes(), "clear preserves pins and their bytes")
        print("PASS — \(checks) checks. No user clipboard, login keychain or persistent vault accessed.")
    }

    @MainActor static func checkPasteDelivery(_ check: (Bool, String) -> Void) async {
        func focus(_ front: Int?, active: Bool = true) -> PasteDelivery.Focus {
            .resolve(front: front, sender: 1, destination: 2, active: active)
        }
        check(focus(nil) == .returning, "nil foreground during activation is transient")
        check(focus(1) == .returning && focus(2, active: false) == .returning, "wait for focus handoff")
        check(focus(2) == .destination && focus(3) == .elsewhere, "only the original destination is eligible")
        typealias State = PasteDelivery.Snapshot
        let ready = State(focus: .destination, modifiersHeld: false, changeCount: 12, valid: true)
        let waiting = State(focus: .returning, modifiersHeld: false, changeCount: 12, valid: true)
        let held = State(focus: .destination, modifiersHeld: true, changeCount: 12, valid: true)
        let other = State(focus: .elsewhere, modifiersHeld: false, changeCount: 12, valid: true)
        let changed = State(focus: .destination, modifiersHeld: false, changeCount: 13, valid: true)
        let closed = State(focus: .destination, modifiersHeld: false, changeCount: 12, valid: false)
        @MainActor func exercise(_ samples: [State], _ expected: PasteDelivery.Outcome,
                                 _ name: String, authorized: Bool = true, emit: Bool = true,
                                 cancel: Bool = false, after: Int? = nil) async {
            var index = 0, attempts = 0
            let result = await PasteDelivery.run(changeCount: 12, snapshot: {
                defer { index += 1 }
                return samples[min(index, samples.count - 1)]
            }, authorized: { authorized }, post: {
                attempts += 1
                return emit
            }, wait: {
                if cancel { throw CancellationError() }
            })
            check(result == expected && attempts == (expected == .posted || !emit ? 1 : 0)
                  && (after == nil || after == index), name)
        }
        await exercise([ready], .posted, "stable focus emits once", after: 3)
        await exercise(Array(repeating: waiting, count: 16) + [ready], .posted,
                       "slow activation outlasts old retry limit", after: 19)
        await exercise([ready, waiting, held, ready], .posted, "release modifiers then settle", after: 6)
        await exercise([waiting], .manual, "focus timeout")
        await exercise([held], .manual, "stuck shortcut cannot modify paste")
        await exercise([other, ready], .manual, "switch to a third app aborts", after: 1)
        await exercise([ready, ready, other], .manual, "focus changed during permission check")
        await exercise([ready, changed], .cancelled, "clipboard owner changed")
        await exercise([ready, ready, changed], .cancelled, "last-moment clipboard change")
        await exercise([ready, closed], .cancelled, "panel reopened or vault locked")
        await exercise([ready], .cancelled, "cancel on sleep or new request", cancel: true)
        await exercise([ready], .needsPermission, "authorization revoked", authorized: false)
        await exercise([ready], .manual, "event construction failure never retries", emit: false)

        // Intercept real Quartz events in memory. Tests never post to the desktop.
        var events: [CGEvent] = []
        let success = PasteDelivery.postCommandV { events.append($0) }
        check(success && events.map(\.type) == [.keyDown, .keyUp], "one complete keyboard stroke")
        check(events.allSatisfy {
            $0.flags == .maskCommand && $0.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_ANSI_V)
        }, "exact Command-V keycode and flags")
    }
}
private extension String.UTF16View {
    var bigEndianBytes: [UInt8] { flatMap { [UInt8($0 >> 8),UInt8($0 & 255)] } }
}
