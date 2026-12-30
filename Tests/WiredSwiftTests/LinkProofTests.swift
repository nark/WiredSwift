import XCTest
import SocketSwift
@testable import WiredSwift

final class LinkProofTests: XCTestCase {
    private final class Accounts: SocketPasswordDelegate {
        func passwordForUsername(username: String) -> String? { "secret".sha256() }
        func passwordSaltForUsername(username: String) -> String? { nil }
        func isLegacyUser(username: String) -> Bool { false }
    }

    private let accounts = Accounts()
    private var folders: [URL] = []

    override func tearDown() {
        folders.forEach { try? FileManager.default.removeItem(at: $0) }
        folders = []
    }

    private func identity() throws -> (ServerIdentity, ServerFingerprints) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wired-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        let identity = try XCTUnwrap(ServerIdentity(workingDirectory: folder.path))
        return (identity, try XCTUnwrap(ServerFingerprints(identity: identity.fingerprint, postQuantum: XCTUnwrap(identity.postQuantumFingerprint))))
    }

    func testProofIsWorthNothingElsewhere() throws {
        let (first, firstPrints) = try identity(), (second, secondPrints) = try identity()
        let session = Data(repeating: 1, count: 32)
        let statement = LinkStatement(.hello, from: firstPrints, to: secondPrints, sessionKey: session, details: ["a", "bc"])
        let proof = try XCTUnwrap(first.linkProof(for: statement))
        XCTAssertTrue(proof.proves(statement))
        XCTAssertEqual(proof.fingerprints, firstPrints)

        for other in [
            LinkStatement(.link, from: firstPrints, to: secondPrints, sessionKey: session, details: ["a", "bc"]),
            LinkStatement(.hello, from: secondPrints, to: firstPrints, sessionKey: session, details: ["a", "bc"]),
            LinkStatement(.hello, from: firstPrints, to: secondPrints, sessionKey: Data(repeating: 2, count: 32), details: ["a", "bc"]),
            LinkStatement(.hello, from: firstPrints, to: secondPrints, sessionKey: session, details: ["ab", "c"])
        ] { XCTAssertFalse(proof.proves(other)) }

        // Both signatures are needed, each by its own key.
        let forged = try XCTUnwrap(second.linkProof(for: statement))
        XCTAssertFalse(LinkProof(identityKey: proof.identityKey, postQuantumIdentityKey: proof.postQuantumIdentityKey, signature: proof.signature,
                                 postQuantumSignature: forged.postQuantumSignature).proves(statement))
        XCTAssertFalse(LinkProof(identityKey: proof.identityKey, postQuantumIdentityKey: proof.postQuantumIdentityKey, signature: forged.signature,
                                 postQuantumSignature: proof.postQuantumSignature).proves(statement))
        XCTAssertFalse(LinkProof(identityKey: Data(), postQuantumIdentityKey: Data(), signature: Data(), postQuantumSignature: Data()).proves(statement))
        // The signature of the P7 handshake cannot stand for it.
        let handshake = try XCTUnwrap(first.signWithPostQuantumIdentity(data: statement.data))
        XCTAssertFalse(LinkProof(identityKey: proof.identityKey, postQuantumIdentityKey: proof.postQuantumIdentityKey, signature: proof.signature,
                                 postQuantumSignature: handshake).proves(statement))
    }

    /// The keys two ends of a session export, and whether the client was told that its password is wrong.
    private func export(password: String = "secret", version: String? = nil) throws -> (client: [Data?], server: [Data?], rejected: Bool) {
        let spec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL)), serverSpec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL))
        if let version { spec.builtinProtocolVersion = version }
        let listener = try Socket.tcpListening(port: 0, address: "127.0.0.1")
        defer { listener.close() }
        let finished = expectation(description: "server side finished")
        var exported: [Data?] = []
        DispatchQueue.global().async { [accounts] in
            defer { finished.fulfill() }
            guard let native = try? listener.accept() else { return }
            let server = P7Socket(socket: native, spec: serverSpec)
            server.passwordProvider = accounts
            defer { server.disconnect() }
            guard (try? server.accept(compression: .NONE, cipher: .SECURE_ONLY, checksum: .HMAC_256)) != nil else { return }
            exported = [server.exportedKey(label: "a"), server.exportedKey(label: "b")]
        }
        let client = P7Socket(hostname: "127.0.0.1", port: Int(try listener.port()), spec: spec)
        client.username = "peer"
        client.password = password
        client.cipherType = .ECDH_CHACHA20_POLY1305
        client.checksum = .HMAC_256
        XCTAssertNil(client.exportedKey(label: "a"))
        try? client.connect()
        let keys = [client.exportedKey(label: "a"), client.exportedKey(label: "b")]
        let rejected = client.rejectedPassword
        client.disconnect()
        XCTAssertNil(client.exportedKey(label: "a"))
        wait(for: [finished], timeout: 40)
        return (keys, exported, rejected)
    }

    func testBothEndsExportTheSameKeyForOneSession() throws {
        let first = try export(), second = try export()
        XCTAssertEqual(first.client.compactMap { $0?.count }, [32, 32])
        XCTAssertEqual(first.client, first.server)
        XCTAssertNotEqual(first.client[0], first.client[1])
        XCTAssertNotEqual(first.client[0], second.client[0])
        XCTAssertFalse(first.rejected)
    }

    func testNothingToExportWithAnOlderPeer() throws {
        XCTAssertEqual(try export(version: "1.3").client, [nil, nil])
    }

    func testClientIsToldThatItsPasswordIsWrong() throws {
        let refused = try export(password: "wrong")
        XCTAssertTrue(refused.rejected)
        XCTAssertEqual(refused.client, [nil, nil])
    }
}
