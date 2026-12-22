//
//  ECDH.swift
//  WiredSwift
//
//  Created by Rafael Warnault on 19/04/2021.
//

import Foundation
import Crypto

/// P-521 Elliptic Curve Diffie-Hellman key agreement.
///
/// Used during the P7 key-exchange handshake.  One side generates a fresh
/// ephemeral key pair; both sides call `computeSecret` with the peer's public
/// key and then call `derivedKey` to obtain the symmetric key and IV for
/// the session `Cipher`.
open class ECDH {
    private var publicKey: P521.KeyAgreement.PublicKey?
    private var privateKey: P521.KeyAgreement.PrivateKey?
    private var sharedSecret: SharedSecret?
    /// A second shared secret, from a post-quantum key encapsulation, and what it is bound to.
    private var postQuantumSecret: Data?
    private var postQuantumBinding: Data?

    /// `true` once a post-quantum secret takes part in every key derived here.
    public var isHybrid: Bool { postQuantumSecret != nil }

    /// Makes every key derived from now on depend on `secret` as well as on the ECDH secret:
    /// whoever breaks one of the two still lacks the other. `binding` ties the keys to the
    /// public values of this exchange; both peers must build it identically.
    public func addPostQuantumSecret(_ secret: Data, binding: Data) {
        self.postQuantumSecret = secret
        self.postQuantumBinding = binding
    }

    /// HKDF-SHA-512 over the ECDH secret alone or, in a hybrid exchange, over both secrets.
    private func derive(salt: Data, info: Data, count: Int) -> SymmetricKey? {
        guard let sharedSecret else { return nil }
        guard let postQuantumSecret, let postQuantumBinding else {
            return sharedSecret.hkdfDerivedSymmetricKey(using: SHA512.self, salt: salt, sharedInfo: info, outputByteCount: count)
        }
        var material = sharedSecret.withUnsafeBytes { Data($0) }
        material.append(postQuantumSecret)
        var hybridInfo = Data("wired-p7-hybrid-p521-mlkem768".utf8)
        hybridInfo.append(0x1f)
        hybridInfo.append(postQuantumBinding)
        hybridInfo.append(0x1f)
        hybridInfo.append(info)
        let key = HKDF<SHA512>.deriveKey(inputKeyMaterial: SymmetricKey(data: material), salt: salt,
                                         info: hybridInfo, outputByteCount: count)
        material.resetBytes(in: 0..<material.count)
        return key
    }

    /// Creates a new ephemeral P-521 key pair.
    public init() {
        let privateKey = P521.KeyAgreement.PrivateKey()
        self.privateKey = privateKey
        self.publicKey  = privateKey.publicKey
    }

    /// Creates an ECDH instance that holds only the remote peer's public key.
    ///
    /// Use this when you need to represent the peer without a local private key.
    ///
    /// - Parameter data: Raw P-521 public key: X then Y, 132 bytes, without the leading byte of the X9.63 form.
    public init(withPublicKey data: Data) {
        do {
            self.publicKey  = try P521.KeyAgreement.PublicKey(rawRepresentation: data)
            self.privateKey = nil
        } catch let error {
            Logger.error("Cannot init public key: \(error)")
        }
    }

    /// Returns the raw representation of the local public key, the one sent on the wire: X then Y.
    ///
    /// - Returns: 132-byte P-521 public key (133 in the X9.63 form, which is not used), or `nil` if no key has been generated.
    public func publicKeyData() -> Data? {
        self.publicKey?.rawRepresentation
    }

    /// The hex-encoded shared secret produced by the most recent `computeSecret` call.
    ///
    /// `nil` if `computeSecret` has not yet been called successfully.
    public var secret: String? {
        guard let sharedSecret else { return nil }
        return sharedSecret.description
            .split(separator: ":")
            .last
            .map { $0.trimmingCharacters(in: CharacterSet.whitespaces) }
    }

    /// Performs the ECDH key agreement with the remote peer's public key.
    ///
    /// The resulting shared secret is stored internally and also returned as a
    /// hex string for use as the HKDF salt in subsequent key derivation.
    ///
    /// - Parameter data: The peer's raw P-521 public key (132 bytes).
    /// - Returns: Hex-encoded shared secret, or `nil` if the operation fails.
    public func computeSecret(withPublicKey data: Data) -> String? {
        guard let privateKey else {
            Logger.error("Cannot compute secret without a private key")
            return nil
        }

        do {
            let publicKey = try P521.KeyAgreement.PublicKey(rawRepresentation: data)
            self.sharedSecret = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)

            return self.secret
        } catch let error {
            Logger.error("Cannot init public key: \(error)")
        }

        return nil
    }

    /// Derives a 32-byte symmetric key from the shared secret using HKDF-SHA-512.
    ///
    /// - Parameter salt: Salt data (typically the shared secret hex string encoded as UTF-8).
    /// - Returns: Hex-encoded 32-byte key, or `nil` if no shared secret is available.
    public func derivedSymmetricKey(withSalt salt: Data) -> String? {
        guard let deviredKey = self.derive(salt: salt, info: Data(), count: 32) else { return nil }

        return deviredKey.withUnsafeBytes { body in
            Data(body).hexEncodedString()
        }
    }

    /// Derives a symmetric key and IV from the shared secret using HKDF-SHA-512.
    ///
    /// The output material is `32 + ivLength` bytes; the first 32 bytes become the
    /// cipher key and the remaining `ivLength` bytes become the nonce base / IV
    /// passed to `Cipher.init`.
    ///
    /// - Parameters:
    ///   - salt: Salt data (typically the shared-secret hex string encoded as UTF-8).
    ///   - ivLength: Required IV length for the chosen cipher suite
    ///     (use `Cipher.IVlength(forCipher:)`).
    /// - Returns: A tuple `(key, iv)` of the appropriate lengths, or `nil` if no
    ///   shared secret is available.
    public func derivedKey(withSalt salt: Data, andIVofLength ivLength: Int) -> (Data, Data)? {
        guard let deviredKey = self.derive(salt: salt, info: Data(), count: 32 + ivLength) else { return nil }

        let combined = deviredKey.withUnsafeBytes { body in
            Data(body)
        }
        return (combined.dropLast(ivLength), combined.dropFirst(32))
    }

    /// Derives `count` bytes bound to `info`, which both peers must build identically.
    public func derivedKeyMaterial(withSalt salt: Data, info: Data, count: Int) -> Data? {
        guard let material = self.derive(salt: salt, info: info, count: count) else { return nil }
        return material.withUnsafeBytes { Data($0) }
    }
}
