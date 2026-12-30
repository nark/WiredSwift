import Foundation
import XCTest
import GRDB
import WiredSwift
@testable import wired3Lib

/// Two real servers: The Workshop, in a process of its own, and Shared Garden, in this one.
final class FederationIntegrationTests: SerializedIntegrationTestCase {
    private var garden: IntegrationServerRuntime!
    private var workshop: ServerProcess!
    private var gardener: TestClient!
    private var worker: TestClient!
    private let branch = "Shared by The Workshop"

    private var gardenAddress: String { "127.0.0.1:\(garden.port)" }

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Before the server starts: each link reads them once.
        FederationTiming.current = FederationTiming(connect: 3, reply: 5, linking: 20, firstRetry: 0.2, longestRetry: 1, refusedRetry: 3600,
                                                    ping: 1, silence: 5, grace: 0.3, thread: 3)
        garden = try IntegrationServerRuntime()
        workshop = try ServerProcess(name: "The Workshop")
        try garden.start()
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

    private func signIn(specPath: String? = nil) throws -> TestClient {
        try TestClient(port: garden.port, username: "gardener", password: "secret", specPath: specPath)
    }

    /// The Workshop invites, Shared Garden accepts.
    /// - Returns: The number of the link.
    @discardableResult
    private func link() throws -> String {
        let code = try XCTUnwrap(worker.invite(address: workshop.address).string(forField: "wired.federation.code"))
        XCTAssertNil(try accept(code))
        let link = try XCTUnwrap(gardener.links().first?.uuid(forField: "wired.federation.link"))
        try eventually("both servers are connected") { try state(gardener) == 0 && state(worker) == 0 }
        return link
    }

    private func accept(_ code: String, from address: String? = nil) throws -> String? {
        try gardener.refusal("wired.federation.accept_invitation",
                             ["wired.federation.code": code, "wired.federation.address": address ?? gardenAddress])
    }

    private func state(_ client: TestClient) throws -> UInt32? {
        try client.links().first?.enumeration(forField: "wired.federation.state")
    }

    /// Links the servers and shares a board that has a thread.
    private func share() throws -> (link: String, thread: String) {
        let link = try self.link()
        try worker.addBoard("Tools")
        let thread = try worker.addThread("Lathes", in: "Tools", text: "Which one?")
        try worker.share("Tools", with: [link])
        try eventually("the board is there") { try gardener.boards().contains("\(branch)/Tools") }
        return (link, thread)
    }

    // MARK: - Linking

    func testInvitationLinksBothServers() throws {
        let invitation = try worker.invite(address: workshop.address)
        XCTAssertEqual(try worker.ask("wired.federation.list_invitations").count, 1)
        // The link says the same as the code.
        XCTAssertNil(try accept(XCTUnwrap(invitation.string(forField: "wired.federation.url"))))
        XCTAssertEqual(try worker.ask("wired.federation.list_invitations").count, 0)

        let here = try XCTUnwrap(gardener.links().first), there = try XCTUnwrap(worker.links().first)
        XCTAssertEqual(here.uuid(forField: "wired.federation.link"), there.uuid(forField: "wired.federation.link"))
        XCTAssertEqual(here.string(forField: "wired.federation.name"), "The Workshop")
        XCTAssertEqual(here.string(forField: "wired.federation.address"), workshop.address)
        XCTAssertEqual(there.string(forField: "wired.federation.name"), "Integration Test Server")
        XCTAssertEqual(there.string(forField: "wired.federation.address"), gardenAddress)
        XCTAssertEqual(there.string(forField: "wired.federation.fingerprint"), App.serverController.serverIdentity?.fingerprint)
        XCTAssertEqual(here.bool(forField: "wired.federation.shown"), true)
        XCTAssertEqual(there.bool(forField: "wired.federation.shown"), true)
        try eventually("both servers are connected") { try state(gardener) == 0 && state(worker) == 0 }
        _ = try worker.hear("wired.federation.links_changed")

        // Servers are no users.
        XCTAssertEqual(App.clientsController.connectedClientsSnapshot().count, 1)
        // The secrets are for the account of the server only.
        let mode = try FileManager.default.attributesOfItem(atPath: garden.dbPath)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        for secret in [App.federationController.currentLinks[0].server.password] { XCTAssertFalse(workshop.log.contains(secret)) }
    }

    func testInvitationServesOnce() throws {
        let code = try XCTUnwrap(worker.invite(address: workshop.address).string(forField: "wired.federation.code"))
        XCTAssertNil(try accept(code))
        XCTAssertEqual(try accept(code), "invitation_used")
        XCTAssertEqual(try gardener.links().count, 1)
        XCTAssertEqual(try worker.links().count, 1)
    }

    func testCancelledInvitation() throws {
        let invitation = try worker.invite(address: workshop.address)
        let number = try XCTUnwrap(invitation.uuid(forField: "wired.federation.invitation"))
        try worker.ask("wired.federation.cancel_invitation", ["wired.federation.invitation": number])
        XCTAssertEqual(try accept(XCTUnwrap(invitation.string(forField: "wired.federation.code"))), "invitation_cancelled")
        XCTAssertEqual(try worker.refusal("wired.federation.cancel_invitation", ["wired.federation.invitation": number]), "invitation_cancelled")
        XCTAssertEqual(try gardener.links().count, 0)
    }

    func testExpiredInvitation() throws {
        // Made here, a day too early: the server in this process is the one that invites.
        let (invitation, _) = try XCTUnwrap(App.federationController.createInvitation(address: XCTUnwrap(ServerAddress(gardenAddress)), name: "Garden"))
        try App.databaseController.dbQueue.write { db in
            try db.execute(sql: "UPDATE federation_invitations SET created_at = created_at - 86401, expires_at = expires_at - 86401")
        }
        let refusal = try worker.refusal("wired.federation.accept_invitation",
                                         ["wired.federation.code": invitation.code, "wired.federation.address": workshop.address])
        XCTAssertEqual(refusal, "invitation_expired")
        XCTAssertEqual(try gardener.ask("wired.federation.list_invitations").count, 0)
        XCTAssertEqual(try worker.links().count, 0)
    }

    func testWrongTokenWrongIdentityAndUnreachable() throws {
        let code = try XCTUnwrap(worker.invite(address: workshop.address).string(forField: "wired.federation.code"))
        let real = try XCTUnwrap(ServerInvitation(code))
        func accept(token: Data? = nil, address: ServerAddress? = nil, fingerprints: ServerFingerprints? = nil) throws -> String? {
            let forged = ServerInvitation(number: real.number, token: token ?? real.token, address: address ?? real.address,
                                          fingerprints: fingerprints ?? real.fingerprints, name: "x")
            return try self.accept(XCTUnwrap(forged).code)
        }
        XCTAssertEqual(try accept(token: Data(repeating: 1, count: 32)), "invitation_invalid")
        let other = String(repeating: "a", count: 64)
        XCTAssertEqual(try accept(fingerprints: ServerFingerprints(identity: other, postQuantum: real.fingerprints.postQuantum)), "link_identity_mismatch")
        XCTAssertEqual(try accept(fingerprints: ServerFingerprints(identity: real.fingerprints.identity, postQuantum: other)), "link_identity_mismatch")
        XCTAssertEqual(try accept(address: ServerAddress(host: "127.0.0.1", port: findAvailableLoopbackPort())), "link_unreachable")
        XCTAssertEqual(try self.accept("WIRED1ABC"), "invitation_invalid")
        // Failures do not use the invitation, nor keep the users of the address away.
        XCTAssertNil(try self.accept(code))
        worker.close()
        worker = try workshop.signIn()
    }

    func testWrongTokensDoNotBanTheAddress() throws {
        let number = UUID().uuidString.lowercased()
        let fingerprints = try XCTUnwrap(App.serverController.serverIdentity?.fingerprints)
        for _ in 0..<12 {
            XCTAssertThrowsError(try LinkConnection.open(XCTUnwrap(ServerAddress(gardenAddress)), as: .link(number), password: "wrong",
                                                         expecting: fingerprints, spec: App.spec))
        }
        eventually("the failures are counted") { App.federationController.attempts.isHeldBack("127.0.0.1") }
        XCTAssertFalse(App.serverController.isRateLimited(ip: "127.0.0.1"))
        let client = try signIn()
        client.close()
    }

