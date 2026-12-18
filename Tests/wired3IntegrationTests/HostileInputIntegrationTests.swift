import XCTest
import WiredSwift
#if canImport(CryptoSwift)
import CryptoSwift
#endif
@testable import wired3Lib

/// What a peer can send before it has logged in must not stop the server nor fill its memory.
final class HostileInputIntegrationTests: SerializedIntegrationTestCase {
    func testUnknownMessageBeforeLoginDoesNotStopTheServer() throws {
        try withServer { runtime in
            for sendClientInfo in [false, true] {
                let peer = try runtime.connectClient(username: "user", password: "pw")
                if sendClientInfo { try sendClientInfoAndExpectServerInfo(socket: peer) }

                let unknown = P7Message(withName: "wired.send_ping", spec: peer.spec)
                unknown.id = "16000000"
                XCTAssertTrue(peer.write(unknown))
                let reply = try readMessage(from: peer, expectedName: "wired.error", maxReads: 8)
                XCTAssertEqual(reply.string(forField: "wired.error.string"), "wired.error.message_out_of_sequence")
                peer.disconnect()
            }
            try assertStillServing(runtime)
        }
    }

    func testOversizedMessageBeforeLoginIsRefused() throws {
        try withServer { runtime in
            let peer = try runtime.connectClient(username: "user", password: "pw")
            try sendClientInfoAndExpectServerInfo(socket: peer)

            let icon = P7Message(withName: "wired.user.set_icon", spec: peer.spec)
            icon.addParameter(field: "wired.user.icon", value: Data(repeating: 7, count: 3 * 1024 * 1024))
            _ = peer.write(icon)

            XCTAssertThrowsError(try peer.readMessage(timeout: 5, enforceDeadline: true))
            try assertStillServing(runtime)
        }
    }

    func testCompressedMessageExpandingPastTheLimitBeforeLoginIsRefused() throws {
        try withServer { runtime in
            let peer = P7Socket(hostname: "127.0.0.1", port: runtime.port, spec: P7Spec(withPath: runtime.specPath))
            peer.cipherType = .ECDH_CHACHA20_POLY1305
            peer.checksum = .HMAC_256
            peer.compression = .DEFLATE
            peer.username = "user"
            peer.password = "pw"
            try peer.connect()
            try sendClientInfoAndExpectServerInfo(socket: peer)

            // A few kilobytes on the wire, 3 MB once decompressed.
            let icon = P7Message(withName: "wired.user.set_icon", spec: peer.spec)
            icon.addParameter(field: "wired.user.icon", value: Data(count: 3 * 1024 * 1024))
            _ = peer.write(icon)

            XCTAssertThrowsError(try peer.readMessage(timeout: 5, enforceDeadline: true))
            try assertStillServing(runtime)
        }
    }

    func testLargeMessagesAreStillAcceptedAfterLogin() throws {
        try withServer { runtime in
            let client = try connectAndAuthenticate(runtime: runtime, username: "user", password: "pw").socket

            let status = P7Message(withName: "wired.user.set_status", spec: client.spec)
            status.addParameter(field: "wired.user.status", value: String(repeating: "s", count: 3 * 1024 * 1024))
            XCTAssertTrue(client.write(status))
            _ = try readMessage(from: client, expectedName: "wired.okay", maxReads: 20)
        }
    }

    /// Nickname, status and icon are kept in memory and repeated to every user.
    func testWhatAUserSaysAboutItselfIsBounded() throws {
        try withServer { runtime in
            let client = try connectAndAuthenticate(runtime: runtime, username: "user", password: "pw").socket

            for (name, field) in [("wired.user.set_nick", "wired.user.nick"), ("wired.user.set_status", "wired.user.status")] {
                let message = P7Message(withName: name, spec: client.spec)
                message.addParameter(field: field, value: String(repeating: "é", count: 5000))
                XCTAssertTrue(client.write(message))
                _ = try readMessage(from: client, expectedName: "wired.okay", maxReads: 20)
            }
            let icon = P7Message(withName: "wired.user.set_icon", spec: client.spec)
            icon.addParameter(field: "wired.user.icon", value: Data(repeating: 7, count: 300 * 1024))
            XCTAssertTrue(client.write(icon))
            _ = try readMessage(from: client, expectedName: "wired.error", maxReads: 20)

            let seen = try XCTUnwrap(App.clientsController.connectedClientsSnapshot().first { $0.user?.username == "user" })
            XCTAssertEqual(seen.nick?.count, 128)
            XCTAssertEqual(seen.status?.count, 256)
            XCTAssertLessThan(seen.icon?.count ?? 0, 300 * 1024)

            let small = P7Message(withName: "wired.user.set_icon", spec: client.spec)
            small.addParameter(field: "wired.user.icon", value: Data(repeating: 7, count: 100 * 1024))
            XCTAssertTrue(client.write(small))
            _ = try readMessage(from: client, expectedName: "wired.okay", maxReads: 20)
        }
    }

    private func assertStillServing(_ runtime: IntegrationServerRuntime) throws {
        let other = try connectAndAuthenticate(runtime: runtime, username: "user", password: "pw").socket
        XCTAssertTrue(other.write(P7Message(withName: "wired.send_ping", spec: other.spec)))
        _ = try readMessage(from: other, expectedName: "wired.ping", maxReads: 20)
        other.disconnect()
    }

    private func withServer(_ body: (IntegrationServerRuntime) throws -> Void) throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop(cleanup: true) }

        XCTAssertTrue(App.usersController.save(user: User(username: "user", password: "pw".sha256())))
        try body(runtime)
    }
}
