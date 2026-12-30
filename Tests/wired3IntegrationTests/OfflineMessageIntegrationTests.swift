import XCTest
#if canImport(FoundationXML)
import FoundationXML
#endif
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

    // MARK: - Several devices

    func testEveryDeviceReceivesItsOwnCopy() throws {
        try withServer { runtime, alice in
            let second = try connect(runtime, "bob")
            try register(secondKey, on: second)
            second.disconnect()

            XCTAssertEqual(Set(try deviceKeys(from: alice)), [firstKey, secondKey])
            try sendCopies([(firstKey, "for first"), (secondKey, "for second")], from: alice)

            for (key, body) in [(secondKey, "for second"), (firstKey, "for first")] {
                let bob = try connect(runtime, "bob")
                defer { bob.disconnect() }
                try register(key, on: bob)
                try assertReceives(body, on: bob)
            }
            XCTAssertTrue(waitForPendingCount(0))
        }
    }

    func testUnconfirmedMessageIsDeliveredAgainWithTheSameIdentifier() throws {
        try withServer { runtime, alice in
            try send("hello", from: alice)
            var identifiers: Set<String> = []
            for confirm in [false, true] {
                let bob = try connect(runtime, "bob")
                try register(firstKey, on: bob)
                let message = try assertReceives("hello", on: bob, confirm: confirm)
                identifiers.insert(try XCTUnwrap(message.string(forField: "wired.message.offline.id")))
                if !confirm { XCTAssertEqual(pendingCount(), 1) }
                bob.disconnect()
                XCTAssertTrue(waitUntilAbsent("bob"))
            }
            XCTAssertEqual(identifiers.count, 1)
            XCTAssertTrue(waitForPendingCount(0))
        }
    }

    func testConfirmationOnlyDeletesTheCopyOfThisDevice() throws {
        try withServer { runtime, alice in
            let second = try connect(runtime, "bob")
            defer { second.disconnect() }
            try register(secondKey, on: second)
            try sendCopies([(firstKey, "for first"), (secondKey, "for second")], from: alice)
            let message = try assertReceives("for second", on: second)
            XCTAssertTrue(waitForPendingCount(1))

            // Neither another account nor a repeated confirmation may delete the remaining copy.
            let identifier = try XCTUnwrap(message.string(forField: "wired.message.offline.id"))
            try register(firstKey, on: alice)
            try confirm(identifier, on: alice)
            try confirm(identifier, on: second)
            XCTAssertEqual(pendingCount(), 1)
        }
    }

    func testInvalidCopiesAreRejected() throws {
        try withServer { _, alice in
            let unknownKey = Data(repeating: 9, count: 32)
            try sendCopies([(unknownKey, "x")], from: alice, expecting: "wired.error")
            try sendCopies([(firstKey, "x"), (firstKey, "y")], from: alice, expecting: "wired.error")
            try sendCopies([(firstKey, "  ")], from: alice, expecting: "wired.error")
            try sendCopies([], from: alice, expecting: "wired.error")
            let tooMany = (0...OfflineDevices.maxPerAccount).map { (Data(repeating: UInt8($0), count: 32), "x") }
            try sendCopies(tooMany, from: alice, expecting: "wired.error")
            XCTAssertEqual(pendingCount(), 0)
        }
    }

    func testClientsUsingTheProtocolOfBeta24StillWork() throws {
        try withServer { runtime, _ in
            let oldSpec = try specWithoutOfflineCopies(runtime)
            let oldAlice = try connect(runtime, "alice", specPath: oldSpec)
            defer { oldAlice.disconnect() }
            try send("hello", from: oldAlice)

            let oldBob = try connect(runtime, "bob", specPath: oldSpec)
            defer { oldBob.disconnect() }
            try register(firstKey, on: oldBob)
            let message = try assertReceives("hello", on: oldBob, confirm: false)
            XCTAssertNil(message.string(forField: "wired.message.offline.id"))
            XCTAssertTrue(waitForPendingCount(0))
        }
    }

    // MARK: - Post-quantum keys

    func testSenderLearnsThePostQuantumKeyOfEachDevice() throws {
        try withServer { runtime, alice in
            let kemKey = try WiredMLKEM768.PrivateKey().publicKey
            let phone = try connect(runtime, "bob"), laptop = try connect(runtime, "bob")
            try register(firstKey, on: phone)
            try register(secondKey, kemKey: kemKey, on: laptop)
            phone.disconnect(); laptop.disconnect()
            XCTAssertTrue(waitUntilAbsent("bob"))

            let announced = try deviceKEMKeys(from: alice)
            XCTAssertEqual(Set(announced.keys), [firstKey, secondKey])
            let kemKeys = try XCTUnwrap(announced.kemKeys)
            XCTAssertEqual(kemKeys.count, announced.keys.count)
            for (key, kem) in zip(announced.keys, kemKeys) {
                XCTAssertEqual(kem, key == secondKey ? kemKey.base64EncodedString() : "")
            }
        }
    }

    func testReplyHasNoPostQuantumFieldWhenNoDeviceHasAKey() throws {
        try withServer { runtime, alice in
            let bob = try connect(runtime, "bob")
            try register(firstKey, on: bob)
            bob.disconnect()
            XCTAssertTrue(waitUntilAbsent("bob"))

            let announced = try deviceKEMKeys(from: alice)
            XCTAssertEqual(announced.keys, [firstKey])
            XCTAssertNil(announced.kemKeys)
        }
    }

    func testMalformedPostQuantumKeyIsRefused() throws {
        try withServer { runtime, alice in
            let bob = try connect(runtime, "bob")
            defer { bob.disconnect() }
            try register(secondKey, kemKey: Data(repeating: 1, count: 100), on: bob, expecting: "wired.error")
            // The right size, but not a key: every coefficient is out of range.
            try register(secondKey, kemKey: Data(repeating: 0xff, count: 1184), on: bob, expecting: "wired.error")
            // Nothing of the refused device was kept.
            XCTAssertEqual(try deviceKeys(from: alice), [firstKey])
        }
    }

    /// A device that comes back with an older client can no longer read what is encrypted
    /// for its post-quantum key.
    func testDeviceComingBackWithoutItsPostQuantumKeyLosesIt() throws {
        try withServer { runtime, alice in
            let kemKey = try WiredMLKEM768.PrivateKey().publicKey
            var bob = try connect(runtime, "bob")
            try register(firstKey, kemKey: kemKey, on: bob)
            bob.disconnect()
            XCTAssertTrue(waitUntilAbsent("bob"))
            XCTAssertEqual(try deviceKEMKeys(from: alice).kemKeys, [kemKey.base64EncodedString()])

            bob = try connect(runtime, "bob")
            try register(firstKey, on: bob)
            bob.disconnect()
            XCTAssertTrue(waitUntilAbsent("bob"))
            let announced = try deviceKEMKeys(from: alice)
            XCTAssertEqual(announced.keys, [firstKey])
            XCTAssertNil(announced.kemKeys)
        }
    }

    func testClientsUsingTheProtocolOfBeta25WithoutPostQuantumStillWork() throws {
        try withServer { runtime, _ in
            let kemKey = try WiredMLKEM768.PrivateKey().publicKey
            let newBob = try connect(runtime, "bob")
            try register(firstKey, kemKey: kemKey, on: newBob)
            newBob.disconnect()
            XCTAssertTrue(waitUntilAbsent("bob"))

            let oldSpec = try specWithoutPostQuantumKeys(runtime)
            let oldAlice = try connect(runtime, "alice", specPath: oldSpec)
            defer { oldAlice.disconnect() }
            let announced = try deviceKEMKeys(from: oldAlice)
            XCTAssertEqual(announced.keys, [firstKey])
            XCTAssertNil(announced.kemKeys)
            try sendCopies([(firstKey, "for the classical key")], from: oldAlice)

            let oldBob = try connect(runtime, "bob", specPath: oldSpec)
            defer { oldBob.disconnect() }
            try register(firstKey, on: oldBob)
            _ = try assertReceives("for the classical key", on: oldBob)
        }
    }

    func testOutdatedDevicesAreForgottenButNeverTheLastOne() throws {
        try withServer { _, _ in
            try App.databaseController.dbQueue.write { db in
                let now = Date()
                let old = now.addingTimeInterval(-OfflineDevices.unusedLifetime - 1)
                try OfflineDevices.register(self.firstKey, of: "carol", at: old, db)
                XCTAssertEqual(try OfflineDevices.keys(of: "carol", db), [self.firstKey])

                var message = OfflineMessage(senderLogin: "alice", recipientLogin: "carol", body: "x", sentAt: now,
                                             isEncrypted: true, recipientKey: self.firstKey)
                try message.insert(db)
                try OfflineDevices.register(self.secondKey, of: "carol", at: now, db)
                XCTAssertEqual(try OfflineDevices.keys(of: "carol", db), [self.secondKey])
                XCTAssertEqual(try OfflineMessage.fetchCount(db), 0)

                for index in 0..<20 {
                    try OfflineDevices.register(Data(repeating: UInt8(100 + index), count: 32), of: "carol",
                                                at: now.addingTimeInterval(Double(index + 1)), db)
                }
                XCTAssertEqual(try OfflineDevices.keys(of: "carol", db).count, OfflineDevices.maxPerAccount)
            }
        }
    }

    func testRenamedAccountKeepsItsMessagesAndDeletedAccountLeavesNone() throws {
        try withServer { _, alice in
            try send("hello", from: alice)
            try App.databaseController.dbQueue.write { try OfflineDevices.rename("bob", to: "robert", $0) }
            let keys = try App.databaseController.dbQueue.read { try OfflineDevices.keys(of: "robert", $0) }
            XCTAssertEqual(keys, [firstKey])
            XCTAssertEqual(pendingCount(), 1)

            let user = User(username: "robert", password: "x")
            XCTAssertTrue(App.usersController.save(user: user))
            let saved = try XCTUnwrap(App.usersController.user(withUsername: "robert"))
            XCTAssertTrue(App.usersController.delete(user: saved))
            XCTAssertEqual(pendingCount(), 0)
        }
    }

    func testGuestCannotReceiveOfflineMessagesNorReadKeys() throws {
        try withServer { runtime, _ in
            let guest = try connectAndAuthenticate(runtime: runtime, username: "guest", password: "").socket
            defer { guest.disconnect() }
            try register(secondKey, on: guest, expecting: "wired.error")
            try guest.writeKeyRequest(for: "bob")
            try readMessage(from: guest, expectedName: "wired.error", maxReads: 20)
        }
    }

    /// A server upgraded from a version that accepted the key of a guest may still hold one.
    func testNothingIsKeptForGuestEvenWithAnOldKey() throws {
        try withServer { _, alice in
            try App.databaseController.dbQueue.write { try OfflineDevices.register(secondKey, of: "guest", $0) }
            try send("hello", to: "guest", from: alice, expecting: "wired.error")
            try sendCopies([(secondKey, "hello")], to: "guest", from: alice, expecting: "wired.error")
            XCTAssertEqual(pendingCount(), 0)
        }
    }

    func testAccountRenamedToGuestKeepsNothing() throws {
        try withServer { _, alice in
            try send("hello", from: alice)
            try App.databaseController.dbQueue.write { try OfflineDevices.rename("bob", to: "guest", $0) }
            let keys = try App.databaseController.dbQueue.read {
                try OfflineDevices.keys(of: "guest", $0) + OfflineDevices.keys(of: "bob", $0)
            }
            XCTAssertEqual(keys, [])
            XCTAssertEqual(pendingCount(), 0)
        }
    }

    func testUpgradeRemovesTheKeyAndTheMessagesOfGuestAlone() throws {
        let queue = try DatabaseQueue()
        var migrator = DatabaseMigrator()
        WiredMigrations.register(into: &migrator)
        try migrator.migrate(queue, upTo: "v17_offline_message_recipient_key")
        try queue.write { db in
            for (name, key) in [("guest", firstKey), ("bob", secondKey)] {
                try db.execute(sql: "INSERT INTO users (username, password, offline_public_key, offline_key_id) VALUES (?, 'x', ?, 'x25519')",
                               arguments: [name, key])
                try db.execute(sql: """
                    INSERT INTO offline_messages (sender_login, recipient_login, body, sent_at, is_encrypted, recipient_key)
                    VALUES ('alice', ?, 'x', ?, 1, ?)
                """, arguments: [name, Date(), key])
            }
        }
        try migrator.migrate(queue, upTo: "v19_offline_device_kem_key")
        XCTAssertEqual(try queue.read { try OfflineDevices.keys(of: "guest", $0) }, [firstKey])

        try migrator.migrate(queue)
        try queue.read { db in
            XCTAssertEqual(try OfflineDevices.keys(of: "guest", db), [])
            XCTAssertEqual(try OfflineDevices.keys(of: "bob", db), [secondKey])
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT recipient_login FROM offline_messages"), ["bob"])
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT username FROM users WHERE offline_public_key IS NOT NULL"), ["bob"])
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

    private func connect(_ runtime: IntegrationServerRuntime, _ username: String, specPath: String? = nil) throws -> P7Socket {
        try connectAndAuthenticate(runtime: runtime, username: username, password: "secret", specPath: specPath).socket
    }

    private func register(_ key: Data, kemKey: Data? = nil, on socket: P7Socket, expecting reply: String = "wired.okay") throws {
        let message = P7Message(withName: "wired.user.set_public_key", spec: socket.spec)
        message.addParameter(field: "wired.user.public_key", value: key)
        if let kemKey { message.addParameter(field: "wired.user.kem_public_key", value: kemKey) }
        XCTAssertTrue(socket.write(message))
        try readMessage(from: socket, expectedName: reply, maxReads: 20)
    }

    private func send(_ body: String, to login: String = "bob", from socket: P7Socket, expecting reply: String = "wired.okay") throws {
        let message = P7Message(withName: "wired.message.send_offline_message", spec: socket.spec)
        message.addParameter(field: "wired.message.offline.recipient_login", value: login)
        message.addParameter(field: "wired.message.message", value: body)
        message.addParameter(field: "wired.message.offline.encrypted", value: true)
        XCTAssertTrue(socket.write(message))
        try readMessage(from: socket, expectedName: reply, maxReads: 20)
    }

    private func sendCopies(_ copies: [(Data, String)], to login: String = "bob", from socket: P7Socket, expecting reply: String = "wired.okay") throws {
        let message = P7Message(withName: "wired.message.send_offline_copies", spec: socket.spec)
        message.addParameter(field: "wired.message.offline.recipient_login", value: login)
        message.addParameter(field: "wired.message.offline.recipient_keys", value: copies.map { $0.0.base64EncodedString() })
        message.addParameter(field: "wired.message.offline.bodies", value: copies.map { $0.1 })
        XCTAssertTrue(socket.write(message))
        try readMessage(from: socket, expectedName: reply, maxReads: 20)
    }

    /// The post-quantum keys the server announces for bob's devices, as sent: `nil` if the
    /// reply has no such field.
    private func deviceKEMKeys(from socket: P7Socket) throws -> (keys: [Data], kemKeys: [String]?) {
        try socket.writeKeyRequest(for: "bob")
        let reply = try readMessage(from: socket, expectedName: "wired.user.public_key", maxReads: 20)
        return ((reply.stringList(forField: "wired.user.public_keys") ?? []).compactMap { Data(base64Encoded: $0) },
                reply.stringList(forField: "wired.user.kem_public_keys"))
    }

    private func deviceKeys(from socket: P7Socket) throws -> [Data] {
        try socket.writeKeyRequest(for: "bob")
        let reply = try readMessage(from: socket, expectedName: "wired.user.public_key", maxReads: 20)
        return (reply.stringList(forField: "wired.user.public_keys") ?? []).compactMap { Data(base64Encoded: $0) }
    }

    private func confirm(_ identifier: String, on socket: P7Socket) throws {
        let message = P7Message(withName: "wired.message.offline_received", spec: socket.spec)
        message.addParameter(field: "wired.message.offline.id", value: identifier)
        XCTAssertTrue(socket.write(message))
        try readMessage(from: socket, expectedName: "wired.okay", maxReads: 20)
    }

    @discardableResult
    private func assertReceives(_ body: String, on socket: P7Socket, confirm: Bool = true, line: UInt = #line) throws -> P7Message {
        let message = try readMessage(from: socket, expectedName: "wired.message.offline_message", maxReads: 20)
        XCTAssertEqual(message.string(forField: "wired.message.message"), body, line: line)
        XCTAssertEqual(message.bool(forField: "wired.message.offline.encrypted"), true, line: line)
        if confirm { try self.confirm(try XCTUnwrap(message.string(forField: "wired.message.offline.id")), on: socket) }
        return message
    }

    /// Writes the protocol specification as it was before 3.3.
    private func specWithoutOfflineCopies(_ runtime: IntegrationServerRuntime) throws -> String {
        try spec(runtime, as: "3.2", without: ["3.3", "3.4", "3.5", "3.6"])
    }

    /// Writes the protocol specification as it was before 3.4.
    private func specWithoutPostQuantumKeys(_ runtime: IntegrationServerRuntime) throws -> String {
        try spec(runtime, as: "3.3", without: ["3.4", "3.5", "3.6"])
    }

    private func spec(_ runtime: IntegrationServerRuntime, as version: String, without removed: [String]) throws -> String {
        let document = try XMLDocument(contentsOf: URL(fileURLWithPath: runtime.specPath))
        for old in removed {
            for node in try document.nodes(forXPath: "//*[@version='\(old)']") where node !== document.rootElement() { node.detach() }
        }
        document.rootElement()?.attribute(forName: "version")?.stringValue = version
        let url = runtime.filesURL.deletingLastPathComponent().appendingPathComponent("wired-\(version).xml")
        try document.xmlData.write(to: url)
        return url.path
    }

    private func waitUntilAbsent(_ login: String) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while App.clientsController.presentLogins().contains(login), Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        return !App.clientsController.presentLogins().contains(login)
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

private extension P7Socket {
    func writeKeyRequest(for login: String) throws {
        let message = P7Message(withName: "wired.user.get_public_key", spec: spec)
        message.addParameter(field: "wired.message.offline.recipient_login", value: login)
        XCTAssertTrue(write(message))
    }
}
