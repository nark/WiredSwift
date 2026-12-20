import XCTest
@testable import WiredSwift
#if canImport(CryptoKit)
import CryptoKit
#endif

/// ML-KEM-768 and ML-DSA-65 against NIST's published answers, and against Apple's
/// implementation where the system has one.
final class PostQuantumTests: XCTestCase {
    private struct Vectors: Decodable {
        struct KEMKeyGen: Decodable { let tcId: Int, d: String, z: String, ek: String, dk: String }
        struct KEMEncap: Decodable { let tcId: Int, ek: String, m: String, c: String, k: String }
        struct KEMDecap: Decodable { let tcId: Int, dk: String, c: String, k: String }
        struct KEMKeyCheck: Decodable { let tcId: Int, ek: String, testPassed: Bool }
        struct DSAKeyGen: Decodable { let tcId: Int, seed: String, pk: String, sk: String }
        struct DSASigVer: Decodable { let tcId: Int, pk: String, message: String, context: String, signature: String, testPassed: Bool }
        let mlkemKeyGen: [KEMKeyGen], mlkemEncap: [KEMEncap], mlkemDecap: [KEMDecap], mlkemKeyCheck: [KEMKeyCheck]
        let mldsaKeyGen: [DSAKeyGen], mldsaSigVer: [DSASigVer]
    }

