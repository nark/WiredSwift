import Foundation
import XCTest
import WiredSwift
@testable import wired3Lib

/// Everything at the same time, to find two threads that wait for each other: a linked server that does not
/// stop, and users in the chats, the boards, the files and the settings.
final class FederationStressTests: HostileServerTestCase {
    /// Threads that repeat something until the end.
    private final class Crowd {
        private let lock = NSLock()
        private var isOver = false
        private var turns: [String: Int] = [:]
        private let group = DispatchGroup()

        /// - Parameter body: Failures do not matter here: the server may refuse, not stop.
        func start(_ name: String, _ body: @escaping (Int) throws -> Void) {
            group.enter()
            let thread = Foundation.Thread { [self] in
                defer { group.leave() }
                var turn = 0
                while !lock.withLock({ isOver }) {
                    // Not at full speed when the server has cut someone who reads too slowly.
                    do { try body(turn) } catch { usleep(1000) }
                    turn += 1
                    lock.withLock { turns[name] = turn }
                }
            }
            thread.stackSize = 1 << 20
            thread.start()
        }

        func count(_ name: String) { lock.withLock { turns[name, default: 0] += 1 } }

        var counts: [String: Int] { lock.withLock { turns } }

        func end() { lock.withLock { isOver = true } }

        /// - Returns: `false` when some do not come back.
        func wait(_ timeout: TimeInterval) -> Bool { group.wait(timeout: .now() + timeout) == .success }
    }

    private func client(_ name: String) throws -> TestClient {
        garden.ensurePrivilegedUser(username: name, password: "secret")
        return try TestClient(port: garden.port, username: name, password: "secret")
    }

    private func change(_ socket: P7Socket, _ turn: Int, _ chat: String) {
        let ids = (0..<20).map { _ in UUID().uuidString }
        _ = socket.write(message("wired.federation.chats", ["wired.federation.chat_ids": [chat] + ids, "wired.federation.chat_names": ["Lounge"] + ids,
                                                            "wired.federation.writable_chats": [chat]]))
        _ = socket.write(message("wired.federation.folders", ["wired.federation.folder_ids": ids, "wired.federation.folder_names": ids]))
        announce(Array(ids.prefix(3)), on: socket)
        let card: [String: Any] = ["wired.federation.chat": chat, "wired.federation.person": UInt32(turn % 5), "wired.user.nick": "Mallory \(turn)",
                                   "wired.user.status": "", "wired.user.idle": false]
        _ = socket.write(message("wired.federation.chat_join", card))
        _ = socket.write(message("wired.federation.chat_say", ["wired.federation.chat": chat, "wired.federation.person": UInt32(turn % 5), "wired.chat.say": "Hello"]))
        if turn % 2 == 0 { _ = socket.write(message("wired.federation.chat_leave", ["wired.federation.chat": chat, "wired.federation.person": UInt32(turn % 5)])) }
        usleep(2000)
    }

    /// Answers everything with "yes".
    private func agree(_ socket: P7Socket) {
        guard let request = try? socket.readMessage(timeout: 1, enforceDeadline: true), let id = request.uint32(forField: "wired.transaction") else { return }
        let okay = P7Message(withName: "wired.okay", spec: App.spec)
        okay.addParameter(field: "wired.transaction", value: id)
        _ = socket.write(okay)
    }

