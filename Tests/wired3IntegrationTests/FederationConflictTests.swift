import XCTest
import WiredSwift
@testable import wired3Lib

/// Two linked servers, one of which says that it has what belongs to the other.
final class FederationConflictTests: HostileServerTestCase {
    private var controller: FederationController { App.federationController }

    /// Another link, never connected: what it says is given to the controller.
    private func addLink(_ name: String, createdAt: Date) throws -> LinkedServer {
        var other = LinkedServer(id: UUID().uuidString.lowercased(), secret: Data(repeating: 7, count: 32), name: name,
                                 address: try XCTUnwrap(ServerAddress("127.0.0.1:9")),
                                 fingerprints: try XCTUnwrap(ServerFingerprints(identity: String(repeating: name == "Older" ? "a" : "b", count: 64),
                                                                  postQuantum: String(repeating: "c", count: 64))),
                                 shown: true, branch: LinkedServer.Branch(name: "Shared by \(name)"))
        other.createdAt = createdAt
        XCTAssertTrue(try controller.store.add(other))
        controller.change { [other] in $0.links[other.id] = FederationController.Link(server: other) }
        return other
    }

    private func boards(_ threads: [String]) -> RemoteBoards {
        var boards = RemoteBoards(from: message("wired.federation.shares", ["wired.federation.share_ids": [UUID().uuidString], "wired.federation.share_paths": ["Board"]]))
        threads.forEach { _ = boards.add(header(uuid: $0)) }
        return boards
    }

    private func threads(_ link: LinkedServer) -> Set<String> { Set(controller.link(link.id)?.boards.threads.keys.map { $0 } ?? []) }

    // MARK: - What happens at the same moment

    /// A session that opens while the link is being undone.
    func testNothingRemainsOfALinkUndoneMeanwhile() throws {
        let isHeld = expectation(description: "the database is busy")
        let socket = try connect {
            DispatchQueue.global().async {
                try? App.databaseController.dbQueue.write { _ in
                    isHeld.fulfill()
                    Foundation.Thread.sleep(forTimeInterval: 1.5)
                }
            }
            wait(for: [isHeld], timeout: 5)
            controller.work.async { _ = self.controller.unlink(self.server.id) }
            Foundation.Thread.sleep(forTimeInterval: 0.2)
        }
        defer { socket.disconnect() }
        XCTAssertNotNil(controller.link(server.id)?.incoming)
        controller.work.sync {}
        var isToldToGo = false
        while !isToldToGo, let message = try? socket.readMessage(timeout: 10, enforceDeadline: true) {
            isToldToGo = message.name == "wired.federation.unlink"
        }
        XCTAssertTrue(isToldToGo)
    }

    /// A private board takes the path of a shared one that was deleted, or renamed, a moment ago.
    func testAPrivateBoardInheritsNoShare() throws {
        func whileBusy(_ change: () throws -> Void) throws {
            controller.work.async { Foundation.Thread.sleep(forTimeInterval: 1) }
            try change()
            try gardener.addBoard("Seeds", everyone: false)
            XCTAssertNil(controller.sharedBoards(with: server.id).shownPath(of: "Seeds"))
            controller.work.sync {}
            XCTAssertNil(controller.sharedBoards(with: server.id).shownPath(of: "Seeds"))
            XCTAssertEqual(try controller.store.shares()[server.id]?["Seeds"], nil)
        }
        try gardener.addBoard("Seeds")
        try gardener.share("Seeds", with: [server.id])
        XCTAssertNotNil(controller.sharedBoards(with: server.id).shownPath(of: "Seeds"))
        try whileBusy { try gardener.ask("wired.board.delete_board", ["wired.board.board": "Seeds"]) }

        try gardener.ask("wired.board.delete_board", ["wired.board.board": "Seeds"])
        try gardener.addBoard("Seeds")
        try gardener.share("Seeds", with: [server.id])
        try whileBusy { try gardener.ask("wired.board.rename_board", ["wired.board.board": "Seeds", "wired.board.new_board": "Plants"]) }
        XCTAssertNotNil(controller.sharedBoards(with: server.id).shownPath(of: "Plants"), "the share follows the board")
    }

    /// Somebody banned while another of their windows enters.
    func testBannedWhileEntering() throws {
        try gardener.share(chat: 1, with: [server.id])
        try gardener.join(1)
        let socket = try connect()
        defer { socket.disconnect() }
        let share = try XCTUnwrap(controller.link(server.id)?.chats[1]?.id)
        for round in 0..<20 {
            let author = Data(repeating: UInt8(round + 1), count: 24), first = UInt32(round * 2)
            func enter(_ number: UInt32) {
                _ = socket.write(message("wired.federation.chat_join", [
                    "wired.transaction": number, "wired.federation.chat": share, "wired.federation.person": number, "wired.user.nick": "Mallory \(number)",
                    "wired.user.status": "", "wired.user.idle": false, "wired.federation.author_id": author
                ]))
            }
            enter(first)
            let id = try XCTUnwrap(gardener.hear("wired.chat.user_join") { $0.string(forField: "wired.user.nick")?.hasPrefix("Mallory \(first)") == true }
                .uint32(forField: "wired.user.id"))
            enter(first + 1)
            try gardener.ask("wired.user.ban_user", ["wired.user.id": id, "wired.user.disconnect_message": ""])
            try eventually("nobody is left") { controller.people(inChat: 1).isEmpty }
        }
    }

