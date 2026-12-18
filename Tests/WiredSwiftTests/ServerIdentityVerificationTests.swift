import XCTest
import SocketSwift
@testable import WiredSwift

/// A client that checks server identities must not be fooled by a peer that only knows the
/// public identity key of the server it knows.
final class ServerIdentityVerificationTests: XCTestCase {
    private final class Accounts: SocketPasswordDelegate {
        // SHA-256 of the empty password of "guest".
        func passwordForUsername(username: String) -> String? {
            username == "guest" ? "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" : nil
        }
        func passwordSaltForUsername(username: String) -> String? { nil }
        func isLegacyUser(username: String) -> Bool { false }
    }

    /// Presents `publicKey` as its identity and signs with whatever `signer` it really holds.
    private final class Impostor: ServerIdentityProvider {
        let identityPublicKey: Data
        let strictIdentity = true
        let signer: ServerIdentity?
        init(presenting publicKey: Data, signer: ServerIdentity?) { identityPublicKey = publicKey; self.signer = signer }
        func signWithIdentity(data: Data) -> Data? { signer?.signWithIdentity(data: data) }
    }

    private let accounts = Accounts()

    private func makeIdentity() throws -> ServerIdentity {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wired-identity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return try XCTUnwrap(ServerIdentity(workingDirectory: directory.path))
    }

    /// Connects a client to a server using `provider`; returns the fingerprints the client was asked to trust.
    private func connect(to provider: ServerIdentityProvider?, trusting: Bool = true) throws -> (error: Error?, seen: [String]) {
        let spec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL))
        let listener = try Socket.tcpListening(port: 0, address: "127.0.0.1")
        let port = Int(try listener.port())
        let finished = expectation(description: "server side finished")

        DispatchQueue.global().async { [accounts] in
            defer { finished.fulfill() }
            guard let native = try? listener.accept() else { return }
            let server = P7Socket(socket: native, spec: P7Spec(withUrl: TestResources.specURL)!)
            server.passwordProvider = accounts
            server.identityProvider = provider
            try? server.accept(compression: .NONE, cipher: .ECDH_CHACHA20_POLY1305, checksum: .HMAC_256)
            server.disconnect()
        }

        var seen: [String] = []
        let client = P7Socket(hostname: "127.0.0.1", port: port, spec: spec)
        client.username = "guest"
        client.password = ""
        client.cipherType = .ECDH_CHACHA20_POLY1305
        client.checksum = .HMAC_256
        client.compression = .NONE
        client.serverTrustHandler = { fingerprint, _, _ in seen.append(fingerprint); return trusting }

        var failure: Error?
        do { try client.connect() } catch { failure = error }
        client.disconnect()
        wait(for: [finished], timeout: 10)
        listener.close()
        return (failure, seen)
    }

    func testServerProvingItsIdentityIsAccepted() throws {
        let identity = try makeIdentity()

        let result = try connect(to: identity)

        XCTAssertNil(result.error)
        XCTAssertEqual(result.seen, [identity.fingerprint])
    }

    func testKnownIdentityWithoutSignatureIsRefused() throws {
        let known = try makeIdentity()

        let result = try connect(to: Impostor(presenting: known.identityPublicKey, signer: nil))

        XCTAssertNotNil(result.error)
        XCTAssertEqual(result.seen, [], "the client must not even be asked to trust an unproven identity")
    }

    func testKnownIdentitySignedWithAnotherKeyIsRefused() throws {
        let known = try makeIdentity(), other = try makeIdentity()

        let result = try connect(to: Impostor(presenting: known.identityPublicKey, signer: other))

        XCTAssertNotNil(result.error)
        XCTAssertEqual(result.seen, [])
    }

    func testServerWithoutIdentityIsReportedToTheClient() throws {
        let accepted = try connect(to: nil, trusting: true)
        XCTAssertNil(accepted.error)
        XCTAssertEqual(accepted.seen, [""])

        let refused = try connect(to: nil, trusting: false)
        XCTAssertNotNil(refused.error)
        XCTAssertEqual(refused.seen, [""])
    }
}
