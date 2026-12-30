import Foundation
import GRDB
import SocketSwift
import XCTest
import WiredSwift
@testable import wired3Lib

/// A linked server that does what no honest one would.
final class FederationHostileTests: HostileServerTestCase {
    func testServerFromBeforeLinksIsRecognised() throws {
        let path = try olderSpecification("3.5", without: ["3.6"], in: garden.rootURL)
        let finished = expectation(description: "the older server is done")
        DispatchQueue.global().async { [listener, identity] in
            defer { finished.fulfill() }
            guard let listener, let native = try? listener.accept() else { return }
            let socket = P7Socket(socket: native, spec: P7Spec(withPath: path))
            // It has no such account.
            let accounts = Secret(UUID().uuidString)
            socket.passwordProvider = accounts
            socket.identityProvider = identity
            XCTAssertNil(try? socket.accept(compression: .ALL, cipher: .SECURE_ONLY, checksum: .SECURE_ONLY))
            socket.disconnect()
            withExtendedLifetime(accounts) {}
        }
        let invitation = try XCTUnwrap(ServerInvitation(number: UUID(), token: Data(count: 32), address: server.address,
                                                        fingerprints: server.fingerprints, name: "Old"))
        XCTAssertEqual(try gardener.refusal("wired.federation.accept_invitation", ["wired.federation.code": invitation.code, "wired.federation.address": "a.example"]),
                       "link_server_too_old")
        wait(for: [finished], timeout: 10)
    }

    /// A server that has an invitation, and answers when it is called back once it is let to.
    private final class Guest {
        let identity: ServerIdentity
        let listener: Socket
        private let name: String
        /// What it shows as the token of the invitation.
        var token: Data?
        private let mayAnswer = DispatchSemaphore(value: 0)

        init(_ folder: URL, name: String = "Guest") throws {
            self.name = name
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            identity = try XCTUnwrap(ServerIdentity(workingDirectory: folder.path))
            listener = try Socket.tcpListening(port: 0, address: "127.0.0.1")
        }

        func letAnswer() { mayAnswer.signal() }

        /// - Returns: What the server that invited says in the end.
        func accept(_ invitation: ServerInvitation) throws -> P7Message {
            let address = "127.0.0.1:\(try listener.port())", number = invitation.number.uuidString.lowercased()
            let socket = try LinkConnection.open(invitation.address, as: .link(number), password: invitation.token.linkPassword,
                                                 expecting: invitation.fingerprints, spec: App.spec)
            defer { socket.disconnect() }
            let statement = try XCTUnwrap(LinkStatement(.link, from: XCTUnwrap(identity.fingerprints), to: invitation.fingerprints, session: socket,
                                                        details: [number, name, address]))
            let request = P7Message(withName: "wired.federation.link", spec: App.spec)
            request.addParameter(field: "wired.federation.invitation", value: number)
            request.addParameter(field: "wired.federation.token", value: token ?? invitation.token)
            request.addParameter(field: "wired.federation.name", value: name)
            request.addParameter(field: "wired.federation.address", value: address)
            request.add(try XCTUnwrap(identity.linkProof(for: statement)))
            let secret = Secret(try XCTUnwrap(socket.callbackPassword).sha256())
            DispatchQueue.global().async { [self] in
                mayAnswer.wait()
                guard let native = try? listener.accept() else { return }
                let called = P7Socket(socket: native, spec: App.spec)
                called.passwordProvider = secret
                called.identityProvider = identity
                try? called.accept(compression: .ALL, cipher: .SECURE_ONLY, checksum: .SECURE_ONLY)
                _ = try? called.readMessage(timeout: 5, enforceDeadline: true)
                called.disconnect()
                withExtendedLifetime(secret) {}
            }
            XCTAssertTrue(socket.write(request))
            return try socket.readMessage(timeout: 20, enforceDeadline: true)
        }
    }

    func testOneInvitationAcceptedTwiceAtTheSameMoment() throws {
        let federation = try XCTUnwrap(App.federationController)
        func outcome(_ message: P7Message) -> String { message.errorName ?? message.name ?? "?" }
        /// Both accept, each in its thread. The first is let to answer only when `meanwhile` is over.
        func accept(_ round: Int, meanwhile: (_ second: () throws -> String) throws -> Void) throws -> [String] {
            let invitation = try XCTUnwrap(federation.createInvitation(address: XCTUnwrap(ServerAddress("127.0.0.1:\(garden.port)")), name: "Garden")).invitation
            let guests = try (0..<2).map { try Guest(garden.rootURL.appendingPathComponent("guest-\(round)-\($0)")) }
            defer { guests.forEach { $0.listener.shutdown(); $0.listener.close() } }
            guests[1].letAnswer()
            var first = "nothing", others: [String] = []
            let over = DispatchGroup()
            DispatchQueue.global().async(group: over) { first = (try? outcome(guests[0].accept(invitation))) ?? "failed" }
            let number = invitation.number.uuidString.lowercased()
            try meanwhile {
                try eventually("the first is being called back") { federation.read { $0.invitationsInUse.contains(number) } }
                others.append(try outcome(guests[1].accept(invitation)))
                return others[0]
            }
            guests[0].letAnswer()
            if others.isEmpty { others.append(try outcome(guests[1].accept(invitation))) }
            XCTAssertEqual(over.wait(timeout: .now() + 25), .success)
            XCTAssertEqual(try federation.store.invitation(number)?.status, .used)
            return [first] + others
        }
        let before = try federation.store.servers().count

        // The second comes while the first is held in the middle, and has its answer before it.
        XCTAssertEqual(try accept(0) { XCTAssertEqual(try $0(), "wired.error.invitation_used") }, ["wired.federation.link_done", "wired.error.invitation_used"])
        XCTAssertEqual(try federation.store.servers().count, before + 1)
        XCTAssertEqual(federation.currentLinks.count, before + 1)

        // Both at full speed: whoever wins, one link each time.
        for round in 1...10 {
            XCTAssertEqual(try accept(round) { _ in }.sorted(), ["wired.error.invitation_used", "wired.federation.link_done"], "\(round)")
            XCTAssertEqual(try federation.store.servers().count, before + 1 + round)
        }

        // The database alone would not let a second one in either.
        let last = try XCTUnwrap(federation.createInvitation(address: XCTUnwrap(ServerAddress("127.0.0.1:\(garden.port)")), name: "Garden")).invitation
        let recorded = Records()
        DispatchQueue.concurrentPerform(iterations: 8) { index in
            guard let identity = try? ServerIdentity(workingDirectory: self.folder("same-\(index)").path), let fingerprints = identity.fingerprints else { return }
            let server = LinkedServer(id: UUID().uuidString.lowercased(), secret: Data(repeating: 1, count: 32), name: "\(index)", address: self.server.address,
                                      fingerprints: fingerprints, shown: true, branch: LinkedServer.Branch(name: "Same \(index)"))
            recorded.add((try? federation.store.add(server, using: last.number.uuidString.lowercased())) == true)
        }
        XCTAssertEqual(recorded.all.filter { $0 }.count, 1)
        XCTAssertEqual(recorded.all.count, 8)
    }

