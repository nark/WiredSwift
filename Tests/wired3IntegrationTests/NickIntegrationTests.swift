import GRDB
import WiredSwift
import XCTest
@testable import wired3Lib

/// Everybody has a nick, and the login is never shown in its place.
final class NickIntegrationTests: SerializedIntegrationTestCase {
    private var runtime: IntegrationServerRuntime!

    override func setUpWithError() throws {
        try super.setUpWithError()
        runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "login-okapi", password: "secret")
    }

    override func tearDownWithError() throws {
        try runtime.stop(cleanup: true)
        try super.tearDownWithError()
    }

    private func signIn(_ nick: String?, as login: String = "login-okapi") throws -> TestClient {
        try TestClient(port: runtime.port, username: login, password: "secret", nick: nick)
    }

    private func nick(of client: TestClient) -> String? { App.clientsController.user(withID: client.id)?.nick }

    private func lastNick() throws -> String? {
        try App.databaseController.dbQueue.read { try String.fetchOne($0, sql: "SELECT last_nick FROM users WHERE username = 'login-okapi'") }
    }

    func testOneIsGivenToThoseWhoHaveNone() throws {
        for missing in [nil, "", " \t", "\u{202E}\n"] as [String?] {
            let client = try signIn(missing)
            defer { client.close() }
            XCTAssertEqual(nick(of: client), "User \(client.id)")
            XCTAssertNil(try lastNick())
        }
        let first = try signIn(nil), second = try signIn(nil)
        defer { first.close(); second.close() }
        XCTAssertNotEqual(nick(of: first), nick(of: second))

        let board = "Nicks", thread: String
        try first.addBoard(board)
        thread = try first.addThread("Hello", in: board)
        try first.ask("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "Again"])
        let given = "User \(first.id)"
        XCTAssertEqual(try first.threads(in: board).map { $0.string(forField: "wired.user.nick") }, [given])
        XCTAssertEqual(App.boardsController.posts.values.filter { $0.thread.lowercased() == thread.lowercased() }.map(\.nick), [given])

        // They choose theirs afterwards.
        try first.ask("wired.user.set_nick", ["wired.user.nick": "Paul"])
        XCTAssertEqual(nick(of: first), "Paul")
        try eventually("kept") { try lastNick() == "Paul" }
    }

    func testAnEmptyOneIsRefused() throws {
        let client = try signIn("Paul")
        defer { client.close() }
        for empty in ["", "  ", "\u{202E}"] {
            XCTAssertEqual(try client.refusal("wired.user.set_nick", ["wired.user.nick": empty]), "invalid_message")
        }
        XCTAssertEqual(nick(of: client), "Paul")
        XCTAssertNil(try client.refusal("wired.user.set_nick", ["wired.user.nick": "Zoé"]))
        XCTAssertEqual(nick(of: client), "Zoé")
    }

    func testThoseWhoMayNotChangeItKeepTheirs() throws {
        runtime.ensurePrivilegedUser(username: "kiosk", password: "secret", without: ["wired.account.account.edit_users"], keepsNick: true)
        let client = try signIn("Visitor", as: "kiosk")
        defer { client.close() }
        XCTAssertEqual(try client.refusal("wired.user.set_nick", ["wired.user.nick": "Boss"]), "permission_denied")
        XCTAssertNil(try client.refusal("wired.user.set_nick", ["wired.user.nick": "Visitor"]))
        XCTAssertEqual(nick(of: client), "Visitor")

        // The name of the account comes first.
        let account = try XCTUnwrap(App.usersController.user(withUsername: "kiosk"))
        account.fullName = "Reading room"
        XCTAssertTrue(App.usersController.save(user: account))
        for asked in ["Boss", nil] {
            let other = try signIn(asked, as: "kiosk")
            defer { other.close() }
            XCTAssertEqual(nick(of: other), "Reading room")
        }
    }

    /// It takes something away: who edits accounts may give it without having it, and still look after those that have it.
    func testWhoEditsAccountsMayHaveSomebodyKeepTheirNick() throws {
        let right = "wired.account.user.cannot_set_nick", raise = "wired.account.account.raise_account_privileges", other = "wired.account.user.ban_users"
        runtime.ensurePrivilegedUser(username: "editor", password: "secret", without: [raise, other])
        let editor = try signIn("Editor", as: "editor")
        defer { editor.close() }
        func holds(_ user: String) -> Bool? { App.usersController.userWithPrivileges(withUsername: user)?.hasPrivilege(name: right) }

        XCTAssertNil(try editor.refusal("wired.account.create_user", ["wired.account.name": "one", "wired.account.password": "x".sha256(), right: true]))
        XCTAssertNil(try editor.refusal("wired.account.create_user", ["wired.account.name": "two", "wired.account.password": "x".sha256()]))
        XCTAssertEqual(holds("one"), true)
        XCTAssertEqual(holds("two"), false)
        XCTAssertNil(try editor.refusal("wired.account.edit_user", ["wired.account.name": "two", right: true]))
        XCTAssertEqual(holds("two"), true)
        XCTAssertNil(try editor.refusal("wired.account.create_group", ["wired.account.name": "readers", right: true]))
        XCTAssertNil(try editor.refusal("wired.account.create_group", ["wired.account.name": "writers"]))
        XCTAssertNil(try editor.refusal("wired.account.edit_group", ["wired.account.name": "writers", right: true]))
        let groups = try App.databaseController.dbQueue.read { db in
            try String.fetchAll(db, sql: """
                SELECT groups.name FROM groups JOIN group_privileges ON group_id = groups.id WHERE group_privileges.name = ? AND value = 1 ORDER BY groups.name
                """, arguments: [right])
        }
        XCTAssertEqual(groups, ["readers", "writers"])

        // The others are still not theirs to give.
        for (message, name) in [("create_user", "three"), ("edit_user", "two"), ("create_group", "bans"), ("edit_group", "writers")] {
            var fields: [String: Any] = ["wired.account.name": name, other: true]
            if message == "create_user" { fields["wired.account.password"] = "x".sha256() }
            XCTAssertEqual(try editor.refusal("wired.account." + message, fields), "permission_denied", message)
        }
        XCTAssertNil(try editor.refusal("wired.account.delete_user", ["wired.account.name": "one", "wired.account.disconnect_users": false]))
    }

    func testTheFirstAdministratorMayChangeTheirs() throws {
        let admin = try XCTUnwrap(App.usersController.userWithPrivileges(withUsername: "admin"))
        XCTAssertTrue(admin.hasPrivilege(name: "wired.account.account.edit_users"))
        XCTAssertFalse(admin.hasPrivilege(name: "wired.account.user.cannot_set_nick"))
    }
}
