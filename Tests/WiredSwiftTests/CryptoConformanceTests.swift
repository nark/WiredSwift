import Crypto
import SocketSwift
import XCTest
@testable import WiredSwift

/// The classical primitives against published answers and an independent use of the same curves,
/// then whole sessions in every combination of cipher, compression and checksum a current peer
/// accepts. The post-quantum primitives are in `PostQuantumTests`.
final class CryptoConformanceTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("conformance-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    // MARK: - Published answers

    /// Test cases 2 and 14 of the GCM specification: a zero key, a zero nonce, one zero block.
    func testAESGCMMatchesThePublishedAnswers() throws {
        let answers: [(P7Socket.CipherType, String)] = [
            (.ECDH_AES128_GCM, "0388dace60b6a392f328c2b971b2fe78ab6e47d42cec13bdf53a67b21257bddf"),
            (.ECDH_AES256_GCM, "cea7403d4d606b6e074ec5d3baf39d18d0d1c8a799996bf0265b98b5d48ab919")
        ]
        for (suite, answer) in answers {
            let cipher = try Cipher(cipher: suite, keyData: Data(count: 32), iv: Data(count: 12))
            let sealed = try cipher.encrypt(data: Data(count: 16))
            XCTAssertEqual(hex(sealed), answer)
            XCTAssertEqual(try cipher.decrypt(data: sealed), Data(count: 16))
        }
    }

    /// RFC 8439, section 2.8.2.
    func testChaCha20Poly1305MatchesTheRFC() throws {
        let cipher = try Cipher(cipher: .ECDH_CHACHA20_POLY1305, keyData: Data(0x80...0x9f), iv: Data([7, 0, 0, 0]) + Data(count: 8))
        cipher.resetCounters(send: 0x4041424344454647, recv: 0x4041424344454647)
        let message = Data(("Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, "
            + "sunscreen would be it.").utf8)
        let additionalData = Data(0x50...0x53) + Data(0xc0...0xc7)
        let sealed = try cipher.encrypt(data: message, additionalData: additionalData)
        XCTAssertEqual(hex(sealed),
                       "d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d6"
                       + "3dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b36"
                       + "92ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc"
                       + "3ff4def08e4b7a9de576d26586cec64b6116"
                       + "1ae10b594f09e26a7e902ecbd0600691")
        XCTAssertEqual(try cipher.decrypt(data: sealed, additionalData: additionalData), message)
    }

    // MARK: - Formats on the wire

    /// Both peers cut the keys they receive at these lengths: X then Y, without the leading byte
    /// of the X9.63 form.
    func testPublicKeysHaveTheLengthTheProtocolExpects() throws {
        let raw = try XCTUnwrap(ECDH().publicKeyData())
        XCTAssertEqual(raw.count, 132)
        XCTAssertEqual(try P521.KeyAgreement.PublicKey(rawRepresentation: raw).x963Representation, Data([4]) + raw)

        let identity = try XCTUnwrap(ServerIdentity(workingDirectory: try temporaryDirectory().path))
        XCTAssertEqual(identity.identityPublicKey.count, 64)
    }

    func testKeyDerivationAgreesWithAnIndependentPeer() throws {
        let ours = ECDH()
        let theirs = P521.KeyAgreement.PrivateKey()
        XCTAssertNotNil(ours.computeSecret(withPublicKey: theirs.publicKey.rawRepresentation))

        let shared = try theirs.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: try XCTUnwrap(ours.publicKeyData())))
        let salt = Data("salt".utf8), info = Data("info".utf8)
        let expected = shared.hkdfDerivedSymmetricKey(using: SHA512.self, salt: salt, sharedInfo: info, outputByteCount: 96)
        XCTAssertEqual(ours.derivedKeyMaterial(withSalt: salt, info: info, count: 96), expected.withUnsafeBytes { Data($0) })
    }

    func testTheIdentitySignatureIsPlainECDSA() throws {
        let identity = try XCTUnwrap(ServerIdentity(workingDirectory: try temporaryDirectory().path))
        let message = Data("signed by the server".utf8)
        let signature = try XCTUnwrap(identity.signWithIdentity(data: message))
        XCTAssertEqual(signature.count, 64)
        let key = try P256.Signing.PublicKey(rawRepresentation: identity.identityPublicKey)
        XCTAssertTrue(key.isValidSignature(try .init(rawRepresentation: signature), for: message))
    }

    // MARK: - Whole sessions

    private final class GuestAccount: SocketPasswordDelegate {
        func passwordForUsername(username: String) -> String? { username == "guest" ? "".sha256() : nil }
        func passwordSaltForUsername(username: String) -> String? { nil }
        func isLegacyUser(username: String) -> Bool { false }
    }

    /// One server met twenty times, its keys and the client's records read again each time.
    func testEveryCombinationGivesAHybridSessionWithTheSameServer() throws {
        let folder = try temporaryDirectory()
        let listener = try Socket.tcpListening(port: 0, address: "127.0.0.1")
        defer { listener.close() }
        let port = Int(try listener.port())

        let ciphers: [P7Socket.CipherType] = [.ECDH_AES256_SHA256, .ECDH_AES128_GCM, .ECDH_AES256_GCM,
                                              .ECDH_CHACHA20_POLY1305, .ECDH_XCHACHA20_POLY1305]
        for cipher in ciphers {
            for compression in [P7Socket.Compression.NONE, .LZ4] {
                for checksum in [P7Socket.Checksum.HMAC_256, .HMAC_384] {
                    try exchange(cipher, compression, checksum, listener: listener, port: port, folder: folder)
                }
            }
        }
    }

    private func exchange(_ cipher: P7Socket.CipherType, _ compression: P7Socket.Compression, _ checksum: P7Socket.Checksum,
                          listener: Socket, port: Int, folder: URL) throws {
        let label = "\(cipher) \(compression) \(checksum)"
        let identity = try XCTUnwrap(ServerIdentity(workingDirectory: folder.path))
        let serverSpec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL))
        let clientSpec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL))
        let account = GuestAccount()

        func check(_ socket: P7Socket) {
            XCTAssertTrue(socket.usesPostQuantumKeyExchange && socket.usesDirectionalKeys, label)
            XCTAssertEqual(socket.cipherType, cipher, label)
            XCTAssertEqual(socket.compression, compression, label)
            XCTAssertEqual(socket.checksum, checksum, label)
        }

        let served = expectation(description: label)
        DispatchQueue.global().async {
            defer { served.fulfill() }
            do {
                let socket = P7Socket(socket: try listener.accept(), spec: serverSpec)
                defer { socket.disconnect() }
                socket.passwordProvider = account
                socket.identityProvider = identity
                socket.requiresPostQuantumKeyExchange = true
                socket.requiresDirectionalKeys = true
                try socket.accept(compression: compression, cipher: cipher, checksum: checksum)
                check(socket)
                for _ in 0..<3 {
                    XCTAssertEqual(try socket.readMessage(timeout: 5, enforceDeadline: true).name, "wired.send_ping", label)
                    XCTAssertTrue(socket.write(P7Message(withName: "wired.ping", spec: serverSpec)), label)
                }
            } catch { XCTFail("server, \(label): \(error)") }
        }

        let client = P7Socket(hostname: "127.0.0.1", port: port, spec: clientSpec)
        defer { client.disconnect() }
        client.username = "guest"
        client.password = ""
        client.cipherType = cipher
        client.compression = compression
        client.checksum = checksum
        client.handshakeReplyTimeout = 5
        client.requiresPostQuantumKeyExchange = true
        client.requiresDirectionalKeys = true
        let records = folder.appendingPathComponent("known.json")
        let trust = KnownServerIdentities(fileURL: records).handlers(host: "127.0.0.1", port: port)
        client.serverTrustHandler = trust.identity
        client.postQuantumTrustHandler = trust.postQuantum
        try client.connect()
        check(client)
        for _ in 0..<3 {
            XCTAssertTrue(client.write(P7Message(withName: "wired.send_ping", spec: clientSpec)), label)
            XCTAssertEqual(try client.readMessage(timeout: 5, enforceDeadline: true).name, "wired.ping", label)
        }
        wait(for: [served], timeout: 10)

        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: records)),
                       ["127.0.0.1:\(port)": identity.fingerprint,
                        "127.0.0.1:\(port)#pq": try XCTUnwrap(identity.postQuantumFingerprint)], label)
    }
}
