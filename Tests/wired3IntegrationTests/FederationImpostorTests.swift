import Foundation
import XCTest
import WiredSwift
@testable import wired3Lib

/// A linked server that passes for the users of this one: only what they wrote bears their name.
final class FederationImpostorTests: HostileServerTestCase {
    private var socket: P7Socket!

    override func setUpWithError() throws {
        try super.setUpWithError()
        try gardener.ask("wired.user.set_nick", ["wired.user.nick": "Inès"])
        socket = try acceptConnection()
    }

    override func tearDownWithError() throws {
        socket?.disconnect()
        try super.tearDownWithError()
    }

    /// Lets a user do something, and answers for the linked server.
    /// - Parameter error: What it refuses with. Empty: it does not answer.
    /// - Returns: What it received.
    private func answering(_ name: String, with error: String? = nil, _ body: () throws -> Void) throws -> P7Message {
        let received = expectation(description: name)
        var request: P7Message?
        DispatchQueue.global().async { [socket] in
            defer { received.fulfill() }
            while let message = try? socket?.readMessage(timeout: 5, enforceDeadline: true) {
                guard message.name == "wired.federation." + name, let id = message.uint32(forField: "wired.transaction") else { continue }
                request = message
                guard error != "" else { return }
                let answer = error.map { FederationController.error("wired.error." + $0, spec: App.spec) } ?? P7Message(withName: "wired.okay", spec: App.spec)
                answer.addParameter(field: "wired.transaction", value: id)
                _ = socket?.write(answer)
                return
            }
        }
        try body()
        wait(for: [received], timeout: 10)
        return try XCTUnwrap(request)
    }

    /// What a new thread is called once submitted.
    private func identifier(of submitted: P7Message) throws -> String {
        SubmissionIdentifier.derived(from: try XCTUnwrap(LinkLimits.uuid(submitted.uuid(forField: "wired.federation.submission"))),
                                     of: try XCTUnwrap(App.federationController.identity?.fingerprints?.identity))
    }

    /// Written with an earlier version, which gave the identifier itself.
    func testWhatWasWrittenBeforeIsStillTheirs() throws {
        share([])
        let user = try XCTUnwrap(App.usersController.user(withUsername: "gardener")?.id), former = UUID().uuidString.lowercased()
        let seal = try XCTUnwrap(App.federationController.read { $0.links[server.id]?.outgoing?.seal })
        var written = WrittenText(user: user, nick: "Inès")
        written.add(.subject, Data("Roses".utf8))
        XCTAssertNotNil(try App.federationController.store.noteWritten(former, on: server.fingerprints.identity, written, isNew: true))
        _ = socket.write(signed("thread_put", former, "Roses", seal.id(of: user)))
        let shown = try gardener.hear("wired.board.thread_added")
        XCTAssertEqual(shown.bool(forField: "wired.board.own_thread"), true)
        XCTAssertNil(shown.string(forField: "wired.federation.author"))
        let edited = try answering("submit_edit") {
            try gardener.ask("wired.board.edit_thread", ["wired.board.thread": former, "wired.board.subject": "Thorns", "wired.board.text": "Red"])
        }
        XCTAssertEqual(edited.uuid(forField: "wired.board.thread")?.lowercased(), former)
    }

    private func share(_ headers: [P7Message]) {
        _ = socket.write(message("wired.federation.shares", ["wired.federation.share_ids": [UUID().uuidString], "wired.federation.share_paths": ["Board"],
                                                             "wired.federation.writable_paths": ["Board"]]))
        headers.forEach { _ = socket.write($0) }
        _ = socket.write(message("wired.federation.thread_headers.done"))
    }

