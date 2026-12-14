import Foundation
import CryptoKit
import Security

enum Kind: String, Codable, CaseIterable {
    case text = "文本", image = "图片", files = "文件"
    var icon: String {
        switch self { case .text: return "text.alignleft"; case .image: return "photo"; case .files: return "doc.on.doc" }
    }
}

enum Payload: Codable, Equatable {
    case text(String)
    case image(Data, String)
    case files([String])

    var kind: Kind {
        switch self { case .text: return .text; case .image: return .image; case .files: return .files }
    }
    var size: Int {
        switch self {
        case .text(let s): return s.utf8.count
        case .image(let data, _): return data.count
        case .files(let paths): return paths.reduce(0) { $0 + $1.utf8.count }
        }
    }
}

struct Clip: Codable, Identifiable, Equatable {
    var id = UUID()
    var date = Date()
    var pinned = false
    var source: String
    var body: Payload
    var ocr = ""
    var title: String {
        switch body {
        case .text(let text):
            return String(text.prefix(240)).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        case .files(let paths):
            // A one-line title doesn't need a filesystem lookup for every path.
            let names = paths.prefix(4).map { URL(fileURLWithPath: $0, isDirectory: false).lastPathComponent }
            return names.joined(separator: "、") + (paths.count > names.count ? "…" : "")
        case .image: return ocr.isEmpty ? "图片" : String(ocr.prefix(120)).replacingOccurrences(of: "\n", with: " ")
        }
    }
    func matches(_ tokens: [Substring]) -> Bool {
        if tokens.isEmpty { return true }
        let content: String
        switch body {
        case .text(let text): content = text
        case .files(let paths): content = paths.joined(separator: " ")
        case .image: content = ocr
        }
        return tokens.allSatisfy { token in
            [source, body.kind.rawValue, content].contains { $0.localizedStandardContains(String(token)) }
        }
    }
    static func ordered(_ a: Clip, _ b: Clip) -> Bool {
        if a.pinned != b.pinned { return a.pinned }
        return a.date > b.date
    }
}

enum Retention: Int, CaseIterable {
    case day = 1, week = 7, fortnight = 14, month = 30, quarter = 90
    case halfYear = 180, year = 365, forever = 0

    static let key = "historyRetentionDays"
    init(preference: Int?) {
        // Missing is distinct from an explicit zero (keep forever).
        self = preference.flatMap(Self.init(rawValue:)) ?? .month
    }

    var label: String { self == .forever ? "永不清理" : "\(rawValue) 天" }

    func expired(in clips: [Clip], now: Date) -> [Clip] {
        guard self != .forever else { return [] }
        let cutoff = now.addingTimeInterval(-Double(rawValue) * 86_400)
        return clips.filter { !$0.pinned && $0.date <= cutoff }
    }
}

enum VaultFailure: Error { case invalid, damaged, random, size, full, keychain }