    func testNobodyWaitsForEver() throws {
        // As much as it can.
        (FederationTiming.current.reading, FederationTiming.current.telling) = (1e6, 1e6)
        try gardener.addBoard("Local")
        try gardener.addThread("Mine", in: "Local")
        try gardener.share("Local", with: [server.id])
        try gardener.share(chat: 1, with: [server.id])
        let offered = UUID().uuidString.lowercased(), peer = server.fingerprints.identity
        let out = try acceptConnection(), incoming = try connect()
        change(out, 0, offered)
        try eventually("the chat is there") { App.federationController.read { $0.chat.number(peer: peer, share: offered) } != nil }
        let lounge = try XCTUnwrap(App.federationController.read { $0.chat.number(peer: peer, share: offered) })
        let hosted = try XCTUnwrap(App.federationController.link(server.id)?.chats[1]?.id)

        let clients = try (0..<9).map { try client("user\($0)") }
        try clients[8].ask("wired.log.subscribe")
        let crowd = Crowd()
        var users: [String: TestClient] = [:]
        func user(_ number: Int, _ name: String, _ body: @escaping (TestClient, Int) throws -> Void) {
            let client = clients[number]
            users[name] = client
            crowd.start(name) { turn in
                client.forget()
                try body(client, turn)
            }
        }
        crowd.start("offers") { self.change(out, $0, offered) }
        crowd.start("agrees") { _ in self.agree(out) }
        crowd.start("visits") { turn in
            let place: [String: Any] = ["wired.federation.chat": hosted, "wired.federation.person": UInt32(turn % 7)]
            _ = incoming.write(self.message("wired.federation.chat_join", place.merging([
                "wired.user.nick": "\(turn)", "wired.user.status": "", "wired.user.idle": false, "wired.federation.author_id": Data(repeating: 1, count: 24)
            ]) { $1 }))
            _ = incoming.write(self.message("wired.federation.chat_say", place.merging(["wired.chat.say": "Hi"]) { $1 }))
            if turn % 3 == 0 { _ = incoming.write(self.message("wired.federation.chat_leave", place)) }
            usleep(5000)
        }
        let told = Crowd()
        crowd.start("hears") { _ in
            _ = try incoming.readMessage(timeout: 1, enforceDeadline: true)
            told.count("visits")
        }
        for number in 0..<3 { user(number, "lists \(number)") { client, _ in _ = try client.chats() } }
        user(3, "private") { client, _ in
            let chat = try XCTUnwrap(client.ask("wired.chat.create_chat").first?.uint32(forField: "wired.chat.id"))
            try client.join(chat)
            try client.ask("wired.chat.leave_chat", ["wired.chat.id": chat])
        }
        user(4, "comes and goes") { client, turn in
            for chat in [1, lounge] {
                try client.join(chat)
                // Beyond the pace of a user, there is no answer.
                _ = client.socket.write(self.message("wired.chat.send_say", ["wired.chat.id": chat, "wired.chat.say": "\(turn)"]))
                try client.ask("wired.chat.leave_chat", ["wired.chat.id": chat])
            }
        }
        user(5, "changes") { client, turn in
            _ = try? client.join(1)
            _ = try? client.join(lounge)
            try client.ask("wired.user.set_nick", ["wired.user.nick": "Nick \(turn)"])
            try client.ask("wired.chat.send_typing", ["wired.chat.id": lounge, "wired.chat.typing": turn % 2 == 0])
        }
        user(6, "shares") { client, turn in
            try client.share(chat: 1, with: turn % 2 == 0 ? [] : [self.server.id])
            try client.share("Local", with: turn % 2 == 0 ? [] : [self.server.id])
            _ = try client.links()
        }
        user(7, "reads") { client, turn in
            _ = try client.boards()
            try client.addThread("\(turn)", in: "Local")
            _ = try client.ask("wired.file.list_directory", ["wired.file.path": "/"])
            _ = try client.ask("wired.board.get_threads")
        }
        user(8, "follows the log") { client, _ in _ = try client.links() }

        Foundation.Thread.sleep(forTimeInterval: 8)
        // An answer comes after all that the server sent before it, thousands of messages at times: such a user
        // hears something. One that waits for a thread that waits for another hears nothing any more.
        func progress() -> [String: Int] {
            var progress = crowd.counts
            for (name, client) in users { progress[name, default: 0] += client.received }
            // The server reads this one as slowly as it wants, and goes on answering.
            progress["visits"] = told.counts["visits"] ?? 0
            return progress
        }
        let before = progress()
        let end = Date().addingTimeInterval(20)
        var stuck: [String] = []
        repeat {
            Foundation.Thread.sleep(forTimeInterval: 1)
            stuck = progress().filter { $0.value == before[$0.key] }.keys.sorted()
        } while !stuck.isEmpty && Date() < end
        XCTAssertEqual(stuck, [], "\(progress())")
        crowd.end()
        // Those who wait for an answer that does not come would do so for a long time, and what the other server
        // says is read at its pace.
        if !crowd.wait(5) {
            clients.forEach { $0.socket.abort() }
            [out, incoming].forEach { $0.abort() }
            XCTAssertTrue(crowd.wait(20))
        }
        [out, incoming].forEach { $0.abort() }
        clients.forEach { $0.close() }
        XCTAssertNoThrow(try self.client("last").chats())
    }

    /// Lists that change entirely, as fast as they go: a user on a slow line stays connected.
    func testAServerThatChangesEverythingWithoutEnd() throws {
        try gardener.ask("wired.file.subscribe_directory", ["wired.file.path": "/"])
        let socket = try acceptConnection()
        defer { socket.disconnect() }
        let crowd = Crowd()
        crowd.start("lists") { _ in
            func names(_ count: Int) -> [String] { (0..<count).map { _ in UUID().uuidString } }
            let chats = names(LinkLimits.chats), folders = names(LinkLimits.folders), boards = names(LinkLimits.boards)
            _ = socket.write(self.message("wired.federation.chats", ["wired.federation.chat_ids": chats, "wired.federation.chat_names": chats]))
            _ = socket.write(self.message("wired.federation.folders", ["wired.federation.folder_ids": folders, "wired.federation.folder_names": folders]))
            _ = socket.write(self.message("wired.federation.shares", ["wired.federation.share_ids": boards, "wired.federation.share_paths": boards]))
            _ = socket.write(self.message("wired.federation.thread_headers.done"))
            if !socket.connected { usleep(100_000) }
        }
        var count = 0
        let end = Date().addingTimeInterval(15)
        while Date() < end, gardener.socket.connected {
            if (try? gardener.socket.readMessage(timeout: 0.5, enforceDeadline: true)) != nil { count += 1 }
            usleep(5000)
        }
        crowd.end()
        socket.abort()
        XCTAssertTrue(crowd.wait(20))
        XCTAssertTrue(gardener.socket.connected)
        XCTAssertGreaterThan(count, 100)
        XCTAssertLessThan(count, 2500)
        XCTAssertNoThrow(try gardener.links())
    }
}
