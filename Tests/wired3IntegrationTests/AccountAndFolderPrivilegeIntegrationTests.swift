import XCTest
import WiredSwift
#if canImport(CryptoSwift)
import CryptoSwift
#endif
@testable import wired3Lib

final class AccountAndFolderPrivilegeIntegrationTests: SerializedIntegrationTestCase {
    // MARK: - Editing accounts migrated from Wired 2.5

    func testAdminPasswordResetOnLegacyAccountAllowsLoginWithNewPassword() throws {
        let runtime = try startRuntime()
        defer { try? runtime.stop(cleanup: true) }
        try addUser("legacy_reset", passwordHash: "old-password".sha1(), isLegacy: true)

        let admin = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret").socket
        defer { admin.disconnect() }
        try editUser(admin, name: "legacy_reset", password: "new-password".sha256())

        XCTAssertFalse(App.usersController.isLegacyUser(username: "legacy_reset"))
        let client = try connectAndAuthenticate(runtime: runtime, username: "legacy_reset", password: "new-password").socket
        client.disconnect()
    }

    func testEditingLegacyAccountWithUnchangedPasswordKeepsCredentials() throws {
        let runtime = try startRuntime()
        defer { try? runtime.stop(cleanup: true) }
        let storedHash = "old-password".sha1()
        try addUser("legacy_edit", passwordHash: storedHash, isLegacy: true)

        let admin = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret").socket
        defer { admin.disconnect() }
        try editUser(admin, name: "legacy_edit", password: storedHash)

        let account = try XCTUnwrap(App.usersController.user(withUsername: "legacy_edit"))
        XCTAssertEqual(account.comment, "edited")
        XCTAssertEqual(account.password, storedHash)
        XCTAssertTrue(account.isLegacy)
        let client = try connectAndAuthenticate(runtime: runtime, username: "legacy_edit", password: "old-password").socket
        client.disconnect()
    }

    // MARK: - Administering managed folders

    func testManagedFolderAdministrationRequiresPrivilegeEvenWithWriteAccess() throws {
        let runtime = try startRuntime()
        defer { try? runtime.stop(cleanup: true) }
        try addUser("writer", passwordHash: "pw".sha256())
        let dropbox = makeFolder(runtime, "Drop", type: .dropbox)
        let sync = makeFolder(runtime, "Sync", type: .sync)

        let writer = try connectAndAuthenticate(runtime: runtime, username: "writer", password: "pw").socket
        defer { writer.disconnect() }

        for message in [
            permissionsMessage(writer, path: "/Drop"),
            typeMessage(writer, path: "/Drop", type: .directory),
            syncPolicyMessage(writer, path: "/Sync")
        ] {
            let reply = try send(message, on: writer)
            XCTAssertEqual(
                reply.string(forField: "wired.error.string"),
                "wired.error.permission_denied",
                message.name ?? ""
            )
        }

        XCTAssertEqual(FilePrivilege(path: dropbox)?.owner, "someone")
        XCTAssertEqual(File.FileType.type(path: dropbox), .dropbox)
        XCTAssertNotEqual(SyncPolicy.load(path: sync)?.everyoneMode, .bidirectional)
    }

    func testPrivilegedUserCanAdministerFoldersOwnedByOthers() throws {
        let runtime = try startRuntime()
        defer { try? runtime.stop(cleanup: true) }
        let sync = makeFolder(runtime, "Sync", type: .sync, mode: [.ownerRead, .ownerWrite])
        let dropbox = makeFolder(runtime, "Drop", type: .dropbox)

        let admin = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret").socket
        defer { admin.disconnect() }

        for message in [
            permissionsMessage(admin, path: "/Sync"),
            permissionsMessage(admin, path: "/Drop"),
            syncPolicyMessage(admin, path: "/Sync"),
            typeMessage(admin, path: "/Drop", type: .directory)
        ] {
            XCTAssertEqual(try send(message, on: admin).name, "wired.okay", message.name ?? "")
        }

        XCTAssertEqual(FilePrivilege(path: sync)?.owner, "it_admin")
        XCTAssertEqual(File.FileType.type(path: dropbox), .directory)
    }

    // MARK: - Moving files out of managed folders