struct Vault {
    static let maxBytes = 256 * 1024 * 1024, maxItem = 32 * 1024 * 1024, maxItems = 300
    static let marker = Data("ClipShelf/key-check/v1".utf8)
    let folder: URL
    let key: SymmetricKey
    let account: String
    static func location() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true).appendingPathComponent("ClipShelf/Vault", isDirectory: true)
    }
    static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent("vault.v1").path)
    }
    static func seal(_ clear: Data, _ key: SymmetricKey, aad: Data) throws -> Data {
        guard let data = try AES.GCM.seal(clear, using: key, authenticating: aad).combined else { throw VaultFailure.invalid }
        return data
    }
    static func open(_ packed: Data, _ key: SymmetricKey, aad: Data) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: packed), using: key, authenticating: aad)
    }
    static func create(at url: URL, keys: KeyStore = .login) throws -> Vault {
        let fm = FileManager.default
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try fm.contentsOfDirectory(atPath: url.path).isEmpty else { throw VaultFailure.damaged }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        var identifier = Data(count: 32)
        let rc = identifier.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard rc == errSecSuccess else { throw VaultFailure.random }
        let key = SymmetricKey(size: .bits256)
        let account = identifier.base64EncodedString()
        let header = identifier + (try seal(marker, key, aad: identifier))
        // Fail closed. Never replace any existing key, even if a previous file was damaged.
        try keys.insert(account, key)
        guard try keys.load(account) == key else { throw VaultFailure.keychain }
        // Create exactly once. A detached or lost header must never reset an existing store.
        let path = url.appendingPathComponent("vault.v1")
        try header.write(to: path, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        return Vault(folder: url, key: key, account: account)
    }
    static func unlock(at url: URL, keys: KeyStore = .login) throws -> Vault {
        try unlock(at: url, loadKey: keys.load)
    }
    static func unlock(at url: URL, loadKey: (String) throws -> SymmetricKey) throws -> Vault {
        let header = try Data(contentsOf: url.appendingPathComponent("vault.v1"))
        guard header.count == 32 + marker.count + 28 else { throw VaultFailure.damaged }
        let identifier = Data(header.prefix(32)), account = identifier.base64EncodedString()
        let key = try loadKey(account)
        guard try open(Data(header.dropFirst(32)), key, aad: identifier) == marker else { throw VaultFailure.invalid }
        return Vault(folder: url, key: key, account: account)
    }
    private func path(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".clip") }
    private func binding(_ id: UUID) -> Data { Data(("ClipShelf/clip/v1/" + id.uuidString).utf8) }
    func write(_ clip: Clip) throws {
        guard clip.body.size <= Self.maxItem else { throw VaultFailure.size }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let encrypted = try Self.seal(encoder.encode(clip), key, aad: binding(clip.id))
        let url = path(clip.id)
        // The atomic writer and its temporary file only ever receive ciphertext.
        try encrypted.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    func delete(_ id: UUID) throws { try FileManager.default.removeItem(at: path(id)) }
    // Only drop successfully deleted ciphertext from memory. Other records can be retried.
    func deleteRecords(_ records: [Clip]) -> Set<UUID> {
        var removed = Set<UUID>()
        for record in records {
            do {
                try delete(record.id)
                removed.insert(record.id)
            } catch { continue }
        }
        return removed
    }
    func read(_ id: UUID) throws -> Clip {
        let url = path(id)
        let attr = try url.resourceValues(forKeys: [.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])
        guard attr.isRegularFile == true, attr.isSymbolicLink == false,
              (attr.fileSize ?? Int.max) < Self.maxItem + 4*1024*1024 else { throw VaultFailure.damaged }
        let data = try Self.open(Data(contentsOf: url), key, aad: binding(id))
        let clip = try PropertyListDecoder().decode(Clip.self, from: data)
        guard clip.id == id else { throw VaultFailure.damaged }
        return clip
    }
    func load() throws -> ([Clip], Int) {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        var result: [Clip] = [], failures = 0
        for url in files where url.pathExtension == "clip" {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  let clip = try? autoreleasepool(invoking: { try read(id) }) else { failures += 1; continue }
            result.append(clip)
        }
        return (result.sorted(by: Clip.ordered), failures)
    }
    static func plan(_ body: Payload, source: String, in clips: [Clip],
                     retention: Retention = .month) throws -> (Clip, [Clip]) {
        let size = body.size
        guard size <= maxItem else { throw VaultFailure.size }
        var clip = clips.first { $0.body == body } ?? Clip(source: source, body: body)
        clip.date = Date()
        clip.source = source
        var rest = clips.filter { $0.id != clip.id }.sorted(by: Clip.ordered)
        var bytes = rest.reduce(size) { $0 + $1.body.size }
        var evict: [Clip] = []
        while rest.count >= maxItems || bytes > maxBytes {
            guard retention != .forever, let old = rest.last, !old.pinned else { throw VaultFailure.full }
            bytes -= old.body.size
            evict.append(rest.removeLast())
        }
        return (clip, evict)
    }
}

// The Mac login keychain supports a locally signed build with no team entitlements.
// No synchronizable items. Tests inject an ephemeral in-memory implementation.
struct KeyStore {
    let insert: (String, SymmetricKey) throws -> Void
    let load: (String) throws -> SymmetricKey
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "local.mosky.ClipShelf.vault.v1",
         kSecAttrAccount as String: account, kSecAttrSynchronizable as String: false]
    }
    static let login = KeyStore(insert: { account, key in
        var q = query(account)
        q[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        q[kSecAttrLabel as String] = "ClipShelf · 本机历史密钥"
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw VaultFailure.keychain }
    }, load: { account in
        var q = query(account)
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, data.count == 32 else { throw VaultFailure.keychain }
        return SymmetricKey(data: data)
    })
}
