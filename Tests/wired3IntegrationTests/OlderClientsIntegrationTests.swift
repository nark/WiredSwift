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
}
