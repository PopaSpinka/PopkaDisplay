import CryptoKit
import Foundation

enum PDCrypto {
    static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let url = base.appendingPathComponent("PopkaDisplayHost", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }()

    static let identity: P256.KeyAgreement.PrivateKey = {
        let url = directory.appendingPathComponent("identity-p256")
        if let raw = try? Data(contentsOf: url),
           let key = try? P256.KeyAgreement.PrivateKey(rawRepresentation: raw) {
            return key
        }
        let key = P256.KeyAgreement.PrivateKey()
        try? key.rawRepresentation.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return key
    }()

    static var identityPublic: Data { identity.publicKey.x963Representation }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    static func hmac(key: Data, text: String) -> Data {
        let key = SymmetricKey(data: key)
        return Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key))
    }

    static func hkdf(ikm: Data, salt: Data, info: String, count: Int) -> Data {
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: SymmetricKey(data: salt),
            info: Data(info.utf8),
            outputByteCount: count
        )
        return key.withUnsafeBytes { Data($0) }
    }

    static func sharedSecret(privateKey: P256.KeyAgreement.PrivateKey, publicKey: Data) -> Data? {
        guard publicKey.count == 65,
              let peer = try? P256.KeyAgreement.PublicKey(x963Representation: publicKey),
              let secret = try? privateKey.sharedSecretFromKeyAgreement(with: peer) else { return nil }
        return secret.withUnsafeBytes { Data($0) }
    }

    static func sessionKeys(
        hostStatic: P256.KeyAgreement.PrivateKey,
        hostEphemeral: P256.KeyAgreement.PrivateKey,
        tabletStatic: Data,
        tabletEphemeral: Data,
        session: UInt16
    ) -> Data? {
        guard let d1 = sharedSecret(privateKey: hostEphemeral, publicKey: tabletEphemeral),
              let d2 = sharedSecret(privateKey: hostStatic, publicKey: tabletStatic) else { return nil }
        var s = PDWriter(); s.u16(session)
        let transcript = Data("PopkaDisplay p256 session v1".utf8)
            + hostStatic.publicKey.x963Representation
            + tabletStatic
            + hostEphemeral.publicKey.x963Representation
            + tabletEphemeral
            + s.data
        return hkdf(ikm: d1 + d2, salt: sha256(transcript), info: "keys", count: 64)
    }

    static func pairingMaterial(
        hostStatic: P256.KeyAgreement.PrivateKey,
        hostEphemeral: P256.KeyAgreement.PrivateKey,
        tabletStatic: Data,
        tabletEphemeral: Data
    ) -> (code: String, confirmKey: Data)? {
        guard let d1 = sharedSecret(privateKey: hostEphemeral, publicKey: tabletEphemeral),
              let d2 = sharedSecret(privateKey: hostStatic, publicKey: tabletStatic) else { return nil }
        let transcript = Data("PopkaDisplay p256 pair v1".utf8)
            + hostStatic.publicKey.x963Representation
            + tabletStatic
            + hostEphemeral.publicKey.x963Representation
            + tabletEphemeral
        let material = hkdf(ikm: d1 + d2, salt: sha256(transcript), info: "pair", count: 36)
        let number = material.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let code = String(format: "%06u", number % 1_000_000)
        return (code, material.subdata(in: 4..<36))
    }
}

/// One direction of the PopkaDisplay AES-256-GCM channel. Call from one serial queue.
final class PDAEAD {
    private let key: SymmetricKey
    private let direction: UInt32
    private var highest: UInt64 = 0
    private var seen = Set<UInt64>()

    init(key: Data, direction: UInt32) {
        self.key = SymmetricKey(data: key)
        self.direction = direction
    }

    private func nonce(_ counter: UInt64) throws -> AES.GCM.Nonce {
        var writer = PDWriter(); writer.u32(direction); writer.u64(counter)
        return try AES.GCM.Nonce(data: writer.data)
    }

    func seal(counter: UInt64, aad: Data, plaintext: Data) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce(counter), authenticating: aad)
        return box.ciphertext + box.tag
    }

    func open(counter: UInt64, aad: Data, sealed: Data) -> Data? {
        guard counter > 0, sealed.count >= 16 else { return nil }
        if counter <= highest {
            if highest - counter >= 1024 || seen.contains(counter) { return nil }
        }
        do {
            let box = try AES.GCM.SealedBox(
                nonce: nonce(counter),
                ciphertext: sealed.dropLast(16),
                tag: sealed.suffix(16)
            )
            let plaintext = try AES.GCM.open(box, using: key, authenticating: aad)
            highest = max(highest, counter)
            seen.insert(counter)
            seen = seen.filter { $0 > (highest > 1024 ? highest - 1024 : 0) }
            return plaintext
        } catch {
            return nil
        }
    }
}

final class PDPairedStore {
    static let shared = PDPairedStore()
    private struct Entry: Codable { let publicKey: Data; let name: String }
    private let lock = NSLock()
    private var entries: [Entry] = []
    private let url = PDCrypto.directory.appendingPathComponent("paired-tablets.json")

    private init() {
        if let data = try? Data(contentsOf: url),
           let values = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = values
        }
    }

    func contains(_ key: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries.contains { $0.publicKey == key }
    }

    func add(_ key: Data, name: String) {
        lock.lock()
        entries.removeAll { $0.publicKey == key }
        entries.append(Entry(publicKey: key, name: name))
        let data = try? JSONEncoder().encode(entries)
        lock.unlock()
        if let data {
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}
