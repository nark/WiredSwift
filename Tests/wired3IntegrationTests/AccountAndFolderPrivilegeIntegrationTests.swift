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

    // MARK: - Reading and managing other accounts

    func testAccountDetailsDoNotRevealThePasswordHash() throws {
        let runtime = try startRuntime()
        defer { try? runtime.stop(cleanup: true) }
        try addUser("someone", passwordHash: "their-password".sha256())
        let stored = try XCTUnwrap(App.usersController.user(withUsername: "someone")?.password)

        let admin = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret").socket
        defer { admin.disconnect() }
        let read = P7Message(withName: "wired.account.read_user", spec: admin.spec)
        read.addParameter(field: "wired.account.name", value: "someone")
        XCTAssertTrue(admin.write(read))
        let details = try readMessage(from: admin, expectedName: "wired.account.user", maxReads: 40)
        let shown = try XCTUnwrap(details.string(forField: "wired.account.password"))

        XCTAssertFalse(shown.isEmpty)
        XCTAssertNotEqual(shown.lowercased(), stored.lowercased())
        XCTAssertNotEqual(shown.lowercased(), "their-password".sha256())

        // A client sends back what it received when the password field was left alone.
        try editUser(admin, name: "someone", password: shown)
        XCTAssertEqual(App.usersController.user(withUsername: "someone")?.password, stored)
        let client = try connectAndAuthenticate(runtime: runtime, username: "someone", password: "their-password").socket
        client.disconnect()
    }

    func testEditorCannotTakeOverAnAccountWithMorePrivileges() throws {
        let runtime = try startRuntime()
        defer { try? runtime.stop(cleanup: true) }
        try addUser("helper", passwordHash: "pw".sha256())
        try addUser("moderator", passwordHash: "moderator-password".sha256())
        try addUser("member", passwordHash: "member-password".sha256())
        let accountRights = ["wired.account.account.edit_users", "wired.account.account.delete_users"]
        try grant(accountRights, to: "helper")
        try grant(accountRights + ["wired.account.user.disconnect_users"], to: "moderator")

        let helper = try connectAndAuthenticate(runtime: runtime, username: "helper", password: "pw").socket
        defer { helper.disconnect() }

        let edit = P7Message(withName: "wired.account.edit_user", spec: helper.spec)
        edit.addParameter(field: "wired.account.name", value: "moderator")
        edit.addParameter(field: "wired.account.password", value: "chosen-by-helper".sha256())
        XCTAssertEqual(try send(edit, on: helper).string(forField: "wired.error.string"), "wired.error.permission_denied")

        let delete = P7Message(withName: "wired.account.delete_user", spec: helper.spec)
        delete.addParameter(field: "wired.account.name", value: "moderator")
        delete.addParameter(field: "wired.account.disconnect_users", value: true)
        XCTAssertEqual(try send(delete, on: helper).string(forField: "wired.error.string"), "wired.error.permission_denied")

        let moderator = try connectAndAuthenticate(runtime: runtime, username: "moderator", password: "moderator-password").socket
        moderator.disconnect()

        // An account with no more rights than the editor is still theirs to manage.
        try editUser(helper, name: "member", password: "new-member-password".sha256())
        let member = try connectAndAuthenticate(runtime: runtime, username: "member", password: "new-member-password").socket
        member.disconnect()
    }

    // MARK: - Searching

    func testASearchLimitedToAFolderKeepsToItAndToTheRightsOfTheUser() throws {
        let runtime = try startRuntime()
        defer { try? runtime.stop(cleanup: true) }
        try addUser("writer", passwordHash: "pw".sha256())
        try grant(["wired.account.file.search_files", "wired.account.file.list_files"], to: "writer")
        for folder in ["Music", "Music/Live", "Musical"] { _ = makeFolder(runtime, folder, type: .directory) }
        _ = makeFolder(runtime, "Music/Drop", type: .dropbox)
        for path in ["Music/tune.txt", "Music/Live/tune.txt", "Musical/tune.txt", "tune.txt", "Music/Drop/tune.txt"] {
            try Data("x".utf8).write(to: runtime.filesURL.appendingPathComponent(path))
        }
        App.indexController.forceReindex()
        let deadline = Date().addingTimeInterval(10)
        while !runtime.searchIndexContains(virtualPath: "/Music/Drop/tune.txt") || !runtime.searchIndexContains(virtualPath: "/tune.txt"), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }

        func search(_ socket: P7Socket, _ folder: String?) throws -> Set<String> {
            let message = P7Message(withName: "wired.file.search", spec: socket.spec)
            message.addParameter(field: "wired.file.query", value: "tune")
            if let folder { message.addParameter(field: "wired.file.path", value: folder) }
            XCTAssertTrue(socket.write(message))
            var found = Set<String>()
            for _ in 0..<60 {
                let reply = try socket.readMessage(timeout: 2, enforceDeadline: true)
                if reply.name == "wired.file.search_list" { found.insert(reply.string(forField: "wired.file.path") ?? "") }
                if reply.name == "wired.file.search_list.done" { return found }
            }
            XCTFail("The search did not end")
            return found
        }
        let writer = try connectAndAuthenticate(runtime: runtime, username: "writer", password: "pw").socket
        defer { writer.disconnect() }
        XCTAssertEqual(try search(writer, nil), ["/Music/tune.txt", "/Music/Live/tune.txt", "/Musical/tune.txt", "/tune.txt"])
        XCTAssertEqual(try search(writer, "/Music"), ["/Music/tune.txt", "/Music/Live/tune.txt"])
        XCTAssertEqual(try search(writer, "/Music/Live"), ["/Music/Live/tune.txt"])
        // Asking for the drop box itself opens nothing, nor does a folder that is not there.
        XCTAssertEqual(try search(writer, "/Music/Drop"), [])
        XCTAssertEqual(try search(writer, "/Nowhere"), [])
        let admin = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret").socket
        defer { admin.disconnect() }
        XCTAssertEqual(try search(admin, "/Music/Drop"), ["/Music/Drop/tune.txt"])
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

    func testSyncFolderRefusesUploadsItsModeDoesNotAllow() throws {
        let runtime = try startRuntime()
        defer { try? runtime.stop(cleanup: true) }
        try addUser("writer", passwordHash: "pw".sha256())
        let uploads = ["upload_files", "upload_directories", "upload_anywhere"].map { "wired.account.transfer.\($0)" }
        try grant(uploads, to: "writer")
        let access: File.FilePermissions = [.ownerRead, .ownerWrite, .everyoneRead, .everyoneWrite]
        let writer = try connectAndAuthenticate(runtime: runtime, username: "writer", password: "pw").socket
        defer { writer.disconnect() }

        // The mode of the owner is the opposite one: only the mode of this account counts.
        for (name, mode, owner, allowed) in [
            ("Off", SyncPolicy.Mode.disabled, SyncPolicy.Mode.bidirectional, false),
            ("Down", .serverToClient, .bidirectional, false),
            ("Up", .clientToServer, .disabled, true),
            ("Both", .bidirectional, .disabled, true)
        ] {
            let folder = makeFolder(runtime, name, type: .sync, mode: access)
            XCTAssertTrue(SyncPolicy.save(SyncPolicy(userMode: owner, everyoneMode: mode), path: folder))
            try FileManager.default.createDirectory(atPath: folder + "/deep", withIntermediateDirectories: true)

            let directory = P7Message(withName: "wired.transfer.upload_directory", spec: writer.spec)
            directory.addParameter(field: "wired.file.path", value: "/\(name)/deep/new")
            let reply = try send(directory, on: writer)
            XCTAssertEqual(reply.name, allowed ? "wired.okay" : "wired.error", name)
            if !allowed { XCTAssertEqual(reply.string(forField: "wired.error.string"), "wired.error.permission_denied", name) }
            XCTAssertEqual(FileManager.default.fileExists(atPath: folder + "/deep/new"), allowed, name)

            // Each upload on a connection of its own: an accepted one waits for the content.
            let sender = try connectAndAuthenticate(runtime: runtime, username: "writer", password: "pw").socket
            defer { sender.disconnect() }
            let file = P7Message(withName: "wired.transfer.upload_file", spec: sender.spec)
            file.addParameter(field: "wired.file.path", value: "/\(name)/deep/a.txt")
            file.addParameter(field: "wired.transfer.data_size", value: UInt64(4))
            file.addParameter(field: "wired.transfer.rsrc_size", value: UInt64(0))
            XCTAssertTrue(sender.write(file))
            let answer = try readMessage(from: sender, expectedNames: ["wired.transfer.upload_ready", "wired.error"], maxReads: 40, timeout: 5)
            XCTAssertEqual(answer.name, allowed ? "wired.transfer.upload_ready" : "wired.error", name)
        }
    }

    func testTheOwnerOfASyncFolderFollowsItsOwnMode() throws {
        let runtime = try startRuntime()
        defer { try? runtime.stop(cleanup: true) }
        let folder = makeFolder(runtime, "Down", type: .sync, mode: [.everyoneRead, .everyoneWrite])
        let user = try XCTUnwrap(App.usersController.userWithPrivileges(withUsername: "it_admin"))
        XCTAssertTrue(FilePrivilege.set(privileges: FilePrivilege(owner: "it_admin", group: "", mode: [.ownerRead, .ownerWrite]), path: folder))

        XCTAssertTrue(SyncPolicy.save(SyncPolicy(userMode: .serverToClient, everyoneMode: .bidirectional), path: folder))
        XCTAssertFalse(App.filesController.syncModeAllowsUpload(forVirtualPath: "/Down/a.txt", user: user))
        XCTAssertTrue(SyncPolicy.save(SyncPolicy(userMode: .clientToServer), path: folder))
        XCTAssertTrue(App.filesController.syncModeAllowsUpload(forVirtualPath: "/Down/a.txt", user: user))
        XCTAssertTrue(App.filesController.syncModeAllowsUpload(forVirtualPath: "/a.txt", user: user), "outside a sync folder")
    }

    /// A list with the folders below must not tell more than a list of each folder.
    func testARecursiveListKeepsTheNamesOfAClosedDropBox() throws {
        let runtime = try startRuntime()
        defer { try? runtime.stop(cleanup: true) }
        for (name, mode) in [("Closed", [.ownerRead, .ownerWrite, .everyoneWrite]), ("Open", [.everyoneRead])] as [(String, File.FilePermissions)] {
            let box = makeFolder(runtime, name, type: .dropbox, mode: mode)
            let inner = box + "/inner"
            try FileManager.default.createDirectory(atPath: inner, withIntermediateDirectories: true)
            XCTAssertTrue(FileManager.default.createFile(atPath: box + "/letter.txt", contents: Data("x".utf8)))
            XCTAssertTrue(FileManager.default.createFile(atPath: inner + "/deep.txt", contents: Data("x".utf8)))
        }
        try addUser("reader", passwordHash: "pw".sha256())
        try grant(["wired.account.file.list_files"], to: "reader")
        let reader = try connectAndAuthenticate(runtime: runtime, username: "reader", password: "pw").socket
        defer { reader.disconnect() }

        func list(_ path: String) throws -> Set<String>? {
            let message = P7Message(withName: "wired.file.list_directory", spec: reader.spec)
            message.addParameter(field: "wired.file.path", value: path)
            message.addParameter(field: "wired.file.recursive", value: true)
            XCTAssertTrue(reader.write(message))
            var paths: Set<String> = []
            for _ in 0..<60 {
                let reply = try readMessage(from: reader, expectedNames: ["wired.file.file_list", "wired.file.file_list.done", "wired.error"], maxReads: 20)
                if reply.name == "wired.error" { return nil }
                if reply.name == "wired.file.file_list.done" { return paths }
                if let path = reply.string(forField: "wired.file.path") { paths.insert(path) }
            }
            return paths
        }
        XCTAssertNil(try list("/Closed"))
        let all = try XCTUnwrap(try list("/"))
        XCTAssertTrue(all.isSuperset(of: ["/Closed", "/Open", "/Open/letter.txt", "/Open/inner", "/Open/inner/deep.txt"]), "\(all)")
        XCTAssertEqual(all.filter { $0.hasPrefix("/Closed/") }, [])
    }

    // MARK: - Helpers

    /// The path names a folder the account may not read: only those who watch the users have it.
    func testThePathOfATransferOnlyGoesToThoseWhoWatchTheUsers() throws {
        let runtime = try startRuntime()
        defer { try? runtime.stop(cleanup: true) }
        for (name, rights) in [("visitor", ["wired.account.user.get_info"]), ("watcher", ["wired.account.user.get_users"])] {
            try addUser(name, passwordHash: "pw".sha256())
            try grant(rights, to: name)
        }
        let admin = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")
        let visitor = try connectAndAuthenticate(runtime: runtime, username: "visitor", password: "pw").socket
        let watcher = try connectAndAuthenticate(runtime: runtime, username: "watcher", password: "pw").socket
        defer { for socket in [admin.socket, visitor, watcher] { socket.disconnect() } }

        let client = try XCTUnwrap(App.clientsController.user(withID: admin.userID))
        client.setTransfer(Transfer(path: "/Reserve/secret.txt", client: client, message: P7Message(withName: "wired.okay", spec: visitor.spec), type: .download))
        App.serverController.sendUserStatus(forClient: client)

        func path(on socket: P7Socket) throws -> String? {
            for _ in 0..<20 {
                let status = try readMessage(from: socket, expectedName: "wired.chat.user_status", maxReads: 20)
                guard status.uint32(forField: "wired.user.id") == admin.userID else { continue }
                // That a transfer is on is no secret: the lists of users show it.
                XCTAssertNotNil(status.enumeration(forField: "wired.transfer.type") ?? status.uint32(forField: "wired.transfer.type"))
                return status.string(forField: "wired.file.path")
            }
            return nil
        }
        XCTAssertEqual(try path(on: visitor), "")
        XCTAssertEqual(try path(on: watcher), "/Reserve/secret.txt")

        let ask = P7Message(withName: "wired.user.get_info", spec: visitor.spec)
        ask.addParameter(field: "wired.user.id", value: admin.userID)
        XCTAssertTrue(visitor.write(ask))
        XCTAssertEqual(try readMessage(from: visitor, expectedName: "wired.user.info", maxReads: 40).string(forField: "wired.file.path"), "")
    }

    func testPeopleAreListedInTheOrderTheyArrived() throws {
        let runtime = try startRuntime()
        defer { try? runtime.stop(cleanup: true) }
        var people: [SyncUserClient] = []
        defer { for one in people { one.socket.disconnect() } }

        func join(_ socket: P7Socket) throws -> [UInt32] {
            let join = P7Message(withName: "wired.chat.join_chat", spec: socket.spec)
            join.addParameter(field: "wired.chat.id", value: UInt32(1))
            XCTAssertTrue(socket.write(join))
            var listed: [UInt32] = []
            for _ in 0..<60 {
                let reply = try readMessage(from: socket, expectedNames: ["wired.chat.user_list", "wired.chat.user_list.done"], maxReads: 40)
                if reply.name == "wired.chat.user_list.done" { break }
                if let id = reply.uint32(forField: "wired.user.id") { listed.append(id) }
            }
            return listed
        }
        for _ in 0..<9 { people.append(try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")) }
        // Not in the order they logged in: joining is arriving.
        let order = [4, 0, 7, 2, 8, 1, 6, 3, 5].map { people[$0] }
        for (index, one) in order.enumerated() {
            let listed = try join(one.socket)
            XCTAssertEqual(listed.filter { $0 != one.userID }, order.prefix(index).map(\.userID))
        }
    }

    func testRightsOfAGroupAreAnnouncedToTheAccount() throws {
        let runtime = try startRuntime()
        defer { try? runtime.stop(cleanup: true) }
        let group = Group(name: "readers")
        XCTAssertTrue(App.usersController.save(group: group))
        let saved = try XCTUnwrap(App.usersController.group(withName: "readers"))
        XCTAssertTrue(App.usersController.setGroupPrivilege("wired.account.board.read_boards", value: true, for: saved))
        try addUser("reader", passwordHash: "pw".sha256())
        let user = try XCTUnwrap(App.usersController.userWithPrivileges(withUsername: "reader"))
        user.group = "readers"
        XCTAssertTrue(App.usersController.save(user: user))
        try grant(["wired.account.chat.create_chats"], to: "reader")

        let member = try XCTUnwrap(App.usersController.userWithPrivileges(withUsername: "reader"))
        let told = App.serverController.accountPrivilegesMessage(for: member)
        XCTAssertEqual(told.bool(forField: "wired.account.board.read_boards"), true, "from the group")
        XCTAssertEqual(told.bool(forField: "wired.account.chat.create_chats"), true, "its own")
        // What is announced is what is allowed, for every right.
        for name in spec(of: told).accountPrivileges ?? [] where told.bool(forField: name) != nil {
            XCTAssertEqual(told.bool(forField: name), member.hasPrivilege(name: name), name)
        }
    }

    private func spec(of message: P7Message) -> P7Spec { message.spec }

    func testANewColourIsSeenAtOnce() throws {
        let runtime = try startRuntime()
        defer { try? runtime.stop(cleanup: true) }
        try addUser("lea", passwordHash: "pw".sha256())
        let admin = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret").socket
        let lea = try connectAndAuthenticate(runtime: runtime, username: "lea", password: "pw")
        defer { admin.disconnect(); lea.socket.disconnect() }

        let edit = P7Message(withName: "wired.account.edit_user", spec: admin.spec)
        edit.addParameter(field: "wired.account.name", value: "lea")
        edit.addParameter(field: "wired.account.color", value: UInt32(3))
        XCTAssertTrue(admin.write(edit))
        for _ in 0..<10 {
            let status = try readMessage(from: admin, expectedName: "wired.chat.user_status", maxReads: 40)
            guard status.uint32(forField: "wired.user.id") == lea.userID else { continue }
            XCTAssertEqual(status.enumeration(forField: "wired.account.color") ?? status.uint32(forField: "wired.account.color"), 3)
            return
        }
        XCTFail("nobody was told")
    }

    private func startRuntime() throws -> IntegrationServerRuntime {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
        return runtime
    }

    private func grant(_ privileges: [String], to name: String) throws {
        let user = try XCTUnwrap(App.usersController.userWithPrivileges(withUsername: name))
        for privilege in privileges {
            XCTAssertTrue(App.usersController.setUserPrivilege(privilege, value: true, for: user))
        }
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
