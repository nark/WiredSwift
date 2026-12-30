//
//  ServerIdentity.swift
//  WiredSwift
//
//  Manages the server's persistent P256 identity keypair used for TOFU
//  (Trust On First Use) client verification.
//
//  The private key is stored on disk at `<workingDir>/wired-identity.key`.
//  On each connection the server signs the ephemeral ECDH public key so
//  clients can verify they are talking to the same server across sessions.
//

import Foundation
import Crypto
import CryptoSwift

/// Server-side persistent identity key.
///
/// Usage on server:
///   1. Init once at startup: `ServerIdentity(workingDirectory: "…")`
///   2. On each connection: set as `identityProvider` on the P7Socket.
///   3. The socket will call `signWithIdentity(data:)` inside `acceptKeyExchange`.
public class ServerIdentity: ServerIdentityProvider {

    private let privateKey: P256.Signing.PrivateKey

    /// The post-quantum identity (ML-DSA-65), beside the P256 one. `nil` if its key file could
    /// not be read or written: the server then runs with the P256 identity alone.
    private let postQuantumKey: WiredMLDSA65.PrivateKey?

    /// Where the 32-byte seed of the post-quantum identity key is stored.
    public let postQuantumKeyFilePath: String

    /// SHA-256 fingerprint of the post-quantum identity public key (hex string).
    public let postQuantumFingerprint: String?

    /// Path to the key file on disk.
    public let keyFilePath: String

    /// Hex SHA-256 fingerprint of the raw (64-byte) P256 public key.
    public let fingerprint: String

    /// Whether clients that detect a key change should hard-fail.
    /// Configurable via `[security] strict_identity` in config.ini.
    public var strictIdentity: Bool

    // MARK: - ServerIdentityProvider conformance

    public var identityPublicKey: Data {
        privateKey.publicKey.rawRepresentation
    }

    public func signWithIdentity(data: Data) -> Data? {
        let signature = try! privateKey.signature(for: data)
        return signature.rawRepresentation
    }

    public var postQuantumIdentityPublicKey: Data? {
        postQuantumKey?.publicKey
    }

    public func signWithPostQuantumIdentity(data: Data) -> Data? {
        try? postQuantumKey?.signature(for: data, context: P7Socket.postQuantumIdentityContext)
    }

