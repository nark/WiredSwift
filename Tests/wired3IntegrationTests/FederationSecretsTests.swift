import Foundation
import XCTest
import WiredSwift
@testable import wired3Lib

/// Values that must not be found where they have nothing to do, whatever they are written like.
private final class Secrets {
    private let lock = NSLock()
    private var values: [(name: String, forms: [Data])] = []
    /// All that was seen: a secret may be known only after it went by.
    private var seen: [(data: Data, place: String)] = []
    private(set) var messages: [String: Int] = [:]

    func add(_ name: String, _ text: String) { add(name, forms: [text]) }

    func add(_ name: String, bytes: Data) {
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        add(name, forms: [hex, hex.uppercased(), bytes.base64EncodedString(), hex.sha256()], raw: [bytes, Data(hex.utf8).base64EncodedData()])
    }

    private func add(_ name: String, forms: [String], raw: [Data] = []) {
        lock.withLock { values.append((name, forms.map { Data($0.utf8) } + raw)) }
    }

    func look(in data: Data, _ place: String) {
        lock.withLock { seen.append((data, place)) }
    }

    func look(in text: String, _ place: String) { look(in: Data(text.utf8), place) }

    func look(in message: P7Message, _ place: String) {
        lock.withLock { messages[message.name ?? "?", default: 0] += 1 }
        for field in message.parameterKeys {
            let where_ = "\(place) \(message.name ?? "?") \(field)"
            if let data = message.data(forField: field) { look(in: data, where_) }
            if let text = message.string(forField: field) { look(in: text, where_) }
            for item in message.list(forField: field) ?? [] {
                if let data = item as? Data { look(in: data, where_) } else { look(in: "\(item)", where_) }
            }
        }
    }

    var found: [String] {
        lock.withLock {
            Set(values.flatMap { value in
                seen.filter { item in value.forms.contains { item.data.range(of: $0) != nil } }.map { "\(value.name) in \($0.place)" }
            }).sorted()
        }
    }
}

private func signIn(_ port: Int, _ login: String, _ password: String, nick: String = "Inès") throws -> TestClient {
    let client = try TestClient(port: port, username: login, password: password, nick: nick)
    App.clientsController.connectedClientsSnapshot().first { $0.userID == client.id }?.ip = "203.0.113.77"
    return client
}