    func testCallbackRefusedKeepsTheInvitation() throws {
        let code = try XCTUnwrap(worker.invite(address: workshop.address).string(forField: "wired.federation.code"))
        XCTAssertEqual(try accept(code, from: "127.0.0.1:\(findAvailableLoopbackPort())"), "link_callback_failed")
        // Another server answers there: this one does not have the identity of Shared Garden.
        XCTAssertEqual(try accept(code, from: workshop.address), "link_callback_failed")
        XCTAssertEqual(try worker.links().count, 0)
        XCTAssertNil(try accept(code))
    }

    func testServerDoesNotLinkWithItself() throws {
        let code = try XCTUnwrap(gardener.invite(address: gardenAddress).string(forField: "wired.federation.code"))
        XCTAssertEqual(try accept(code), "invitation_invalid")
    }

    func testManagingLinksNeedsThePrivilege() throws {
        garden.ensurePrivilegedUser(username: "visitor", password: "visitor", without: ["wired.account.settings.set_settings"])
        let visitor = try TestClient(port: garden.port, username: "visitor", password: "visitor")
        defer { visitor.close() }
        let link = UUID().uuidString
        for (name, fields) in [("create_invitation", ["wired.federation.address": "a.example"]), ("list_invitations", [:]), ("list_links", [:]),
                               ("cancel_invitation", ["wired.federation.invitation": link]), ("unlink", ["wired.federation.link": link]),
                               ("accept_invitation", ["wired.federation.code": "x", "wired.federation.address": "a"]),
                               ("show_link", ["wired.federation.link": link]), ("get_shares", ["wired.board.board": "Welcome"]),
                               ("set_shares", ["wired.board.board": "Welcome", "wired.federation.links": link])] {
            XCTAssertEqual(try visitor.refusal("wired.federation." + name, fields.mapValues { $0 as Any }), "permission_denied", name)
        }
        // What servers say to each other means nothing from a client.
        XCTAssertEqual(try gardener.refusal("wired.federation.get_thread", ["wired.board.thread": link]), "unrecognized_message")
    }

    // MARK: - Reading