    func testMovingFileOutOfDropBoxRequiresReadAccess() throws {
        let runtime = try startRuntime()
        defer { try? runtime.stop(cleanup: true) }
        try addUser("writer", passwordHash: "pw".sha256())
        let source = makeFolder(runtime, "Drop", type: .dropbox)
        let target = makeFolder(runtime, "Open", type: .dropbox, mode: [.everyoneRead, .everyoneWrite])
        for name in ["kept.txt", "moved.txt"] {
            try Data("content".utf8).write(to: URL(fileURLWithPath: source).appendingPathComponent(name))
        }
        try FileManager.default.createDirectory(atPath: source + "/Sub", withIntermediateDirectories: false)

        let writer = try connectAndAuthenticate(runtime: runtime, username: "writer", password: "pw").socket
        defer { writer.disconnect() }
        let denied = try send(moveMessage(writer, from: "/Drop/kept.txt", to: "/Open/kept.txt"), on: writer)
        XCTAssertEqual(denied.string(forField: "wired.error.string"), "wired.error.permission_denied")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target + "/kept.txt"))
        XCTAssertEqual(
            try send(moveMessage(writer, from: "/Drop/kept.txt", to: "/Drop/Sub/kept.txt"), on: writer).name,
            "wired.okay"
        )

        let admin = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret").socket
        defer { admin.disconnect() }
        XCTAssertEqual(
            try send(moveMessage(admin, from: "/Drop/moved.txt", to: "/Open/moved.txt"), on: admin).name,
            "wired.okay"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: target + "/moved.txt"))
    }

    func testMovingFileOutOfSyncFolderOnlyRequiresWriteAccess() throws {
        let runtime = try startRuntime()
        defer { try? runtime.stop(cleanup: true) }
        try addUser("writer", passwordHash: "pw".sha256())
        let source = makeFolder(runtime, "Sync", type: .sync)
        let target = makeFolder(runtime, "Open", type: .dropbox, mode: [.everyoneRead, .everyoneWrite])
        try Data("content".utf8).write(to: URL(fileURLWithPath: source).appendingPathComponent("a.txt"))

        let writer = try connectAndAuthenticate(runtime: runtime, username: "writer", password: "pw").socket
        defer { writer.disconnect() }
        XCTAssertEqual(try send(moveMessage(writer, from: "/Sync/a.txt", to: "/Open/a.txt"), on: writer).name, "wired.okay")
        XCTAssertTrue(FileManager.default.fileExists(atPath: target + "/a.txt"))
    }

    // MARK: - Helpers

    private func startRuntime() throws -> IntegrationServerRuntime {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
        return runtime
    }

    private func addUser(_ name: String, passwordHash: String, isLegacy: Bool = false) throws {
        XCTAssertTrue(App.usersController.save(user: User(username: name, password: passwordHash, isLegacy: isLegacy)))
    }

    private func makeFolder(
        _ runtime: IntegrationServerRuntime,
        _ name: String,
        type: File.FileType,
        mode: File.FilePermissions = [.ownerRead, .ownerWrite, .everyoneWrite]
    ) -> String {
        let path = runtime.filesURL.appendingPathComponent(name).path
        App.filesController.createDefaultDirectoryIfMissing(
            path: path,
            type: type,
            privileges: FilePrivilege(owner: "someone", group: "", mode: mode)
        )
        return path
    }

    private func send(_ message: P7Message, on socket: P7Socket) throws -> P7Message {
        XCTAssertTrue(socket.write(message))
        return try readMessage(from: socket, expectedNames: ["wired.okay", "wired.error"], maxReads: 40, timeout: 3)
    }

    private func editUser(_ socket: P7Socket, name: String, password: String) throws {
        let message = P7Message(withName: "wired.account.edit_user", spec: socket.spec)
        message.addParameter(field: "wired.account.name", value: name)
        message.addParameter(field: "wired.account.comment", value: "edited")
        message.addParameter(field: "wired.account.password", value: password)
        XCTAssertEqual(try send(message, on: socket).name, "wired.okay")
    }

    private func permissionsMessage(_ socket: P7Socket, path: String) -> P7Message {
        let message = P7Message(withName: "wired.file.set_permissions", spec: socket.spec)
        message.addParameter(field: "wired.file.path", value: path)
        message.addParameter(field: "wired.file.owner", value: "it_admin")
        message.addParameter(field: "wired.file.group", value: "")
        for scope in ["owner", "group", "everyone"] {
            message.addParameter(field: "wired.file.\(scope).read", value: true)
            message.addParameter(field: "wired.file.\(scope).write", value: true)
        }
        return message
    }

    private func moveMessage(_ socket: P7Socket, from: String, to: String) -> P7Message {
        let message = P7Message(withName: "wired.file.move", spec: socket.spec)
        message.addParameter(field: "wired.file.path", value: from)
        message.addParameter(field: "wired.file.new_path", value: to)
        return message
    }

    private func typeMessage(_ socket: P7Socket, path: String, type: File.FileType) -> P7Message {
        let message = P7Message(withName: "wired.file.set_type", spec: socket.spec)
        message.addParameter(field: "wired.file.path", value: path)
        message.addParameter(field: "wired.file.type", value: UInt32(type.rawValue))
        return message
    }

    private func syncPolicyMessage(_ socket: P7Socket, path: String) -> P7Message {
        let message = P7Message(withName: "wired.file.set_sync_policy", spec: socket.spec)
        message.addParameter(field: "wired.file.path", value: path)
        for scope in ["user", "group", "everyone"] {
            message.addParameter(field: "wired.file.sync.\(scope)_mode", value: "bidirectional")
        }
        return message
    }
}
