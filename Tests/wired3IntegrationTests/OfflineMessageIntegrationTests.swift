import XCTest
import GRDB
import WiredSwift
@testable import wired3Lib

/// An offline message must reach a session able to display it, or stay on the server.
final class OfflineMessageIntegrationTests: SerializedIntegrationTestCase {
    private let firstKey = Data(repeating: 1, count: 32)
    private let secondKey = Data(repeating: 2, count: 32)

    func testMessageWaitsForASessionThatDisplaysMessages() throws {
        try withServer { runtime, alice in
            // Same account, but no registered key: a transfer or sync connection.
            let background = try connect(runtime, "bob")
            defer { background.disconnect() }
            try send("hello", from: alice)
            XCTAssertEqual(pendingCount(), 1)

            let otherBackground = try connect(runtime, "bob")
            defer { otherBackground.disconnect() }
            XCTAssertEqual(pendingCount(), 1)

            let bob = try connect(runtime, "bob")
            defer { bob.disconnect() }
            try register(firstKey, on: bob)
            try assertReceives("hello", on: bob)
            XCTAssertTrue(waitForPendingCount(0))
        }
    }

    func testMessageIsDeliveredAtOnceWhenRecipientIsConnected() throws {
        try withServer { runtime, alice in
            let background = try connect(runtime, "bob")
            defer { background.disconnect() }
            let bob = try connect(runtime, "bob")
            defer { bob.disconnect() }
            try register(firstKey, on: bob)

            try send("hello", from: alice)
            try assertReceives("hello", on: bob)
            XCTAssertTrue(waitForPendingCount(0))
        }
    }

    func testMessageWaitsForTheDeviceItWasEncryptedFor() throws {
        try withServer { runtime, alice in
            try send("for first device", from: alice)

            let second = try connect(runtime, "bob")
            defer { second.disconnect() }
            try register(secondKey, on: second)
            try send("for second device", from: alice)
            try assertReceives("for second device", on: second)
            XCTAssertTrue(waitForPendingCount(1))

            let first = try connect(runtime, "bob")
            defer { first.disconnect() }
            try register(firstKey, on: first)
            try assertReceives("for first device", on: first)
            XCTAssertTrue(waitForPendingCount(0))
        }
    }

    func testQueueOfAnAbandonedDeviceDoesNotBlockTheAccount() throws {
        try withServer { _, _ in
            let insert = { (key: Data) in
                try App.databaseController.dbQueue.write { db in
                    var message = OfflineMessage(senderLogin: "alice", recipientLogin: "bob", body: "x",
                                                 sentAt: Date(), isEncrypted: true, recipientKey: key)
                    try message.insert(db)
                }
            }
            for _ in 0..<100 { try insert(firstKey) }
            XCTAssertThrowsError(try insert(firstKey))
            XCTAssertNoThrow(try insert(secondKey))
        }
    }

    func testOversizedMessageIsRejected() throws {
        try withServer { _, alice in
            let body = String(repeating: "x", count: ServerController.maxOfflineMessageBytes + 1)
            try send(body, from: alice, expecting: "wired.error")
            XCTAssertEqual(pendingCount(), 0)
        }
    }

    func testBackgroundSessionDoesNotMakeItsUserPresent() throws {
        try withServer { runtime, _ in
            let background = try connect(runtime, "bob")
            XCTAssertFalse(App.clientsController.presentLogins().contains("bob"))

            let bob = try connect(runtime, "bob")
            defer { bob.disconnect() }
            try register(firstKey, on: bob)
            XCTAssertTrue(App.clientsController.presentLogins().contains("bob"))

            background.disconnect()
            XCTAssertTrue(App.clientsController.presentLogins().contains("bob"))
        }
    }

    // MARK: - Helpers

    /// Starts a server where "bob" registered `firstKey` and left, and "alice" is connected.
    private func withServer(_ body: (IntegrationServerRuntime, P7Socket) throws -> Void) throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop(cleanup: true) }
        runtime.ensurePrivilegedUser(username: "alice", password: "secret")
        runtime.ensurePrivilegedUser(username: "bob", password: "secret")

        let bob = try connect(runtime, "bob")
        try register(firstKey, on: bob)
        bob.disconnect()
        let deadline = Date().addingTimeInterval(5)
        while App.clientsController.presentLogins().contains("bob"), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }

        let alice = try connect(runtime, "alice")
        defer { alice.disconnect() }
        try body(runtime, alice)
    }

    private func connect(_ runtime: IntegrationServerRuntime, _ username: String) throws -> P7Socket {
        try connectAndAuthenticate(runtime: runtime, username: username, password: "secret").socket
    }

    private func register(_ key: Data, on socket: P7Socket) throws {
        let message = P7Message(withName: "wired.user.set_public_key", spec: socket.spec)
        message.addParameter(field: "wired.user.public_key", value: key)
        XCTAssertTrue(socket.write(message))
        try readMessage(from: socket, expectedName: "wired.okay", maxReads: 20)
    }

    private func send(_ body: String, from socket: P7Socket, expecting reply: String = "wired.okay") throws {
        let message = P7Message(withName: "wired.message.send_offline_message", spec: socket.spec)
        message.addParameter(field: "wired.message.offline.recipient_login", value: "bob")
        message.addParameter(field: "wired.message.message", value: body)
        message.addParameter(field: "wired.message.offline.encrypted", value: true)
        XCTAssertTrue(socket.write(message))
        try readMessage(from: socket, expectedName: reply, maxReads: 20)
    }

    private func assertReceives(_ body: String, on socket: P7Socket, line: UInt = #line) throws {
        let message = try readMessage(from: socket, expectedName: "wired.message.offline_message", maxReads: 20)
        XCTAssertEqual(message.string(forField: "wired.message.message"), body, line: line)
        XCTAssertEqual(message.bool(forField: "wired.message.offline.encrypted"), true, line: line)
    }

    private func pendingCount() -> Int? {
        try? App.databaseController.dbQueue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM offline_messages") }
    }

    private func waitForPendingCount(_ count: Int) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while pendingCount() != count, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        return pendingCount() == count
    }
}