/// What goes to a linked server, which is the test itself.
final class FederationSentTests: HostileServerTestCase {
    func testNothingPrivateIsSent() throws {
        let secrets = Secrets()
        secrets.add("login", "login-zebra-17")
        secrets.add("login without a nick", "login-okapi-19")
        secrets.add("password", "password-zebra-18")
        secrets.add("address", "203.0.113.77")
        secrets.add("path", garden.rootURL.lastPathComponent)
        secrets.add("secret of the link", bytes: server.secret)
        let invitation = try gardener.invite(address: "garden.example")
        let code = try XCTUnwrap(ServerInvitation(XCTUnwrap(invitation.string(forField: "wired.federation.code"))))
        secrets.add("invitation", code.code)
        secrets.add("token", bytes: code.token)
        for login in ["login-zebra-17", "login-okapi-19"] { garden.ensurePrivilegedUser(username: login, password: "password-zebra-18") }
        let user = try signIn(garden.port, "login-zebra-17", "password-zebra-18"), blank = try signIn(garden.port, "login-okapi-19", "password-zebra-18", nick: "\u{200B}")
        defer { [user, blank].forEach { $0.close() } }

        // What this server shares.
        let files = garden.filesURL
        for name in ["a.txt", "gone.txt"] {
            try FileManager.default.createDirectory(at: files.appendingPathComponent("Shared"), withIntermediateDirectories: true)
            try Data("text".utf8).write(to: files.appendingPathComponent("Shared/" + name))
        }
        try user.addBoard("Local")
        let thread = try user.addThread("Mine", in: "Local")
        try user.ask("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "Post"])
        try user.ask("wired.board.add_reaction", ["wired.board.thread": thread, "wired.board.reaction.emoji": "👍"])
        try gardener.share("Local", with: [server.id], writable: true)
        try gardener.share(chat: 1, with: [server.id], writable: true)
        try gardener.ask("wired.federation.set_shares", ["wired.file.path": "/Shared", "wired.federation.links": [server.id]])

        let outgoing = try acceptConnection(), incoming = try connect()
        var shares: [String: String] = [:]
        let lock = NSLock()
        let over = DispatchGroup()
        for (name, socket) in [("outgoing", outgoing), ("incoming", incoming)] {
            DispatchQueue.global().async(group: over) {
                while let message = try? socket.readMessage(timeout: 20, enforceDeadline: true) {
                    secrets.look(in: message, name)
                    lock.withLock {
                        shares[message.name ?? ""] = (message.stringList(forField: "wired.federation.chat_ids") ?? message.stringList(forField: "wired.federation.folder_ids"))?.first
                    }
                    guard name == "outgoing", let id = message.uint32(forField: "wired.transaction") else { continue }
                    _ = socket.write(self.message("wired.okay", ["wired.transaction": id]))
                }
            }
        }
        func sent(_ name: String, _ count: Int = 1) throws { try eventually(name) { secrets.messages[name] ?? 0 >= count } }

        // Asked for by the other server: what is there, and what is not.
        try sent("wired.federation.folders")
        try sent("wired.federation.chats")
        try sent("wired.federation.thread_headers.done")
        let folder = try XCTUnwrap(lock.withLock { shares["wired.federation.folders"] }), chat = try XCTUnwrap(lock.withLock { shares["wired.federation.chats"] })
        try FileManager.default.removeItem(at: files.appendingPathComponent("Shared/gone.txt"))
        var request: UInt32 = 0
        func ask(_ name: String, _ fields: [String: Any]) {
            request += 1
            _ = incoming.write(message("wired.federation." + name, fields.merging(["wired.transaction": request]) { $1 }))
        }
        ask("get_thread", ["wired.board.thread": thread])
        ask("get_thread", ["wired.board.thread": UUID().uuidString])
        for path in ["", "a.txt", "gone.txt", "../..", "none/none"] {
            ask("list_directory", ["wired.federation.share": folder, "wired.file.path": path, "wired.file.recursive": true])
            ask("get_info", ["wired.federation.share": folder, "wired.file.path": path])
            secrets.look(in: try download(folder, path), "download")
        }
        try sent("wired.federation.post_list.done")
        try sent("wired.federation.file_list.done")
        try sent("wired.error", 5)

        // What happens here afterwards, by a user with a nick and by one without.
        ask("chat_join", ["wired.federation.chat": chat, "wired.federation.person": UInt32(1), "wired.user.nick": "Paul", "wired.user.status": "",
                          "wired.user.idle": false, "wired.federation.author_id": Data(repeating: 1, count: 24)])
        for client in [user, blank] {
            let mine = try client.addThread("Second \(client.id)", in: "Local")
            try client.ask("wired.board.edit_thread", ["wired.board.thread": mine, "wired.board.subject": "Third \(client.id)", "wired.board.text": "Text"])
            try client.ask("wired.board.add_post", ["wired.board.thread": mine, "wired.board.text": "Post"])
            try client.join(1)
            try client.ask("wired.chat.send_say", ["wired.chat.id": UInt32(1), "wired.chat.say": "Hello"])
            _ = client.socket.write(message("wired.user.set_status", ["wired.user.status": "Here"]))
            try client.ask("wired.chat.set_topic", ["wired.chat.id": UInt32(1), "wired.chat.topic.topic": "Topic"])
        }
        try sent("wired.federation.thread_put", 4)
        try sent("wired.federation.chat_say", 2)

        // What they do in the other server.
        let place = UUID().uuidString
        _ = outgoing.write(message("wired.federation.shares", ["wired.federation.share_ids": [UUID().uuidString], "wired.federation.share_paths": ["Board"],
                                                               "wired.federation.writable_paths": ["Board"]]))
        _ = outgoing.write(header(uuid: place))
        _ = outgoing.write(message("wired.federation.thread_headers.done"))
        _ = outgoing.write(message("wired.federation.chats", ["wired.federation.chat_ids": [place], "wired.federation.chat_names": ["Lounge"],
                                                              "wired.federation.writable_chats": [place]]))
        _ = outgoing.write(message("wired.federation.folders", ["wired.federation.folder_ids": [place], "wired.federation.folder_names": ["Tools"]]))
        try eventually("the chat is there") { try user.chats().count == 2 }
        let there = try XCTUnwrap(user.chats().last?.uint32(forField: "wired.chat.id"))
        for client in [user, blank] {
            try client.ask("wired.board.add_thread", ["wired.board.board": branch + "/Board", "wired.board.subject": "There", "wired.board.text": "Text"])
            try client.ask("wired.board.add_post", ["wired.board.thread": place, "wired.board.text": "Text"])
            try client.ask("wired.board.add_reaction", ["wired.board.thread": place, "wired.board.reaction.emoji": "👍"])
            try client.join(there)
            _ = try client.refusal("wired.chat.send_say", ["wired.chat.id": there, "wired.chat.say": "Hello"])
            _ = try client.refusal("wired.file.list_directory", ["wired.file.path": "/\(branch)/Tools"])
        }
        for name in ["submit_thread", "submit_post", "submit_reaction", "chat_say", "chat_join", "list_directory"] { try sent("wired.federation." + name, 2) }
        try gardener.ask("wired.federation.unlink", ["wired.federation.link": server.id])
        [outgoing, incoming].forEach { $0.abort() }
        XCTAssertEqual(over.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(secrets.found, [])
    }

    /// - Returns: What comes back.
    private func download(_ share: String, _ path: String) throws -> Data {
        let own = try XCTUnwrap(App.serverController.serverIdentity?.fingerprints)
        let socket = try LinkConnection.open(XCTUnwrap(ServerAddress("127.0.0.1:\(garden.port)")), as: .peer(server.id), password: server.password,
                                             expecting: own, spec: App.spec)
        defer { socket.disconnect() }
        let statement = try XCTUnwrap(LinkStatement(.download, from: server.fingerprints, to: own, session: socket, details: [server.id, share, path, "0"]))
        let request = message("wired.federation.download_file", ["wired.federation.share": share, "wired.file.path": path, "wired.transfer.data_offset": UInt64(0)])
        request.add(try XCTUnwrap(identity.linkProof(for: statement)))
        XCTAssertTrue(socket.write(request))
        let answer = try socket.readMessage(timeout: 10, enforceDeadline: true)
        XCTAssertEqual(answer.name, path == "a.txt" ? "wired.transfer.download" : "wired.error", path)
        return Data(answer.xml().utf8)
    }
}

/// What two real servers keep, and tell their users.
final class FederationTracesTests: SerializedIntegrationTestCase {
    private final class Log: LoggerDelegate {
        let secrets: Secrets
        let next: LoggerDelegate?
        init(_ secrets: Secrets, next: LoggerDelegate?) { (self.secrets, self.next) = (secrets, next) }
        func loggerDidOutput(logger: Logger, output: String) { next?.loggerDidOutput(logger: logger, output: output) }
        func loggerDidLog(level: Logger.LogLevel, message: String, date: Date) {
            secrets.look(in: message, "log here")
            next?.loggerDidLog(level: level, message: message, date: date)
        }
    }

    func testNothingPrivateIsKeptNorTold() throws {
        FederationTiming.current = FederationTiming(connect: 3, reply: 5, linking: 20, firstRetry: 0.2, longestRetry: 0.5, refusedRetry: 3600,
                                                    ping: 1, silence: 5, grace: 0.3, thread: 3)
        defer { FederationTiming.current = FederationTiming() }
        let garden = try IntegrationServerRuntime(), workshop = try ServerProcess(name: "The Workshop")
        defer {
            workshop.remove()
            XCTAssertNoThrow(try garden.stop(cleanup: true))
        }
        try garden.start()
        try workshop.start()
        for login in ["login-zebra-17", "login-okapi-19"] { garden.ensurePrivilegedUser(username: login, password: "password-zebra-18") }

        // `everywhere` goes nowhere, `here` not to the other server, nor `there` to this one.
        let everywhere = Secrets(), here = Secrets(), there = Secrets()
        for (login, name) in [("login-zebra-17", "login"), ("login-okapi-19", "login without a nick"), ("203.0.113.77", "address"), ("password-zebra-18", "password"),
                              (garden.rootURL.lastPathComponent, "path")] { here.add(name, login) }
        for (text, name) in [(workshop.root.lastPathComponent, "path"), (workshop.password, "password")] { there.add(name, text) }
        everywhere.add("password", "password-zebra-18")
        let log = Log(everywhere, next: Logger.delegate)
        Logger.delegate = log
        Logger.setMaxLevel(.VERBOSE)
        defer {
            Logger.delegate = log.next
            Logger.setMaxLevel(.INFO)
        }
        let user = try signIn(garden.port, "login-zebra-17", "password-zebra-18"), blank = try signIn(garden.port, "login-okapi-19", "password-zebra-18", nick: "\u{200B}")
        let worker = try workshop.signIn()
        defer { [user, blank, worker].forEach { $0.close() } }
        for client in [user, blank] {
            client.listener = { message in
                // It is to who invites that the code is given.
                if message.name != "wired.federation.invitation" { everywhere.look(in: message, "message here") }
                there.look(in: message, "message here")
            }
        }
        worker.listener = { message in
            if message.name != "wired.federation.invitation" { everywhere.look(in: message, "message there") }
            here.look(in: message, "message there")
        }

        // Invitations: one spoiled, one that serves, twice.
        func invite(_ client: TestClient, _ address: String) throws -> ServerInvitation {
            let invitation = try client.invite(address: address), code = try XCTUnwrap(invitation.string(forField: "wired.federation.code"))
            let read = try XCTUnwrap(ServerInvitation(code))
            everywhere.add("invitation", code)
            everywhere.add("invitation as a link", try XCTUnwrap(invitation.string(forField: "wired.federation.url")))
            everywhere.add("token", bytes: read.token)
            return read
        }
        func accept(_ invitation: ServerInvitation) throws -> String? {
            try user.refusal("wired.federation.accept_invitation", ["wired.federation.code": invitation.code, "wired.federation.address": "127.0.0.1:\(garden.port)"])
        }
        _ = try invite(user, "127.0.0.1:\(garden.port)")
        let good = try invite(worker, workshop.address)
        let token = Data((0..<32).map { UInt8($0 * 7) })
        let spoiled = try XCTUnwrap(ServerInvitation(number: good.number, token: token, address: good.address, fingerprints: good.fingerprints, name: "x"))
        everywhere.add("spoiled token", bytes: token)
        XCTAssertEqual(try accept(spoiled), "invitation_invalid")
        XCTAssertNil(try accept(good))
        XCTAssertEqual(try accept(good), "invitation_used")
        let link = try XCTUnwrap(App.federationController.currentLinks.first?.server)
        everywhere.add("secret of the link", bytes: link.secret)
        try eventually("both servers are connected") { try user.links().first?.state == 0 && worker.links().first?.state == 0 }

        // Both share, both use.
        for (client, files) in [(user, garden.filesURL), (worker, workshop.root.appendingPathComponent("files"))] {
            try FileManager.default.createDirectory(at: files.appendingPathComponent("Tools"), withIntermediateDirectories: true)
            for name in ["a.txt", "gone.txt"] { try Data(name.utf8).write(to: files.appendingPathComponent("Tools/" + name)) }
            try client.addBoard("Board")
            try client.addThread("First", in: "Board")
            try client.share("Board", with: [link.id], writable: true)
            try client.share(chat: 1, with: [link.id], writable: true)
            try client.ask("wired.federation.set_shares", ["wired.file.path": "/Tools", "wired.federation.links": [link.id]])
        }
        for (client, origin, port, login, password, files) in [
            (user, "The Workshop", garden.port, "login-zebra-17", "password-zebra-18", workshop.root.appendingPathComponent("files")),
            (blank, "The Workshop", garden.port, "login-okapi-19", "password-zebra-18", workshop.root.appendingPathComponent("files")),
            (worker, "Integration Test Server", workshop.port, "admin", workshop.password, garden.filesURL)] {
            let board = "Shared by \(origin)/Board", folder = "/Shared by \(origin)/Tools"
            try eventually("the board is there") { try client.board(board)?.bool(forField: "wired.board.writable") == true }
            try eventually("the folder is there") { try client.refusal("wired.file.list_directory", ["wired.file.path": folder]) == nil }
            let thread = try XCTUnwrap(client.threads(in: board).first?.uuid(forField: "wired.board.thread"))
            _ = try client.texts(thread)
            try client.ask("wired.board.add_thread", ["wired.board.board": board, "wired.board.subject": "Second", "wired.board.text": "Text"])
            try client.ask("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "Text"])
            _ = try client.refusal("wired.board.delete_thread", ["wired.board.thread": thread])
            try eventually("the chat is there") { try client.chats().contains { $0.string(forField: "wired.federation.origin") != nil } }
            let chat = try XCTUnwrap(client.chats().first { $0.string(forField: "wired.federation.origin") != nil }?.uint32(forField: "wired.chat.id"))
            for person in try client.join(chat) + [message("wired.user.info", ["wired.user.id": client.id])] {
                guard let id = person.uint32(forField: "wired.user.id") else { continue }
                _ = try client.refusal("wired.user.get_info", ["wired.user.id": id])
            }
            try client.ask("wired.chat.send_say", ["wired.chat.id": chat, "wired.chat.say": "Hello"])
            // A file that comes, and those that do not.
            _ = try client.ask("wired.file.get_info", ["wired.file.path": folder + "/a.txt"])
            try? FileManager.default.removeItem(at: files.appendingPathComponent("Tools/gone.txt"))
            let privateValues = client === worker ? here : there
            for name in ["a.txt", "gone.txt", "../../wired3.sqlite"] {
                let answer = try download(folder + "/" + name, port, login, password)
                everywhere.look(in: answer, "download")
                privateValues.look(in: answer, "download")
                XCTAssertEqual(answer.name, name == "a.txt" ? "wired.transfer.download" : "wired.error", name)
            }
        }
        XCTAssertGreaterThan(try worker.boards().count, 1)
        // The other server stops, and comes back: the errors of the connection are in the log too.
        workshop.stop()
        try eventually("away") { try user.links().first?.state != 0 }
        XCTAssertNotNil(try download("/Shared by The Workshop/Tools/a.txt", garden.port, "login-zebra-17", "password-zebra-18").errorName)
        try workshop.start()
        try eventually("back", timeout: 30) { try user.links().first?.state == 0 }
        try user.ask("wired.federation.unlink", ["wired.federation.link": link.id])
        let last = try workshop.signIn()
        defer { last.close() }
        last.listener = worker.listener
        try eventually("undone there too") { try last.links().isEmpty }

        // The events are messages to those who read them: they were looked at on the way.
        XCTAssertGreaterThan(try user.ask("wired.event.get_events", ["wired.event.last_event_count": UInt32(1000)]).count, 10)
        XCTAssertGreaterThan(try last.ask("wired.event.get_events", ["wired.event.last_event_count": UInt32(1000)]).count, 10)
        // Its own password is written there once, at its first start.
        for line in workshop.log.split(separator: "\n") {
            everywhere.look(in: String(line), "log there")
            here.look(in: String(line), "log there")
        }
        XCTAssertTrue(workshop.log.contains("Linked with"))
        XCTAssertEqual(everywhere.found + here.found + there.found, [])
    }

    private func message(_ name: String, _ fields: [String: Any]) -> P7Message {
        let message = P7Message(withName: name, spec: App.spec)
        fields.forEach { message.addParameter(field: $0.key, value: $0.value) }
        return message
    }

    /// - Returns: The first answer.
    private func download(_ path: String, _ port: Int, _ login: String, _ password: String) throws -> P7Message {
        let client = try signIn(port, login, password)
        defer { client.close() }
        XCTAssertTrue(client.socket.write(message("wired.transfer.download_file", ["wired.transaction": UInt32(7), "wired.file.path": path,
                                                                                   "wired.transfer.data_offset": UInt64(0), "wired.transfer.rsrc_offset": UInt64(0)])))
        while true {
            let answer = try client.socket.readMessage(timeout: 20, enforceDeadline: true)
            if answer.uint32(forField: "wired.transaction") == 7, answer.name != "wired.transfer.queue" { return answer }
        }
    }
}
