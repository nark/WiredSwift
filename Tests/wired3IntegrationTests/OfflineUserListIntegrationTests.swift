import XCTest
import WiredSwift
#if canImport(CryptoSwift)
import CryptoSwift
#endif
@testable import wired3Lib

/// The list of absent users, sent at login to those allowed to write to them.
final class OfflineUserListIntegrationTests: SerializedIntegrationTestCase {
    func testAbsentUsersSeenWithinThirtyDaysAreListed() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop(cleanup: true) }
        runtime.ensurePrivilegedUser(username: "reader", password: "pw")

        let now = Date().timeIntervalSince1970
        for (login, nick, lastLogin) in [("recent", "Recent", now - 86400), ("longgone", "Long gone", now - 60 * 86400)] {
            XCTAssertTrue(App.usersController.save(user: User(username: login, password: "pw".sha256())))
            try App.databaseController.dbQueue.write { db in
                try db.execute(sql: "UPDATE users SET last_login_at = ?, last_nick = ? WHERE username = ?",
                               arguments: [lastLogin, nick, login])
            }
        }

        // Whoever used the guest account last is not a person one can write to.
        try App.databaseController.dbQueue.write { db in
            try db.execute(sql: "UPDATE users SET last_login_at = ?, last_nick = 'Visitor' WHERE username = 'guest'", arguments: [now])
        }

        let socket = try runtime.connectClient(username: "reader", password: "pw")
        defer { socket.disconnect() }
        try sendClientInfoAndExpectServerInfo(socket: socket)
        XCTAssertTrue(socket.write({
            let login = P7Message(withName: "wired.send_login", spec: socket.spec)
            login.addParameter(field: "wired.user.login", value: "reader")
            login.addParameter(field: "wired.user.password", value: "pw".sha256())
            return login
        }()))

        var listed: [String] = []
        var finished = false
        for _ in 0..<60 where !finished {
            guard let message = try? socket.readMessage(timeout: 3, enforceDeadline: true) else { continue }
            if message.name == "wired.user.offline_list",
               let login = message.string(forField: "wired.message.offline.recipient_login") {
                listed.append(login)
            }
            finished = message.name == "wired.user.offline_list.done"
        }

        XCTAssertTrue(finished, "the list never ended")
        XCTAssertTrue(listed.contains("recent"), "\(listed)")
        XCTAssertFalse(listed.contains("longgone"), "\(listed)")
        XCTAssertFalse(listed.contains("guest"), "\(listed)")
    }
}