    private func signed(_ name: String, _ uuid: String, _ subject: String, _ author: Data, _ fields: [String: Any] = [:]) -> P7Message {
        let message = P7Message(withName: "wired.federation." + name, spec: App.spec)
        ThreadHeader(uuid: uuid, board: "Board", subject: subject, nick: "Administrator", postDate: Date(), replies: 0, emojis: "").write(to: message, board: "Board")
        message.addParameter(field: "wired.federation.author_id", value: author)
        fields.forEach { message.addParameter(field: $0.key, value: $0.value) }
        return message
    }
    /// Shows a thread, and gives its text to whoever opens it.
    /// - Returns: What a client reads.
    private func read(_ uuid: String, as version: (subject: String, text: String), by author: Data) throws -> P7Message {
        gardener.forget()
        _ = socket.write(signed("thread_put", uuid, version.subject, author))
        _ = try gardener.hear("wired.board.thread_changed")
        let received = expectation(description: "thread")
        DispatchQueue.global().async { [self] in
            defer { received.fulfill() }
            while let request = try? socket?.readMessage(timeout: 5, enforceDeadline: true) {
                guard request.name == "wired.federation.get_thread", let id = request.uint32(forField: "wired.transaction") else { continue }
                _ = socket?.write(message("wired.federation.thread", ["wired.transaction": id, "wired.board.thread": uuid, "wired.board.text": version.text]))
                _ = socket?.write(message("wired.federation.post_list.done", ["wired.transaction": id, "wired.board.thread": uuid]))
                return
            }
        }
        defer { wait(for: [received], timeout: 10) }
        return try XCTUnwrap(gardener.ask("wired.board.get_thread", ["wired.board.thread": uuid]).first)
    }

    func testAnOlderVersionIsNotTheirWordsAnyMore() throws {
        share([])
        let board = branch + "/Board"
        try eventually("the board is there") { try gardener.board(board)?.bool(forField: "wired.board.writable") == true }
        let written = try answering("submit_thread") {
            try gardener.ask("wired.board.add_thread", ["wired.board.board": board, "wired.board.subject": "Roses", "wired.board.text": "Red"])
        }
        let author = try XCTUnwrap(written.data(forField: "wired.federation.author_id")), roses = try identifier(of: written)
        _ = socket.write(signed("thread_put", roses, "Roses", author))
        _ = try gardener.hear("wired.board.thread_added")

        /// Whether this version is said to be of the user, its subject and its text.
        func assert(_ subject: String, _ text: String, isTheirs: (subject: Bool, text: Bool), line: UInt = #line) throws {
            let shown = try read(roses, as: (subject, text), by: author)
            XCTAssertEqual(shown.string(forField: "wired.federation.author"), isTheirs.text ? nil : "Hostile", "text", line: line)
            let header = try gardener.threads(in: board).first { $0.uuid(forField: "wired.board.thread")?.lowercased() == roses.lowercased() }
            XCTAssertEqual(header?.string(forField: "wired.federation.author"), isTheirs.subject ? nil : "Hostile", "subject", line: line)
            XCTAssertEqual(header?.bool(forField: "wired.board.own_thread"), true, line: line)
        }
        func edit(_ subject: String, _ text: String, refused error: String? = nil) throws {
            _ = try answering("submit_edit", with: error) {
                let refusal = try gardener.refusal("wired.board.edit_thread", ["wired.board.thread": roses, "wired.board.subject": subject, "wired.board.text": text])
                XCTAssertEqual(refusal, error == "" ? "link_unreachable" : error)
            }
        }
        try assert("Roses", "Red", isTheirs: (true, true))

        // Changed by the user: what it was before is not what they say any more.
        try edit("Thorns", "Black")
        try assert("Thorns", "Black", isTheirs: (true, true))
        try assert("Thorns", "Red", isTheirs: (true, false))
        try assert("Roses", "Black", isTheirs: (false, true))

        // Refused: nothing has changed.
        try edit("Leaves", "Green", refused: "permission_denied")
        try assert("Thorns", "Black", isTheirs: (true, true))
        try assert("Leaves", "Black", isTheirs: (false, true))
        try assert("Thorns", "Green", isTheirs: (true, false))

        // Without an answer, nobody knows: neither is held against the other server.
        try edit("Buds", "White", refused: "")
        try assert("Thorns", "Black", isTheirs: (true, true))
        try assert("Buds", "White", isTheirs: (true, true))
        try assert("Roses", "Red", isTheirs: (false, false))

        // The next one that is recorded settles it. The same words as before are theirs again.
        try edit("Roses", "Red")
        try assert("Roses", "Red", isTheirs: (true, true))
        try assert("Buds", "Black", isTheirs: (false, false))

        // It says that it has a new version, and shows nothing of it.
        try assert("Roses", "Red", isTheirs: (true, true))
        try edit("Petals", "Pink")
        try eventually("the former subject is not theirs any more") {
            try gardener.threads(in: board).first?.string(forField: "wired.federation.author") == "Hostile"
        }
    }

