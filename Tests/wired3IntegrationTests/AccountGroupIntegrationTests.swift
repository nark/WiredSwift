import WiredSwift
import XCTest
@testable import wired3Lib

/// Nobody gives more rights than they have, a group's included.
final class AccountGroupIntegrationTests: SerializedIntegrationTestCase {
    private var runtime: IntegrationServerRuntime!

    override func setUpWithError() throws {
        try super.setUpWithError()
        runtime = try IntegrationServerRuntime()
        try runtime.start()
    }

    override func tearDownWithError() throws {
        try runtime.stop(cleanup: true)
        try super.tearDownWithError()
    }

    private func rights(but kept: Set<String>) -> Set<String> {
        Set((App.spec.accountPrivileges ?? []).filter { App.spec.fieldsByName[$0]?.type == .bool }).subtracting(kept)
    }

    /// Nobody gives more than they have: somebody who may only create accounts cannot make one that has every right.
    func testWhoCreatesAccountsCannotMakeAnAdministrator() throws {
        let kept: Set<String> = ["wired.account.account.create_users", "wired.account.board.read_boards"]
        runtime.ensurePrivilegedUser(username: "clerk", password: "secret", without: rights(but: kept))
        let clerk = try TestClient(port: runtime.port, username: "clerk", password: "secret", nick: "Clerk")
        defer { clerk.close() }
        let own = try XCTUnwrap(App.usersController.userWithPrivileges(withUsername: "clerk"))
        XCTAssertFalse(own.hasPrivilege(name: "wired.account.account.raise_account_privileges"))
        XCTAssertFalse(own.hasPrivilege(name: "wired.account.user.ban_users"))

        // Asking for the right itself is refused, as it should.
        let direct = try clerk.refusal("wired.account.create_user", ["wired.account.name": "direct", "wired.account.password": "x".sha256(),
                                                                     "wired.account.user.ban_users": true])
        XCTAssertEqual(direct, "permission_denied")

        // The same through the group of the administrators.
        let answer = try clerk.refusal("wired.account.create_user", ["wired.account.name": "puppet", "wired.account.password": "x".sha256(),
                                                                     "wired.account.group": "admin"])
        let puppet = App.usersController.userWithPrivileges(withUsername: "puppet")
        let gained = ["wired.account.account.raise_account_privileges", "wired.account.user.ban_users", "wired.account.account.edit_users"]
            .filter { puppet?.hasPrivilege(name: $0) == true }
        XCTAssertEqual(answer, "permission_denied")
        XCTAssertEqual(gained, [], "who may only create accounts made one with the rights of the administrators")
    }

    /// Somebody who may only edit accounts cannot give themselves every right.
    func testWhoEditsAccountsCannotJoinTheAdministrators() throws {
        let kept: Set<String> = ["wired.account.account.edit_users", "wired.account.board.read_boards"]
        runtime.ensurePrivilegedUser(username: "editor", password: "secret", without: rights(but: kept))
        let editor = try TestClient(port: runtime.port, username: "editor", password: "secret", nick: "Editor")
        defer { editor.close() }
        XCTAssertFalse(try XCTUnwrap(App.usersController.userWithPrivileges(withUsername: "editor")).hasPrivilege(name: "wired.account.user.ban_users"))
        let answer = try editor.refusal("wired.account.edit_user", ["wired.account.name": "editor", "wired.account.group": "admin"])
        let after = try XCTUnwrap(App.usersController.userWithPrivileges(withUsername: "editor"))
        let gained = ["wired.account.account.raise_account_privileges", "wired.account.user.ban_users"].filter { after.hasPrivilege(name: $0) }
        XCTAssertEqual(answer, "permission_denied")
        XCTAssertEqual(gained, [], "who may only edit accounts took the rights of the administrators")
    }

    func testNoOtherWayInAGroupAboveOnesOwn() throws {
        let kept: Set<String> = ["wired.account.account.edit_users", "wired.account.account.create_users", "wired.account.board.read_boards"]
        runtime.ensurePrivilegedUser(username: "editor", password: "secret", without: rights(but: kept))
        let equal = Group(name: "readers")
        XCTAssertTrue(App.usersController.save(group: equal))
        let readers = try XCTUnwrap(App.usersController.group(withName: "readers"))
        XCTAssertTrue(App.usersController.setGroupPrivilege("wired.account.board.read_boards", value: true, for: readers))
        let editor = try TestClient(port: runtime.port, username: "editor", password: "secret", nick: "Editor")
        defer { editor.close() }
        func edit(_ fields: [String: Any], of name: String = "editor") throws -> String? {
            try editor.refusal("wired.account.edit_user", ["wired.account.name": name].merging(fields) { $1 })
        }
        for fields: [String: Any] in [["wired.account.groups": ["admin"]], ["wired.account.groups": ["readers", "admin"]], ["wired.account.groups": ["readers, admin"]],
                                      ["wired.account.group": "readers,admin"], ["wired.account.group": " admin "], ["wired.account.group": "not there yet"]] {
            XCTAssertEqual(try edit(fields), "permission_denied", "\(fields)")
        }
        XCTAssertEqual(try XCTUnwrap(App.usersController.user(withUsername: "editor")).effectiveGroupNames(), [])
        // What they have themselves is theirs to give.
        XCTAssertNil(try edit(["wired.account.group": "readers"]))
        XCTAssertNil(try edit(["wired.account.group": "readers", "wired.account.comment": "same group"]))
        XCTAssertNil(try editor.refusal("wired.account.create_user", ["wired.account.name": "reader", "wired.account.password": "x".sha256(), "wired.account.group": "readers"]))

        // Somebody who holds every right still does as before.
        let boss = User(username: "boss", password: "secret".sha256())
        boss.group = "admin"
        XCTAssertTrue(App.usersController.save(user: boss))
        runtime.ensurePrivilegedUser(username: "chief", password: "secret")
        let chief = try TestClient(port: runtime.port, username: "chief", password: "secret", nick: "Chief")
        defer { chief.close() }
        XCTAssertNil(try chief.refusal("wired.account.edit_user", ["wired.account.name": "reader", "wired.account.group": "admin"]))
        XCTAssertEqual(try edit(["wired.account.comment": "x"], of: "reader"), "permission_denied")
    }

    func testAGroupAboveOnesOwnDoesNotTakeTheNameOfAnother() throws {
        let kept: Set<String> = ["wired.account.account.edit_groups", "wired.account.account.delete_groups", "wired.account.board.read_boards"]
        runtime.ensurePrivilegedUser(username: "editor", password: "secret", without: rights(but: kept))
        XCTAssertTrue(App.usersController.save(group: Group(name: "helpers")))
        let account = try XCTUnwrap(App.usersController.user(withUsername: "editor"))
        account.group = "helpers"
        XCTAssertTrue(App.usersController.save(user: account))
        let editor = try TestClient(port: runtime.port, username: "editor", password: "secret", nick: "Editor")
        defer { editor.close() }
        XCTAssertNil(try editor.refusal("wired.account.edit_group", ["wired.account.name": "helpers", "wired.account.new_name": "aides"]))
        XCTAssertEqual(try editor.refusal("wired.account.edit_group", ["wired.account.name": "admin", "wired.account.new_name": "helpers"]), "permission_denied")
        XCTAssertNotNil(App.usersController.group(withName: "admin"))
        XCTAssertFalse(try XCTUnwrap(App.usersController.userWithPrivileges(withUsername: "editor")).hasPrivilege(name: "wired.account.user.ban_users"))
    }
}
