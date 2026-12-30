import Foundation
import XCTest
import WiredSwift
@testable import wired3Lib

/// Folders shared by The Workshop, a server in a process of its own, and read by the users of the one in this process.
final class FederationFoldersTests: SerializedIntegrationTestCase {
    private var garden: IntegrationServerRuntime!
    private var workshop: ServerProcess!
    private var gardener: TestClient!
    private var worker: TestClient!
    private let branch = "/Shared by The Workshop"

    override func setUpWithError() throws {
        try super.setUpWithError()
        FederationTiming.current = FederationTiming(connect: 3, reply: 5, linking: 20, firstRetry: 0.2, longestRetry: 1, refusedRetry: 3600,
                                                    ping: 1, silence: 5, grace: 0.3, thread: 3)
        garden = try IntegrationServerRuntime()
        workshop = try ServerProcess(name: "The Workshop")
        try garden.start()
        try write("Tools/Plans/lathe.txt", "lathe")
        try write("Tools/notes.txt", "notes")
        try write("Private/secret.txt", "secret")
        try workshop.start()
        garden.ensurePrivilegedUser(username: "gardener", password: "secret")
        gardener = try signIn()
        worker = try workshop.signIn()
    }

    override func tearDownWithError() throws {
        gardener?.close()
        worker?.close()
        try garden?.stop(cleanup: true)
        workshop?.remove()
        FederationTiming.current = FederationTiming()
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func signIn(specPath: String? = nil) throws -> TestClient {
        try TestClient(port: garden.port, username: "gardener", password: "secret", specPath: specPath)
    }

    private func there(_ path: String) -> URL { workshop.root.appendingPathComponent("files/" + path) }

    private func write(_ path: String, _ text: String) throws { try write(path, Data(text.utf8)) }

    private func write(_ path: String, _ data: Data) throws {
        try FileManager.default.createDirectory(at: there(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: there(path))
    }

    private func link() throws -> String {
        let code = try XCTUnwrap(worker.invite(address: workshop.address).string(forField: "wired.federation.code"))
        try gardener.ask("wired.federation.accept_invitation",
                         ["wired.federation.code": code, "wired.federation.address": "127.0.0.1:\(garden.port)"])
        let link = try XCTUnwrap(gardener.links().first?.uuid(forField: "wired.federation.link"))
        try eventually("both servers are connected") {
            try [gardener, worker].allSatisfy { try $0?.links().first?.enumeration(forField: "wired.federation.state") == 0 }
        }
        return link
    }

    private func share(_ path: String, with links: [String]) throws {
        try worker.ask("wired.federation.set_shares", ["wired.file.path": path, "wired.federation.links": links])
    }

    /// Links the servers, and shares /Tools.
    @discardableResult
    private func share() throws -> String {
        let link = try self.link()
        try share("/Tools", with: [link])
        try eventually("the folder is there") { try paths(branch) == [branch + "/Tools"] }
        return link
    }

    private func list(_ path: String, recursive: Bool = false, _ client: TestClient? = nil) throws -> [P7Message] {
        try (client ?? gardener).ask("wired.file.list_directory", ["wired.file.path": path, "wired.file.recursive": recursive])
    }

    private func paths(_ path: String, recursive: Bool = false) throws -> [String] {
        do {
            return try list(path, recursive: recursive).compactMap { $0.string(forField: "wired.file.path") }
        } catch is TestClient.Refusal {
            return []
        }
    }

    private func refusal(_ path: String) throws -> String? { try gardener.refusal("wired.file.list_directory", ["wired.file.path": path]) }

    /// Asks for a file on a connection of its own.
    private func ask(_ path: String, from offset: UInt64 = 0, resource: UInt64 = 0, as user: String? = nil) throws -> P7Socket {
        if let user, App.usersController.user(withUsername: user) == nil { garden.ensurePrivilegedUser(username: user, password: "secret") }
        let client = try user.map { try TestClient(port: garden.port, username: $0, password: "secret") } ?? signIn()
        let message = P7Message(withName: "wired.transfer.download_file", spec: client.socket.spec)
        message.addParameter(field: "wired.transaction", value: UInt32(7))
        message.addParameter(field: "wired.file.path", value: path)
        message.addParameter(field: "wired.transfer.data_offset", value: offset)
        message.addParameter(field: "wired.transfer.rsrc_offset", value: resource)
        XCTAssertTrue(client.socket.write(message))
        return client.socket
    }

    private func answer(_ socket: P7Socket, _ name: String, timeout: TimeInterval = 20) throws -> P7Message {
        while true {
            let message = try socket.readMessage(timeout: timeout, enforceDeadline: true)
            if message.uint32(forField: "wired.transaction") != 7 { continue }
            if message.name == name { return message }
            if message.name == "wired.transfer.queue" { continue }
            throw TestClient.Refusal(name: message.errorName ?? message.name ?? "?")
        }
    }

    private func receive(_ socket: P7Socket, _ count: UInt64) throws -> Data {
        var data = Data()
        while data.count < Int(count) { data += try socket.readOOB(timeout: 30) }
        return data
    }

    private func download(_ path: String, from offset: UInt64 = 0) throws -> Data {
        let socket = try ask(path, from: offset)
        defer { socket.disconnect() }
        return try receive(socket, answer(socket, "wired.transfer.download").uint64(forField: "wired.transfer.data") ?? 0)
    }

    private func downloadRefusal(_ path: String, from offset: UInt64 = 0, resource: UInt64 = 0) throws -> String? {
        let socket = try ask(path, from: offset, resource: resource)
        defer { socket.disconnect() }
        do {
            _ = try answer(socket, "wired.transfer.download")
            return nil
        } catch let refusal as TestClient.Refusal {
            return refusal.name.replacingOccurrences(of: "wired.error.", with: "")
        }
    }

    private func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count / 8).flatMap { _ in withUnsafeBytes(of: generator.next() as UInt64) { Array($0) } })
    }

    /// Transfers that The Workshop shows its administrators.
    private func transfersThere() throws -> [P7Message] {
        try worker.ask("wired.user.get_users").filter { $0.enumeration(forField: "wired.transfer.type") != nil }
    }

    private func setMode(_ path: String, _ mode: [String]) throws {
        var fields: [String: Any] = ["wired.file.path": path, "wired.file.owner": "admin", "wired.file.group": "staff"]
        for who in ["owner", "group", "everyone"] {
            for what in ["read", "write"] { fields["wired.file.\(who).\(what)"] = mode.contains("\(who).\(what)") }
        }
        try worker.ask("wired.file.set_permissions", fields)
    }

    private func make(_ path: String, _ type: File.FileType, _ mode: [String]) throws {
        try worker.ask("wired.file.create_directory", ["wired.file.path": path, "wired.file.type": type.rawValue])
        try setMode(path, mode)
    }

    // MARK: - Reading

    func testReadingASharedFolder() throws {
        try worker.ask("wired.file.set_comment", ["wired.file.path": "/Tools/notes.txt", "wired.file.comment": "To read first"])
        let link = try share()
        XCTAssertEqual(try worker.ask("wired.federation.get_shares", ["wired.file.path": "/Tools"]).first?.stringList(forField: "wired.federation.links"), [link])

        let root = try XCTUnwrap(list("/").first { $0.string(forField: "wired.file.path") == branch })
        XCTAssertEqual(root.enumeration(forField: "wired.file.type"), File.FileType.directory.rawValue)
        XCTAssertEqual(root.uint32(forField: "wired.file.directory_count"), 1)
        XCTAssertEqual(root.string(forField: "wired.federation.origin"), "The Workshop")
        XCTAssertEqual(root.bool(forField: "wired.federation.available"), true)

        XCTAssertEqual(try paths(branch + "/Tools"), ["\(branch)/Tools/Plans", "\(branch)/Tools/notes.txt"])
        XCTAssertEqual(try paths(branch + "/Tools/Plans/"), ["\(branch)/Tools/Plans/lathe.txt"])
        let all = ["Tools", "Tools/Plans", "Tools/Plans/lathe.txt", "Tools/notes.txt"].map { branch + "/" + $0 }
        XCTAssertEqual(try paths(branch, recursive: true), all)
        XCTAssertEqual(try paths(branch + "/Tools", recursive: true), Array(all.dropFirst()))
        let file = try XCTUnwrap(list(branch + "/Tools").last)
        XCTAssertEqual(file.uint64(forField: "wired.file.data_size"), 5)
        XCTAssertEqual(file.string(forField: "wired.federation.origin"), "The Workshop")
        // The whole of this server does not hold the other one.
        XCTAssertFalse(try paths("/", recursive: true).contains(branch + "/Tools"))

        let info = try XCTUnwrap(gardener.ask("wired.file.get_info", ["wired.file.path": branch + "/Tools/notes.txt"]).first)
        XCTAssertEqual(info.string(forField: "wired.file.comment"), "To read first")
        XCTAssertEqual(info.string(forField: "wired.file.path"), branch + "/Tools/notes.txt")
        XCTAssertNil(info.string(forField: "wired.file.owner"))
        XCTAssertEqual(try gardener.ask("wired.file.get_info", ["wired.file.path": branch]).first?.uint32(forField: "wired.file.directory_count"), 1)
        XCTAssertEqual(try gardener.ask("wired.file.get_info", ["wired.file.path": branch + "/Tools"]).first?.uint32(forField: "wired.file.directory_count"), 2)
        let preview = try gardener.ask("wired.file.preview_file", ["wired.file.path": branch + "/Tools/notes.txt"]).first
        XCTAssertEqual(preview?.data(forField: "wired.file.preview"), Data("notes".utf8))

        XCTAssertEqual(try gardener.ask("wired.file.search", ["wired.file.query": "notes", "wired.file.path": branch]).count, 0)
        XCTAssertFalse(App.indexController.totalFilesCount > 100)

        // Both sides are told.
        let here = try XCTUnwrap(gardener.links().first), there = try XCTUnwrap(worker.links().first)
        XCTAssertEqual(here.stringList(forField: "wired.federation.offered_folders"), ["Tools"])
        XCTAssertEqual(here.uint32(forField: "wired.federation.offered_folder_count"), 1)
        XCTAssertEqual(here.uint32(forField: "wired.federation.offered"), 0)
        XCTAssertEqual(here.string(forField: "wired.federation.branch"), "Shared by The Workshop")
        XCTAssertEqual(there.stringList(forField: "wired.federation.shared_folders"), ["/Tools"])
        XCTAssertEqual(try worker.events("Shared \"/Tools\" with \"Integration Test Server\" (127.0.0.1:\(garden.port))"), 1)
        // No board: none is shown.
        XCTAssertFalse(try gardener.boards().contains("Shared by The Workshop"))

        try share("/Tools", with: [])
        try eventually("the folder is gone") { try !paths("/").contains(branch) }
        XCTAssertEqual(try refusal(branch + "/Tools"), "file_not_found")
        XCTAssertEqual(try worker.links().first?.stringList(forField: "wired.federation.shared_folders") ?? [], [])
    }

    func testNothingElseCanBeReached() throws {
        try FileManager.default.createSymbolicLink(at: there("Tools/way"), withDestinationURL: there("Private"))
        try share()
        XCTAssertEqual(try paths(branch + "/Tools").count, 2)
        for path in ["Private", "Tools/way", "Tools/way/secret.txt", "Tools/%2e%2e/Private/secret.txt", "Tools/.wired", "secret.txt"] {
            XCTAssertEqual(try refusal(branch + "/" + path), "file_not_found", path)
            XCTAssertEqual(try gardener.refusal("wired.file.get_info", ["wired.file.path": branch + "/" + path]), "file_not_found", path)
            XCTAssertEqual(try gardener.refusal("wired.file.preview_file", ["wired.file.path": branch + "/" + path]), "file_not_found", path)
            XCTAssertEqual(try downloadRefusal(branch + "/" + path), "file_not_found", path)
        }
        // This leads back to the files of this server, where there is nothing.
        for path in ["/../Private", "/Tools/../../Private/secret.txt"] {
            XCTAssertNotNil(try refusal(branch + path))
            XCTAssertNotNil(try downloadRefusal(branch + path))
        }
        XCTAssertEqual(try downloadRefusal(branch), "file_not_found")
        XCTAssertEqual(try downloadRefusal(branch + "/Tools"), "file_not_found")
        XCTAssertEqual(try downloadRefusal(branch + "/Tools/Plans"), "file_not_found")
        XCTAssertEqual(try refusal(branch + "/Tools/notes.txt"), "file_not_found")
    }

    func testNothingCanBeChanged() throws {
        try write("Tools/mine.txt", "mine")
        let mine = garden.filesURL.appendingPathComponent("mine.txt")
        try Data("mine".utf8).write(to: mine)
        try share()
        let file = branch + "/Tools/notes.txt", folder = branch + "/Tools"
        for target in [file, folder, branch, branch + "/New", branch.uppercased() + "/Tools"] {
            let changes: [(String, [String: Any])] = [
                ("create_directory", [:]), ("delete", [:]), ("move", ["wired.file.new_path": "/elsewhere"]), ("link", ["wired.file.new_path": "/elsewhere"]),
                ("set_type", ["wired.file.type": UInt32(3)]), ("set_comment", ["wired.file.comment": "x"]), ("set_label", ["wired.file.label": UInt32(1)]),
                ("set_executable", ["wired.file.executable": true]),
                ("set_permissions", ["wired.file.owner": "", "wired.file.group": "", "wired.file.everyone.read": true]),
                ("set_sync_policy", ["wired.file.sync.user_mode": UInt32(0)])]
            for (name, fields) in changes {
                XCTAssertEqual(try gardener.refusal("wired.file." + name, fields.merging(["wired.file.path": target]) { $1 }), "permission_denied", "\(name) \(target)")
            }
            for name in ["move", "link"] {
                XCTAssertEqual(try gardener.refusal("wired.file." + name, ["wired.file.path": "/mine.txt", "wired.file.new_path": target]), "permission_denied", name)
            }
            XCTAssertEqual(try gardener.refusal("wired.transfer.upload_file", ["wired.file.path": target, "wired.transfer.data_size": UInt64(4),
                                                                              "wired.transfer.rsrc_size": UInt64(0)]), "permission_denied")
            XCTAssertEqual(try gardener.refusal("wired.transfer.upload_directory", ["wired.file.path": target]), "permission_denied")
            XCTAssertEqual(try gardener.refusal("wired.federation.set_shares", ["wired.file.path": target, "wired.federation.links": [String]()]), "permission_denied")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: mine.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: garden.filesURL.path).filter { $0.lowercased().contains("shared by") }, [])
        XCTAssertEqual(try download(file), Data("notes".utf8))
    }

    func testPrivilegesOfTheUser() throws {
        try share()
        let needed = ["wired.account.file.list_files": "wired.file.list_directory", "wired.account.file.get_info": "wired.file.get_info",
                      "wired.account.transfer.download_files": "wired.file.preview_file"]
        garden.ensurePrivilegedUser(username: "visitor", password: "visitor", without: Set(needed.keys))
        let visitor = try TestClient(port: garden.port, username: "visitor", password: "visitor")
        defer { visitor.close() }
        for message in needed.values { XCTAssertEqual(try visitor.refusal(message, ["wired.file.path": branch + "/Tools/notes.txt"]), "permission_denied", message) }
        XCTAssertEqual(try visitor.refusal("wired.transfer.download_file", ["wired.file.path": branch + "/Tools/notes.txt", "wired.transfer.data_offset": UInt64(0),
                                                                           "wired.transfer.rsrc_offset": UInt64(0)]), "permission_denied")
    }

    /// The branch has one name and the same readers for boards and folders.
    func testTheBranchBelongsToTheAdministratorHere() throws {
        let link = try share()
        try worker.addBoard("Talks")
        try worker.share("Talks", with: [link])
        try eventually("the board is there") { try gardener.boards().contains("Shared by The Workshop/Talks") }
        try gardener.ask("wired.board.rename_board", ["wired.board.board": "Shared by The Workshop", "wired.board.new_board": "Workshop"])
        XCTAssertEqual(try paths("/Workshop"), ["/Workshop/Tools"])
        XCTAssertFalse(try paths("/").contains(branch))
        // Neither a board nor a file may be there already.
        try FileManager.default.createDirectory(at: garden.filesURL.appendingPathComponent("Taken"), withIntermediateDirectories: true)
        XCTAssertEqual(try gardener.refusal("wired.board.rename_board", ["wired.board.board": "Workshop", "wired.board.new_board": "Taken"]), "board_exists")

        garden.ensurePrivilegedUser(username: "visitor", password: "visitor")
        let visitor = try TestClient(port: garden.port, username: "visitor", password: "visitor")
        defer { visitor.close() }
        XCTAssertTrue(try list("/", visitor).contains { $0.string(forField: "wired.file.path") == "/Workshop" })
        var rights = TestClient.permissions("Workshop", everyone: false, group: "nobody")
        rights["wired.board.owner"] = "gardener"
        try gardener.ask("wired.board.set_board_info", rights)
        XCTAssertFalse(try list("/", visitor).contains { $0.string(forField: "wired.file.path") == "/Workshop" })
        XCTAssertEqual(try visitor.refusal("wired.file.list_directory", ["wired.file.path": "/Workshop/Tools"]), "permission_denied")
        XCTAssertEqual(try paths("/Workshop"), ["/Workshop/Tools"])

        try gardener.ask("wired.board.delete_board", ["wired.board.board": "Workshop"])
        XCTAssertFalse(try paths("/").contains("/Workshop"))
        XCTAssertEqual(try refusal("/Workshop/Tools"), "file_not_found")
        try gardener.ask("wired.federation.show_link", ["wired.federation.link": link])
        XCTAssertEqual(try paths("/Workshop"), ["/Workshop/Tools"])
        try gardener.ask("wired.federation.show_link", ["wired.federation.link": link, "wired.federation.shown": false])
        XCTAssertFalse(try paths("/").contains("/Workshop"))
        XCTAssertEqual(try refusal("/Workshop/Tools"), "file_not_found")
        try gardener.ask("wired.federation.show_link", ["wired.federation.link": link, "wired.federation.shown": true])
        XCTAssertEqual(try paths("/Workshop"), ["/Workshop/Tools"])
    }

    /// A folder that comes from the disk is never hidden by a branch.
    func testAFolderOfThisServerHasTheSameName() throws {
        let link = try self.link()
        let own = garden.filesURL.appendingPathComponent("Shared by The Workshop")
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        try Data("own".utf8).write(to: own.appendingPathComponent("own.txt"))
        try share("/Tools", with: [link])
        let other = "/Shared by The Workshop (\(workshop.address))"
        try eventually("the branch has another name") { try paths(other) == [other + "/Tools"] }
        XCTAssertEqual(try paths(branch), [branch + "/own.txt"])
        // While it is there.
        try FileManager.default.createDirectory(at: garden.filesURL.appendingPathComponent(other), withIntermediateDirectories: true)
        try eventually("it changes again") { try paths("/").contains(other + " 2") }
        XCTAssertEqual(try paths(other), [])
    }

    func testAnOlderClient() throws {
        try share()
        let old = try signIn(specPath: olderSpecification("3.5", without: ["3.6"], in: garden.rootURL))
        defer { old.close() }
        XCTAssertEqual(try list(branch + "/Tools", old).compactMap { $0.string(forField: "wired.file.path") }.count, 2)
        XCTAssertEqual(try old.ask("wired.file.get_info", ["wired.file.path": branch + "/Tools/notes.txt"]).count, 1)
        XCTAssertEqual(try old.refusal("wired.file.delete", ["wired.file.path": branch + "/Tools/notes.txt"]), "permission_denied")
        workshop.stop()
        try eventually("the other server is away") { try gardener.links().first?.enumeration(forField: "wired.federation.state") != 0 }
        XCTAssertEqual(try old.refusal("wired.file.list_directory", ["wired.file.path": branch + "/Tools/Plans"]), "internal_error")
    }

    func testTheOtherServerGoesAndComesBack() throws {
        try share()
        try gardener.ask("wired.file.subscribe_directory", ["wired.file.path": branch])
        gardener.forget()
        workshop.stop()
        _ = try gardener.hear("wired.file.directory_changed") { $0.string(forField: "wired.file.path") == self.branch }
        let root = try XCTUnwrap(list("/").first { $0.string(forField: "wired.file.path") == branch })
        XCTAssertEqual(root.bool(forField: "wired.federation.available"), false)
        XCTAssertEqual(try paths(branch), [branch + "/Tools"])
        XCTAssertEqual(try refusal(branch + "/Tools/Plans"), "link_unreachable")
        XCTAssertEqual(try downloadRefusal(branch + "/Tools/notes.txt"), "link_unreachable")
        XCTAssertEqual(try gardener.refusal("wired.file.preview_file", ["wired.file.path": branch + "/Tools/Plans/lathe.txt"]), "link_unreachable")
        try workshop.start()
        try eventually("it is back") { try paths(branch + "/Tools/Plans") == [branch + "/Tools/Plans/lathe.txt"] }
        XCTAssertEqual(try download(branch + "/Tools/notes.txt"), Data("notes".utf8))
        try gardener.ask("wired.file.unsubscribe_directory", ["wired.file.path": branch])
        XCTAssertEqual(try gardener.refusal("wired.file.unsubscribe_directory", ["wired.file.path": branch]), "not_subscribed")
    }

    // MARK: - What may be shared

    func testDropBoxesAndRestrictedFolders() throws {
        let link = try share()
        try make("/Drop", .dropbox, ["everyone.write", "owner.read"])
        try make("/Staff", .dropbox, ["group.read", "group.write"])
        try write("Staff/rota.txt", "rota")
        try make("/Tools/Inside", .dropbox, ["group.read"])
        try write("Tools/Inside/secret.txt", "secret")
        func shareRefusal(_ path: String) throws -> String? {
            try worker.refusal("wired.federation.set_shares", ["wired.file.path": path, "wired.federation.links": [link]])
        }
        XCTAssertEqual(try shareRefusal("/Drop"), "permission_denied")
        XCTAssertEqual(try shareRefusal("/"), "permission_denied")
        XCTAssertEqual(try shareRefusal("/Nothing"), "file_not_found")
        XCTAssertEqual(try shareRefusal("/Tools/notes.txt"), "file_not_found")
        XCTAssertEqual(try shareRefusal("/../outside"), "file_not_found")
        XCTAssertFalse(try paths(branch + "/Tools").contains(branch + "/Tools/Inside"))
        XCTAssertEqual(try refusal(branch + "/Tools/Inside"), "file_not_found")
        XCTAssertEqual(try downloadRefusal(branch + "/Tools/Inside/secret.txt"), "file_not_found")
        XCTAssertNil(try shareRefusal("/Staff"))
        XCTAssertNil(try shareRefusal("/Tools/Inside"))
        try eventually("those that were ticked are there") {
            try Set(paths(branch)) == Set(["Staff", "Tools", "Inside"].map { branch + "/" + $0 })
        }
        XCTAssertEqual(try download(branch + "/Staff/rota.txt"), Data("rota".utf8))
        XCTAssertFalse(try list(branch).contains { $0.string(forField: "wired.file.owner") != nil || $0.enumeration(forField: "wired.file.type") != 1 })
        // It becomes a drop box.
        try setMode("/Staff", ["group.write"])
        try eventually("it is not shared any more") { try !paths(branch).contains(branch + "/Staff") }
        XCTAssertEqual(try worker.events("Stopped sharing \"/Staff\" with \"Integration Test Server\" (127.0.0.1:\(garden.port))"), 1)
    }

    func testAFolderThatIsRestrictedLaterIsClosed() throws {
        let link = try self.link()
        try make("/Open", .dropbox, ["everyone.read", "group.write"])
        try write("Open/a.bin", random(12_000_000))
        try share("/Open", with: [link])
        try eventually("the folder is there") { try paths(branch) == [branch + "/Open"] }
        let socket = try ask(branch + "/Open/a.bin")
        defer { socket.disconnect() }
        _ = try answer(socket, "wired.transfer.download")
        _ = try socket.readOOB(timeout: 10)

        try setMode("/Open", ["group.read", "group.write"])
        // At once, for a client that knew the path.
        XCTAssertNotNil(try downloadRefusal(branch + "/Open/a.bin"))
        XCTAssertThrowsError(try receive(socket, 12_000_000))
        try eventually("the share is closed") { try worker.links().first?.stringList(forField: "wired.federation.shared_folders") ?? [] == [] }
        try eventually("the branch is gone") { try !paths("/").contains(branch) }
        // Opened again to all, it is not shared again.
        try setMode("/Open", ["everyone.read"])
        XCTAssertEqual(try worker.ask("wired.federation.get_shares", ["wired.file.path": "/Open"]).first?.stringList(forField: "wired.federation.links") ?? [], [])
    }

    func testAMovedFolderFollowsAndADeletedOneDoesNotComeBack() throws {
        let link = try share()
        try share("/Tools/Plans", with: [link])
        func shared() throws -> [String] { try worker.links().first?.stringList(forField: "wired.federation.shared_folders") ?? [] }
        try worker.ask("wired.file.move", ["wired.file.path": "/Tools", "wired.file.new_path": "/Machines"])
        try eventually("the new name is there") { try paths(branch) == [branch + "/Machines"] }
        XCTAssertEqual(try shared(), ["/Machines", "/Machines/Plans"])
        XCTAssertEqual(try download(branch + "/Machines/Plans/lathe.txt"), Data("lathe".utf8))

        try worker.ask("wired.file.delete", ["wired.file.path": "/Machines"])
        try eventually("the branch is gone") { try !paths("/").contains(branch) }
        XCTAssertEqual(try shared(), [])
        try worker.ask("wired.file.create_directory", ["wired.file.path": "/Machines"])
        Foundation.Thread.sleep(forTimeInterval: 0.5)
        XCTAssertFalse(try paths("/").contains(branch))
    }

    func testSharesStayAndLeaveWithTheLink() throws {
        let link = try share()
        worker.close()
        workshop.stop()
        try workshop.start()
        worker = try workshop.signIn()
        try eventually("the folder is still there") { try paths(branch + "/Tools").count == 2 }
        let second = try self.link()
        XCTAssertNotEqual(link, second)
        try eventually("linked again, it is there") { try paths(branch + "/Tools").count == 2 }
        try worker.ask("wired.federation.unlink", ["wired.federation.link": second])
        try eventually("nothing remains") { try !paths("/").contains(branch) }
        XCTAssertEqual(try refusal(branch + "/Tools"), "file_not_found")
    }

    // MARK: - What the users of the server that shares are told

    /// What is said to be read elsewhere in a list, as "path: names".
    private func readElsewhere(_ path: String, _ client: TestClient) throws -> [String] {
        try list(path, recursive: true, client).compactMap { file in
            file.stringList(forField: "wired.federation.shared_with").map { "\(file.string(forField: "wired.file.path") ?? ""): \($0.joined(separator: ", "))" }
        }.sorted()
    }

    private func readers(_ path: String, _ client: TestClient) throws -> [String]? {
        try client.ask("wired.file.get_info", ["wired.file.path": path]).first?.stringList(forField: "wired.federation.shared_with")
    }

    /// The folders a client was told to list again since `forget()`.
    private func changes(_ client: TestClient) throws -> [String] {
        // What the server had left to do is done, then what it sent has been heard.
        Foundation.Thread.sleep(forTimeInterval: 0.5)
        _ = try list("/", client)
        return Set(client.heard.filter { $0.name == "wired.file.directory_changed" }.compactMap { $0.string(forField: "wired.file.path") }).sorted()
    }

    func testUsersKnowWhichFoldersAreReadElsewhere() throws {
        let link = try self.link(), name = "Integration Test Server"
        try worker.ask("wired.account.create_user", ["wired.account.name": "reader", "wired.account.password": "reader".sha256(),
                                                     "wired.account.board.read_boards": true,
                                                     "wired.account.file.list_files": true, "wired.account.file.get_info": true])
        let reader = try TestClient(port: workshop.port, username: "reader", password: "reader")
        defer { reader.close() }
        let old = try TestClient(port: workshop.port, username: "admin", password: workshop.password,
                                 specPath: olderSpecification("3.5", without: ["3.6"], in: garden.rootURL))
        defer { old.close() }
        try make("/Tools/Staff", .dropbox, ["owner.read", "group.read"])
        try write("Tools/Staff/rota.txt", "rota")
        try make("/Tools/Open", .dropbox, ["everyone.read"])
        try write("Tools/Open/a.txt", "a")
        try FileManager.default.createSymbolicLink(at: there("Tools/way"), withDestinationURL: there("Private"))
        try FileManager.default.createSymbolicLink(at: there("plans"), withDestinationURL: there("Tools/Plans"))
        XCTAssertEqual(try readElsewhere("/", worker), [])
        for client in [reader, old] {
            for path in ["/", "/Tools", "/Tools/Plans", "/Private"] { try client.ask("wired.file.subscribe_directory", ["wired.file.path": path]) }
        }
        // The disk is watched too: what it says of the files made above has come.
        Foundation.Thread.sleep(forTimeInterval: 1.5)
        func forget() throws {
            for client in [reader, old] {
                _ = try changes(client)
                client.forget()
            }
        }
        try forget()

        try share("/Tools", with: [link])
        XCTAssertEqual(try changes(reader), ["/", "/Tools", "/Tools/Plans"])
        XCTAssertEqual(try changes(old), [], "nothing new for an older client")
        let shared = ["/Tools", "/Tools/Open", "/Tools/Open/a.txt", "/Tools/Plans", "/Tools/Plans/lathe.txt", "/Tools/notes.txt"]
        // By another way, it is the same folder.
        XCTAssertEqual(Set(try readElsewhere("/", reader)).subtracting(["/plans/lathe.txt: \(name)"]), Set((shared + ["/plans"]).map { "\($0): \(name)" }))
        for path in shared { XCTAssertEqual(try readers(path, reader), [name], path) }
        for path in ["/Private", "/Private/secret.txt", "/Tools/way"] { XCTAssertNil(try readers(path, reader), path) }
        // What stays out does not say it, even to whoever reads it.
        for path in ["/Tools/Staff", "/Tools/Staff/rota.txt"] { XCTAssertNil(try readers(path, worker), path) }
        XCTAssertNil(try readers("/Tools", old))
        XCTAssertEqual(try readElsewhere("/", old), [])
        // Nor does the other server hear of it.
        try eventually("the folder is there") { try paths(branch) == [branch + "/Tools"] }
        XCTAssertFalse(try list(branch, recursive: true).contains { $0.stringList(forField: "wired.federation.shared_with") != nil })

        // Ticked itself, a restricted folder says it to those who read it only.
        try forget()
        try share("/Tools/Staff", with: [link])
        XCTAssertEqual(try changes(reader), [])
        XCTAssertEqual(try readers("/Tools/Staff/rota.txt", worker), [name])
        XCTAssertFalse(try readElsewhere("/Tools", reader).contains { $0.hasPrefix("/Tools/Staff") })
        try share("/Tools/Staff", with: [])

        // Closed to some, a folder inside stays out. The administrator reads it still.
        try worker.ask("wired.file.subscribe_directory", ["wired.file.path": "/Tools"])
        worker.forget()
        try setMode("/Tools/Open", ["owner.read"])
        _ = try worker.hear("wired.file.directory_changed") { $0.string(forField: "wired.file.path") == "/Tools" }
        XCTAssertNil(try readers("/Tools/Open/a.txt", worker))

        try worker.ask("wired.file.move", ["wired.file.path": "/Tools", "wired.file.new_path": "/Machines"])
        try eventually("it follows") { try readers("/Machines/notes.txt", reader) == [name] }

        // Away, the other server will read when it is back.
        gardener.close()
        try garden.stop(cleanup: false)
        try eventually("the other server is away") { try worker.links().first?.enumeration(forField: "wired.federation.state") != 0 }
        XCTAssertEqual(try readers("/Machines", reader), [name])
        try forget()
        try worker.ask("wired.federation.unlink", ["wired.federation.link": XCTUnwrap(worker.links().first?.uuid(forField: "wired.federation.link"))])
        XCTAssertEqual(try changes(reader), ["/"])
        XCTAssertEqual(try changes(old), [])
        XCTAssertEqual(try readElsewhere("/", reader), [])
    }

    // MARK: - Downloads

    func testDownloadingAndResuming() throws {
        let content = random(5_000_000)
        try write("Tools/big.bin", content)
        try write("Tools/empty", Data())
        try share()
        XCTAssertEqual(try download(branch + "/Tools/big.bin"), content)
        XCTAssertEqual(try download(branch + "/Tools/big.bin", from: 3_333_333), content.dropFirst(3_333_333))
        XCTAssertEqual(try download(branch + "/Tools/big.bin", from: 5_000_000), Data())
        XCTAssertEqual(try download(branch + "/Tools/empty"), Data())
        XCTAssertEqual(try downloadRefusal(branch + "/Tools/big.bin", from: 5_000_001), "internal_error")
        XCTAssertEqual(try downloadRefusal(branch + "/Tools/big.bin", from: .max), "internal_error")
        XCTAssertEqual(try downloadRefusal(branch + "/Tools/big.bin", resource: 1), "internal_error")
        try eventually("the downloads are counted") { try worker.links().first?.uint64(forField: "wired.federation.downloads") == 4 }
        XCTAssertEqual(try worker.links().first?.uint64(forField: "wired.federation.downloaded"), UInt64(5_000_000 + 1_666_667))
        // Not one event each.
        XCTAssertEqual(try worker.ask("wired.event.get_events", ["wired.event.last_event_count": UInt32(500)])
            .compactMap(WiredServerEventRecord.init(message:)).filter { $0.messageText.contains("big.bin") }.count, 0)
        XCTAssertFalse(workshop.log.contains("gardener"))
        try eventually("nothing remains here") { App.federationController.currentLinks[0].folders.relays.isEmpty }
        XCTAssertEqual(App.transfersController.transfers, [])
        // No trace on the disk.
        XCTAssertFalse(try FileManager.default.subpathsOfDirectory(atPath: garden.rootURL.path).contains { $0.contains("big.bin") })
    }

    /// As clients do for a whole folder: one list, then one file after the other.
    func testDownloadingAWholeFolder() throws {
        var expected: [String: Data] = ["Plans/lathe.txt": Data("lathe".utf8), "notes.txt": Data("notes".utf8)]
        for index in 0..<20 {
            let data = random(8 * (index * 1000 + 1))
            expected["Set \(index % 3)/été \(index).bin"] = data
            try write("Tools/Set \(index % 3)/été \(index).bin", data)
        }
        try share()
        var received: [String: Data] = [:]
        for file in try list(branch + "/Tools", recursive: true) where file.enumeration(forField: "wired.file.type") == 0 {
            let path = try XCTUnwrap(file.string(forField: "wired.file.path"))
            XCTAssertTrue(path.hasPrefix(branch + "/Tools/"))
            received[String(path.dropFirst(branch.count + 7))] = try download(path)
        }
        XCTAssertEqual(received, expected)
    }

    func testTheAdministratorsSeeTheServerThatDownloads() throws {
        try write("Tools/big.bin", random(40_000_000))
        try share()
        let socket = try ask(branch + "/Tools/big.bin")
        _ = try answer(socket, "wired.transfer.download")
        try eventually("the transfer is listed") { try transfersThere().count == 1 }
        let transfer = try XCTUnwrap(transfersThere().first)
        XCTAssertEqual(transfer.string(forField: "wired.user.nick"), "Integration Test Server")
        XCTAssertEqual(transfer.string(forField: "wired.file.path"), "/Tools/big.bin")
        XCTAssertEqual(transfer.uint64(forField: "wired.transfer.data_size"), 40_000_000)
        // Here, it is a download like another.
        XCTAssertEqual(App.transfersController.transfers.map(\.path), [branch + "/Tools/big.bin"])
        // It is no user.
        let id = try XCTUnwrap(transfer.uint32(forField: "wired.user.id"))
        XCTAssertEqual(try worker.refusal("wired.user.get_info", ["wired.user.id": id]), "user_not_found")

        // The user leaves: everything is free, on both sides.
        socket.disconnect()
        try eventually("nothing remains there", timeout: 10) { try transfersThere().isEmpty }
        eventually("nor here") { App.transfersController.transfers.isEmpty && App.federationController.currentLinks[0].folders.relays.isEmpty }
    }

    func testTheOtherServerStopsInTheMiddle() throws {
        let content = random(40_000_000)
        try write("Tools/big.bin", content)
        try share()
        let socket = try ask(branch + "/Tools/big.bin")
        defer { socket.disconnect() }
        _ = try answer(socket, "wired.transfer.download")
        var data = try socket.readOOB(timeout: 10)
        workshop.stop()
        while let block = try? socket.readOOB(timeout: 10) { data += block }
        XCTAssertLessThan(data.count, content.count)
        XCTAssertEqual(data, content.prefix(data.count))
        eventually("nothing remains here") { App.transfersController.transfers.isEmpty && App.federationController.currentLinks[0].folders.relays.isEmpty }
        try workshop.start()
        var rest = Data()
        try eventually("it is back") {
            rest = (try? download(branch + "/Tools/big.bin", from: UInt64(data.count))) ?? Data()
            return !rest.isEmpty
        }
        XCTAssertEqual(data + rest, content)
    }

    func testUndoingTheLinkEndsTheDownloads() throws {
        try write("Tools/big.bin", random(40_000_000))
        for isHere in [true, false] {
            let link = try share()
            let socket = try ask(branch + "/Tools/big.bin")
            defer { socket.disconnect() }
            _ = try answer(socket, "wired.transfer.download")
            try (isHere ? gardener : worker)?.ask("wired.federation.unlink", ["wired.federation.link": link])
            XCTAssertThrowsError(try receive(socket, 40_000_000))
            eventually("nothing remains here") { App.transfersController.transfers.isEmpty }
            try eventually("nor there") { try transfersThere().isEmpty && worker.links().isEmpty && gardener.links().isEmpty }
        }
    }

    // MARK: - Queues and limits

    private func setThere(_ fields: [String: Any]) throws { try worker.ask("wired.settings.set_settings", fields) }

    func testTheQueueOfTheOtherServer() throws {
        try write("Tools/big.bin", random(40_000_000))
        try share()
        try setThere(["wired.info.downloads": UInt32(1)])
        let first = try ask(branch + "/Tools/big.bin")
        _ = try answer(first, "wired.transfer.download")
        let second = try ask(branch + "/Tools/notes.txt")
        defer { second.disconnect() }
        let place = try answer(second, "wired.transfer.queue")
        XCTAssertEqual(place.uint32(forField: "wired.transfer.queue_position"), 1)
        XCTAssertEqual(place.string(forField: "wired.file.path"), branch + "/Tools/notes.txt")
        // One that waits may ask whether the server is there.
        let ping = P7Message(withName: "wired.send_ping", spec: second.spec)
        ping.addParameter(field: "wired.transaction", value: UInt32(7))
        XCTAssertTrue(second.write(ping))
        _ = try answer(second, "wired.ping")
        // A third one waits, then leaves.
        let third = try ask(branch + "/Tools/notes.txt")
        XCTAssertEqual(try answer(third, "wired.transfer.queue").uint32(forField: "wired.transfer.queue_position"), 2)
        XCTAssertEqual(try transfersThere().count, 3)
        third.disconnect()
        try eventually("the one that left is forgotten") { try transfersThere().count == 2 }

        first.disconnect()
        let size = try answer(second, "wired.transfer.download").uint64(forField: "wired.transfer.data")
        XCTAssertEqual(try receive(second, XCTUnwrap(size)), Data("notes".utf8))
    }

    func testTheQueueOfThisServer() throws {
        try write("Tools/big.bin", random(40_000_000))
        try share()
        try gardener.ask("wired.settings.set_settings", ["wired.info.downloads": UInt32(1)])
        let first = try ask(branch + "/Tools/big.bin")
        _ = try answer(first, "wired.transfer.download")
        let second = try ask(branch + "/Tools/notes.txt")
        defer { second.disconnect() }
        XCTAssertEqual(try answer(second, "wired.transfer.queue").uint32(forField: "wired.transfer.queue_position"), 1)
        // Nothing is asked to the other server meanwhile.
        XCTAssertEqual(try transfersThere().count, 1)
        first.disconnect()
        _ = try answer(second, "wired.transfer.download")
    }

    func testOneLinkSendsSoManyFilesAtOnce() throws {
        try write("Tools/big.bin", random(40_000_000))
        try share()
        let running = try (0..<LinkLimits.downloads).map { index -> P7Socket in
            let socket = try ask(branch + "/Tools/big.bin", as: "reader\(index)")
            _ = try answer(socket, "wired.transfer.download")
            return socket
        }
        let waiting = try ask(branch + "/Tools/notes.txt")
        defer { waiting.disconnect() }
        XCTAssertEqual(try answer(waiting, "wired.transfer.queue").uint32(forField: "wired.transfer.queue_position"), 1)
        XCTAssertEqual(try transfersThere().count, LinkLimits.downloads)
        running[3].disconnect()
        _ = try answer(waiting, "wired.transfer.download")
        running.forEach { $0.disconnect() }
    }

    func testOneUserDoesNotTakeAllThePlacesOfALink() throws {
        try write("Tools/big.bin", random(40_000_000))
        try share()
        let running = try (0..<LinkLimits.placesPerPerson).map { _ -> P7Socket in
            let socket = try ask(branch + "/Tools/big.bin")
            _ = try answer(socket, "wired.transfer.download")
            return socket
        }
        let waiting = try ask(branch + "/Tools/notes.txt")
        defer { waiting.disconnect() }
        XCTAssertEqual(try answer(waiting, "wired.transfer.queue").uint32(forField: "wired.transfer.queue_position"), 1)
        let other = try ask(branch + "/Tools/notes.txt", as: "reader")
        defer { other.disconnect() }
        XCTAssertNotEqual(try other.readUntilAnswer().name, "wired.transfer.queue")
        running[0].disconnect()
        _ = try answer(waiting, "wired.transfer.download")
        running.forEach { $0.disconnect() }
    }

    func testSpeedLimitsOfBothServers() throws {
        let content = random(600_000)
        try write("Tools/slow.bin", content)
        try share()
        func measure() throws -> TimeInterval {
            let start = Date()
            XCTAssertEqual(try download(branch + "/Tools/slow.bin"), content)
            return Date().timeIntervalSince(start)
        }
        try setThere(["wired.info.download_speed": UInt32(200_000)])
        XCTAssertGreaterThan(try measure(), 2)
        try setThere(["wired.info.download_speed": UInt32(0)])
        XCTAssertLessThan(try measure(), 2)
        try gardener.ask("wired.settings.set_settings", ["wired.info.download_speed": UInt32(200_000)])
        XCTAssertGreaterThan(try measure(), 2)
    }

    /// A user that reads slowly holds back what this server takes from the other one: nothing piles up.
    func testTheSlowestSideSetsThePace() throws {
        try write("Tools/big.bin", random(80_000_000))
        try share()
        let socket = try ask(branch + "/Tools/big.bin")
        defer { socket.disconnect() }
        _ = try answer(socket, "wired.transfer.download")
        _ = try socket.readOOB(timeout: 10)
        Foundation.Thread.sleep(forTimeInterval: 3)
        let sent = try XCTUnwrap(transfersThere().first?.uint64(forField: "wired.transfer.transferred"))
        XCTAssertLessThan(sent, 40_000_000)
        Foundation.Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(try transfersThere().first?.uint64(forField: "wired.transfer.transferred"), sent)
    }
}

private extension P7Socket {
    /// The first thing said about the download that `ask` asked for.
    func readUntilAnswer() throws -> P7Message {
        while true {
            let message = try readMessage(timeout: 20, enforceDeadline: true)
            if message.uint32(forField: "wired.transaction") == 7 { return message }
        }
    }
}
