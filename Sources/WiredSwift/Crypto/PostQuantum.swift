//
//  PostQuantum.swift
//  WiredSwift
//
//  ML-KEM-768 (FIPS 203) and ML-DSA-65 (FIPS 204), over the vendored C in CWiredPQ.
//  The same code runs on every platform Wired supports. The names carry a prefix because
//  CryptoKit has its own `MLKEM768` and `MLDSA65` on recent systems only.
//

import Foundation
import CWiredPQ

public enum PostQuantumError: Error, Equatable {
    case invalidKey
    case invalidCiphertext
    case operationFailed(Int32)
}

private func withBytes<R>(_ data: Data, _ body: (UnsafePointer<UInt8>) -> R) -> R {
    data.withUnsafeBytes { body($0.bindMemory(to: UInt8.self).baseAddress!) }
}

/// Overwrites the bytes of a secret before it is released.
private func wipe(_ data: inout Data) {
    data.resetBytes(in: 0..<data.count)
}

/// Key encapsulation: the holder of a private key publishes its public key; anyone can use
/// that to produce a ciphertext and a shared secret only the holder can recover.
public enum WiredMLKEM768 {
    public static let publicKeySize = Int(WIRED_MLKEM768_PUBLICKEYBYTES)
    public static let ciphertextSize = Int(WIRED_MLKEM768_CIPHERTEXTBYTES)
    public static let sharedSecretSize = Int(WIRED_MLKEM768_SHAREDSECRETBYTES)
    static let privateKeySize = Int(WIRED_MLKEM768_SECRETKEYBYTES)

    public final class PrivateKey {
        public let publicKey: Data
        private var secret: Data
        private var seed: Data

        /// The 64 bytes the key pair is derived from: what a long-lived key is stored as.
        /// Empty for a key built from its expanded form.
        public var seedRepresentation: Data { seed }

        /// A fresh key pair.
        public convenience init() throws {
            var seed = Data(count: Int(WIRED_MLKEM768_KEYPAIRCOINBYTES))
            let status = seed.withUnsafeMutableBytes { wired_pq_randombytes($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
            guard status == 0 else { throw PostQuantumError.operationFailed(status) }
            defer { wipe(&seed) }
            try self.init(seed: seed)
        }

        /// A key pair from its 64 bytes of randomness: for stored keys and known-answer tests.
        public init(seed: Data) throws {
            guard seed.count == Int(WIRED_MLKEM768_KEYPAIRCOINBYTES) else { throw PostQuantumError.invalidKey }
            var pk = Data(count: WiredMLKEM768.publicKeySize), sk = Data(count: WiredMLKEM768.privateKeySize)
            let status = pk.withUnsafeMutableBytes { pkp in
                sk.withUnsafeMutableBytes { skp in
                    withBytes(seed) { wired_mlkem768_keypair_derand(pkp.bindMemory(to: UInt8.self).baseAddress, skp.bindMemory(to: UInt8.self).baseAddress, $0) }
                }
            }
            guard status == 0 else { throw PostQuantumError.operationFailed(status) }
            self.publicKey = pk
            self.secret = sk
            self.seed = Data(seed)
        }

        /// From the expanded private key: for known-answer tests only.
        init(expandedRepresentation: Data, publicKey: Data) throws {
            guard expandedRepresentation.count == WiredMLKEM768.privateKeySize else { throw PostQuantumError.invalidKey }
            self.publicKey = publicKey
            self.secret = expandedRepresentation
            self.seed = Data()
        }

        deinit { wipe(&secret); wipe(&seed) }

        /// The shared secret a peer put into `ciphertext`. A ciphertext made for another key
        /// gives an unrelated secret rather than an error, as the standard requires.
        public func decapsulate(_ ciphertext: Data) throws -> Data {
            guard ciphertext.count == WiredMLKEM768.ciphertextSize else { throw PostQuantumError.invalidCiphertext }
            var shared = Data(count: WiredMLKEM768.sharedSecretSize)
            let status = shared.withUnsafeMutableBytes { ssp in
                withBytes(ciphertext) { ctp in
                    withBytes(secret) { skp in wired_mlkem768_dec(ssp.bindMemory(to: UInt8.self).baseAddress, ctp, skp) }
                }
            }
            guard status == 0 else { throw PostQuantumError.operationFailed(status) }
            return shared
        }

        /// The expanded private key, for known-answer tests.
        var expandedRepresentation: Data { secret }
    }

    /// Checks a public key received from a peer.
    public static func isValidPublicKey(_ publicKey: Data) -> Bool {
        guard publicKey.count == publicKeySize else { return false }
        return withBytes(publicKey) { wired_mlkem768_check_pk($0) } == 0
    }

    /// A fresh shared secret and the ciphertext that carries it to the holder of `publicKey`.
    public static func encapsulate(to publicKey: Data) throws -> (ciphertext: Data, sharedSecret: Data) {
        try encapsulate(to: publicKey, coins: nil)
    }

    /// With fixed randomness: for known-answer tests only.
    static func encapsulate(to publicKey: Data, coins: Data?) throws -> (ciphertext: Data, sharedSecret: Data) {
        guard isValidPublicKey(publicKey) else { throw PostQuantumError.invalidKey }
        if let coins, coins.count != Int(WIRED_MLKEM768_ENCCOINBYTES) { throw PostQuantumError.invalidKey }
        var ciphertext = Data(count: ciphertextSize), shared = Data(count: sharedSecretSize)
        let status = ciphertext.withUnsafeMutableBytes { ctp in
            shared.withUnsafeMutableBytes { ssp in
                withBytes(publicKey) { pkp -> Int32 in
                    let ct = ctp.bindMemory(to: UInt8.self).baseAddress, ss = ssp.bindMemory(to: UInt8.self).baseAddress
                    if let coins { return withBytes(coins) { wired_mlkem768_enc_derand(ct, ss, pkp, $0) } }
                    return wired_mlkem768_enc(ct, ss, pkp)
                }
            }
        }
        guard status == 0 else { throw PostQuantumError.operationFailed(status) }
        return (ciphertext, shared)
    }
}

/// Signatures.
public enum WiredMLDSA65 {
    public static let publicKeySize = Int(WIRED_MLDSA65_PUBLICKEYBYTES)
    public static let signatureSize = Int(WIRED_MLDSA65_SIGNATUREBYTES)
    public static let seedSize = Int(WIRED_MLDSA65_SEEDBYTES)
    static let privateKeySize = Int(WIRED_MLDSA65_SECRETKEYBYTES)