    /// Those who come and go in a list that never ends are not kept.
    func testAListOfPeopleThatDoesNotEnd() throws {
        let share = UUID().uuidString, federation = try XCTUnwrap(App.federationController)
        func about(_ name: String, _ fields: [String: Any] = [:]) { _ = socket.write(message("wired.federation.chat_" + name, ["wired.federation.chat": share].merging(fields) { $1 })) }
        _ = socket.write(message("wired.federation.chats", ["wired.federation.chat_ids": [share], "wired.federation.chat_names": ["Lounge"]]))
        try eventually("the chat is there") { try gardener.chats().count == 2 }
        let chat = try XCTUnwrap(gardener.chats().last?.uint32(forField: "wired.chat.id"))
        _ = try answering("chat_join") { try gardener.join(chat) }
        for number in 0..<200 {
            about("users", ["wired.federation.person": UInt32(number % 2), "wired.user.nick": "\(number)", "wired.user.status": "", "wired.user.idle": false])
            about("leave", ["wired.federation.person": UInt32(number % 2)])
        }
        about("users", ["wired.federation.person": UInt32(5), "wired.user.nick": "Last", "wired.user.status": "", "wired.user.idle": false])
        _ = try gardener.hear("wired.chat.user_join") { $0.string(forField: "wired.user.nick") == "Last" }
        XCTAssertEqual(federation.read { $0.chat.remote[chat]?.listed?.count }, 1)
        about("users.done")
        eventually("the list is over") { federation.read { $0.chat.remote[chat]?.listed == nil && $0.chat.people.people(in: chat).count == 1 } }
    }

    func testNobodyIsMadeToSpeakInAChat() throws {
        let share = UUID().uuidString
        func about(_ name: String, _ fields: [String: Any]) { _ = socket.write(message("wired.federation.chat_" + name, ["wired.federation.chat": share].merging(fields) { $1 })) }
        _ = socket.write(message("wired.federation.chats", ["wired.federation.chat_ids": [share], "wired.federation.chat_names": ["Lounge"],
                                                            "wired.federation.writable_chats": [share]]))
        try eventually("the chat is there") { try gardener.chats().count == 2 }
        let chat = try XCTUnwrap(gardener.chats().last?.uint32(forField: "wired.chat.id"))
        let entry = try answering("chat_join") { try gardener.join(chat) }
        let me = try XCTUnwrap(entry.uint32(forField: "wired.federation.person"))
        let author = try XCTUnwrap(entry.data(forField: "wired.federation.author_id"))
        about("users", ["wired.federation.person": UInt32(1), "wired.user.nick": "Mallory", "wired.user.status": "", "wired.user.idle": false,
                        "wired.federation.author": "Integration Test Server"])
        // Nor does somebody come from this server through another.
        XCTAssertEqual(try gardener.hear("wired.chat.user_join").string(forField: "wired.federation.author"), "Hostile")

        let text = "Hello", id = UUID().uuidString
        _ = try answering("chat_say") { try gardener.ask("wired.chat.send_say", ["wired.chat.id": chat, "wired.chat.say": text]) }
        gardener.forget()
        about("say", ["wired.federation.own_person": me, "wired.chat.say": "I never said this"])
        about("me", ["wired.federation.own_person": me, "wired.chat.me": text])
        about("say", ["wired.federation.own_person": me, "wired.chat.say": text, "wired.chat.message.id": id])
        // Once: it does not repeat it when it pleases it.
        about("say", ["wired.federation.own_person": me, "wired.chat.say": text])
        about("say", ["wired.federation.person": UInt32(1), "wired.chat.say": "End"])
        let said = try gardener.hear("wired.chat.say")
        XCTAssertEqual(said.string(forField: "wired.chat.say"), text)
        XCTAssertEqual(said.uint32(forField: "wired.user.id"), gardener.id)
        XCTAssertEqual(try gardener.hear("wired.chat.say").string(forField: "wired.chat.say"), "End")
        XCTAssertEqual(gardener.heard.compactMap(\.name), [])

        // The same for what they think of it.
        func react(_ emoji: String, _ nick: String) {
            about("reaction", ["wired.chat.message.id": id, "wired.chat.reaction.emoji": emoji, "wired.chat.reaction.count": UInt32(1),
                               "wired.federation.added": true, "wired.user.nick": nick, "wired.federation.author_id": author])
        }
        react("👎", "Administrator")
        XCTAssertEqual(try gardener.hear("wired.chat.reaction_added").string(forField: "wired.chat.reaction.nick"), "Administrator · Hostile")
        _ = try answering("chat_reaction") {
            try gardener.ask("wired.chat.add_reaction", ["wired.chat.id": chat, "wired.chat.message.id": id, "wired.chat.reaction.emoji": "👍"])
        }
        react("👍", "Administrator")
        XCTAssertEqual(try gardener.hear("wired.chat.reaction_added").string(forField: "wired.chat.reaction.nick"), "Inès")
    }

