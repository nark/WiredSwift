import XCTest
import SocketSwift
@testable import WiredSwift

/// From P7 1.5 on, the session keys also depend on an ML-KEM-768 secret, and the server can
/// prove a post-quantum identity.
final class HybridKeyExchangeTests: XCTestCase {
    private final class Accounts: SocketPasswordDelegate {
        // SHA-256 of the empty password of "guest".
        func passwordForUsername(username: String) -> String? {
            username == "guest" ? "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" : nil
        }
        func passwordSaltForUsername(username: String) -> String? { nil }
        func isLegacyUser(username: String) -> Bool { false }
    }

    /// An identity whose post-quantum half can be absent or dishonest.
    private final class Identity: ServerIdentityProvider {
        enum PostQuantum { case none, honest, signsSomethingElse, signsWithAnotherKey }
        let classical: ServerIdentity
        let mode: PostQuantum
        let other = try! WiredMLDSA65.PrivateKey()
        init(_ classical: ServerIdentity, _ mode: PostQuantum) { self.classical = classical; self.mode = mode }

        var identityPublicKey: Data { classical.identityPublicKey }
        var strictIdentity: Bool { true }
        func signWithIdentity(data: Data) -> Data? { classical.signWithIdentity(data: data) }
        var postQuantumIdentityPublicKey: Data? { mode == .none ? nil : classical.postQuantumIdentityPublicKey }
        func signWithPostQuantumIdentity(data: Data) -> Data? {
            switch mode {
            case .none: return nil
            case .honest: return classical.signWithPostQuantumIdentity(data: data)
            case .signsSomethingElse: return classical.signWithPostQuantumIdentity(data: data + [0])
            case .signsWithAnotherKey: return try? other.signature(for: data, context: P7Socket.postQuantumIdentityContext)
            }
        }
    }

    private let accounts = Accounts()
    private var directories: [URL] = []

    override func tearDown() {
        directories.forEach { try? FileManager.default.removeItem(at: $0) }
        directories = []
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wired-pq-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        directories.append(url)
        return url
    }

    private struct Outcome {
        var clientError: Error?
        var clientHybrid: Bool?, serverHybrid: Bool?
        var echoed: String?
        var classicalFingerprint: String?
        var postQuantumFingerprint: String??
        var socketFingerprint: String?
    }

    private typealias Tamper = (_ fromClient: Bool, _ chunk: inout Data) -> Void

