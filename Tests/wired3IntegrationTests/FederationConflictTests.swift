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