    /// Who has read the database, and that alone, cannot accept an invitation that waits there.
    func testWhatIsKeptOfAnInvitationDoesNotAcceptIt() throws {
        let federation = try XCTUnwrap(App.federationController)
        let invitation = try XCTUnwrap(federation.createInvitation(address: XCTUnwrap(ServerAddress("127.0.0.1:\(garden.port)")), name: "Garden")).invitation
        let kept = try XCTUnwrap(federation.store.invitation(invitation.number.uuidString.lowercased()))
        let everything = try App.databaseController.dbQueue.read { try Row.fetchOne($0, sql: "SELECT * FROM federation_invitations") }.map { "\($0)" } ?? ""
        for form in [invitation.token.hexadecimal, invitation.token.base64EncodedString()] { XCTAssertFalse(everything.lowercased().contains(form.lowercased())) }
        XCTAssertNotEqual(kept.tokenDigest.hexadecimal, kept.verifier)

        let guest = try Guest(garden.rootURL.appendingPathComponent("thief"))
        defer { guest.listener.shutdown(); guest.listener.close() }
        // The session opens with what P7 compares: only the token itself is missing.
        for shown in [kept.tokenDigest, Data(kept.verifier.utf8), Data(hexadecimal: kept.verifier) ?? Data(), Data(), Data(count: 32)] {
            guest.token = shown
            XCTAssertEqual(try guest.accept(invitation).errorName, "wired.error.invitation_invalid")
        }
        XCTAssertEqual(try federation.store.invitation(kept.id)?.status, .pending)
        // They spoil nothing for the one that was invited.
        let invited = try Guest(garden.rootURL.appendingPathComponent("invited"))
        defer { invited.listener.shutdown(); invited.listener.close() }
        invited.letAnswer()
        XCTAssertEqual(try invited.accept(invitation).name, "wired.federation.link_done")
    }

    /// It is shown next to what its users write, and in the list of the administrator.
    func testAServerCannotTakeTheNameOfAnother() throws {
        let federation = try XCTUnwrap(App.federationController), own = federation.ownName
        func link(_ folder: String, as name: String) throws -> (name: String, address: String) {
            let invitation = try XCTUnwrap(federation.createInvitation(address: XCTUnwrap(ServerAddress("127.0.0.1:\(garden.port)")), name: "Garden")).invitation
            let guest = try Guest(garden.rootURL.appendingPathComponent(folder), name: name)
            defer { guest.listener.shutdown(); guest.listener.close() }
            guest.letAnswer()
            let id = try XCTUnwrap(LinkLimits.uuid(guest.accept(invitation).uuid(forField: "wired.federation.link")))
            return (try XCTUnwrap(federation.link(id)?.server.name), "127.0.0.1:\(try guest.listener.port())")
        }
        let asOwn = try link("own", as: own.uppercased())
        XCTAssertEqual(asOwn.name, "\(own.uppercased()) (\(asOwn.address))")
        let asOther = try link("other", as: server.name)
        XCTAssertEqual(asOther.name, "\(server.name) (\(asOther.address))")
        XCTAssertEqual(try link("free", as: "Meadow").name, "Meadow")
        // Linked again, it is not in its own way, but still in that of the others.
        XCTAssertEqual(try link("free", as: "MEADOW").name, "MEADOW")
        let again = try link("free", as: own)
        XCTAssertEqual(again.name, "\(own) (\(again.address))")
        // One that takes the name with the address beforehand.
        XCTAssertEqual(federation.freeServerName("Meadow", at: server.address, except: "nobody"), "Meadow")
        for name in ["Meadow", "Meadow (\(server.address))"] {
            let other = LinkedServer(id: name, secret: Data(count: 32), name: name, address: server.address,
                                     fingerprints: try XCTUnwrap(ServerIdentity(workingDirectory: self.folder(name).path)?.fingerprints), shown: true,
                                     branch: LinkedServer.Branch(name: name))
            federation.change { $0.links[name] = FederationController.Link(server: other) }
        }
        XCTAssertEqual(federation.freeServerName("meadow", at: server.address, except: "nobody"), "meadow (\(server.address)) 2")
        let long = String(repeating: "é", count: LinkLimits.name / 2)
        XCTAssertEqual(try link("long", as: long).name, long)
        let cut = try link("long too", as: long)
        XCTAssertTrue(cut.name.hasSuffix("é (\(cut.address))"))
        XCTAssertLessThanOrEqual(cut.name.utf8.count, LinkLimits.name)
        XCTAssertEqual(Set(federation.currentLinks.map { $0.server.name.lowercased() }).count, federation.currentLinks.count)
    }

    private final class Records {
        private let lock = NSLock()
        private var values: [Bool] = []
        func add(_ value: Bool) { lock.withLock { values.append(value) } }
        var all: [Bool] { lock.withLock { values } }
    }