    /// One connection, one message each way.
    private func connect(suite: P7Socket.CipherType = .ECDH_CHACHA20_POLY1305,
                         clientVersion: String? = nil, serverVersion: String? = nil,
                         clientRequires: Bool = false, serverRequires: Bool = false,
                         identity: ServerIdentityProvider? = nil,
                         accept: ((String?) -> Bool)? = nil,
                         tamper: Tamper? = nil) throws -> Outcome {
        let clientSpec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL)), serverSpec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL))
        if let clientVersion { clientSpec.builtinProtocolVersion = clientVersion }
        if let serverVersion { serverSpec.builtinProtocolVersion = serverVersion }
        let listener = try Socket.tcpListening(port: 0, address: "127.0.0.1")
        var port = Int(try listener.port())
        let finished = expectation(description: "server side finished")
        var outcome = Outcome()
        var stopRelay = {}
        if let tamper {
            let relay = try startRelay(to: port, tamper: tamper)
            port = relay.port
            stopRelay = relay.stop
        }

        DispatchQueue.global().async { [accounts] in
            defer { finished.fulfill() }
            guard let native = try? listener.accept() else { return }
            let server = P7Socket(socket: native, spec: serverSpec)
            server.passwordProvider = accounts
            server.identityProvider = identity
            server.requiresPostQuantumKeyExchange = serverRequires
            defer { server.disconnect() }
            guard (try? server.accept(compression: .NONE, cipher: suite, checksum: .HMAC_256)) != nil else { return }
            outcome.serverHybrid = server.usesPostQuantumKeyExchange
            guard let ping = try? server.readMessage(timeout: 5, enforceDeadline: true), ping.name == "wired.send_ping" else { return }
            _ = server.write(P7Message(withName: "wired.ping", spec: serverSpec))
        }

        let client = P7Socket(hostname: "127.0.0.1", port: port, spec: clientSpec)
        client.username = "guest"
        client.password = ""
        client.cipherType = suite
        client.checksum = .HMAC_256
        client.compression = .NONE
        client.handshakeReplyTimeout = 5
        client.requiresPostQuantumKeyExchange = clientRequires
        client.serverTrustHandler = { fingerprint, _, _ in outcome.classicalFingerprint = fingerprint; return true }
        client.postQuantumTrustHandler = { fingerprint in outcome.postQuantumFingerprint = .some(fingerprint); return accept?(fingerprint) ?? true }
        do {
            try client.connect()
            outcome.clientHybrid = client.usesPostQuantumKeyExchange
            outcome.socketFingerprint = client.serverPostQuantumFingerprint
            XCTAssertTrue(client.write(P7Message(withName: "wired.send_ping", spec: clientSpec)))
            outcome.echoed = try client.readMessage(timeout: 5, enforceDeadline: true).name
        } catch {
            outcome.clientError = error
        }
        client.disconnect()
        stopRelay()
        wait(for: [finished], timeout: 45)
        listener.close()
        return outcome
    }

    /// A relay that can change what passes, as someone on the path could.
    private func startRelay(to port: Int, tamper: @escaping Tamper) throws -> (port: Int, stop: () -> Void) {
        let listener = try Socket.tcpListening(port: 0, address: "127.0.0.1")
        var sockets: [Socket] = [listener]
        let lock = NSLock()

        func pump(from source: Socket, to destination: Socket, fromClient: Bool) {
            DispatchQueue.global().async {
                var buffer = [UInt8](repeating: 0, count: 65536)
                while let count = try? source.read(&buffer, size: buffer.count), count > 0 {
                    var chunk = Data(buffer[0..<count])
                    tamper(fromClient, &chunk)
                    guard (try? destination.write(Array(chunk))) != nil else { break }
                }
                _ = shutdown(source.fileDescriptor, Int32(SHUT_RDWR))
                _ = shutdown(destination.fileDescriptor, Int32(SHUT_RDWR))
                source.close()
                destination.close()
            }
        }

        DispatchQueue.global().async {
            guard let inbound = try? listener.accept(), let outbound = try? Socket(.inet) else { return }
            guard (try? outbound.connect(port: Port(port), address: "127.0.0.1")) != nil else { return }
            lock.lock(); sockets += [inbound, outbound]; lock.unlock()
            pump(from: inbound, to: outbound, fromClient: true)
            pump(from: outbound, to: inbound, fromClient: false)
        }
        return (Int(try listener.port()), {
            lock.lock()
            sockets.forEach { _ = shutdown($0.fileDescriptor, Int32(SHUT_RDWR)); $0.close() }
            lock.unlock()
        })
    }

    // MARK: - Negotiation

    func testCurrentPeersUseTheHybridExchangeWithEverySuite() throws {
        let suites: [P7Socket.CipherType] = [.ECDH_AES256_SHA256, .ECDH_AES128_GCM, .ECDH_AES256_GCM, .ECDH_CHACHA20_POLY1305, .ECDH_XCHACHA20_POLY1305]
        for suite in suites {
            let outcome = try connect(suite: suite)

            XCTAssertNil(outcome.clientError, "\(suite)")
            XCTAssertEqual(outcome.clientHybrid, true, "\(suite)")
            XCTAssertEqual(outcome.serverHybrid, true, "\(suite)")
            XCTAssertEqual(outcome.echoed, "wired.ping", "\(suite)")
        }
    }

    func testOlderPeersAreStillServedWithoutIt() throws {
        for (client, server) in [("1.4", nil), (nil, "1.4"), ("1.3", nil), (nil, "1.3")] as [(String?, String?)] {
            let outcome = try connect(clientVersion: client, serverVersion: server)
            let label = "client \(client ?? "current"), server \(server ?? "current")"

            XCTAssertNil(outcome.clientError, label)
            XCTAssertEqual(outcome.clientHybrid, false, label)
            XCTAssertEqual(outcome.serverHybrid, false, label)
            XCTAssertEqual(outcome.echoed, "wired.ping", label)
        }
    }

    func testStrictServerRefusesAnOlderClient() throws {
        let outcome = try connect(clientVersion: "1.4", serverRequires: true)

        XCTAssertNotNil(outcome.clientError)
        XCTAssertNil(outcome.serverHybrid)
    }

    func testStrictClientRefusesAnOlderServer() throws {
        let outcome = try connect(serverVersion: "1.4", clientRequires: true)

        XCTAssertNotNil(outcome.clientError)
        XCTAssertNil(outcome.clientHybrid)
    }

    func testStrictPeersAcceptEachOther() throws {
        let outcome = try connect(clientRequires: true, serverRequires: true)

        XCTAssertNil(outcome.clientError)
        XCTAssertEqual(outcome.echoed, "wired.ping")
    }

    // MARK: - Someone on the path

    /// Making either peer believe the other is older must not give a session without the
    /// post-quantum secret: the keys depend on the versions each side announced.
    func testAnnouncingAnOlderVersionOnTheWayBreaksTheConnection() throws {
        for towardsServer in [true, false] {
            var done = false
            let outcome = try connect(tamper: { fromClient, chunk in
                guard fromClient == towardsServer, !done, let range = chunk.range(of: Data("1.5".utf8)) else { return }
                chunk.replaceSubrange(range, with: Data("1.4".utf8))
                done = true
            })

            XCTAssertTrue(done)
            XCTAssertNotNil(outcome.clientError, "towards server: \(towardsServer)")
            XCTAssertNil(outcome.echoed)
        }
    }

    func testAnUntouchedRelayChangesNothing() throws {
        let outcome = try connect(tamper: { _, _ in })

        XCTAssertNil(outcome.clientError)
        XCTAssertEqual(outcome.clientHybrid, true)
        XCTAssertEqual(outcome.echoed, "wired.ping")
    }

    /// The server's post-quantum key and the client's ciphertext are the largest things sent
    /// during the exchange: a byte changed near the end of the first large piece is in them.
    func testChangingThePostQuantumValuesOnTheWayBreaksTheConnection() throws {
        for (fromClientSide, withIdentity) in [(false, false), (false, true), (true, false)] {
            let identity = withIdentity ? try XCTUnwrap(ServerIdentity(workingDirectory: try temporaryDirectory().path)) : nil
            var done = false
            let outcome = try connect(identity: identity, tamper: { fromClient, chunk in
                guard fromClient == fromClientSide, !done, chunk.count > 1000 else { return }
                chunk[chunk.count - 100] ^= 0x01
                done = true
            })
            let label = "from client: \(fromClientSide), identity: \(withIdentity)"

            XCTAssertTrue(done, label)
            XCTAssertNotNil(outcome.clientError, label)
            XCTAssertNil(outcome.echoed, label)
        }
    }

    // MARK: - Identity

    func testServerProvesItsPostQuantumIdentity() throws {
        let directory = try temporaryDirectory()
        let identity = try XCTUnwrap(ServerIdentity(workingDirectory: directory.path))
        let expected = try XCTUnwrap(identity.postQuantumFingerprint)

        let outcome = try connect(identity: identity)

        XCTAssertNil(outcome.clientError)
        XCTAssertEqual(outcome.echoed, "wired.ping")
        XCTAssertEqual(outcome.classicalFingerprint, identity.fingerprint)
        XCTAssertEqual(outcome.postQuantumFingerprint, .some(expected))
        XCTAssertEqual(outcome.socketFingerprint, expected)
        XCTAssertNotEqual(expected, identity.fingerprint)
    }

    func testPostQuantumIdentityIsKeptBetweenRuns() throws {
        let directory = try temporaryDirectory()
        let first = try XCTUnwrap(ServerIdentity(workingDirectory: directory.path))
        let second = try XCTUnwrap(ServerIdentity(workingDirectory: directory.path))

        XCTAssertNotNil(first.postQuantumFingerprint)
        XCTAssertEqual(first.postQuantumFingerprint, second.postQuantumFingerprint)
        XCTAssertEqual(first.fingerprint, second.fingerprint)

        let attributes = try FileManager.default.attributesOfItem(atPath: first.postQuantumKeyFilePath)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((attributes[.size] as? NSNumber)?.intValue, 32)
    }

    /// A server that already has its P256 identity gets the post-quantum one beside it, and
    /// keeps the first.
    func testExistingIdentityGainsAPostQuantumKeyWithoutChanging() throws {
        let directory = try temporaryDirectory()
        let before = try XCTUnwrap(ServerIdentity(workingDirectory: directory.path))
        try FileManager.default.removeItem(atPath: before.postQuantumKeyFilePath)

        let after = try XCTUnwrap(ServerIdentity(workingDirectory: directory.path))

        XCTAssertEqual(after.fingerprint, before.fingerprint)
        XCTAssertNotNil(after.postQuantumFingerprint)
        XCTAssertNotEqual(after.postQuantumFingerprint, before.postQuantumFingerprint)
    }

    func testUnreadablePostQuantumKeyLeavesTheClassicalIdentity() throws {
        let directory = try temporaryDirectory()
        let before = try XCTUnwrap(ServerIdentity(workingDirectory: directory.path))
        try Data("not a key".utf8).write(to: URL(fileURLWithPath: before.postQuantumKeyFilePath))

        let after = try XCTUnwrap(ServerIdentity(workingDirectory: directory.path))
        XCTAssertEqual(after.fingerprint, before.fingerprint)
        XCTAssertNil(after.postQuantumFingerprint)
        XCTAssertNil(after.postQuantumIdentityPublicKey)

        let outcome = try connect(identity: after)
        XCTAssertNil(outcome.clientError)
        XCTAssertEqual(outcome.clientHybrid, true)
        XCTAssertEqual(outcome.postQuantumFingerprint, .some(nil))
    }

    func testPostQuantumIdentityThatDoesNotSignThisSessionIsRefused() throws {
        let classical = try XCTUnwrap(ServerIdentity(workingDirectory: try temporaryDirectory().path))
        for mode in [Identity.PostQuantum.signsSomethingElse, .signsWithAnotherKey] {
            let outcome = try connect(identity: Identity(classical, mode))

            XCTAssertNotNil(outcome.clientError, "\(mode)")
            XCTAssertNil(outcome.echoed, "\(mode)")
            XCTAssertNil(outcome.postQuantumFingerprint, "\(mode)")
        }
    }

    func testServerWithoutPostQuantumIdentityIsReportedAsSuch() throws {
        let classical = try XCTUnwrap(ServerIdentity(workingDirectory: try temporaryDirectory().path))
        let outcome = try connect(identity: Identity(classical, .none))

        XCTAssertNil(outcome.clientError)
        XCTAssertEqual(outcome.clientHybrid, true)
        XCTAssertEqual(outcome.classicalFingerprint, classical.fingerprint)
        XCTAssertEqual(outcome.postQuantumFingerprint, .some(nil))
    }

    func testOlderServerIsReportedWithoutPostQuantumIdentity() throws {
        let identity = try XCTUnwrap(ServerIdentity(workingDirectory: try temporaryDirectory().path))
        let outcome = try connect(serverVersion: "1.4", identity: identity)

        XCTAssertNil(outcome.clientError)
        XCTAssertEqual(outcome.classicalFingerprint, identity.fingerprint)
        XCTAssertEqual(outcome.postQuantumFingerprint, .some(nil))
        XCTAssertNil(outcome.socketFingerprint)
    }

    func testOlderClientStillChecksTheClassicalIdentity() throws {
        let identity = try XCTUnwrap(ServerIdentity(workingDirectory: try temporaryDirectory().path))
        let outcome = try connect(clientVersion: "1.4", identity: identity)

        XCTAssertNil(outcome.clientError)
        XCTAssertEqual(outcome.classicalFingerprint, identity.fingerprint)
        XCTAssertEqual(outcome.echoed, "wired.ping")
    }

    func testClientCanRefuseThePostQuantumIdentity() throws {
        let identity = try XCTUnwrap(ServerIdentity(workingDirectory: try temporaryDirectory().path))
        let outcome = try connect(identity: identity, accept: { _ in false })

        XCTAssertNotNil(outcome.clientError)
        XCTAssertNil(outcome.echoed)
    }

    /// The store behind bots, trackers and the sync daemon: a server that showed a post-quantum
    /// identity cannot later come without it, or with another.
    func testKnownServersKeepTheirPostQuantumIdentity() throws {
        let file = try temporaryDirectory().appendingPathComponent("known.json")
        let store = KnownServerIdentities(fileURL: file)

        XCTAssertEqual(store.decidePostQuantum(fingerprint: nil, host: "a.example", port: 4871), .withoutIdentity)
        XCTAssertEqual(store.decidePostQuantum(fingerprint: nil, host: "a.example", port: 4871), .withoutIdentity)
        XCTAssertEqual(store.decidePostQuantum(fingerprint: "aa", host: "a.example", port: 4871), .recorded)
        XCTAssertEqual(store.decidePostQuantum(fingerprint: "aa", host: "a.example", port: 4871), .known)
        XCTAssertEqual(store.decidePostQuantum(fingerprint: nil, host: "a.example", port: 4871), .refused)
        XCTAssertEqual(store.decidePostQuantum(fingerprint: "bb", host: "a.example", port: 4871), .refused)
        XCTAssertEqual(store.decidePostQuantum(fingerprint: "bb", host: "a.example", port: 4872), .recorded)

        // The classical identity of the same server is a separate entry.
        XCTAssertEqual(store.decide(fingerprint: "cc", host: "a.example", port: 4871), .recorded)
        XCTAssertEqual(store.decide(fingerprint: "cc", host: "a.example", port: 4871), .known)

        let reloaded = KnownServerIdentities(fileURL: file)
        XCTAssertEqual(reloaded.decidePostQuantum(fingerprint: "aa", host: "a.example", port: 4871), .known)
        XCTAssertEqual(reloaded.decidePostQuantum(fingerprint: nil, host: "a.example", port: 4871), .refused)
    }

    // MARK: - Key derivation

    func testHybridKeysDependOnBothSecretsAndOnTheBinding() throws {
        // Each ECDH() has a fresh key: compare derivations made from one same instance instead.
        let instance = ECDH()
        XCTAssertNotNil(instance.computeSecret(withPublicKey: try XCTUnwrap(ECDH().publicKeyData())))
        let classical = try XCTUnwrap(instance.derivedKeyMaterial(withSalt: Data([9]), info: Data([8]), count: 64))
        XCTAssertFalse(instance.isHybrid)

        instance.addPostQuantumSecret(Data(repeating: 1, count: 32), binding: Data([1]))
        XCTAssertTrue(instance.isHybrid)
        let hybrid = try XCTUnwrap(instance.derivedKeyMaterial(withSalt: Data([9]), info: Data([8]), count: 64))
        XCTAssertEqual(hybrid, try XCTUnwrap(instance.derivedKeyMaterial(withSalt: Data([9]), info: Data([8]), count: 64)))

        instance.addPostQuantumSecret(Data(repeating: 2, count: 32), binding: Data([1]))
        let otherSecret = try XCTUnwrap(instance.derivedKeyMaterial(withSalt: Data([9]), info: Data([8]), count: 64))
        instance.addPostQuantumSecret(Data(repeating: 1, count: 32), binding: Data([2]))
        let otherBinding = try XCTUnwrap(instance.derivedKeyMaterial(withSalt: Data([9]), info: Data([8]), count: 64))

        XCTAssertEqual(Set([classical, hybrid, otherSecret, otherBinding]).count, 4)
        // The other derivations go through the same mixing.
        let (key, iv) = try XCTUnwrap(instance.derivedKey(withSalt: Data([9]), andIVofLength: 12))
        XCTAssertEqual(key.count, 32)
        XCTAssertEqual(iv.count, 12)
    }

    func testBothPeersBuildTheSameBindingAndSignedData() {
        let binding = P7Socket.hybridBinding(kemKey: Data([1, 2]), ciphertext: Data([3]), serverKey: Data([4]), clientKey: Data([5]))
        XCTAssertEqual(binding.count, 32)
        XCTAssertEqual(binding, P7Socket.hybridBinding(kemKey: Data([1, 2]), ciphertext: Data([3]), serverKey: Data([4]), clientKey: Data([5])))
        // Moving a byte from one value to its neighbour gives another binding.
        XCTAssertNotEqual(binding, P7Socket.hybridBinding(kemKey: Data([1]), ciphertext: Data([2, 3]), serverKey: Data([4]), clientKey: Data([5])))

        let signed = P7Socket.serverKeySignedData(ecdhKey: Data([1]), kemKey: Data([2]), identityKey: Data([3]), postQuantumIdentityKey: Data())
        XCTAssertNotEqual(signed, P7Socket.serverKeySignedData(ecdhKey: Data([1]), kemKey: Data([2]), identityKey: Data(), postQuantumIdentityKey: Data([3])))
    }
}