    // MARK: - Bounds

    /// Whoever has a code cannot make this server knock at every door of its network.
    func testAnInvitationCallsOnlyAFewAddresses() throws {
        let own = try XCTUnwrap(App.serverController.serverIdentity?.fingerprints), address = "127.0.0.1:\(try listener.port())"
        let (invitation, _) = try XCTUnwrap(controller.createInvitation(address: XCTUnwrap(ServerAddress("127.0.0.1:\(garden.port)")), name: "Garden"))
        let number = invitation.number.uuidString.lowercased(), lock = NSLock()
        var calls = 0
        DispatchQueue.global().async { [listener] in
            while let socket = try? listener?.accept() {
                lock.withLock { calls += 1 }
                socket.close()
            }
        }
        for _ in 0..<LinkLimits.callbacks + 3 {
            let socket = try LinkConnection.open(XCTUnwrap(ServerAddress("127.0.0.1:\(garden.port)")), as: .link(number),
                                                 password: invitation.token.linkPassword, expecting: own, spec: App.spec)
            defer { socket.disconnect() }
            let request = message("wired.federation.link", ["wired.federation.invitation": number, "wired.federation.token": invitation.token,
                                                                    "wired.federation.name": "x", "wired.federation.address": address])
            let statement = try XCTUnwrap(LinkStatement(.link, from: server.fingerprints, to: own, session: socket, details: [number, "x", address]))
            request.add(try XCTUnwrap(identity.linkProof(for: statement)))
            XCTAssertTrue(socket.write(request))
            XCTAssertEqual(try socket.readMessage(timeout: 10, enforceDeadline: true).errorName, "wired.error.link_callback_failed")
        }
        XCTAssertEqual(lock.withLock { calls }, LinkLimits.callbacks)
    }

    /// It closes the connection on the secret, as one that restarts at that moment does.
    func testAServerThatRefusesIsTriedAgainWithinAnHour() throws {
        XCTAssertLessThanOrEqual(FederationTiming().refusedRetry, 3600)
        FederationTiming.current.refusedRetry = 0.3
        let tries = expectation(description: "tried again")
        tries.expectedFulfillmentCount = 6
        tries.assertForOverFulfill = false
        DispatchQueue.global().async { [listener, identity] in
            while let native = try? listener?.accept() {
                let socket = P7Socket(socket: native, spec: App.spec)
                let secret = Secret("wrong")
                socket.passwordProvider = secret
                socket.identityProvider = identity
                _ = try? socket.accept(compression: .ALL, cipher: .SECURE_ONLY, checksum: .SECURE_ONLY)
                socket.disconnect()
                withExtendedLifetime(secret) {}
                tries.fulfill()
            }
        }
        controller.connect(server.id)
        eventually("it is said to refuse") { self.controller.link(self.server.id)?.state == .refused }
        wait(for: [tries], timeout: 15)
    }

    // MARK: - Threads

    func testTheOldestLinkKeepsItsThreads() throws {
        let older = try addLink("Older", createdAt: Date(timeIntervalSinceNow: -86400)), newer = try addLink("Newer", createdAt: Date(timeIntervalSinceNow: 86400))
        let first = UUID().uuidString.lowercased(), second = UUID().uuidString.lowercased(), own = UUID().uuidString.lowercased()
        // The newer one is the first to speak, as after a restart.
        _ = controller.received(boards([first, second, own]), from: newer.id)
        XCTAssertEqual(threads(newer), [first, second, own])
        _ = try gardener.boards()
        gardener.forget()

        _ = controller.received(boards([first]), from: older.id)
        XCTAssertEqual(threads(older), [first])
        XCTAssertEqual(threads(newer), [second, own])
        // The clients know a thread by its identifier: it goes before it comes.
        XCTAssertEqual(try gardener.hear("wired.board.thread_deleted").uuid(forField: "wired.board.thread")?.lowercased(), first)
        _ = try gardener.hear("wired.board.board_added")

        // One at a time too.
        _ = controller.receivedAnnouncement(header("wired.federation.thread_put", uuid: second), from: older.id)
        XCTAssertEqual(threads(older), [first, second])
        XCTAssertEqual(threads(newer), [own])
        // And the newer one cannot take them back.
        _ = controller.receivedAnnouncement(header("wired.federation.thread_put", uuid: first), from: newer.id)
        _ = controller.received(boards([first, second, own]), from: newer.id)
        XCTAssertEqual(threads(newer), [own])
        XCTAssertEqual(threads(older), [first, second])
        XCTAssertEqual(controller.link(newer.id)?.lacksThreads, true)

        // Those of this server are nobody else's.
        try gardener.addBoard("Mine")
        let mine = try gardener.addThread("Mine", in: "Mine")
        _ = controller.receivedAnnouncement(header("wired.federation.thread_put", uuid: mine), from: older.id)
        XCTAssertFalse(threads(older).contains(mine.lowercased()))
    }
}