    /// A secret of this server alone, the same as long as its identity is: one for each purpose.
    public func secret(for purpose: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(("wired-secret:" + purpose).utf8), using: SymmetricKey(data: privateKey.rawRepresentation)))
    }

    /// Proves to a linked server, within one session, who is connecting. `nil` without a
    /// post-quantum identity: links need both.
    public func linkProof(for statement: LinkStatement) -> LinkProof? {
        guard let postQuantumKey,
              let signature = try? privateKey.signature(for: statement.data),
              let postQuantumSignature = try? postQuantumKey.signature(for: statement.data, context: LinkProof.context) else { return nil }
        return LinkProof(identityKey: identityPublicKey, postQuantumIdentityKey: postQuantumKey.publicKey,
                         signature: signature.rawRepresentation, postQuantumSignature: postQuantumSignature)
    }

    /// Loads the post-quantum identity key, or creates it on first use.
    private static func loadOrCreatePostQuantumKey(at path: String) -> WiredMLDSA65.PrivateKey? {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) {
            guard let seed = try? Data(contentsOf: url), let key = try? WiredMLDSA65.PrivateKey(seed: seed) else {
                Logger.error("ServerIdentity: failed to load post-quantum identity key from \(path)")
                return nil
            }
            return key
        }
        guard let key = try? WiredMLDSA65.PrivateKey() else {
            Logger.error("ServerIdentity: failed to generate a post-quantum identity key")
            return nil
        }
        do {
            try PrivateFile.create(key.seed, atPath: path)
        } catch {
            Logger.error("ServerIdentity: failed to write post-quantum identity key to \(path): \(error)")
            return nil
        }
        return key
    }

    // MARK: - Init

    public init?(workingDirectory: String, strictIdentity: Bool = true) {
        let keyPath = (workingDirectory as NSString).appendingPathComponent("wired-identity.key")
        self.keyFilePath = keyPath
        self.strictIdentity = strictIdentity

        if FileManager.default.fileExists(atPath: keyPath) {
            guard let rawData = try? Data(contentsOf: URL(fileURLWithPath: keyPath)),
                  let pk = try? P256.Signing.PrivateKey(rawRepresentation: rawData) else {
                Logger.error("ServerIdentity: failed to load identity key from \(keyPath)")
                return nil
            }
            privateKey = pk
        } else {
            let pk = P256.Signing.PrivateKey()
            do {
                // SECURITY: readable by its owner only, from the first instant and on every platform.
                try PrivateFile.create(pk.rawRepresentation, atPath: keyPath)
            } catch {
                Logger.error("ServerIdentity: failed to write identity key to \(keyPath): \(error)")
                return nil
            }
            privateKey = pk
        }

        fingerprint = ServerIdentity.computeFingerprint(privateKey.publicKey.rawRepresentation)

        let postQuantumPath = (workingDirectory as NSString).appendingPathComponent("wired-identity-pq.key")
        self.postQuantumKeyFilePath = postQuantumPath
        self.postQuantumKey = ServerIdentity.loadOrCreatePostQuantumKey(at: postQuantumPath)
        self.postQuantumFingerprint = self.postQuantumKey.map { ServerIdentity.computeFingerprint($0.publicKey) }
    }

    // MARK: - Public helpers

    /// Verify a signature produced by `signWithIdentity(data:)`.
    public func verify(data: Data, signature: Data) -> Bool {
        guard let sig = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else {
            return false
        }
        return privateKey.publicKey.isValidSignature(sig, for: data)
    }

    /// Human-readable fingerprint: "SHA256:xx:xx:xx:…"
    public func formattedFingerprint() -> String {
        return ServerIdentity.format(fingerprint: fingerprint)
    }

    /// Export the public key as Base64 (for manual verification / out-of-band pinning).
    public func exportPublicKeyBase64() -> String {
        return identityPublicKey.base64EncodedString()
    }

    // MARK: - Static helpers

    /// Compute fingerprint from raw public key bytes.
    public static func computeFingerprint(_ publicKeyData: Data) -> String {
        return publicKeyData.sha256().toHexString()
    }

    /// Load the raw P256 private key from a file and return its formatted fingerprint,
    /// or nil if the file doesn't exist or is not a valid key.
    /// Intended for use in GUI code that cannot import `Crypto` directly.
    public static func fingerprintFromKeyFile(at path: String) -> String? {
        guard let rawData = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let pk = try? P256.Signing.PrivateKey(rawRepresentation: rawData) else {
            return nil
        }
        let fp = computeFingerprint(pk.publicKey.rawRepresentation)
        return format(fingerprint: fp)
    }

    /// Export the public key as base64 from a key file, or nil on failure.
    public static func publicKeyBase64FromKeyFile(at path: String) -> Data? {
        guard let rawData = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let pk = try? P256.Signing.PrivateKey(rawRepresentation: rawData) else {
            return nil
        }
        return pk.publicKey.rawRepresentation.base64EncodedData()
    }

    /// Format a hex fingerprint as "SHA256:xx:xx:xx:…"
    public static func format(fingerprint: String) -> String {
        var parts: [String] = []
        var i = fingerprint.startIndex
        while i < fingerprint.endIndex {
            let end = fingerprint.index(i, offsetBy: 2, limitedBy: fingerprint.endIndex) ?? fingerprint.endIndex
            parts.append(String(fingerprint[i..<end]))
            i = end
        }
        return "SHA256:" + parts.joined(separator: ":")
    }
}