    private static let vectors: Vectors = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/pq-acvp.json")
        // swiftlint:disable:next force_try
        return try! JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }()

    private func hex(_ string: String) -> Data {
        var data = Data(capacity: string.count / 2)
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            data.append(UInt8(string[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    // MARK: - NIST known answers

    func testMLKEMKeyGenerationMatchesNIST() throws {
        XCTAssertFalse(Self.vectors.mlkemKeyGen.isEmpty)
        for vector in Self.vectors.mlkemKeyGen {
            let key = try WiredMLKEM768.PrivateKey(seed: hex(vector.d) + hex(vector.z))
            XCTAssertEqual(key.publicKey, hex(vector.ek), "tcId \(vector.tcId)")
            XCTAssertEqual(key.expandedRepresentation, hex(vector.dk), "tcId \(vector.tcId)")
        }
    }

    func testMLKEMEncapsulationMatchesNIST() throws {
        XCTAssertFalse(Self.vectors.mlkemEncap.isEmpty)
        for vector in Self.vectors.mlkemEncap {
            let result = try WiredMLKEM768.encapsulate(to: hex(vector.ek), coins: hex(vector.m))
            XCTAssertEqual(result.ciphertext, hex(vector.c), "tcId \(vector.tcId)")
            XCTAssertEqual(result.sharedSecret, hex(vector.k), "tcId \(vector.tcId)")
        }
    }

    /// Includes ciphertexts that were tampered with: the answer is then the standard's
    /// "implicit rejection" secret, not an error.
    func testMLKEMDecapsulationMatchesNIST() throws {
        XCTAssertFalse(Self.vectors.mlkemDecap.isEmpty)
        for vector in Self.vectors.mlkemDecap {
            let key = try WiredMLKEM768.PrivateKey(expandedRepresentation: hex(vector.dk), publicKey: Data())
            XCTAssertEqual(try key.decapsulate(hex(vector.c)), hex(vector.k), "tcId \(vector.tcId)")
        }
    }

    func testMLKEMPublicKeyCheckMatchesNIST() {
        XCTAssertTrue(Self.vectors.mlkemKeyCheck.contains { !$0.testPassed })
        for vector in Self.vectors.mlkemKeyCheck {
            XCTAssertEqual(WiredMLKEM768.isValidPublicKey(hex(vector.ek)), vector.testPassed, "tcId \(vector.tcId)")
        }
    }

    func testMLDSAKeyGenerationMatchesNIST() throws {
        XCTAssertFalse(Self.vectors.mldsaKeyGen.isEmpty)
        for vector in Self.vectors.mldsaKeyGen {
            let key = try WiredMLDSA65.PrivateKey(seed: hex(vector.seed))
            XCTAssertEqual(key.publicKey, hex(vector.pk), "tcId \(vector.tcId)")
            XCTAssertEqual(key.expandedRepresentation, hex(vector.sk), "tcId \(vector.tcId)")
        }
    }

    func testMLDSAVerificationMatchesNIST() {
        XCTAssertTrue(Self.vectors.mldsaSigVer.contains { $0.testPassed })
        XCTAssertTrue(Self.vectors.mldsaSigVer.contains { !$0.testPassed })
        for vector in Self.vectors.mldsaSigVer {
            let valid = WiredMLDSA65.isValidSignature(hex(vector.signature), for: hex(vector.message),
                                                      context: hex(vector.context), publicKey: hex(vector.pk))
            XCTAssertEqual(valid, vector.testPassed, "tcId \(vector.tcId)")
        }
    }

    // MARK: - Behaviour

    func testMLKEMRoundTrip() throws {
        let key = try WiredMLKEM768.PrivateKey()
        XCTAssertEqual(key.publicKey.count, 1184)
        let sent = try WiredMLKEM768.encapsulate(to: key.publicKey)
        XCTAssertEqual(sent.ciphertext.count, 1088)
        XCTAssertEqual(sent.sharedSecret.count, 32)
        XCTAssertEqual(try key.decapsulate(sent.ciphertext), sent.sharedSecret)

        // A stored key is its seed.
        XCTAssertEqual(key.seedRepresentation.count, 64)
        let restored = try WiredMLKEM768.PrivateKey(seed: key.seedRepresentation)
        XCTAssertEqual(restored.publicKey, key.publicKey)
        XCTAssertEqual(try restored.decapsulate(sent.ciphertext), sent.sharedSecret)

        let again = try WiredMLKEM768.encapsulate(to: key.publicKey)
        XCTAssertNotEqual(again.sharedSecret, sent.sharedSecret)
        XCTAssertNotEqual(try WiredMLKEM768.PrivateKey().publicKey, key.publicKey)
    }

    func testMLKEMTamperedCiphertextGivesAnotherSecret() throws {
        let key = try WiredMLKEM768.PrivateKey()
        let sent = try WiredMLKEM768.encapsulate(to: key.publicKey)
        var tampered = sent.ciphertext
        tampered[10] ^= 0x01
        XCTAssertNotEqual(try key.decapsulate(tampered), sent.sharedSecret)
        XCTAssertNotEqual(try WiredMLKEM768.PrivateKey().decapsulate(sent.ciphertext), sent.sharedSecret)
    }

    func testMLKEMRejectsMalformedInput() throws {
        let key = try WiredMLKEM768.PrivateKey()
        XCTAssertThrowsError(try WiredMLKEM768.encapsulate(to: key.publicKey.dropLast()))
        XCTAssertThrowsError(try WiredMLKEM768.encapsulate(to: Data(repeating: 0xff, count: 1184)))
        XCTAssertThrowsError(try WiredMLKEM768.encapsulate(to: Data()))
        XCTAssertThrowsError(try key.decapsulate(Data(count: 1087)))
        XCTAssertThrowsError(try key.decapsulate(Data()))
        XCTAssertThrowsError(try WiredMLKEM768.PrivateKey(seed: Data(count: 63)))
    }

    func testMLDSARoundTrip() throws {
        let key = try WiredMLDSA65.PrivateKey()
        XCTAssertEqual(key.publicKey.count, 1952)
        let message = Data("the server's session key".utf8), context = Data("wired".utf8)
        let signature = try key.signature(for: message, context: context)
        XCTAssertEqual(signature.count, 3309)
        XCTAssertTrue(WiredMLDSA65.isValidSignature(signature, for: message, context: context, publicKey: key.publicKey))

        XCTAssertFalse(WiredMLDSA65.isValidSignature(signature, for: message + [0], context: context, publicKey: key.publicKey))
        XCTAssertFalse(WiredMLDSA65.isValidSignature(signature, for: message, context: Data("other".utf8), publicKey: key.publicKey))
        XCTAssertFalse(WiredMLDSA65.isValidSignature(signature, for: message, publicKey: key.publicKey))
        XCTAssertFalse(WiredMLDSA65.isValidSignature(signature, for: message, context: context, publicKey: try WiredMLDSA65.PrivateKey().publicKey))
        var tampered = signature
        tampered[100] ^= 0x01
        XCTAssertFalse(WiredMLDSA65.isValidSignature(tampered, for: message, context: context, publicKey: key.publicKey))
        XCTAssertFalse(WiredMLDSA65.isValidSignature(signature.dropLast(), for: message, context: context, publicKey: key.publicKey))
        XCTAssertFalse(WiredMLDSA65.isValidSignature(Data(), for: message, context: context, publicKey: key.publicKey))
    }

    func testMLDSAEmptyMessageAndStoredSeed() throws {
        let key = try WiredMLDSA65.PrivateKey()
        let signature = try key.signature(for: Data())
        XCTAssertTrue(WiredMLDSA65.isValidSignature(signature, for: Data(), publicKey: key.publicKey))

        let restored = try WiredMLDSA65.PrivateKey(seed: key.seed)
        XCTAssertEqual(restored.publicKey, key.publicKey)
        XCTAssertTrue(WiredMLDSA65.isValidSignature(try restored.signature(for: Data([1])), for: Data([1]), publicKey: key.publicKey))
        XCTAssertThrowsError(try key.signature(for: Data(), context: Data(count: 256)))
        XCTAssertThrowsError(try WiredMLDSA65.PrivateKey(seed: Data(count: 31)))
    }

    /// The server signs and decapsulates on its own threads, whose stacks are smaller than
    /// the main one.
    func testWorksOnASecondaryThread() throws {
        let done = expectation(description: "secondary thread")
        var failure: String?
        let thread = Thread {
            do {
                for _ in 0..<20 {
                    let kem = try WiredMLKEM768.PrivateKey()
                    let sent = try WiredMLKEM768.encapsulate(to: kem.publicKey)
                    if try kem.decapsulate(sent.ciphertext) != sent.sharedSecret { failure = "KEM mismatch" }
                    let dsa = try WiredMLDSA65.PrivateKey()
                    let signature = try dsa.signature(for: sent.ciphertext)
                    if !WiredMLDSA65.isValidSignature(signature, for: sent.ciphertext, publicKey: dsa.publicKey) { failure = "signature refused" }
                }
            } catch { failure = "\(error)" }
            done.fulfill()
        }
        thread.stackSize = 512 * 1024
        thread.start()
        wait(for: [done], timeout: 60)
        XCTAssertNil(failure)
    }

    func testManyKeysInParallel() {
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            guard let key = try? WiredMLKEM768.PrivateKey(),
                  let sent = try? WiredMLKEM768.encapsulate(to: key.publicKey),
                  let received = try? key.decapsulate(sent.ciphertext) else { return XCTFail("KEM failed") }
            XCTAssertEqual(received, sent.sharedSecret)
        }
    }

    // MARK: - Against Apple's implementation

    #if canImport(CryptoKit)
    func testMLKEMInteroperatesWithCryptoKit() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { throw XCTSkip("CryptoKit has no ML-KEM on this system") }

        // Ours decapsulates what CryptoKit encapsulated.
        let ours = try WiredMLKEM768.PrivateKey()
        let theirSide = try CryptoKit.MLKEM768.PublicKey(rawRepresentation: ours.publicKey).encapsulate()
        XCTAssertEqual(try ours.decapsulate(theirSide.encapsulated), theirSide.sharedSecret.withUnsafeBytes { Data($0) })

        // CryptoKit decapsulates what ours encapsulated.
        let theirs = try CryptoKit.MLKEM768.PrivateKey()
        let ourSide = try WiredMLKEM768.encapsulate(to: theirs.publicKey.rawRepresentation)
        XCTAssertEqual(try theirs.decapsulate(ourSide.ciphertext).withUnsafeBytes { Data($0) }, ourSide.sharedSecret)

        // The same seed gives the same key pair.
        let seeded = try WiredMLKEM768.PrivateKey(seed: theirs.seedRepresentation)
        XCTAssertEqual(seeded.publicKey, theirs.publicKey.rawRepresentation)
    }

    func testMLDSAInteroperatesWithCryptoKit() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { throw XCTSkip("CryptoKit has no ML-DSA on this system") }
        let message = Data("signed by one, checked by the other".utf8), context = Data("wired-test".utf8)

        let ours = try WiredMLDSA65.PrivateKey()
        let theirView = try CryptoKit.MLDSA65.PublicKey(rawRepresentation: ours.publicKey)
        XCTAssertTrue(theirView.isValidSignature(try ours.signature(for: message, context: context), for: message, context: context))
        XCTAssertTrue(theirView.isValidSignature(try ours.signature(for: message), for: message))
        XCTAssertFalse(theirView.isValidSignature(try ours.signature(for: message), for: message, context: context))

        let theirs = try CryptoKit.MLDSA65.PrivateKey()
        let publicKey = theirs.publicKey.rawRepresentation
        XCTAssertTrue(WiredMLDSA65.isValidSignature(try theirs.signature(for: message, context: context), for: message, context: context, publicKey: publicKey))
        XCTAssertTrue(WiredMLDSA65.isValidSignature(try theirs.signature(for: message), for: message, publicKey: publicKey))

        XCTAssertEqual(try WiredMLDSA65.PrivateKey(seed: theirs.seedRepresentation).publicKey, publicKey)
    }
    #endif
}