    func testNobodyIsMadeToWriteInABoard() throws {
        func thread(_ uuid: String) throws -> P7Message? {
            try gardener.threads(in: branch + "/Board").first { $0.uuid(forField: "wired.board.thread")?.lowercased() == uuid.lowercased() }
        }
        share([])
        try eventually("the board is there") { try gardener.board(branch + "/Board")?.bool(forField: "wired.board.writable") == true }
        let written = try answering("submit_thread") {
            try gardener.ask("wired.board.add_thread", ["wired.board.board": branch + "/Board", "wired.board.subject": "Roses", "wired.board.text": "Red"])
        }
        let author = try XCTUnwrap(written.data(forField: "wired.federation.author_id")), roses = try identifier(of: written)

        // Their thread, with their name whatever the other server says.
        gardener.forget()
        _ = socket.write(signed("thread_put", roses, "Roses", author, ["wired.board.text": "Red"]))
        let mine = try gardener.hear("wired.board.thread_added")
        XCTAssertEqual(mine.string(forField: "wired.user.nick"), "Inès")
        XCTAssertNil(mine.string(forField: "wired.federation.author"))
        XCTAssertEqual(mine.bool(forField: "wired.board.own_thread"), true)

        // Something they never wrote is from the other server.
        let forged = UUID().uuidString
        _ = socket.write(signed("thread_put", forged, "Tulips", author, ["wired.board.text": "Blue"]))
        let theirs = try gardener.hear("wired.board.thread_added")
        XCTAssertEqual(theirs.string(forField: "wired.federation.author"), "Hostile")
        XCTAssertEqual(theirs.bool(forField: "wired.board.own_thread"), false)
        _ = socket.write(message("wired.federation.post_put", ["wired.board.thread": roses, "wired.board.post": UUID().uuidString, "wired.board.text": "Never",
                                                                "wired.board.post_date": Date(), "wired.user.nick": "Inès", "wired.federation.author_id": author]))
        let post = try gardener.hear("wired.board.thread_changed")
        XCTAssertEqual(post.string(forField: "wired.federation.author"), "Hostile")
        XCTAssertEqual(post.bool(forField: "wired.board.own_post"), false)
        // Nor is it from this one because it says so.
        let named = signed("thread_put", UUID().uuidString, "Lilies", Data(repeating: 1, count: 24))
        named.addParameter(field: "wired.federation.author", value: "Integration Test Server")
        _ = socket.write(named)
        XCTAssertEqual(try gardener.hear("wired.board.thread_added").string(forField: "wired.federation.author"), "Hostile")

        // Changed there: still theirs, to change or delete, but not their words.
        XCTAssertEqual(try read(roses, as: ("Roses", "Black"), by: author).string(forField: "wired.federation.author"), "Hostile")
        XCTAssertNil(try read(roses, as: ("Roses", "Red"), by: author).string(forField: "wired.federation.author"))
        share([signed("thread_headers", roses, "Thorns", author), signed("thread_headers", forged, "Tulips", author)])
        try eventually("the subject has changed") { try thread(roses)?.string(forField: "wired.board.subject") == "Thorns" }
        XCTAssertEqual(try thread(roses)?.string(forField: "wired.federation.author"), "Hostile")
        XCTAssertEqual(try thread(roses)?.string(forField: "wired.user.nick"), "Inès")
        XCTAssertEqual(try thread(roses)?.bool(forField: "wired.board.own_thread"), true)
        XCTAssertEqual(try thread(forged)?.bool(forField: "wired.board.own_thread"), false)
        XCTAssertEqual(try thread(forged)?.string(forField: "wired.federation.author"), "Hostile")
    }
}
