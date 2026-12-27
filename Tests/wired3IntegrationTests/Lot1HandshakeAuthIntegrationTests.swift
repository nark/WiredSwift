import XCTest
import WiredSwift
@testable import wired3Lib

final class Lot1HandshakeAuthIntegrationTests: SerializedIntegrationTestCase {
    func testHandshakeClientInfoAndGuestLoginSucceed() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop() }

        let socket = try runtime.connectClient(username: "guest", password: "")
        defer { socket.disconnect() }

        try sendClientInfoAndExpectServerInfo(socket: socket)
        let login = try sendLoginAndExpectSuccess(socket: socket, username: "guest", password: "")
        XCTAssertNotNil(login.uint32(forField: "wired.user.id"))
    }

    func testLoginBroadcastsAccountPrivilegesIncludingFileLabelPrivilegeAndIdentityFields() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop() }

        let socket = try runtime.connectClient(username: "guest", password: "")
        defer { socket.disconnect() }

        try sendClientInfoAndExpectServerInfo(socket: socket)
        _ = try sendLoginAndExpectSuccess(socket: socket, username: "guest", password: "")

        let privileges = try readMessage(from: socket, expectedName: "wired.account.privileges", maxReads: 12)
        XCTAssertEqual(privileges.string(forField: "wired.account.name"), "guest")
        XCTAssertEqual(privileges.string(forField: "wired.account.group"), "")
        XCTAssertEqual(privileges.stringList(forField: "wired.account.groups") ?? [], [])
        XCTAssertNotNil(privileges.bool(forField: "wired.account.file.set_label"))
    }

    func testConnectionWithoutRequiredEncryptionIsRejected() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop() }

        let spec = P7Spec(withPath: runtime.specPath)
        let insecure = P7Socket(hostname: "127.0.0.1", port: runtime.port, spec: spec)
        insecure.cipherType = .NONE
        insecure.checksum = .NONE
        insecure.compression = .NONE
        insecure.username = "guest"
        insecure.password = ""

        XCTAssertThrowsError(try insecure.connect())
    }

    func testLoginWithBadPasswordReturnsWiredError() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop() }

        let socket = try runtime.connectClient(username: "guest", password: "")
        defer { socket.disconnect() }

        try sendClientInfoAndExpectServerInfo(socket: socket)
        let response = try sendLoginAndExpectError(socket: socket, username: "guest", password: "wrong")
        XCTAssertEqual(response.name, "wired.error")
    }

    /// A wrong password is refused during the key exchange, before wired.send_login: it must count
    /// toward the ban of the address and be recorded, or passwords could be tried without end.
    func testWrongPasswordsInTheKeyExchangeBanTheAddressAndAreRecorded() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop() }
        runtime.ensurePrivilegedUser(username: "alice", password: "secret")

        let attempts = App.serverController.maxLoginAttempts
        for attempt in 0..<attempts {
            XCTAssertThrowsError(try runtime.connectClient(username: "alice", password: "wrong\(attempt)"))
        }
        XCTAssertTrue(waitUntilTrue { App.serverController.isRateLimited(ip: "127.0.0.1") })

        // Held back, the address learns nothing, not even that the right password is right.
        XCTAssertThrowsError(try runtime.connectClient(username: "alice", password: "secret"))

        func failures() -> [EventEntry] {
            ((try? App.eventsController.listEvents(from: nil, numberOfDays: 0, lastEventCount: 50)) ?? [])
                .filter { $0.eventCode == WiredServerEvent.userLoginFailed.rawValue }
        }
        XCTAssertTrue(waitUntilTrue { failures().count == attempts })
        XCTAssertEqual(failures().count, attempts)
        XCTAssertTrue(failures().allSatisfy { $0.login == "alice" && $0.ip == "127.0.0.1" })
    }

    func testOutOfSequenceMessageBeforeClientInfoReturnsError() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop() }

        let socket = try runtime.connectClient(username: "guest", password: "")
        defer { socket.disconnect() }

        let message = P7Message(withName: "wired.chat.get_chats", spec: socket.spec)
        XCTAssertTrue(socket.write(message))

        let response = try readMessage(from: socket, expectedName: "wired.error", maxReads: 6)
        XCTAssertEqual(response.name, "wired.error")
    }

    func testSecondLoginAttemptAfterSuccessfulLoginReturnsOutOfSequenceError() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop() }

        let socket = try runtime.connectClient(username: "guest", password: "")
        defer { socket.disconnect() }

        try sendClientInfoAndExpectServerInfo(socket: socket)
        _ = try sendLoginAndExpectSuccess(socket: socket, username: "guest", password: "")
        drainMessages(socket: socket)

        let retry = try sendLoginAndExpectError(socket: socket, username: "guest", password: "")
        XCTAssertEqual(retry.name, "wired.error")
        XCTAssertEqual(retry.string(forField: "wired.error.string"), "wired.error.message_out_of_sequence")
    }

    private func waitUntilTrue(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return condition()
    }
}
