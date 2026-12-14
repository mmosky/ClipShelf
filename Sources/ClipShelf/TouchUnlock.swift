import Foundation
import CryptoKit
import Security
import LocalAuthentication

enum TouchFailure: Error { case unavailable, invalid, mismatch, cancelled }

/// No raw vault key or unprotected private key is serialized.
/// The Secure Enclave requires the enrolled fingerprints to use its private key.
struct TouchEnvelope: Codable {
    let deviceKey: Data
    let peer: Data
    let sealed: Data

    private static func binding(_ account: String, _ deviceKey: Data, _ peer: Data) -> Data {
        Data("ClipShelf/TouchID/v1/".utf8) + Data(account.utf8) + Data(SHA256.hash(data: deviceKey)) + peer
    }
    private static func wrappingKey(_ secret: SharedSecret, _ binding: Data) -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(SHA256.hash(data: binding)),
            sharedInfo: Data("ClipShelf/vault-key".utf8), outputByteCount: 32)
    }
    static func wrap(_ vault: Vault, deviceKey: Data, publicKey: P256.KeyAgreement.PublicKey) throws -> Self {
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let peer = ephemeral.publicKey.x963Representation
        let aad = binding(vault.account, deviceKey, peer)
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: publicKey)
        var raw = vault.key.withUnsafeBytes { Data($0) }
        defer { raw.resetBytes(in: raw.indices) }
        return Self(deviceKey: deviceKey, peer: peer,
                    sealed: try Vault.seal(raw, wrappingKey(shared, aad), aad: aad))
    }
    func unwrap(account: String, agreement: (P256.KeyAgreement.PublicKey) throws -> SharedSecret) throws -> SymmetricKey {
        guard peer.count == 65, sealed.count == 60, !deviceKey.isEmpty else { throw TouchFailure.invalid }
        let aad = Self.binding(account, deviceKey, peer)
        let shared = try agreement(P256.KeyAgreement.PublicKey(x963Representation: peer))
        var raw = try Vault.open(sealed, Self.wrappingKey(shared, aad), aad: aad)
        defer { raw.resetBytes(in: raw.indices) }
        guard raw.count == 32 else { throw TouchFailure.invalid }
        return SymmetricKey(data: raw)
    }
    static func path(_ folder: URL) -> URL { folder.appendingPathComponent("touch-id.v1") }
    static func exists(_ folder: URL) -> Bool { FileManager.default.fileExists(atPath: path(folder).path) }
    static func read(_ folder: URL) throws -> Self {
        let url = path(folder)
        let info = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
        guard info.isSymbolicLink == false, info.isRegularFile == true,
              (info.fileSize ?? Int.max) <= 65536 else { throw TouchFailure.invalid }
        return try PropertyListDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
    func install(in vault: Vault, verifiedKey: SymmetricKey) throws {
        guard verifiedKey == vault.key else { throw TouchFailure.mismatch }
        let file = Self.path(vault.folder)
        let encoded = try PropertyListEncoder().encode(self)
        guard encoded.count <= 65536 else { throw TouchFailure.invalid }
        try encoded.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

enum TouchUnlock {
    typealias DeviceKey = SecureEnclave.P256.KeyAgreement.PrivateKey
    static let preference = "touchIDEnrolled"

    static func supported(_ context: LAContext) -> Bool {
        SecureEnclave.isAvailable &&
        context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) &&
        context.biometryType == .touchID
    }

    private static func key(from envelope: TouchEnvelope, account: String,
                            context: LAContext) throws -> SymmetricKey {
        guard supported(context) else { throw TouchFailure.unavailable }
        context.localizedFallbackTitle = ""
        context.localizedReason = "解锁 ClipShelf 的本机剪贴板历史"
        let device = try DeviceKey(dataRepresentation: envelope.deviceKey, authenticationContext: context)
        return try envelope.unwrap(account: account) { peer in
            try device.sharedSecretFromKeyAgreement(with: peer)
        }
    }
    static func unlock(at folder: URL, context: LAContext) throws -> Vault {
        let envelope = try TouchEnvelope.read(folder)
        return try Vault.unlock(at: folder, loadKey: { account in
            try key(from: envelope, account: account, context: context)
        })
    }
    static func prepare(_ vault: Vault, context: LAContext) throws -> (TouchEnvelope, SymmetricKey) {
        guard supported(context), let acl = SecAccessControlCreateWithFlags(nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .biometryCurrentSet], nil)
        else { throw TouchFailure.unavailable }
        let device = try DeviceKey(accessControl: acl)
        let envelope = try TouchEnvelope.wrap(vault, deviceKey: device.dataRepresentation, publicKey: device.publicKey)
        // Exercise the actual persisted representation and require Touch ID before committing.
        let proven = try key(from: envelope, account: vault.account, context: context)
        guard proven == vault.key else { throw TouchFailure.mismatch }
        return (envelope, proven)
    }
}