    private func folder(_ name: String) -> URL {
        let url = garden.rootURL.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testTooManyThreadsEndTheConnection() throws {
        let socket = try acceptConnection()
        defer { socket.disconnect() }
        _ = socket.write(message("wired.federation.shares", ["wired.federation.share_ids": [UUID().uuidString], "wired.federation.share_paths": ["Board"]]))
        for _ in 0...LinkLimits.threads { _ = socket.write(header()) }
        XCTAssertThrowsError(try { while true { _ = try socket.readMessage(timeout: 10, enforceDeadline: true) } }())
        XCTAssertEqual(App.federationController.read { $0.links[server.id]?.boards.threads.count }, 0)
        XCTAssertFalse(try gardener.boards().contains { $0.hasPrefix(branch) })
    }

    func testNonsenseIsIgnored() throws {
        try gardener.addBoard("Local")
        let local = try gardener.addThread("Mine", in: "Local")
        let socket = try acceptConnection()
        defer { socket.disconnect() }
        let known = UUID().uuidString
        announce([known, local], on: socket)
        try eventually("the board is there") { try gardener.boards().contains(branch + "/Board") }
        XCTAssertEqual(try gardener.subjects(in: branch + "/Board").count, 1)

        // It cannot take the place of a thread of this server, nor act as one of its users.
        _ = socket.write(header("wired.federation.thread_put", uuid: local))
        _ = socket.write(header("wired.federation.thread_put", board: "Elsewhere"))
        _ = socket.write(message("wired.federation.thread_removed", ["wired.board.thread": local]))
        _ = socket.write(message("wired.board.delete_board", ["wired.board.board": "Local"]))
        _ = socket.write(message("wired.federation.thread_headers.done"))
        _ = socket.write(message("wired.federation.post_put"))
        _ = socket.write(message("wired.federation.post_list", ["wired.transaction": UInt32(7)]))
        let last = UUID().uuidString
        _ = socket.write(header("wired.federation.thread_put", uuid: last))
        _ = try gardener.hear("wired.board.thread_added") { $0.uuid(forField: "wired.board.thread") == last }
        XCTAssertEqual(try gardener.subjects(in: branch + "/Board").count, 2)
        XCTAssertEqual(try gardener.subjects(in: "Local"), ["Mine"])
        XCTAssertEqual(try gardener.texts(local), ["Text"])
    }

    func testThreadThatNeverComesHoldsNobody() throws {
        let socket = try acceptConnection()
        defer { socket.disconnect() }
        let thread = UUID().uuidString
        announce([thread], on: socket)
        try eventually("the board is there") { try gardener.boards().contains(branch + "/Board") }

        let request = message("wired.board.get_thread", ["wired.transaction": UInt32(7), "wired.board.thread": thread])
        let start = Date()
        XCTAssertTrue(gardener.socket.write(request))
        // The client is served meanwhile.
        XCTAssertTrue(try gardener.boards().contains("Welcome"))
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.9)
        let answer = try gardener.hear("wired.error", timeout: 5) { $0.uint32(forField: "wired.transaction") == 7 }
        XCTAssertEqual(answer.errorName, "wired.error.link_unreachable")

        // An answer that does not end is given up as well.
        let asked = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { asked.signal() }
            var requests: [UInt32] = []
            while requests.count < 2, let message = try? socket.readMessage(timeout: 5, enforceDeadline: true) {
                if message.name == "wired.federation.get_thread", let id = message.uint32(forField: "wired.transaction") { requests.append(id) }
            }
            guard let id = requests.last else { return }
            _ = socket.write(self.message("wired.federation.thread", ["wired.transaction": id, "wired.board.thread": thread, "wired.board.text": "x"]))
            for _ in 0..<(LinkLimits.posts + 100) {
                let post = self.message("wired.federation.post_list", ["wired.transaction": id])
                RelayedPost(uuid: UUID().uuidString, text: "x", nick: "x", icon: Data(), postDate: Date()).write(to: post, thread: thread)
                _ = socket.write(post)
            }
        }
        XCTAssertEqual(try gardener.refusal("wired.board.get_thread", ["wired.board.thread": thread]), "link_unreachable")
        XCTAssertEqual(asked.wait(timeout: .now() + 20), .success)
    }

    func testServerThatAsksAndNeverReads() throws {
        try gardener.addBoard("Local")
        try gardener.addThread("First", in: "Local", text: String(repeating: "word ", count: 20_000))
        try gardener.share("Local", with: [server.id])
        let socket = try connect()
        defer { socket.disconnect() }

        // It never reads again: the users of this server do not notice.
        let start = Date()
        for number in 0..<300 { try gardener.ask("wired.board.add_thread", ["wired.board.board": "Local", "wired.board.subject": "\(number)",
                                                                            "wired.board.text": String(repeating: "\(number) ", count: 5000)]) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
        XCTAssertEqual(try gardener.threads(in: "Local").count, 301)
    }

    // MARK: - Folders

    private func file(_ path: String, _ request: P7Message, directory: Bool = false, size: UInt64 = 1, share: String? = nil) -> P7Message {
        let message = message("wired.federation.file_list", ["wired.transaction": request.uint32(forField: "wired.transaction") ?? 0])
        var file = SharedFile(path: path, isDirectory: directory)
        file.size = size
        file.write(to: message, path: path)
        if let share { message.addParameter(field: "wired.federation.share", value: share) }
        return message
    }

    private func done(_ request: P7Message) -> P7Message {
        message("wired.federation.file_list.done", ["wired.transaction": request.uint32(forField: "wired.transaction") ?? 0])
    }

    private func offer(_ names: [String], ids: [String]? = nil, on socket: P7Socket) {
        _ = socket.write(message("wired.federation.folders", ["wired.federation.folder_ids": ids ?? names.map { _ in UUID().uuidString },
                                                              "wired.federation.folder_names": names]))
        announce([], on: socket)
    }

    /// Answers the questions about files until the connection ends.
    private func serve(_ socket: P7Socket, _ body: @escaping (P7Message) -> Void) {
        DispatchQueue.global().async {
            while let message = try? socket.readMessage(timeout: 20, enforceDeadline: true) {
                if message.name == "wired.send_ping" { _ = socket.write(self.message("wired.ping")) }
                if message.name == "wired.federation.list_directory" || message.name == "wired.federation.get_info" { body(message) }
            }
        }
    }

    private func list(_ path: String, recursive: Bool = false) throws -> [String] {
        try gardener.ask("wired.file.list_directory", ["wired.file.path": path, "wired.file.recursive": recursive])
            .compactMap { $0.string(forField: "wired.file.path") }
    }

    func testNamesOfFoldersThatLeadElsewhere() throws {
        let socket = try acceptConnection()
        defer { socket.disconnect() }
        offer(["..", ".", "", "a/b", "/etc", ".hidden", "Good", "good", "line\nbreak", String(repeating: "x", count: 3000), "../../Private"], on: socket)
        try eventually("the good one is there") { try list("/").contains("/" + branch) }
        serve(socket) { request in
            for name in ["../..", "Good", "/etc"] { _ = socket.write(self.file(name, request, directory: true, share: UUID().uuidString)) }
            _ = socket.write(self.done(request))
        }
        XCTAssertEqual(try list("/" + branch), ["/\(branch)/Good"])
    }

    func testAListThatSaysMoreThanWasAsked() throws {
        let socket = try acceptConnection()
        defer { socket.disconnect() }
        offer(["Good"], on: socket)
        try eventually("the folder is there") { try list("/").contains("/" + branch) }
        serve(socket) { request in
            let names = ["../x", "/etc/passwd", "..", ".", "", "a//b", ".wired", "Sub/b.txt", "Sub", "Sub/a.txt", "Sub/a.txt", "a.txt", "Else/where.txt",
                         "Sub/../../x", "new\nline", "Good", "x/"]
            for name in names { _ = socket.write(self.file(name, request, directory: name == "Sub", size: .max)) }
            // Answers to questions that nobody asked.
            _ = socket.write(self.message("wired.federation.file_list.done", ["wired.transaction": UInt32(0x8000_FFFF)]))
            _ = socket.write(self.message("wired.federation.file_list.done", ["wired.transaction": UInt32(3)]))
            _ = socket.write(self.message("wired.file.file_list", ["wired.file.path": "/x"]))
            _ = socket.write(self.done(request))
        }
        let root = "/\(branch)/Good/"
        XCTAssertEqual(try list(root, recursive: true), ["Sub", "Sub/a.txt", "a.txt", "Good"].map { root + $0 })
        XCTAssertEqual(try list(root), ["Sub", "a.txt", "Good"].map { root + $0 })
        XCTAssertEqual(try list(root + "Sub"), ["Sub/b.txt", "Sub/a.txt"].map { root + $0 })
        // Another file than the one that was asked for.
        XCTAssertEqual(try gardener.refusal("wired.file.get_info", ["wired.file.path": root + "other.txt"]), "internal_error")
        XCTAssertEqual(try gardener.ask("wired.file.get_info", ["wired.file.path": root + "a.txt"]).first?.uint64(forField: "wired.file.data_size"),
                       UInt64(Int64.max))
    }

    func testAListThatDoesNotEnd() throws {
        let socket = try acceptConnection()
        defer { socket.disconnect() }
        offer(["Good"], on: socket)
        try eventually("the folder is there") { try list("/").contains("/" + branch) }
        serve(socket) { request in
            // The first is never answered.
            guard request.string(forField: "wired.file.path") == "long" else { return }
            for number in 0...LinkLimits.listedFiles { _ = socket.write(self.file("long/\(number)", request)) }
        }
        let start = Date()
        XCTAssertEqual(try gardener.refusal("wired.file.list_directory", ["wired.file.path": "/\(branch)/Good/never"]), "link_unreachable")
        XCTAssertLessThan(Date().timeIntervalSince(start), 4)
        XCTAssertEqual(try gardener.refusal("wired.file.list_directory", ["wired.file.path": "/\(branch)/Good/long"]), "internal_error")
        XCTAssertEqual(try list("/" + branch), ["/\(branch)/Good"])
    }

    /// Opens a session as the hostile server would to download a file, and returns the answer.
    private func ask(_ share: String, _ path: String, from offset: UInt64 = 0, signed: [String]? = nil, purpose: LinkStatement.Purpose = .download,
                     with identity: ServerIdentity? = nil) throws -> (socket: P7Socket, answer: P7Message) {
        let own = try XCTUnwrap(App.serverController.serverIdentity?.fingerprints), identity = identity ?? self.identity!
        let socket = try LinkConnection.open(XCTUnwrap(ServerAddress("127.0.0.1:\(garden.port)")), as: .peer(server.id), password: server.password,
                                             expecting: own, spec: App.spec)
        let statement = try XCTUnwrap(LinkStatement(purpose, from: XCTUnwrap(identity.fingerprints), to: own, session: socket,
                                                    details: signed ?? [server.id, share, path, String(offset)]))
        let request = message("wired.federation.download_file", ["wired.federation.share": share, "wired.file.path": path, "wired.transfer.data_offset": offset])
        request.add(try XCTUnwrap(identity.linkProof(for: statement)))
        XCTAssertTrue(socket.write(request))
        return (socket, try socket.readMessage(timeout: 10, enforceDeadline: true))
    }

    func testDownloadingWhatIsNotShared() throws {
        let files = garden.filesURL
        for (path, text) in [("Shared/a.txt", "good"), ("Private/secret.txt", "secret"), ("Shared/.hidden", "secret")] {
            try FileManager.default.createDirectory(at: files.appendingPathComponent(path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: files.appendingPathComponent(path))
        }
        try FileManager.default.createSymbolicLink(at: files.appendingPathComponent("Shared/way"), withDestinationURL: files.appendingPathComponent("Private"))
        try gardener.ask("wired.federation.set_shares", ["wired.file.path": "/Shared", "wired.federation.links": [server.id]])
        let share = App.federationController.folderShares(with: server.id)[0].id

        func refusal(_ share: String, _ path: String) throws -> String? {
            let (socket, answer) = try ask(share, path)
            defer { socket.disconnect() }
            return answer.errorName
        }
        for path in ["../Private/secret.txt", "way/secret.txt", "way", ".hidden", "", "..", "/Private/secret.txt", "a.txt/", "./a.txt",
                     files.path + "/Private/secret.txt", "nothing"] {
            XCTAssertEqual(try refusal(share, path), "wired.error.file_not_found", path)
        }
        XCTAssertEqual(try refusal(UUID().uuidString.lowercased(), "a.txt"), "wired.error.file_not_found")

        let (socket, answer) = try ask(share, "a.txt")
        XCTAssertEqual(answer.name, "wired.transfer.download")
        // Where it is on this server is not said.
        XCTAssertEqual(answer.string(forField: "wired.file.path"), "a.txt")
        XCTAssertEqual(try socket.readOOB(timeout: 5), Data("good".utf8))
        socket.disconnect()

        // A signature of something else, or by someone else.
        for signed in [[server.id, share, "b.txt", "0"], [server.id, share, "a.txt", "1"], [server.id]] {
            let (socket, answer) = try ask(share, "a.txt", signed: signed)
            XCTAssertEqual(answer.errorName, "wired.error.permission_denied")
            socket.disconnect()
        }
        let (other, refused) = try ask(share, "a.txt", signed: [server.id], purpose: .hello)
        XCTAssertEqual(refused.errorName, "wired.error.permission_denied")
        other.disconnect()
        let folder = garden.rootURL.appendingPathComponent("thief")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (thief, mismatch) = try ask(share, "a.txt", with: XCTUnwrap(ServerIdentity(workingDirectory: folder.path)))
        XCTAssertEqual(mismatch.errorName, "wired.error.link_identity_mismatch")
        thief.disconnect()

        try gardener.ask("wired.federation.set_shares", ["wired.file.path": "/Shared", "wired.federation.links": [String]()])
        XCTAssertEqual(try refusal(share, "a.txt"), "wired.error.file_not_found")
    }

    /// Downloads that are opened and never read are bounded, and end with the share.
    func testManyDownloadsThatAreNeverRead() throws {
        let files = garden.filesURL.appendingPathComponent("Shared")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try Data(count: 0).write(to: files.appendingPathComponent("a.bin"))
        XCTAssertEqual(truncate(files.appendingPathComponent("a.bin").path, 2_000_000_000), 0)
        try gardener.ask("wired.federation.set_shares", ["wired.file.path": "/Shared", "wired.federation.links": [server.id]])
        let share = App.federationController.folderShares(with: server.id)[0].id
        var sockets: [P7Socket] = []
        defer { sockets.forEach { $0.disconnect() } }
        for _ in 0..<LinkLimits.downloads * 2 {
            let (socket, answer) = try ask(share, "a.bin")
            XCTAssertEqual(answer.name, "wired.transfer.download")
            sockets.append(socket)
        }
        let (extra, refused) = try ask(share, "a.bin")
        XCTAssertEqual(refused.errorName, "wired.error.internal_error")
        extra.disconnect()
        try gardener.ask("wired.federation.set_shares", ["wired.file.path": "/Shared", "wired.federation.links": [String]()])
        eventually("all are over") { App.transfersController.transfers.isEmpty }
    }

    /// It asks for files and reads nothing: there is always room for the users.
    func testAServerThatHoldsThePlacesOfTheOthers() throws {
        FederationTiming.current.transferStall = 6
        let files = garden.filesURL.appendingPathComponent("Shared")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try Data(count: 0).write(to: files.appendingPathComponent("a.bin"))
        XCTAssertEqual(truncate(files.appendingPathComponent("a.bin").path, 2_000_000_000), 0)
        try gardener.ask("wired.federation.set_shares", ["wired.file.path": "/Shared", "wired.federation.links": [server.id]])
        try gardener.ask("wired.settings.set_settings", ["wired.info.downloads": UInt32(4)])
        let share = App.federationController.folderShares(with: server.id)[0].id
        var sockets: [P7Socket] = [], waiting = 0
        defer { sockets.forEach { $0.disconnect() } }
        for _ in 0..<4 {
            let (socket, answer) = try ask(share, "a.bin")
            if answer.name == "wired.transfer.queue" { waiting += 1 }
            sockets.append(socket)
        }
        XCTAssertEqual(waiting, 2)
        let user = try TestClient(port: garden.port, username: "gardener", password: "secret")
        defer { user.close() }
        XCTAssertTrue(user.socket.write(message("wired.transfer.download_file", ["wired.transaction": UInt32(7), "wired.file.path": "/Shared/a.bin",
                                                                                 "wired.transfer.data_offset": UInt64(0), "wired.transfer.rsrc_offset": UInt64(0)])))
        var answer: P7Message
        repeat { answer = try user.socket.readMessage(timeout: 5, enforceDeadline: true) } while answer.uint32(forField: "wired.transaction") != 7
        XCTAssertEqual(answer.name, "wired.transfer.download")
        user.close()
        // Its places do not stay taken for an hour.
        let deadline = Date().addingTimeInterval(45)
        while !App.transfersController.transfers.isEmpty, Date() < deadline { usleep(200_000) }
        XCTAssertTrue(App.transfersController.transfers.isEmpty)
    }

    /// It takes what users write only as far as the system does by itself.
    func testAServerThatNeverReadsWhatIsWrittenThere() throws {
        FederationTiming.current.stall = 6
        let socket = try acceptConnection()
        defer { socket.disconnect() }
        let thread = UUID().uuidString
        _ = socket.write(message("wired.federation.shares", ["wired.federation.share_ids": [UUID().uuidString], "wired.federation.share_paths": ["Board"],
                                                             "wired.federation.writable_paths": ["Board"]]))
        _ = socket.write(header(uuid: thread))
        _ = socket.write(message("wired.federation.thread_headers.done"))
        try eventually("the board is there") { try gardener.board(branch + "/Board")?.bool(forField: "wired.board.writable") == true }

        socket.setReceiveBuffer(bytes: 8192)
        // It is there, and says so.
        DispatchQueue.global().async { while socket.write(self.message("wired.send_ping")) { usleep(500_000) } }
        // More than what the systems keep on the way.
        let writers = try (0..<4).map { number -> TestClient in
            garden.ensurePrivilegedUser(username: "writer\(number)", password: "secret")
            return try TestClient(port: garden.port, username: "writer\(number)", password: "secret")
        }
        defer { writers.forEach { $0.close() } }
        let start = Date()
        let text = Data((0..<750_000).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        try writers.forEach {
            XCTAssertEqual(try $0.refusal("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": text]), "link_unreachable")
        }
        XCTAssertEqual(try gardener.refusal("wired.board.get_thread", ["wired.board.thread": thread]), "link_unreachable")
        XCTAssertLessThan(Date().timeIntervalSince(start), 8, "nobody waits for what cannot leave")
        // Then it is left alone, and tried again: it may be better.
        let again = expectation(description: "connects again")
        DispatchQueue.global().async { [listener] in
            guard (try? listener?.accept()) != nil else { return }
            again.fulfill()
        }
        wait(for: [again], timeout: 12)
    }

    /// Plays the part of the server that sends a file.
    private func send(_ announced: UInt64, _ body: @escaping (P7Socket) -> Void) throws -> Result<Data, TestClient.Refusal> {
        let user = try TestClient(port: garden.port, username: "gardener", password: "secret")
        defer { user.close() }
        let request = message("wired.transfer.download_file", ["wired.transaction": UInt32(7), "wired.file.path": "/\(branch)/Good/a.bin",
                                                              "wired.transfer.data_offset": UInt64(0), "wired.transfer.rsrc_offset": UInt64(0)])
        DispatchQueue.global().async { [listener, identity, server] in
            guard let native = try? listener?.accept(), let server else { return }
            let socket = P7Socket(socket: native, spec: App.spec)
            let secret = Secret(server.password.sha256())
            socket.passwordProvider = secret
            socket.identityProvider = identity
            guard (try? socket.accept(compression: .ALL, cipher: .SECURE_ONLY, checksum: .SECURE_ONLY)) != nil,
                  (try? socket.readMessage(timeout: 5, enforceDeadline: true))?.name == "wired.federation.download_file" else { return XCTFail("No request") }
            _ = socket.write(self.message("wired.transfer.download", ["wired.file.path": "/elsewhere", "wired.transfer.data": announced,
                                                                      "wired.transfer.rsrc": UInt64(0), "wired.transfer.finderinfo": Data(count: 100_000)]))
            body(socket)
            socket.disconnect()
            withExtendedLifetime(secret) {}
        }
        XCTAssertTrue(user.socket.write(request))
        while true {
            let answer = try user.socket.readMessage(timeout: 20, enforceDeadline: true)
            guard answer.uint32(forField: "wired.transaction") == 7 else { continue }
            guard answer.name == "wired.transfer.download" else { return .failure(TestClient.Refusal(name: answer.errorName ?? "?")) }
            XCTAssertEqual(answer.string(forField: "wired.file.path"), "/\(branch)/Good/a.bin")
            XCTAssertLessThan(answer.data(forField: "wired.transfer.finderinfo")?.count ?? 0, 100)
            break
        }
        var data = Data()
        while data.count < Int(announced), let block = try? user.socket.readOOB(timeout: 10) { data += block }
        return .success(data)
    }

    func testAFileThatIsNotWhatWasAnnounced() throws {
        let control = try acceptConnection()
        defer { control.disconnect() }
        serve(control) { _ in }
        offer(["Good"], on: control)
        try eventually("the folder is there") { try list("/").contains("/" + branch) }
        // Longer than announced.
        XCTAssertEqual(try send(10) { try? $0.writeOOB(data: Data(count: 1000), timeout: 5) }.get(), Data())
        // Shorter.
        XCTAssertEqual(try send(10) { try? $0.writeOOB(data: Data(count: 4), timeout: 5) }.get(), Data(count: 4))
        // A small message that would fill the memory once decompressed.
        XCTAssertEqual(try send(1_000_000_000) { try? $0.writeOOB(data: Data(count: 200_000_000), timeout: 5) }.get(), Data())
        // An impossible size.
        XCTAssertEqual(try send(.max) { _ in }, .failure(TestClient.Refusal(name: "wired.error.internal_error")))
        eventually("nothing remains") { App.transfersController.transfers.isEmpty && App.federationController.link(self.server.id)?.folders.relays.isEmpty == true }
        XCTAssertEqual(try list("/" + branch), ["/\(branch)/Good"])
    }

    // MARK: - Writing

    /// What the user wrote may have been recorded: sent again, it says that it is the same.
    func testAnswerThatIsLostDoesNotMakeTwoPosts() throws {
        let socket = try acceptConnection()
        defer { socket.disconnect() }
        let thread = UUID().uuidString
        _ = socket.write(message("wired.federation.shares", ["wired.federation.share_ids": [UUID().uuidString], "wired.federation.share_paths": ["Board"],
                                                             "wired.federation.writable_paths": ["Board"]]))
        _ = socket.write(header(uuid: thread))
        _ = socket.write(message("wired.federation.thread_headers.done"))
        try eventually("the board is there") { try gardener.board(branch + "/Board")?.bool(forField: "wired.board.writable") == true }

        func submission(_ text: String, answer: String?) throws -> String? {
            let received = DispatchSemaphore(value: 0)
            var submission: String?
            DispatchQueue.global().async {
                defer { received.signal() }
                while let message = try? socket.readMessage(timeout: 5, enforceDeadline: true) {
                    guard message.name == "wired.federation.submit_post" else { continue }
                    submission = message.uuid(forField: "wired.federation.submission")
                    guard let answer, let id = message.uint32(forField: "wired.transaction") else { return }
                    let reply = answer == "okay" ? P7Message(withName: "wired.okay", spec: App.spec) : FederationController.error("wired.error." + answer, spec: App.spec)
                    reply.addParameter(field: "wired.transaction", value: id)
                    _ = socket.write(reply)
                    return
                }
            }
            let refusal = try gardener.refusal("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": text])
            switch answer {
            case nil: XCTAssertEqual(refusal, "link_unreachable")
            case "okay": XCTAssertNil(refusal)
            // Only the errors that make sense here are passed on.
            case "account_exists": XCTAssertEqual(refusal, "internal_error")
            default: XCTAssertEqual(refusal, answer)
            }
            received.wait()
            return submission
        }
        let first = try XCTUnwrap(submission("Hello", answer: nil))
        XCTAssertEqual(try submission("Hello", answer: nil), first)
        XCTAssertNotEqual(try submission("Something else", answer: "account_exists"), first)
        XCTAssertEqual(try submission("Hello", answer: "okay"), first)
        XCTAssertNotEqual(try submission("Hello", answer: "link_busy"), first)
    }

    func testAnotherServerWritesOnlyWhereItMay() throws {
        for board in ["Open", "Closed", "Private"] { try gardener.addBoard(board) }
        let open = try gardener.addThread("Open", in: "Open"), closed = try gardener.addThread("Closed", in: "Closed")
        let hidden = try gardener.addThread("Private", in: "Private")
        try gardener.share("Open", with: [server.id], writable: true)
        try gardener.share("Closed", with: [server.id], writable: false)
        let socket = try connect()
        defer { socket.disconnect() }
        let mallory = Data(repeating: 1, count: 24), other = Data(repeating: 2, count: 24)
        var transaction: UInt32 = 0
        func submit(_ name: String, _ fields: [String: Any], by author: Data? = nil) throws -> String? {
            transaction += 1
            let all: [String: Any] = ["wired.transaction": transaction, "wired.federation.author_id": author ?? mallory, "wired.user.nick": "Mallory",
                                      "wired.federation.submission": UUID().uuidString]
            XCTAssertTrue(socket.write(message("wired.federation.submit_" + name, all.merging(fields) { $1 })))
            while true {
                let reply = try socket.readMessage(timeout: 5, enforceDeadline: true)
                guard reply.uint32(forField: "wired.transaction") == transaction else { continue }
                return reply.errorName?.replacingOccurrences(of: "wired.error.", with: "")
            }
        }
        let text = ["wired.board.text": "x"]
        func post(_ thread: String, _ fields: [String: Any] = [:], by author: Data? = nil) throws -> String? {
            try submit("post", ["wired.board.thread": thread, "wired.board.text": "x"].merging(fields) { $1 }, by: author)
        }
        func thread(_ board: String) throws -> String? { try submit("thread", ["wired.board.board": board, "wired.board.subject": "x", "wired.board.text": "x"]) }

        XCTAssertEqual(try post(closed), "permission_denied")
        XCTAssertEqual(try post(hidden), "thread_not_found")
        XCTAssertEqual(try post(UUID().uuidString), "thread_not_found")
        XCTAssertEqual(try thread("Closed"), "permission_denied")
        XCTAssertEqual(try thread("Private"), "board_not_found")
        XCTAssertEqual(try submit("edit", text.merging(["wired.board.thread": open]) { $1 }), "permission_denied")
        XCTAssertEqual(try submit("delete", ["wired.board.thread": open]), "permission_denied")
        XCTAssertEqual(try post(open, by: Data([1])), "invalid_message")
        XCTAssertEqual(try post(open, ["wired.user.nick": "\u{202E}\n"]), "invalid_message")
        // It cannot take the place of what exists: what it proposes is not the identifier.
        XCTAssertEqual(try gardener.posts(open).count, 0)
        XCTAssertNil(try post(open, ["wired.federation.submission": hidden]))
        XCTAssertEqual(try gardener.posts(open).count, 1)
        XCTAssertEqual(try gardener.texts(hidden), ["Text"])

        // Once, however many times it is said; and by its author only.
        let proposal = UUID().uuidString, mine = SubmissionIdentifier.derived(from: proposal.lowercased(), of: server.fingerprints.identity)
        for _ in 0..<3 { XCTAssertNil(try post(open, ["wired.federation.submission": proposal])) }
        XCTAssertEqual(try post(open, ["wired.federation.submission": proposal], by: other), "invalid_message")
        XCTAssertEqual(try gardener.posts(open).count, 2)
        let edit = ["wired.board.thread": open, "wired.board.post": mine, "wired.board.text": "changed"]
        XCTAssertEqual(try submit("edit", edit, by: other), "permission_denied")
        XCTAssertEqual(try submit("edit", edit.merging(["wired.board.thread": closed]) { $1 }), "permission_denied")
        XCTAssertNil(try submit("edit", edit))
        XCTAssertEqual(try gardener.texts(open), ["Text", "x", "changed"])

        // Written with an earlier version, under the identifier that was proposed: still its author's, and theirs only.
        let former = UUID().uuidString.lowercased(), login = RemoteLogin(server: server.fingerprints.identity, author: mallory).login
        XCTAssertNotNil(App.boardsController.addThread(board: "Open", subject: "Former", text: "x", nick: "Mallory", login: login, icon: Data(), uuid: former,
                                                       origin: server.name))
        XCTAssertEqual(try submit("edit", text.merging(["wired.board.thread": former]) { $1 }, by: other), "permission_denied")
        XCTAssertNil(try submit("edit", ["wired.board.thread": former, "wired.board.subject": "Former", "wired.board.text": "again"]))
        XCTAssertEqual(try gardener.texts(former), ["again"])
        XCTAssertNil(try submit("delete", ["wired.board.thread": former]))

        // It writes too much: it is told so, and the others go on.
        var refusal: String?
        for _ in 0..<200 where refusal == nil { refusal = try post(open) }
        XCTAssertEqual(refusal, "link_busy")
        XCTAssertTrue(try gardener.boards().contains("Open"))

        // The link is undone: nothing comes in any more, what was written stays with its name.
        try gardener.ask("wired.federation.unlink", ["wired.federation.link": server.id])
        XCTAssertEqual(try gardener.posts(open).first?.string(forField: "wired.federation.author"), "Hostile")
    }

    // MARK: - Chats

    /// A server that joins a chat of this one, and does there what no user could.
    func testAnotherServerInAChat() throws {
        try gardener.share(chat: 1, with: [server.id])
        try gardener.join(1)
        let socket = try connect()
        defer { socket.disconnect() }
        let share = try XCTUnwrap(App.federationController.link(server.id)?.chats[1]?.id)
        var transaction: UInt32 = 0
        func ask(_ name: String, _ person: UInt32, _ fields: [String: Any] = [:]) throws -> String? {
            transaction += 1
            let all: [String: Any] = ["wired.transaction": transaction, "wired.federation.chat": share, "wired.federation.person": person]
            XCTAssertTrue(socket.write(message("wired.federation.chat_" + name, all.merging(fields) { $1 })))
            while true {
                let reply = try socket.readMessage(timeout: 5, enforceDeadline: true)
                guard reply.uint32(forField: "wired.transaction") == transaction else { continue }
                return reply.errorName?.replacingOccurrences(of: "wired.error.", with: "")
            }
        }
        func card(_ nick: String, _ author: UInt8 = 1) -> [String: Any] {
            ["wired.user.nick": nick, "wired.user.status": "", "wired.user.idle": false, "wired.federation.author_id": Data(repeating: author, count: 24)]
        }
        let say: [String: Any] = ["wired.chat.say": "x"]

        // Nobody speaks for somebody who is not there: least of all a user of this server.
        for person in [gardener.id, 7] { XCTAssertEqual(try ask("say", person, say), "not_on_chat") }
        XCTAssertEqual(try ask("join", 7, card("\u{202E}\n")), "invalid_message")
        XCTAssertEqual(try ask("join", 7, card("x").merging(["wired.federation.author_id": Data([1])]) { $1 }), "invalid_message")
        // A chat that is not shared is like one that does not exist.
        XCTAssertEqual(try ask("join", 7, card("x").merging(["wired.federation.chat": UUID().uuidString]) { $1 }), "chat_not_found")
        XCTAssertNil(try ask("join", gardener.id, card("Mallory")))
        let mallory = try XCTUnwrap(gardener.hear("wired.chat.user_join").uint32(forField: "wired.user.id"))
        XCTAssertNotEqual(mallory, gardener.id)
        XCTAssertNil(try ask("say", gardener.id, say))
        XCTAssertEqual(try gardener.hear("wired.chat.say").uint32(forField: "wired.user.id"), mallory)
        // The same number for somebody else is somebody else.
        XCTAssertNil(try ask("join", gardener.id, card("Trudy", 2)))
        XCTAssertEqual(try gardener.hear("wired.chat.user_leave").uint32(forField: "wired.user.id"), mallory)
        XCTAssertNotEqual(try gardener.hear("wired.chat.user_join").uint32(forField: "wired.user.id"), mallory)
        XCTAssertEqual(try ask("say", gardener.id, ["wired.chat.say": " \n"]), "invalid_message")
        XCTAssertEqual(try ask("say", gardener.id, ["wired.chat.say": String(repeating: "x", count: LinkLimits.chatText + 1)]), "invalid_message")
        XCTAssertEqual(try ask("reaction", gardener.id, ["wired.chat.message.id": UUID().uuidString, "wired.chat.reaction.emoji": "👍",
                                                         "wired.federation.added": true]), "invalid_message")
        // What this server alone says means nothing from another.
        for name in ["kick", "topic", "users"] {
            XCTAssertEqual(try ask(name, gardener.id, ["wired.federation.own_person": gardener.id, "wired.chat.topic.topic": "x"]), "unrecognized_message", name)
        }

        // It says too much: it is told so, and the others go on.
        var refusal: String?
        for _ in 0..<100 where refusal == nil { refusal = try ask("say", gardener.id, say) }
        XCTAssertEqual(refusal, "link_busy")
        try gardener.ask("wired.chat.send_say", ["wired.chat.id": UInt32(1), "wired.chat.say": "Calm"])

        // Closed: its people leave at once, and nothing more comes in.
        gardener.forget()
        try gardener.share(chat: 1, with: [])
        _ = try gardener.hear("wired.chat.user_leave")
        XCTAssertEqual(try ask("typing", gardener.id, ["wired.chat.typing": true]), "chat_not_found")
        XCTAssertNil(App.federationController.people(inChat: 1).first)
    }

    func testCrowdAndDeafServer() throws {
        try gardener.share(chat: 1, with: [server.id])
        try gardener.join(1)
        let socket = try connect()
        defer { socket.disconnect() }
        let share = try XCTUnwrap(App.federationController.link(server.id)?.chats[1]?.id)
        DispatchQueue.global().async {
            for person in 0..<UInt32(LinkLimits.people + 100) {
                _ = socket.write(self.message("wired.federation.chat_join", [
                    "wired.federation.chat": share, "wired.federation.person": person, "wired.user.nick": "\(person)", "wired.user.status": "", "wired.user.idle": false,
                    "wired.user.icon": Data(repeating: 1, count: 40_000), "wired.federation.author_id": Data(repeating: 1, count: 24)
                ]))
            }
        }
        try eventually("some are there") { App.federationController.people(inChat: 1).count > 100 }
        // It does not read what is said: nobody waits for it, and it does not fill the memory.
        let start = Date()
        // Those beyond the pace of a user are dropped without an answer.
        for number in 0..<30 {
            _ = gardener.socket.write(message("wired.chat.send_say", ["wired.chat.id": UInt32(1), "wired.chat.say": String(repeating: "\(number)", count: 15_000)]))
        }
        XCTAssertEqual(try gardener.chats().count, 1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    /// A server that shares a chat, and says anything about it.
    func testNonsenseAboutAChat() throws {
        let socket = try acceptConnection()
        defer { socket.disconnect() }
        let share = UUID().uuidString
        let tooMany = (0..<200).map { _ in UUID().uuidString }
        func about(_ name: String, _ fields: [String: Any]) { _ = socket.write(message("wired.federation.chat_" + name, ["wired.federation.chat": share].merging(fields) { $1 })) }
        _ = socket.write(message("wired.federation.chats", ["wired.federation.chat_ids": tooMany, "wired.federation.chat_names": tooMany]))
        try eventually("not all are there") { try gardener.chats().count == 1 + LinkLimits.chats }
        _ = socket.write(message("wired.federation.chats", ["wired.federation.chat_ids": [share, share, "x"], "wired.federation.chat_names": ["Lounge\u{202E}", "Again", "No"],
                                                            "wired.federation.writable_chats": [share]]))
        try eventually("one is there") { try gardener.chats().count == 2 }
        let chat = try XCTUnwrap(gardener.chats().last)
        XCTAssertEqual(chat.string(forField: "wired.chat.name"), "Lounge")
        let number = try XCTUnwrap(chat.uint32(forField: "wired.chat.id"))
        let card: [String: Any] = ["wired.user.nick": "Mallory", "wired.user.status": "", "wired.user.idle": false]

        // Nobody is in it: nobody is told anything, and nothing is kept.
        about("join", card.merging(["wired.federation.person": UInt32(1)]) { $1 })
        about("say", ["wired.federation.person": UInt32(1), "wired.chat.say": "Nobody hears"])
        XCTAssertEqual(try gardener.refusal("wired.chat.join_chat", ["wired.chat.id": number]), "link_unreachable", "it does not answer")
        XCTAssertTrue(App.federationController.people(inChat: number).isEmpty)

        let received = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { received.signal() }
            var isFirst = true
            while let message = try? socket.readMessage(timeout: 5, enforceDeadline: true) {
                guard message.name == "wired.federation.chat_join", let id = message.uint32(forField: "wired.transaction") else { continue }
                // Nobody waits for the first one any more.
                guard !isFirst else {
                    isFirst = false
                    continue
                }
                about("users", card.merging(["wired.federation.person": self.gardener.id]) { $1 })
                about("users.done", [:])
                let okay = P7Message(withName: "wired.okay", spec: App.spec)
                okay.addParameter(field: "wired.transaction", value: id)
                _ = socket.write(okay)
                return
            }
        }
        XCTAssertEqual(try gardener.join(number).count, 2)
        received.wait()
        gardener.forget()

        // It cannot make a user of this server say, leave or change anything outside this chat.
        let mallory = try XCTUnwrap(App.federationController.people(inChat: number).first?.id)
        XCTAssertNotEqual(mallory, gardener.id)
        about("say", ["wired.federation.person": UInt32(99), "wired.chat.say": "x"])
        about("say", ["wired.federation.own_person": UInt32(99), "wired.chat.say": "x"])
        about("leave", ["wired.federation.person": UInt32(99)])
        about("kick", ["wired.federation.own_person": UInt32(99), "wired.user.disconnect_message": ""])
        about("reaction", ["wired.chat.message.id": UUID().uuidString, "wired.chat.reaction.emoji": "👍", "wired.chat.reaction.count": UInt32(1),
                           "wired.federation.added": true, "wired.user.nick": "x"])
        about("say", ["wired.federation.person": gardener.id, "wired.chat.say": "Last", "wired.chat.message.id": "not a number"])
        let last = try gardener.hear("wired.chat.say")
        XCTAssertEqual(last.string(forField: "wired.chat.say"), "Last")
        XCTAssertEqual(last.uint32(forField: "wired.user.id"), mallory)
        XCTAssertNil(last.string(forField: "wired.chat.message.id"))
        XCTAssertEqual(gardener.heard.compactMap(\.name), [])
    }
}
