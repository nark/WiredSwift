import SocketSwift
import XCTest
import WiredSwift
@testable import wired3Lib

/// Clients older than P7 1.4 are served unless the administrator refuses them.
final class OlderClientsIntegrationTests: SerializedIntegrationTestCase {
    private func connect(_ runtime: IntegrationServerRuntime, version: String?) throws -> P7Socket {
        let spec = P7Spec(withPath: runtime.specPath)
        if let version { spec.builtinProtocolVersion = version }
        let socket = P7Socket(hostname: "127.0.0.1", port: runtime.port, spec: spec)
        socket.cipherType = .ECDH_CHACHA20_POLY1305
        socket.checksum = .HMAC_256
        socket.compression = .NONE
        socket.username = "guest"
        socket.password = ""
        try socket.connect()
        return socket
    }

    func testOlderClientIsServedByDefault() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop(cleanup: true) }

        let current = try connect(runtime, version: nil)
        XCTAssertTrue(current.usesDirectionalKeys)
        try sendClientInfoAndExpectServerInfo(socket: current)
        current.disconnect()

        let older = try connect(runtime, version: "1.3")
        XCTAssertFalse(older.usesDirectionalKeys)
        try sendClientInfoAndExpectServerInfo(socket: older)
        _ = try sendLoginAndExpectSuccess(socket: older, username: "guest", password: "")
        older.disconnect()
    }

    func testOlderClientIsRefusedWhenTheSettingSaysSo() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop(cleanup: true) }
        App.config["security", "allow_older_clients"] = "no"

        XCTAssertThrowsError(try connect(runtime, version: "1.3"))

        let current = try connect(runtime, version: nil)
        try sendClientInfoAndExpectServerInfo(socket: current)
        current.disconnect()
    }

    func testOlderClientNoticeIsNotRepeatedForEveryConnection() {
        let notice = OlderClientNotice(interval: 3600, capacity: 2)
        let start = Date()

        XCTAssertTrue(notice.isDue(for: "192.0.2.1", now: start))
        XCTAssertFalse(notice.isDue(for: "192.0.2.1", now: start.addingTimeInterval(60)))
        XCTAssertTrue(notice.isDue(for: "192.0.2.2", now: start.addingTimeInterval(61)))
        // Full: a third address within the hour is not remembered, and not announced.
        XCTAssertFalse(notice.isDue(for: "192.0.2.3", now: start.addingTimeInterval(62)))
        XCTAssertTrue(notice.isDue(for: "192.0.2.1", now: start.addingTimeInterval(3601)))
    }

    /// The administrator reads in the log whether each of the two settings can be turned on.
    func testTheNoticeTellsWhichSettingWouldRefuseTheClient() {
        XCTAssertNil(OlderClientNotice.Limit(directionalKeys: true, postQuantum: true))
        XCTAssertEqual(OlderClientNotice.Limit(directionalKeys: true, postQuantum: false), .postQuantum)
        XCTAssertEqual(OlderClientNotice.Limit(directionalKeys: false, postQuantum: false), .directionalKeys)

        // Two clients behind one address are both announced.
        let notice = OlderClientNotice()
        XCTAssertTrue(notice.isDue(for: "192.0.2.1", limit: .directionalKeys))
        XCTAssertTrue(notice.isDue(for: "192.0.2.1", limit: .postQuantum))
        XCTAssertFalse(notice.isDue(for: "192.0.2.1", limit: .postQuantum))
    }

    /// The log must name the visitor. On one machine both ends usually have the same address:
    /// Linux answers on the whole of 127.0.0.0/8, which tells them apart.
    func testRemoteAddressIsThatOfThePeer() throws {
        #if !os(Linux)
        try XCTSkipIf(true, "Needs a second loopback address")
        #endif
        let listener = try Socket.tcpListening(port: 0, address: "0.0.0.0")
        defer { listener.close() }
        let visitor = try Socket(.inet, type: .stream, protocol: .tcp)
        defer { visitor.close() }
        try visitor.connect(port: try listener.port(), address: "127.0.0.2")
        try visitor.write(Array("not P7 at all, so that the handshake ends".utf8))

        let socket = P7Socket(socket: try listener.accept(), spec: P7Spec(withPath: nil))
        XCTAssertEqual(socket.clientAddress(), "127.0.0.2")
        XCTAssertThrowsError(try socket.accept(compression: .NONE, cipher: .ECDH_CHACHA20_POLY1305, checksum: .HMAC_256))
        XCTAssertEqual(socket.remoteAddress, "127.0.0.1")
    }
}
