import XCTest
import SocketSwift
@testable import WiredSwift

/// From P7 1.4 on, each direction of a connection has its own keys.
final class DirectionalKeysTests: XCTestCase {
    private final class Accounts: SocketPasswordDelegate {
        // SHA-256 of the empty password of "guest".
        func passwordForUsername(username: String) -> String? {
            username == "guest" ? "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" : nil
        }
        func passwordSaltForUsername(username: String) -> String? { nil }
        func isLegacyUser(username: String) -> Bool { false }
    }

    private let accounts = Accounts()
    private let aead: [P7Socket.CipherType] = [.ECDH_AES128_GCM, .ECDH_AES256_GCM, .ECDH_CHACHA20_POLY1305, .ECDH_XCHACHA20_POLY1305]

    private func bytes(_ count: Int, _ seed: UInt8) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0) &+ seed }) }

    // MARK: - Cipher

    func testSameRankRecordsOfBothDirectionsDoNotShareKeystream() throws {
        for suite in aead {
            let ivLength = Cipher.IVlength(forCipher: suite)
            let toServer = (bytes(32, 1), bytes(ivLength, 2)), toClient = (bytes(32, 3), bytes(ivLength, 4))
            let client = try Cipher(cipher: suite, sendKey: toServer.0, sendIV: toServer.1, receiveKey: toClient.0, receiveIV: toClient.1)
            let server = try Cipher(cipher: suite, sendKey: toClient.0, sendIV: toClient.1, receiveKey: toServer.0, receiveIV: toServer.1)

            let plain = Data(count: 64)
            let fromClient = try client.encrypt(data: plain), fromServer = try server.encrypt(data: plain)
            XCTAssertNotEqual(fromClient.prefix(64), fromServer.prefix(64), "\(suite)")

            XCTAssertEqual(try server.decrypt(data: fromClient), plain, "\(suite)")
            XCTAssertEqual(try client.decrypt(data: fromServer), plain, "\(suite)")
        }
    }

    func testRecordIsNotAcceptedBackByItsSender() throws {
        for suite in aead {
            let ivLength = Cipher.IVlength(forCipher: suite)
            let client = try Cipher(cipher: suite, sendKey: bytes(32, 1), sendIV: bytes(ivLength, 2), receiveKey: bytes(32, 3), receiveIV: bytes(ivLength, 4))

            let record = try client.encrypt(data: Data("hello".utf8))
            XCTAssertThrowsError(try client.decrypt(data: record), "\(suite)")
        }
    }

    // MARK: - Negotiation

    private struct Outcome { var clientError: Error?; var client: Bool?; var server: Bool?; var echoed: String?; var announcedByServer: String? }

    /// One connection, one message each way; reports whether each side settled on per-direction keys.
    private func connect(suite: P7Socket.CipherType = .ECDH_CHACHA20_POLY1305,
                         clientVersion: String? = nil, serverVersion: String? = nil,
                         clientRequires: Bool = false, serverRequires: Bool = false,
                         relayReplacing: (String, String)? = nil,
                         recordingClientBytes: ((Data) -> Void)? = nil) throws -> Outcome {
        let clientSpec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL)), serverSpec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL))
        if let clientVersion { clientSpec.builtinProtocolVersion = clientVersion }
        if let serverVersion { serverSpec.builtinProtocolVersion = serverVersion }
        let listener = try Socket.tcpListening(port: 0, address: "127.0.0.1")
        var port = Int(try listener.port())
        let finished = expectation(description: "server side finished")
        var outcome = Outcome()
        var stopRelay = {}
        if let relayReplacing {
            let relay = try startRelay(to: port, replacing: relayReplacing.0, with: relayReplacing.1, record: recordingClientBytes)
            port = relay.port
            stopRelay = relay.stop
        }

        DispatchQueue.global().async { [accounts] in
            defer { finished.fulfill() }
            guard let native = try? listener.accept() else { return }
            let server = P7Socket(socket: native, spec: serverSpec)
            server.passwordProvider = accounts
            server.requiresDirectionalKeys = serverRequires
            defer { server.disconnect() }
            guard (try? server.accept(compression: .NONE, cipher: suite, checksum: .HMAC_256)) != nil else { return }
            outcome.server = server.usesDirectionalKeys
            guard let ping = try? server.readMessage(timeout: 5, enforceDeadline: true), ping.name == "wired.send_ping" else { return }
            _ = server.write(P7Message(withName: "wired.ping", spec: serverSpec))
        }

        let client = P7Socket(hostname: "127.0.0.1", port: port, spec: clientSpec)
        client.username = "guest"
        client.password = ""
        client.cipherType = suite
        client.checksum = .HMAC_256
        client.compression = .NONE
        client.requiresDirectionalKeys = clientRequires
        do {
            try client.connect()
            outcome.client = client.usesDirectionalKeys
            outcome.announcedByServer = client.remoteBuiltinProtocolVersion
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

    func testCurrentPeersUsePerDirectionKeysWithEverySuite() throws {
        for suite in aead + [.ECDH_AES256_SHA256] {
            let outcome = try connect(suite: suite)

            XCTAssertNil(outcome.clientError, "\(suite)")
            XCTAssertEqual(outcome.client, true, "\(suite)")
            XCTAssertEqual(outcome.server, true, "\(suite)")
            XCTAssertEqual(outcome.echoed, "wired.ping", "\(suite)")
        }
    }

    /// The keyed checksum, the only one that protects the historical AES-CBC suite, never matched.
    func testKeyedChecksumWorksWithTheHistoricalSuiteAndSharedKeys() throws {
        let outcome = try connect(suite: .ECDH_AES256_SHA256, clientVersion: "1.3", serverVersion: "1.3")

        XCTAssertNil(outcome.clientError)
        XCTAssertEqual(outcome.echoed, "wired.ping")
    }

    /// Up to 3.0 beta 23, a client hangs up unless the server announces the very version it has:
    /// the library of today, playing an older client, does not show it.
    func testOlderClientsAreAnsweredWithTheirOwnVersion() throws {
        XCTAssertEqual(try connect(clientVersion: "1.3").announcedByServer, "1.3")
        XCTAssertEqual(try connect(clientVersion: "1.2").announcedByServer, "1.2")

        let current = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL)?.builtinProtocolVersion)
        XCTAssertEqual(try connect(clientVersion: "1.4").announcedByServer, current)
        XCTAssertEqual(try connect().announcedByServer, current)
    }

    func testOlderClientIsStillServedWithSharedKeys() throws {
        let outcome = try connect(clientVersion: "1.3")

        XCTAssertNil(outcome.clientError)
        XCTAssertEqual(outcome.client, false)
        XCTAssertEqual(outcome.server, false)
        XCTAssertEqual(outcome.echoed, "wired.ping")
    }

    func testOlderServerIsStillReachedWithSharedKeys() throws {
        let outcome = try connect(serverVersion: "1.3")

        XCTAssertNil(outcome.clientError)
        XCTAssertEqual(outcome.client, false)
        XCTAssertEqual(outcome.server, false)
        XCTAssertEqual(outcome.echoed, "wired.ping")
    }

    func testStrictServerRefusesAnOlderClient() throws {
        let outcome = try connect(clientVersion: "1.3", serverRequires: true)

        XCTAssertNotNil(outcome.clientError)
        XCTAssertNil(outcome.server)
    }

    func testStrictClientRefusesAnOlderServer() throws {
        let outcome = try connect(serverVersion: "1.3", clientRequires: true)

        XCTAssertNotNil(outcome.clientError)
        XCTAssertNil(outcome.client)
    }

    /// A relay that changes the version the client announces, as someone on the path could.
    private func startRelay(to port: Int, replacing original: String, with replacement: String,
                            record: ((Data) -> Void)? = nil) throws -> (port: Int, stop: () -> Void) {
        let listener = try Socket.tcpListening(port: 0, address: "127.0.0.1")
        var sockets: [Socket] = [listener]
        let lock = NSLock()

        func pump(from source: Socket, to destination: Socket, rewriteFirst: Bool) {
            DispatchQueue.global().async {
                var buffer = [UInt8](repeating: 0, count: 65536), first = rewriteFirst
                while let count = try? source.read(&buffer, size: buffer.count), count > 0 {
                    var chunk = Data(buffer[0..<count])
                    // The handshake may arrive in several pieces: rewrite the first occurrence only,
                    // in whichever piece it comes.
                    if first, let range = chunk.range(of: Data(original.utf8)) {
                        chunk.replaceSubrange(range, with: Data(replacement.utf8))
                        first = false
                    }
                    if rewriteFirst { record?(chunk) }
                    guard (try? destination.write(Array(chunk))) != nil else { break }
                }
                // Closing alone does not end a read in progress on Linux: shut both ways first, so
                // that the other pump and the peers see the end.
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
            pump(from: inbound, to: outbound, rewriteFirst: true)
            pump(from: outbound, to: inbound, rewriteFirst: false)
        }
        return (Int(try listener.port()), {
            lock.lock()
            sockets.forEach { _ = shutdown($0.fileDescriptor, Int32(SHUT_RDWR)); $0.close() }
            lock.unlock()
        })
    }

    func testChangingTheNegotiationOnTheWayBreaksTheConnection() throws {
        // Through an untouched relay everything works; through one that rewrites the version
        // announced by the client, each side derives other keys and nothing is understood.
        for (replacement, works) in [("1.5", true), ("1.9", false), ("1.4", false)] {
            let outcome = try connect(relayReplacing: ("1.5", replacement))

            XCTAssertEqual(outcome.clientError == nil, works, replacement)
            XCTAssertEqual(outcome.echoed == "wired.ping", works, replacement)
        }
    }

    /// What the client sends to prove its password, as someone listening on the path reads it.
    private func observedProof(clientVersion: String) throws -> Data {
        var sent = Data()
        let lock = NSLock()
        let outcome = try connect(clientVersion: clientVersion, relayReplacing: ("\u{0}", "\u{0}"),
                                  recordingClientBytes: { chunk in lock.lock(); sent.append(chunk); lock.unlock() })
        XCTAssertNil(outcome.clientError)

        let spec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL))
        lock.lock(); var rest = sent; lock.unlock()
        while rest.count >= 4 {
            let length = Int(rest.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            guard length > 0, rest.count >= 4 + length else { break }
            let message = P7Message(withData: rest.subdata(in: rest.startIndex + 4 ..< rest.startIndex + 4 + length), spec: spec)
            if message.name == "p7.encryption.client_key" {
                return try XCTUnwrap(message.data(forField: "p7.encryption.client_password"))
            }
            rest = rest.subdata(in: rest.startIndex + 4 + length ..< rest.endIndex)
        }
        XCTFail("no proof seen on the wire")
        return Data()
    }

    /// A readable proof lets a listener try passwords against it without asking the server.
    func testPasswordProofIsNotReadableOnTheWire() throws {
        // Before 1.4 the signature travels as it is: 64 bytes for this curve.
        XCTAssertEqual(try observedProof(clientVersion: "1.3").count, 64)
        // From 1.4 on it is sealed with the keys of the exchange: the authentication tag shows it.
        XCTAssertEqual(try observedProof(clientVersion: "1.4").count, 64 + 16)
    }
}