    public final class PrivateKey {
        public let publicKey: Data
        /// The 32 bytes the key pair is derived from: what is stored.
        public let seed: Data
        private var secret: Data

        public convenience init() throws {
            var seed = Data(count: WiredMLDSA65.seedSize)
            let status = seed.withUnsafeMutableBytes { wired_pq_randombytes($0.bindMemory(to: UInt8.self).baseAddress, WiredMLDSA65.seedSize) }
            guard status == 0 else { throw PostQuantumError.operationFailed(status) }
            try self.init(seed: seed)
        }

        public init(seed: Data) throws {
            guard seed.count == WiredMLDSA65.seedSize else { throw PostQuantumError.invalidKey }
            var pk = Data(count: WiredMLDSA65.publicKeySize), sk = Data(count: WiredMLDSA65.privateKeySize)
            let status = pk.withUnsafeMutableBytes { pkp in
                sk.withUnsafeMutableBytes { skp in
                    withBytes(seed) { wired_mldsa65_keypair_derand(pkp.bindMemory(to: UInt8.self).baseAddress, skp.bindMemory(to: UInt8.self).baseAddress, $0) }
                }
            }
            guard status == 0 else { throw PostQuantumError.operationFailed(status) }
            self.publicKey = pk
            self.secret = sk
            self.seed = seed
        }

        deinit { wipe(&secret) }

        /// Signs `message`. `context` separates the uses of one key (at most 255 bytes).
        public func signature(for message: Data, context: Data = Data()) throws -> Data {
            guard context.count <= 255 else { throw PostQuantumError.invalidKey }
            var signature = Data(count: WiredMLDSA65.signatureSize)
            let status = signature.withUnsafeMutableBytes { sigp -> Int32 in
                let sig = sigp.bindMemory(to: UInt8.self).baseAddress
                return secret.withUnsafeBytes { skp in
                    message.withUnsafeBytes { mp in
                        context.withUnsafeBytes { cp in
                            wired_mldsa65_sign(sig, mp.bindMemory(to: UInt8.self).baseAddress, message.count,
                                               cp.bindMemory(to: UInt8.self).baseAddress, context.count,
                                               skp.bindMemory(to: UInt8.self).baseAddress)
                        }
                    }
                }
            }
            guard status == 0 else { throw PostQuantumError.operationFailed(status) }
            return signature
        }

        var expandedRepresentation: Data { secret }
    }

    public static func isValidSignature(_ signature: Data, for message: Data, context: Data = Data(), publicKey: Data) -> Bool {
        guard signature.count == signatureSize, publicKey.count == publicKeySize, context.count <= 255 else { return false }
        return signature.withUnsafeBytes { sigp in
            publicKey.withUnsafeBytes { pkp in
                message.withUnsafeBytes { mp in
                    context.withUnsafeBytes { cp in
                        wired_mldsa65_verify(sigp.bindMemory(to: UInt8.self).baseAddress,
                                             mp.bindMemory(to: UInt8.self).baseAddress, message.count,
                                             cp.bindMemory(to: UInt8.self).baseAddress, context.count,
                                             pkp.bindMemory(to: UInt8.self).baseAddress)
                    }
                }
            }
        } == 0
    }
}