    func testReadingASharedBoard() throws {
        let (link, thread) = try share()
        XCTAssertEqual(try worker.ask("wired.federation.get_shares", ["wired.board.board": "Tools"]).first?.stringList(forField: "wired.federation.links"), [link])

        let boards = try gardener.ask("wired.board.get_boards")
        let root = try XCTUnwrap(boards.first { $0.string(forField: "wired.board.board") == branch })
        let board = try XCTUnwrap(boards.first { $0.string(forField: "wired.board.board") == "\(branch)/Tools" })
        for message in [root, board] {
            XCTAssertEqual(message.string(forField: "wired.federation.origin"), "The Workshop")
            XCTAssertEqual(message.bool(forField: "wired.federation.available"), true)
            XCTAssertEqual(message.bool(forField: "wired.board.writable"), false)
        }
        XCTAssertNil(boards.first { $0.string(forField: "wired.board.board") == "Welcome" }?.string(forField: "wired.federation.origin"))

        let header = try XCTUnwrap(gardener.threads(in: "\(branch)/Tools").first)
        XCTAssertEqual(header.string(forField: "wired.board.subject"), "Lathes")
        XCTAssertEqual(header.string(forField: "wired.user.nick"), "Inès")
        XCTAssertEqual(header.string(forField: "wired.federation.author"), "The Workshop")
        XCTAssertEqual(header.bool(forField: "wired.board.own_thread"), false)
        XCTAssertTrue(try gardener.ask("wired.board.get_threads").contains { $0.uuid(forField: "wired.board.thread")?.lowercased() == thread.lowercased() })

        try worker.ask("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "The small one"])
        try worker.ask("wired.board.add_reaction", ["wired.board.thread": thread, "wired.board.reaction.emoji": "👍"])
        try eventually("the thread is complete") { try gardener.texts(thread) == ["Which one?", "The small one"] }
        try eventually("the reaction is there") {
            try gardener.ask("wired.board.get_reactions", ["wired.board.thread": thread]).first?.string(forField: "wired.board.reaction.emoji") == "👍"
        }
        let info = try XCTUnwrap(gardener.ask("wired.board.get_board_info", ["wired.board.board": branch]).first)
        XCTAssertEqual(info.bool(forField: "wired.board.everyone.write"), false)
    }

    func testChangesAtTheOriginAreAnnounced() throws {
        let (link, thread) = try share()
        let board = "\(branch)/Tools"

        let second = try worker.addThread("Saws", in: "Tools", text: "Band or circular?")
        let added = try gardener.hear("wired.board.thread_added")
        XCTAssertEqual(added.string(forField: "wired.board.board"), board)
        XCTAssertEqual(added.string(forField: "wired.board.text"), "Band or circular?")
        XCTAssertEqual(added.string(forField: "wired.federation.author"), "The Workshop")

        try worker.ask("wired.board.edit_thread", ["wired.board.thread": thread, "wired.board.subject": "Old lathes", "wired.board.text": "Which?"])
        _ = try gardener.hear("wired.board.thread_changed") { $0.string(forField: "wired.board.subject") == "Old lathes" }
        XCTAssertEqual(try gardener.texts(thread), ["Which?"])

        try worker.ask("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "This one"])
        let posted = try gardener.hear("wired.board.thread_changed") { $0.string(forField: "wired.board.text") == "This one" }
        XCTAssertEqual(posted.uint32(forField: "wired.board.replies"), 1)
        XCTAssertEqual(try gardener.texts(thread), ["Which?", "This one"])

        let post = try XCTUnwrap(posted.uuid(forField: "wired.board.post"))
        try worker.ask("wired.board.edit_post", ["wired.board.post": post, "wired.board.text": "That one"])
        _ = try gardener.hear("wired.board.thread_changed") { $0.string(forField: "wired.board.text") == "That one" }
        XCTAssertEqual(try gardener.texts(thread), ["Which?", "That one"])
        try worker.ask("wired.board.delete_post", ["wired.board.post": post])
        _ = try gardener.hear("wired.board.thread_changed") { $0.uint32(forField: "wired.board.replies") == 0 }
        XCTAssertEqual(try gardener.texts(thread), ["Which?"])

        try worker.ask("wired.board.delete_thread", ["wired.board.thread": second])
        _ = try gardener.hear("wired.board.thread_deleted")
        XCTAssertEqual(try gardener.refusal("wired.board.get_thread", ["wired.board.thread": second]), "thread_not_found")

        try worker.ask("wired.board.rename_board", ["wired.board.board": "Tools", "wired.board.new_board": "Machines"])
        _ = try gardener.hear("wired.board.board_added") { $0.string(forField: "wired.board.board") == "\(self.branch)/Machines" }
        XCTAssertEqual(try gardener.subjects(in: "\(branch)/Machines"), ["Old lathes"])
        XCTAssertFalse(try gardener.boards().contains(board))
        XCTAssertEqual(try worker.ask("wired.federation.get_shares", ["wired.board.board": "Machines"]).first?.stringList(forField: "wired.federation.links"), [link])

        try worker.ask("wired.board.delete_board", ["wired.board.board": "Machines"])
        try eventually("nothing is shared any more") { try !gardener.boards().contains { $0.hasPrefix(branch) } }
        XCTAssertEqual(try gardener.links().first?.uint32(forField: "wired.federation.offered"), 0)
    }

    func testPrivateBoardsDoNotLeak() throws {
        let (link, _) = try share()
        try worker.addBoard("Tools/Staff", everyone: false)
        try worker.addBoard("Tools/Staff/Open")
        try worker.addBoard("Tools/Wood")
        try worker.addBoard("Elsewhere")
        let secret = try worker.addThread("Salaries", in: "Tools/Staff")
        let elsewhere = try worker.addThread("Nothing to see", in: "Elsewhere")
        try eventually("the open board is there") { try gardener.boards().contains("\(branch)/Tools/Wood") }
        XCTAssertEqual(try gardener.boards().filter { $0.hasPrefix(branch) }, [branch, "\(branch)/Tools", "\(branch)/Tools/Wood"])
        XCTAssertFalse(try gardener.ask("wired.board.get_threads").contains { $0.string(forField: "wired.board.subject") == "Salaries" })

        // A server that asks for it by its identifier learns nothing, not even that it exists.
        let outgoing = try XCTUnwrap(App.federationController.link(link.lowercased())?.outgoing)
        for thread in [secret, elsewhere, UUID().uuidString] {
            let answered = expectation(description: "answered")
            outgoing.read(thread: thread.lowercased(), for: "gardener") { content in
                XCTAssertNil(content)
                answered.fulfill()
            }
            wait(for: [answered], timeout: 5)
        }

        // Ticked itself, it is shared, with the boards below it that everyone reads.
        try worker.share("Tools/Staff", with: [link])
        try eventually("the ticked board is there") { try gardener.boards().contains("\(branch)/Tools/Staff/Open") }
        XCTAssertEqual(try gardener.subjects(in: "\(branch)/Tools/Staff"), ["Salaries"])
        try worker.share("Tools/Staff", with: [])
        try eventually("it is gone") { try !gardener.boards().contains { $0.contains("Staff") } }

        // One that stops being for everyone goes as well, and so does a thread moved out.
        try worker.ask("wired.board.set_board_info", TestClient.permissions("Tools/Wood", everyone: false))
        try eventually("the restricted board is gone") { try !gardener.boards().contains("\(branch)/Tools/Wood") }
        let moved = try worker.addThread("Moving", in: "Tools")
        try eventually("the thread is there") { try gardener.subjects(in: "\(branch)/Tools").contains("Moving") }
        try worker.ask("wired.board.move_thread", ["wired.board.thread": moved, "wired.board.new_board": "Elsewhere"])
        try eventually("the moved thread is gone") { try !gardener.subjects(in: "\(branch)/Tools").contains("Moving") }
    }

    func testLinkSaysWhatIsSharedBothWays() throws {
        let (link, _) = try share()
        try worker.addBoard("Tools/Wood")
        try worker.addBoard("Elsewhere")
        try worker.addBoard("Elsewhere/Inside")
        func shared() throws -> [String] { try worker.links().first?.stringList(forField: "wired.federation.shared_boards") ?? [] }
        func offered() throws -> [String] { try gardener.links().first?.stringList(forField: "wired.federation.offered_boards") ?? [] }
        XCTAssertEqual(try shared(), ["Tools"])
        worker.forget()
        try worker.share("Elsewhere/Inside", with: [link])
        _ = try worker.hear("wired.federation.links_changed")
        XCTAssertEqual(try shared(), ["Elsewhere/Inside", "Tools"])
        try eventually("both are known, without what is below") { try offered() == ["Tools", "Inside"] }
        XCTAssertEqual(try gardener.links().first?.uint32(forField: "wired.federation.offered"), 3)
        XCTAssertEqual(try gardener.links().first?.stringList(forField: "wired.federation.shared_boards") ?? [], [])

        // The count is the same, the name is not.
        gardener.forget()
        worker.forget()
        try worker.ask("wired.board.rename_board", ["wired.board.board": "Elsewhere/Inside", "wired.board.new_board": "Elsewhere/Within"])
        _ = try gardener.hear("wired.federation.links_changed")
        _ = try worker.hear("wired.federation.links_changed")
        XCTAssertEqual(try offered().sorted(), ["Tools", "Within"])
        XCTAssertEqual(try shared(), ["Elsewhere/Within", "Tools"])
    }

    func testBoardMadePrivateIsNoLongerShared() throws {
        let (link, _) = try share()
        let stopped = "Stopped sharing \"Tools\" with \"Integration Test Server\" (\(gardenAddress))"
        func shared() throws -> [String] { try worker.links().first?.stringList(forField: "wired.federation.shared_boards") ?? [] }
        func permissions(everyone: Bool, group: String = "admin") throws {
            try worker.ask("wired.board.set_board_info", TestClient.permissions("Tools", everyone: everyone, group: group))
        }
        // Another change of the same board touches nothing.
        try permissions(everyone: true, group: "carpenters")
        XCTAssertEqual(try shared(), ["Tools"])

        try permissions(everyone: false)
        XCTAssertEqual(try shared(), [])
        try eventually("it is gone") { try !gardener.boards().contains { $0.hasPrefix(branch) } }
        XCTAssertEqual(try worker.events(stopped), 1)
        // Readable by all again, it does not come back by itself.
        try permissions(everyone: true)
        XCTAssertEqual(try shared(), [])

        // Ticked while it is private: someone chose to.
        try permissions(everyone: false)
        try worker.share("Tools", with: [link])
        try permissions(everyone: false, group: "carpenters")
        XCTAssertEqual(try shared(), ["Tools"])
        try eventually("it is there") { try gardener.boards().contains("\(branch)/Tools") }
        XCTAssertEqual(try worker.events(stopped), 1)
    }

    func testBoardWhoseSharesCannotBeRemovedIsNotSentAnyMore() throws {
        try link()
        let link = try XCTUnwrap(gardener.links().first?.uuid(forField: "wired.federation.link"))
        try gardener.addBoard("Seeds")
        try gardener.share("Seeds", with: [link])
        try eventually("it is there") { try worker.boards().contains { $0.hasSuffix("/Seeds") } }
        try App.databaseController.dbQueue.write {
            try $0.execute(sql: "CREATE TRIGGER broken BEFORE DELETE ON federation_shares BEGIN SELECT RAISE(ABORT, 'disk'); END")
        }
        XCTAssertEqual(try gardener.refusal("wired.board.set_board_info", TestClient.permissions("Seeds", everyone: false)), "internal_error")
        try eventually("it is not sent any more") { try !worker.boards().contains { $0.hasSuffix("/Seeds") } }
        // It stays readable by all: a share that comes back after a restart gives nothing private away.
        XCTAssertEqual(App.boardsController.getBoardInfo(path: "Seeds")?.everyoneRead, true)
        XCTAssertNil(try sharedWith("Seeds", gardener))

        try App.databaseController.dbQueue.write { try $0.execute(sql: "DROP TRIGGER broken") }
    }

    /// The names a board is said to be shared with, or `nil`.
    private func sharedWith(_ board: String, _ client: TestClient) throws -> [String]? {
        try client.ask("wired.board.get_boards").first { $0.string(forField: "wired.board.board") == board }?.stringList(forField: "wired.federation.shared_with")
    }

    /// The changes of boards heard since `forget()`, as "board: names".
    private func changes(_ client: TestClient) throws -> [String] {
        // What was sent before the answer has been heard.
        _ = try client.boards()
        return client.heard.filter { $0.name == "wired.board.board_info_changed" }.map { message in
            let names = message.stringList(forField: "wired.federation.shared_with")
            return "\(message.string(forField: "wired.board.board") ?? ""): \(names?.joined(separator: ", ") ?? "-")"
        }
    }

    func testUsersKnowWhichBoardsAreReadElsewhere() throws {
        let link = try self.link(), name = "Integration Test Server"
        try worker.ask("wired.account.create_user", ["wired.account.name": "reader", "wired.account.password": "reader".sha256(),
                                                     "wired.account.board.read_boards": true])
        let reader = try TestClient(port: workshop.port, username: "reader", password: "reader")
        defer { reader.close() }
        let old = try TestClient(port: workshop.port, username: "admin", password: workshop.password,
                                 specPath: olderSpecification("3.5", without: ["3.6"], in: garden.rootURL))
        defer { old.close() }
        for board in ["Tools", "Tools/Wood", "Tools/Wood/Oak", "Tools/Metal"] { try worker.addBoard(board) }
        try worker.addBoard("Tools/Staff", everyone: false)
        XCTAssertNil(try sharedWith("Tools", worker))
        [worker, reader, old].forEach { $0?.forget() }

        // Told once, whatever the number of boards.
        try worker.share("Tools", with: [link])
        XCTAssertEqual(try changes(worker), ["Tools: \(name)"])
        XCTAssertEqual(try changes(reader), ["Tools: \(name)"])
        XCTAssertEqual(try changes(old), [], "nothing new for an older client")
        for board in ["Tools", "Tools/Wood", "Tools/Wood/Oak", "Tools/Metal"] { XCTAssertEqual(try sharedWith(board, reader), [name], board) }
        XCTAssertNil(try sharedWith("Tools/Staff", worker))
        XCTAssertNil(try sharedWith("Welcome", worker))

        // A board added below says it at once.
        [worker, reader, old].forEach { $0?.forget() }
        try worker.addBoard("Tools/Glass")
        XCTAssertEqual(try reader.hear("wired.board.board_added").stringList(forField: "wired.federation.shared_with"), [name])
        try worker.addBoard("Tools/Safe", everyone: false)
        XCTAssertNil(try reader.hear("wired.board.board_added").stringList(forField: "wired.federation.shared_with"))
        XCTAssertEqual(try changes(reader), [])

        // Whoever cannot read a board is not told about it.
        try worker.share("Tools/Staff", with: [link])
        XCTAssertEqual(try changes(worker), ["Tools/Staff: \(name)"])
        XCTAssertEqual(try changes(reader), [])
        try worker.share("Tools/Staff", with: [])

        // Closing the one in the middle takes away what is below, with the only message there was before.
        [worker, reader, old].forEach { $0?.forget() }
        try worker.ask("wired.board.set_board_info", TestClient.permissions("Tools/Wood", everyone: false))
        XCTAssertEqual(try changes(worker), ["Tools/Wood: -"])
        XCTAssertEqual(try changes(old), ["Tools/Wood: -"])
        XCTAssertNil(try sharedWith("Tools/Wood/Oak", worker))

        worker.forget()
        try worker.ask("wired.board.rename_board", ["wired.board.board": "Tools", "wired.board.new_board": "Machines"])
        let renamed = try worker.hear("wired.board.board_info_changed")
        XCTAssertEqual(renamed.string(forField: "wired.board.board"), "Machines")
        XCTAssertEqual(renamed.stringList(forField: "wired.federation.shared_with"), [name])

        worker.forget()
        try worker.share("Machines", with: [])
        XCTAssertEqual(try changes(worker), ["Machines: -"])
        XCTAssertNil(try sharedWith("Machines", worker))
    }

    func testBoardIsReadElsewhereUntilTheLinkIsUndone() throws {
        for isUndoneHere in [true, false] {
            let link = try self.link()
            if isUndoneHere { try gardener.addBoard("Seeds") }
            gardener.forget()
            try gardener.share("Seeds", with: [link])
            XCTAssertEqual(try changes(gardener), ["Seeds: The Workshop"])
            gardener.forget()
            if isUndoneHere {
                // Away, it will read the rest when it comes back.
                worker.close()
                workshop.stop()
                try eventually("the server is away") { try state(gardener) == 1 }
                XCTAssertEqual(try sharedWith("Seeds", gardener), ["The Workshop"])
                try gardener.ask("wired.federation.unlink", ["wired.federation.link": link])
                try workshop.start()
                worker = try workshop.signIn()
                try eventually("the server that comes back is told") { try worker.links().isEmpty }
            } else {
                try worker.ask("wired.federation.unlink", ["wired.federation.link": link])
                try eventually("the other server is told") { try gardener.links().isEmpty }
            }
            XCTAssertEqual(try changes(gardener), ["Seeds: -"])
            XCTAssertNil(try sharedWith("Seeds", gardener))
        }
    }

    // MARK: - Writing

    func testWritingInASharedBoard() throws {
        let (link, thread) = try share()
        let tools = "\(branch)/Tools", garden = "Integration Test Server"
        func isWritable(_ client: TestClient, _ board: String) throws -> Bool? { try client.board(board)?.bool(forField: "wired.board.writable") }
        func shares(_ board: String) throws -> P7Message? { try worker.ask("wired.federation.get_shares", ["wired.board.board": board]).first }
        // What was shared without a word about it is read only; for a new share, the box is proposed.
        XCTAssertEqual(try shares("Tools")?.bool(forField: "wired.federation.writable"), false)
        try worker.addBoard("Other")
        XCTAssertEqual(try shares("Other")?.bool(forField: "wired.federation.writable"), true)
        try worker.addBoard("News", everyone: false)
        XCTAssertEqual(try shares("News")?.bool(forField: "wired.federation.writable"), false)
        XCTAssertEqual(try gardener.refusal("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "x"]), "permission_denied")

        gardener.forget()
        try worker.share("Tools", with: [link], writable: true)
        XCTAssertEqual(try shares("Tools")?.bool(forField: "wired.federation.writable"), true)
        _ = try gardener.hear("wired.board.board_info_changed") { $0.string(forField: "wired.board.board") == self.branch }
        XCTAssertEqual(try isWritable(gardener, tools), true)
        XCTAssertEqual(try isWritable(gardener, branch), false)

        // A thread: their own here, that of somebody of the other server there.
        try gardener.ask("wired.board.add_thread", ["wired.board.board": tools, "wired.board.subject": "Saws", "wired.board.text": "Which?"])
        let mine = try gardener.hear("wired.board.thread_added")
        XCTAssertEqual(mine.bool(forField: "wired.board.own_thread"), true)
        XCTAssertNil(mine.string(forField: "wired.federation.author"))
        XCTAssertEqual(mine.string(forField: "wired.user.nick"), "Inès")
        let saws = try XCTUnwrap(mine.uuid(forField: "wired.board.thread"))
        let theirs = try worker.hear("wired.board.thread_added") { $0.string(forField: "wired.board.subject") == "Saws" }
        XCTAssertEqual(theirs.string(forField: "wired.federation.author"), garden)
        XCTAssertEqual(theirs.bool(forField: "wired.board.own_thread"), false)
        XCTAssertEqual(theirs.string(forField: "wired.board.board"), "Tools")
        XCTAssertEqual(try gardener.threads(in: tools).last?.bool(forField: "wired.board.own_thread"), true)

        // A reply, in a thread of the other server.
        try gardener.ask("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "The small one"])
        let heard = try worker.hear("wired.board.thread_changed") { $0.string(forField: "wired.board.text") == "The small one" }
        XCTAssertEqual(heard.string(forField: "wired.federation.author"), garden)
        let ownEcho = try gardener.hear("wired.board.thread_changed") { $0.string(forField: "wired.board.text") == "The small one" }
        XCTAssertEqual(ownEcho.bool(forField: "wired.board.own_post"), true)
        let post = try XCTUnwrap(gardener.posts(thread).first)
        XCTAssertEqual(post.bool(forField: "wired.board.own_post"), true)
        XCTAssertNil(post.string(forField: "wired.federation.author"))
        XCTAssertEqual(try worker.posts(thread).first?.string(forField: "wired.federation.author"), garden)
        let uuid = try XCTUnwrap(post.uuid(forField: "wired.board.post"))

        // Another user of the same server cannot touch it, nor can the author touch what others wrote.
        self.garden.ensurePrivilegedUser(username: "second", password: "secret")
        let second = try TestClient(port: self.garden.port, username: "second", password: "secret")
        defer { second.close() }
        XCTAssertEqual(try second.posts(thread).first?.bool(forField: "wired.board.own_post"), false)
        XCTAssertNil(try second.posts(thread).first?.string(forField: "wired.federation.author"))
        let edit = ["wired.board.thread": thread, "wired.board.post": uuid, "wired.board.text": "The big one"]
        XCTAssertEqual(try second.refusal("wired.board.edit_post", edit), "permission_denied")
        XCTAssertEqual(try second.refusal("wired.board.delete_thread", ["wired.board.thread": saws]), "permission_denied")
        XCTAssertEqual(try gardener.refusal("wired.board.delete_thread", ["wired.board.thread": thread]), "permission_denied")
        XCTAssertEqual(try gardener.refusal("wired.board.move_thread", ["wired.board.thread": saws, "wired.board.new_board": "Welcome"]), "permission_denied")

        try gardener.ask("wired.board.edit_post", edit)
        XCTAssertEqual(try gardener.texts(thread), ["Which one?", "The big one"])
        XCTAssertEqual(try worker.texts(thread), ["Which one?", "The big one"])
        try gardener.ask("wired.board.edit_thread", ["wired.board.thread": saws, "wired.board.subject": "Old saws", "wired.board.text": "Which one?"])
        try eventually("the subject has changed") { try gardener.subjects(in: tools).contains("Old saws") }

        // Reactions.
        try gardener.ask("wired.board.add_reaction", ["wired.board.thread": thread, "wired.board.reaction.emoji": "👍"])
        XCTAssertEqual(try worker.hear("wired.board.reaction_added").string(forField: "wired.board.reaction.nick"), "Inès · \(garden)")
        func reaction(_ client: TestClient) throws -> Bool? {
            try client.ask("wired.board.get_reactions", ["wired.board.thread": thread]).first?.bool(forField: "wired.board.reaction.is_own")
        }
        XCTAssertEqual(try reaction(gardener), true)
        XCTAssertEqual(try reaction(second), false)
        XCTAssertEqual(try reaction(worker), false)
        try gardener.ask("wired.board.add_reaction", ["wired.board.thread": thread, "wired.board.reaction.emoji": "👍"])
        XCTAssertNil(try reaction(gardener))

        // Those who look after the origin moderate what comes from elsewhere as the rest.
        try worker.ask("wired.board.edit_post", ["wired.board.post": uuid, "wired.board.text": "Moderated"])
        try eventually("the change is there") { try gardener.texts(thread).last == "Moderated" }
        let moderated = try XCTUnwrap(gardener.posts(thread).first)
        XCTAssertEqual(moderated.bool(forField: "wired.board.own_post"), true)
        XCTAssertEqual(moderated.string(forField: "wired.user.nick"), "Inès")
        XCTAssertEqual(moderated.string(forField: "wired.federation.author"), "The Workshop", "it is no longer what they wrote")
        XCTAssertEqual(try worker.ask("wired.board.search", ["wired.board.query": "Moderated"]).first?.string(forField: "wired.federation.author"), garden)

        try gardener.ask("wired.board.delete_post", ["wired.board.thread": thread, "wired.board.post": uuid])
        XCTAssertEqual(try worker.texts(thread), ["Which one?"])
        try gardener.ask("wired.board.delete_thread", ["wired.board.thread": saws])
        XCTAssertEqual(try worker.subjects(in: "Tools"), ["Lathes"])

        // Read only again.
        try worker.share("Tools", with: [link], writable: false)
        try eventually("the board is read only") { try isWritable(gardener, tools) == false }
        XCTAssertEqual(try gardener.refusal("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "x"]), "permission_denied")
    }

    func testWhoMayNotWriteInASharedBoard() throws {
        let (link, thread) = try share()
        let tools = "\(branch)/Tools"
        try worker.share("Tools", with: [link], writable: true)
        // The users of the origin cannot write in this one: those of other servers cannot either.
        var staff = TestClient.permissions("Tools/News", everyone: true)
        staff["wired.board.everyone.write"] = false
        try worker.ask("wired.board.add_board", staff)
        try eventually("both boards are there") {
            try gardener.board(tools + "/News") != nil && gardener.board(tools)?.bool(forField: "wired.board.writable") == true
        }
        XCTAssertEqual(try gardener.board(tools + "/News")?.bool(forField: "wired.board.writable"), false)

        garden.ensurePrivilegedUser(username: "reader", password: "secret", without: ["wired.account.board.add_threads", "wired.account.board.add_posts",
                                                                                      "wired.account.board.add_reactions"])
        let guest = try XCTUnwrap(App.usersController.userWithPrivileges(withUsername: "guest"))
        for privilege in ["read_boards", "add_threads", "add_posts"] {
            XCTAssertTrue(App.usersController.setUserPrivilege("wired.account.board." + privilege, value: true, for: guest))
        }
        let reader = try TestClient(port: garden.port, username: "reader", password: "secret")
        let visitor = try TestClient(port: garden.port, username: "guest", password: "")
        let old = try signIn(specPath: olderSpecification("3.5", without: ["3.6"], in: garden.rootURL))
        defer { [reader, visitor, old].forEach { $0.close() } }
        for (client, isWritable) in [(reader, true), (visitor, false), (old, false)] {
            XCTAssertEqual(try client.board(tools)?.bool(forField: "wired.board.writable"), isWritable)
            for (name, fields) in [("add_thread", ["wired.board.board": tools, "wired.board.subject": "x", "wired.board.text": "x"]),
                                   ("add_post", ["wired.board.thread": thread, "wired.board.text": "x"]),
                                   ("add_reaction", ["wired.board.thread": thread, "wired.board.reaction.emoji": "👍"])] {
                XCTAssertEqual(try client.refusal("wired.board." + name, fields), "permission_denied", name)
            }
        }
        XCTAssertEqual(try gardener.refusal("wired.board.add_thread", ["wired.board.board": branch, "wired.board.subject": "x", "wired.board.text": "x"]),
                       "permission_denied")
        XCTAssertEqual(try gardener.refusal("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "x",
                                                                     "wired.attachment.ids": [UUID().uuidString]]), "permission_denied")
        XCTAssertEqual(try worker.texts(thread), ["Which one?"])

        // Away: said at once.
        workshop.stop()
        try eventually("the server is away") { try state(gardener) == 1 }
        let start = Date()
        XCTAssertEqual(try gardener.refusal("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "x"]), "link_unreachable")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)

        // The box and the authors are still there after a restart.
        try workshop.start()
        try eventually("the server is back") { try state(gardener) == 0 }
        try gardener.ask("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "Back"])
        workshop.stop()
        try workshop.start()
        worker.close()
        worker = try workshop.signIn()
        XCTAssertEqual(try worker.posts(thread).first?.string(forField: "wired.federation.author"), "Integration Test Server")
        try eventually("the post is still theirs") { (try? gardener.posts(thread).first?.bool(forField: "wired.board.own_post")) == true }
    }

    func testReportingWhatAnotherServerShares() throws {
        let (_, thread) = try share()
        garden.ensurePrivilegedUser(username: "moderator", password: "secret")
        try worker.ask("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "A bad post"])
        try eventually("the post is there") { try gardener.texts(thread).count == 2 }
        let posts = try gardener.ask("wired.board.get_thread", ["wired.board.thread": thread])
        let post = try XCTUnwrap(posts.last?.uuid(forField: "wired.board.post"))
        func report(_ fields: [String: Any]) throws -> String? {
            try gardener.refusal("wired.report.send", fields.merging(["wired.report.reason": UInt32(1), "wired.user.nick": "Somebody",
                                                                      "wired.report.quote": "as it was seen"]) { $1 })
        }
        func last() throws -> String {
            try XCTUnwrap(App.databaseController.dbQueue.read {
                try String.fetchOne($0, sql: "SELECT body FROM offline_messages WHERE recipient_login = 'moderator' ORDER BY id DESC LIMIT 1")
            })
        }
        XCTAssertNil(try report(["wired.board.thread": thread, "wired.board.post": post]))
        XCTAssertTrue(try last().contains("About: Inès, of linked server The Workshop\nWhere: boards, \(branch)/Tools, thread “Lathes”"))
        XCTAssertTrue(try last().contains("What was written:\n> A bad post"))
        XCTAssertNil(try report(["wired.board.thread": thread]))
        XCTAssertTrue(try last().contains("What was written:\n> Which one?"))
        XCTAssertEqual(try report(["wired.board.thread": thread, "wired.board.post": UUID().uuidString]), "post_not_found")

        // The other server is away: what the client saw is all there is.
        workshop.stop()
        try eventually("the server is away") { try state(gardener) == 1 }
        App.federationController.change { state in state.links.keys.forEach { state.links[$0]?.cache = ThreadCache() } }
        XCTAssertNil(try report(["wired.board.thread": thread, "wired.board.post": post]))
        XCTAssertTrue(try last().contains("What was written, as sent by the person who reports:\n> as it was seen"))
        // Something said in a chat, by somebody of another server.
        XCTAssertNil(try report(["wired.chat.id": UInt32(1), "wired.federation.author": "The Workshop"]))
        XCTAssertTrue(try last().contains("About: Somebody, of linked server The Workshop"))
    }

    func testAttachedFilesAreNamed() throws {
        let (_, thread) = try share()
        try worker.addFile("plan\u{202E}.pdf", to: "wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "Here it is"],
                           target: ["wired.board.thread": thread])
        try worker.addFile("photo.jpg", to: "wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": ""],
                           target: ["wired.board.thread": thread])
        try eventually("the names are there") { try gardener.texts(thread) == ["Which one?", "Here it is\n\n📎 plan.pdf", "📎 photo.jpg"] }
        // Said live as well, in the message that carries the post.
        _ = try gardener.hear("wired.board.thread_changed") { $0.string(forField: "wired.board.text") == "📎 photo.jpg" }

        try worker.addFile("lathe.stl", to: "wired.board.add_thread",
                           ["wired.board.board": "Tools", "wired.board.subject": "Model", "wired.board.text": "To print"], target: ["wired.board.board": "Tools"])
        let added = try gardener.hear("wired.board.thread_added")
        XCTAssertEqual(added.string(forField: "wired.board.text"), "To print\n\n📎 lathe.stl")
        XCTAssertEqual(try gardener.texts(XCTUnwrap(added.uuid(forField: "wired.board.thread"))), ["To print\n\n📎 lathe.stl"])
        // At home the text is as it was written.
        XCTAssertEqual(try worker.texts(thread), ["Which one?", "Here it is", ""])
    }

    func testNothingIsWrittenInASharedBoard() throws {
        let (_, thread) = try share()
        let board = "\(branch)/Tools"
        try worker.ask("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "A post"])
        let post = try XCTUnwrap(gardener.hear("wired.board.thread_changed").uuid(forField: "wired.board.post"))
        try gardener.addBoard("Local")
        let local = try gardener.addThread("Local", in: "Local")

        let old = try signIn(specPath: olderSpecification("3.5", without: ["3.6"], in: garden.rootURL))
        defer { old.close() }
        for client in [gardener!, old] {
            for (name, fields) in [
                ("add_thread", ["wired.board.board": board, "wired.board.subject": "x", "wired.board.text": "x"]),
                ("add_thread", ["wired.board.board": branch, "wired.board.subject": "x", "wired.board.text": "x"]),
                ("edit_thread", ["wired.board.thread": thread, "wired.board.subject": "x", "wired.board.text": "x"]),
                ("move_thread", ["wired.board.thread": thread, "wired.board.new_board": "Local"]),
                ("move_thread", ["wired.board.thread": local, "wired.board.new_board": board]),
                ("delete_thread", ["wired.board.thread": thread]),
                ("add_post", ["wired.board.thread": thread, "wired.board.text": "x"]),
                ("edit_post", ["wired.board.post": post, "wired.board.text": "x"]),
                ("delete_post", ["wired.board.post": post]),
                ("add_reaction", ["wired.board.thread": thread, "wired.board.reaction.emoji": "👍"]),
                ("add_reaction", ["wired.board.thread": thread, "wired.board.post": post, "wired.board.reaction.emoji": "👍"]),
                ("delete_board", ["wired.board.board": board]),
                ("rename_board", ["wired.board.board": board, "wired.board.new_board": "Mine"]),
                ("move_board", ["wired.board.board": "Local", "wired.board.new_board": board + "/Local"])
            ] {
                XCTAssertEqual(try client.refusal("wired.board." + name, fields), "permission_denied", name)
            }
            XCTAssertEqual(try client.refusal("wired.board.add_board", TestClient.permissions(board + "/New", everyone: true)), "permission_denied")
        }
        XCTAssertEqual(try worker.texts(thread), ["Which one?", "A post"])
        // Nor is it shared again.
        let link = try XCTUnwrap(gardener.links().first?.uuid(forField: "wired.federation.link"))
        XCTAssertEqual(try gardener.refusal("wired.federation.set_shares", ["wired.board.board": board, "wired.federation.links": [link]]), "permission_denied")
        // The boards of this server are as before.
        XCTAssertEqual(try gardener.texts(local), ["Text"])
    }

    func testOlderClientReadsASharedBoard() throws {
        let (_, thread) = try share()
        let old = try signIn(specPath: olderSpecification("3.5", without: ["3.6"], in: garden.rootURL))
        defer { old.close() }
        XCTAssertEqual(old.socket.remoteVersion, "3.6")
        XCTAssertTrue(try old.boards().contains("\(branch)/Tools"))
        let header = try XCTUnwrap(old.threads(in: "\(branch)/Tools").first)
        XCTAssertEqual(header.string(forField: "wired.user.nick"), "Inès · The Workshop")
        try worker.ask("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "A post"])
        let changed = try old.hear("wired.board.thread_changed")
        XCTAssertEqual(changed.string(forField: "wired.user.nick"), "Inès · The Workshop")
        XCTAssertEqual(try old.texts(thread), ["Which one?", "A post"])
        let post = try XCTUnwrap(old.ask("wired.board.get_thread", ["wired.board.thread": thread]).last)
        XCTAssertEqual(post.string(forField: "wired.user.nick"), "Inès · The Workshop")

        // Away, in words it can show.
        workshop.stop()
        try eventually("the server is away") { try state(gardener) == 1 }
        App.federationController.change { state in state.links.keys.forEach { state.links[$0]?.cache = ThreadCache() } }
        XCTAssertEqual(try old.refusal("wired.board.get_thread", ["wired.board.thread": thread]), "internal_error")
        XCTAssertEqual(try gardener.refusal("wired.board.get_thread", ["wired.board.thread": thread]), "link_unreachable")
    }

    // MARK: - The branch

    /// Hidden on purpose, it stays so; a link of before, that nobody had shown yet, does not.
    func testLinkedAgainAfterItWasHidden() throws {
        func linkAgain() throws -> LinkedServer {
            let code = try XCTUnwrap(gardener.invite(address: gardenAddress).string(forField: "wired.federation.code"))
            try worker.ask("wired.federation.accept_invitation", ["wired.federation.code": code, "wired.federation.address": workshop.address])
            return try XCTUnwrap(App.federationController.currentLinks.first?.server)
        }
        let first = try linkAgain()
        XCTAssertTrue(first.shown)
        try App.databaseController.dbQueue.write { try $0.execute(sql: "UPDATE federation_peers SET shown = 0") }
        App.federationController.change { $0.links[first.id]?.server.shown = false }
        let second = try linkAgain()
        XCTAssertTrue(second.shown)
        try gardener.ask("wired.federation.show_link", ["wired.federation.link": second.id, "wired.federation.shown": false])
        XCTAssertEqual(try App.federationController.store.servers().map(\.isHidden), [true])
        let third = try linkAgain()
        XCTAssertFalse(third.shown)
        XCTAssertEqual(try App.federationController.store.servers().map(\.shown), [false])
        try gardener.ask("wired.federation.show_link", ["wired.federation.link": third.id])
        XCTAssertTrue(try linkAgain().shown)
    }

    func testTheServerThatInvitedOwnsTheBranch() throws {
        let link = try self.link()
        // Shared Garden accepted: here it is the other way round.
        try gardener.addBoard("Seeds")
        try gardener.addThread("Tomatoes", in: "Seeds")
        try gardener.share("Seeds", with: [link])
        let root = "Shared by Integration Test Server"
        try eventually("it is there at once") { try worker.boards().contains(root + "/Seeds") }
        XCTAssertEqual(try worker.subjects(in: root + "/Seeds"), ["Tomatoes"])

        try worker.ask("wired.board.rename_board", ["wired.board.board": root, "wired.board.new_board": "Garden"])
        _ = try worker.hear("wired.board.board_added") { $0.string(forField: "wired.board.board") == "Garden/Seeds" }
        XCTAssertEqual(try worker.subjects(in: "Garden/Seeds"), ["Tomatoes"])
        XCTAssertEqual(try worker.refusal("wired.board.rename_board", ["wired.board.board": "Garden", "wired.board.new_board": "Welcome"]), "board_exists")
        XCTAssertEqual(try worker.refusal("wired.board.rename_board", ["wired.board.board": "Garden", "wired.board.new_board": "Welcome/Garden"]), "permission_denied")
        XCTAssertEqual(try worker.refusal("wired.board.add_board", TestClient.permissions("Garden", everyone: true)), "board_exists")

        // Restricted to a group: whoever is not in it does not see it.
        try worker.ask("wired.account.create_user", ["wired.account.name": "reader", "wired.account.password": "reader".sha256(),
                                                     "wired.account.board.read_boards": true])
        let reader = try TestClient(port: workshop.port, username: "reader", password: "reader")
        defer { reader.close() }
        XCTAssertTrue(try reader.boards().contains("Garden/Seeds"))
        try worker.ask("wired.board.set_board_info", TestClient.permissions("Garden", everyone: false))
        XCTAssertFalse(try reader.boards().contains { $0.hasPrefix("Garden") })
        XCTAssertEqual(try reader.refusal("wired.board.get_threads", ["wired.board.board": "Garden/Seeds"]), "permission_denied")
        XCTAssertTrue(try worker.boards().contains("Garden/Seeds"))

        try worker.ask("wired.board.delete_board", ["wired.board.board": "Garden"])
        XCTAssertFalse(try worker.boards().contains { $0.hasPrefix("Garden") })
        XCTAssertEqual(try worker.links().first?.bool(forField: "wired.federation.shown"), false)
        // Hidden, not lost: neither its name nor its restriction, even after a restart.
        worker.close()
        workshop.stop()
        try workshop.start()
        worker = try workshop.signIn()
        try worker.ask("wired.federation.show_link", ["wired.federation.link": link])
        try eventually("the branch is back") { try worker.boards().contains("Garden/Seeds") }
    }

    // MARK: - Cuts

    func testDisconnectionAndReturn() throws {
        let (_, thread) = try share()
        XCTAssertEqual(try gardener.texts(thread), ["Which one?"])
        gardener.forget()
        worker.close()
        workshop.stop()
        let away = try gardener.hear("wired.board.board_info_changed")
        XCTAssertEqual(away.string(forField: "wired.board.board"), branch)
        XCTAssertEqual(away.bool(forField: "wired.federation.available"), false)
        XCTAssertEqual(try state(gardener), 1)
        // The branch stays, and what was read just before too.
        XCTAssertEqual(try gardener.subjects(in: "\(branch)/Tools"), ["Lathes"])
        XCTAssertEqual(try gardener.texts(thread), ["Which one?"])

        try workshop.start()
        worker = try workshop.signIn()
        let back = try gardener.hear("wired.board.board_info_changed") { $0.bool(forField: "wired.federation.available") == true }
        XCTAssertEqual(back.string(forField: "wired.board.board"), branch)
        try worker.ask("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "Back"])
        try eventually("what is new comes") { try gardener.texts(thread) == ["Which one?", "Back"] }
    }

    func testRestartOfTheServerThatReads() throws {
        _ = try share()
        gardener.close()
        try garden.stop()
        garden = try IntegrationServerRuntime(existingRoot: garden.rootURL, port: garden.port)
        try garden.start()
        gardener = try signIn()
        // The branch is there at once, its content as soon as the other server has answered.
        XCTAssertTrue(try gardener.boards().contains(branch))
        try eventually("the boards are back") { try gardener.boards().contains("\(branch)/Tools") }
        XCTAssertEqual(try gardener.subjects(in: "\(branch)/Tools"), ["Lathes"])
        try eventually("The Workshop comes back too") { try state(worker) == 0 }
    }

    // MARK: - Unlinking

    func testUnlinkingFromTheServerThatReads() throws {
        let (link, thread) = try share()
        try gardener.ask("wired.federation.unlink", ["wired.federation.link": link])
        XCTAssertFalse(try gardener.boards().contains { $0.hasPrefix(branch) })
        XCTAssertEqual(try gardener.refusal("wired.board.get_thread", ["wired.board.thread": thread]), "thread_not_found")
        XCTAssertEqual(try gardener.links().count, 0)
        try eventually("the other server knows") { try worker.links().isEmpty }
        XCTAssertEqual(try gardener.refusal("wired.federation.unlink", ["wired.federation.link": link]), "link_not_found")
        // And they can be linked again.
        XCTAssertNotEqual(try self.link(), link)
    }

    func testBranchDoesNotCoverABoardOfThisServer() throws {
        try worker.addBoard("Tools")
        let link = try self.link()
        try gardener.addBoard(branch)
        let own = try gardener.addThread("Own", in: branch)
        try worker.share("Tools", with: [link])
        try eventually("the shared board is there under another name") { try gardener.boards().contains { $0.hasPrefix(branch + " (") && $0.hasSuffix("/Tools") } }
        XCTAssertEqual(try gardener.subjects(in: branch), ["Own"])
        XCTAssertEqual(try gardener.texts(own), ["Text"])
    }

    func testUnlinkingFromTheOrigin() throws {
        let (link, _) = try share()
        try worker.ask("wired.federation.unlink", ["wired.federation.link": link])
        try eventually("the server that reads knows") { try gardener.links().isEmpty }
        XCTAssertFalse(try gardener.boards().contains { $0.hasPrefix(branch) })
        XCTAssertEqual(try worker.ask("wired.federation.get_shares", ["wired.board.board": "Tools"]).first?.stringList(forField: "wired.federation.links") ?? [], [])
        XCTAssertEqual(try worker.subjects(in: "Tools"), ["Lathes"])
    }

    func testEventsAreRecorded() throws {
        let (link, _) = try share()
        try worker.share("Tools", with: [])
        let cancelled = try XCTUnwrap(worker.invite(address: workshop.address).uuid(forField: "wired.federation.invitation"))
        try worker.ask("wired.federation.cancel_invitation", ["wired.federation.invitation": cancelled])
        try worker.ask("wired.federation.unlink", ["wired.federation.link": link])
        let events = try worker.ask("wired.event.get_events", ["wired.event.last_event_count": UInt32(100)]).compactMap(WiredServerEventRecord.init(message:))
        let garden = "\"Integration Test Server\" (\(gardenAddress))"
        for text in ["Created an invitation for a server", "Cancelled an invitation for a server", "Linked with \(garden)", "Unlinked from \(garden)",
                     "Shared \"Tools\" with \(garden)", "Stopped sharing \"Tools\" with \(garden)"] {
            XCTAssertTrue(events.contains { $0.messageText == text }, text)
        }
    }

    func testUnlinkingFromTheOriginWhileTheOtherIsAway() throws {
        let (link, _) = try share()
        gardener.close()
        try garden.stop()
        try worker.ask("wired.federation.unlink", ["wired.federation.link": link])
        garden = try IntegrationServerRuntime(existingRoot: garden.rootURL, port: garden.port)
        try garden.start()
        gardener = try signIn()
        try eventually("the server that comes back is told") { try gardener.links().isEmpty }
        XCTAssertFalse(try gardener.boards().contains { $0.hasPrefix(branch) })
    }

    // MARK: - Identity

    /// The address of a server given to another machine for a while.
    func testLinkComesBackWithTheKnownIdentity() throws {
        let (_, thread) = try share()
        let event = "Suspended the link with \"The Workshop\" (\(workshop.address)): another identity answers at its address"
        worker.close()
        workshop.stop()
        let stranger = try ServerProcess(name: "Stranger", port: workshop.port)
        defer { stranger.remove() }
        try stranger.start()
        try eventually("another server is noticed") { try state(gardener) == 3 }
        // Nothing is erased: the branch is away.
        try eventually("the branch is away") {
            try gardener.ask("wired.board.get_boards").first { $0.string(forField: "wired.board.board") == "\(branch)/Tools" }?
                .bool(forField: "wired.federation.available") == false
        }
        XCTAssertFalse(stranger.log.contains("peer:"), "nothing is said to the other server")
        // Tried again and again, by turns with nobody there: said once.
        Foundation.Thread.sleep(forTimeInterval: 1.5)
        stranger.stop()
        Foundation.Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(try state(gardener), 3)
        try stranger.start()
        Foundation.Thread.sleep(forTimeInterval: 1.5)
        stranger.stop()

        try workshop.start()
        worker = try workshop.signIn()
        try eventually("the link is back") { try state(gardener) == 0 }
        XCTAssertEqual(try gardener.events(event), 1)
        try worker.ask("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "Back"])
        try eventually("what is new comes") { try gardener.texts(thread) == ["Which one?", "Back"] }
    }

    /// The Workshop comes back with new keys, and is invited again.
    private func linkAgainWithNewKeys(address: String) throws -> (former: String, new: String, thread: String) {
        let (former, thread) = try share()
        worker.close()
        workshop.stop()
        for file in try FileManager.default.contentsOfDirectory(at: workshop.root, includingPropertiesForKeys: nil)
        where file.lastPathComponent.contains("identity") {
            try FileManager.default.removeItem(at: file)
        }
        try workshop.start()
        worker = try workshop.signIn()
        try eventually("the change is noticed") { try state(gardener) == 3 }
        XCTAssertNil(try accept(XCTUnwrap(worker.invite(address: address).string(forField: "wired.federation.code"))))
        let links = try gardener.links().compactMap { $0.uuid(forField: "wired.federation.link") }
        XCTAssertEqual(links.count, 2)
        let new = try XCTUnwrap(links.first { $0 != former })
        // The Workshop knows Shared Garden, whose keys are the same: one link, which keeps its shares.
        XCTAssertEqual(try worker.links().map { $0.uuid(forField: "wired.federation.link") }, [new])
        XCTAssertEqual(try worker.links().first?.stringList(forField: "wired.federation.shared_boards"), ["Tools"])
        return (former, new, thread)
    }

    func testNewKeysNeedANewLink() throws {
        let (former, _, thread) = try linkAgainWithNewKeys(address: workshop.address)
        let second = "\(branch) (\(workshop.address))"
        // Both live side by side; the threads are in the one that works.
        try eventually("the new branch has the thread") { try gardener.boards().contains("\(second)/Tools") && gardener.subjects(in: "\(second)/Tools") == ["Lathes"] }
        XCTAssertEqual(try gardener.subjects(in: "\(branch)/Tools"), [])
        XCTAssertEqual(try gardener.texts(thread), ["Which one?"])
        XCTAssertEqual(try gardener.links().map { $0.enumeration(forField: "wired.federation.state") }, [3, 0])

        try gardener.ask("wired.federation.unlink", ["wired.federation.link": former])
        XCTAssertFalse(try gardener.boards().contains("\(branch)/Tools"))
        XCTAssertEqual(try gardener.texts(thread), ["Which one?"])
        XCTAssertEqual(try state(gardener), 0)
        XCTAssertEqual(try worker.links().count, 1)
    }

    /// Nothing says that it is the same server: its threads wait until the former link is undone.
    func testNewKeysAtAnotherAddress() throws {
        let (former, _, thread) = try linkAgainWithNewKeys(address: "localhost:\(workshop.port)")
        let second = "\(branch) (localhost:\(workshop.port))/Tools"
        try eventually("the new branch is there") { try gardener.boards().contains(second) }
        XCTAssertEqual(try gardener.subjects(in: second), [])
        XCTAssertEqual(try gardener.subjects(in: "\(branch)/Tools"), ["Lathes"])
        try gardener.ask("wired.federation.unlink", ["wired.federation.link": former])
        try eventually("its threads come") { try gardener.subjects(in: second) == ["Lathes"] }
        XCTAssertEqual(try gardener.texts(thread), ["Which one?"])
    }

    /// Whoever stole the secret of a link cannot cut it.
    func testSecretWithAnotherIdentityLeavesTheLinkAlone() throws {
        let (link, thread) = try share()
        let server = try XCTUnwrap(App.federationController.link(link.lowercased())?.server)
        let own = try XCTUnwrap(App.serverController.serverIdentity?.fingerprints)
        let folder = garden.rootURL.appendingPathComponent("thief")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let thief = try XCTUnwrap(ServerIdentity(workingDirectory: folder.path))
        let socket = try LinkConnection.open(XCTUnwrap(ServerAddress(gardenAddress)), as: .peer(link.lowercased()), password: server.password, expecting: own, spec: App.spec)
        defer { socket.disconnect() }
        let hello = P7Message(withName: "wired.federation.hello", spec: socket.spec)
        let statement = try XCTUnwrap(LinkStatement(.hello, from: XCTUnwrap(thief.fingerprints), to: own, session: socket, details: [link.lowercased()]))
        hello.add(try XCTUnwrap(thief.linkProof(for: statement)))
        XCTAssertTrue(socket.write(hello))
        XCTAssertEqual(try socket.readMessage(timeout: 5, enforceDeadline: true).errorName, "wired.error.link_identity_mismatch")
        XCTAssertEqual(try state(gardener), 0)
        XCTAssertEqual(try state(worker), 0)
        XCTAssertNotNil(App.federationController.link(link.lowercased())?.incoming, "the session of the real one goes on")
        try worker.ask("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "Still here"])
        try eventually("the link works") { try gardener.texts(thread) == ["Which one?", "Still here"] }
    }

    /// Whoever has the secret of a link, a copy of the database for instance, still needs the identity.
    func testSecretWithoutTheIdentityIsNotEnough() throws {
        let (link, _) = try share()
        let server = try XCTUnwrap(App.federationController.link(link.lowercased())?.server)
        let own = try XCTUnwrap(App.serverController.serverIdentity?.fingerprints)
        let folder = garden.rootURL.appendingPathComponent("thief")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let thief = try XCTUnwrap(ServerIdentity(workingDirectory: folder.path))
        let socket = try LinkConnection.open(XCTUnwrap(ServerAddress(gardenAddress)), as: .peer(link.lowercased()), password: server.password, expecting: own, spec: App.spec)
        defer { socket.disconnect() }

        // The keys of the real server are public, its signature is not to be had.
        let hello = P7Message(withName: "wired.federation.hello", spec: socket.spec)
        let statement = try XCTUnwrap(LinkStatement(.hello, from: XCTUnwrap(thief.fingerprints), to: own, session: socket, details: [link.lowercased()]))
        var proof = try XCTUnwrap(thief.linkProof(for: statement))
        proof = LinkProof(identityKey: proof.identityKey, postQuantumIdentityKey: proof.postQuantumIdentityKey,
                          signature: proof.signature, postQuantumSignature: Data(repeating: 0, count: proof.postQuantumSignature.count))
        hello.add(proof)
        XCTAssertTrue(socket.write(hello))
        XCTAssertEqual(try socket.readMessage(timeout: 5, enforceDeadline: true).errorName, "wired.error.permission_denied")
        XCTAssertEqual(try state(gardener), 0)
    }

    /// A session of a server gives access to nothing that a user has.
    func testLinkedServerCannotUseTheMessagesOfUsers() throws {
        let link = try self.link()
        let server = try XCTUnwrap(App.federationController.link(link.lowercased())?.server)
        let own = try XCTUnwrap(App.serverController.serverIdentity?.fingerprints)
        for name in ["wired.client_info", "wired.send_login", "wired.board.get_boards", "wired.federation.get_thread"] {
            let socket = try LinkConnection.open(XCTUnwrap(ServerAddress(gardenAddress)), as: .peer(link.lowercased()), password: server.password, expecting: own, spec: App.spec)
            defer { socket.disconnect() }
            XCTAssertTrue(socket.write(P7Message(withName: name, spec: socket.spec)))
            XCTAssertEqual(try socket.readMessage(timeout: 5, enforceDeadline: true).errorName, "wired.error.message_out_of_sequence", name)
            XCTAssertThrowsError(try socket.readMessage(timeout: 5, enforceDeadline: true))
        }
    }

    // MARK: - Names kept for servers

    func testReservedNamesAreRefused() throws {
        for name in ["link:x", "Peer:\(UUID().uuidString)", " LINK:a"] {
            XCTAssertEqual(try gardener.refusal("wired.account.create_user", ["wired.account.name": name, "wired.account.password": "x".sha256()]), "invalid_message", name)
            XCTAssertEqual(try gardener.refusal("wired.account.edit_user", ["wired.account.name": "guest", "wired.account.new_name": name]), "invalid_message", name)
        }
        // An account from before: neither P7 nor the login look at it.
        let name = "peer:" + UUID().uuidString.lowercased()
        garden.ensurePrivilegedUser(username: name, password: "secret")
        XCTAssertThrowsError(try garden.connectClient(username: name, password: "secret"))
        XCTAssertEqual(try App.federationController.store.reservedAccounts(), [name])
        let socket = try garden.connectClient(username: "gardener", password: "secret")
        defer { socket.disconnect() }
        try sendClientInfoAndExpectServerInfo(socket: socket)
        XCTAssertEqual(try sendLoginAndExpectError(socket: socket, username: name, password: "secret").name, "wired.error")
        // It can be given another name.
        XCTAssertNil(try gardener.refusal("wired.account.edit_user", ["wired.account.name": name, "wired.account.new_name": "someone"]))
    }

    // MARK: - Without a link

    func testServerWithoutLinkIsAsBefore() throws {
        XCTAssertTrue(App.federationController.read { $0.links.isEmpty && $0.visitors.isEmpty })
        let mode = try FileManager.default.attributesOfItem(atPath: garden.dbPath)[.posixPermissions] as? NSNumber
        XCTAssertNotEqual(mode?.intValue, 0o600, "The files of a server that has no link are left alone")
        try gardener.addBoard("Local")
        let thread = try gardener.addThread("Hello", in: "Local")
        let listed = try XCTUnwrap(gardener.ask("wired.board.get_boards").first { $0.string(forField: "wired.board.board") == "Local" })
        XCTAssertNil(listed.string(forField: "wired.federation.origin"))
        XCTAssertNil(listed.bool(forField: "wired.federation.available"))
        XCTAssertNil(try gardener.threads(in: "Local").first?.string(forField: "wired.federation.author"))
        XCTAssertEqual(try gardener.refusal("wired.board.delete_post", ["wired.board.post": UUID().uuidString]), "post_not_found")
        XCTAssertEqual(try gardener.refusal("wired.board.get_thread", ["wired.board.thread": UUID().uuidString]), "thread_not_found")
        XCTAssertEqual(try gardener.texts(thread), ["Text"])
        XCTAssertEqual(try gardener.links().count, 0)
    }
}
