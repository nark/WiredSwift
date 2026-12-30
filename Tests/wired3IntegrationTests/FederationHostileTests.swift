import Foundation
import SocketSwift
import XCTest
import WiredSwift
@testable import wired3Lib

/// A linked server that does what no honest one would. The test plays its part, with the identity and
/// the secret of a link that exists.
final class FederationHostileTests: SerializedIntegrationTestCase {
    private final class Secret: SocketPasswordDelegate {
        let verifier: String
        init(_ verifier: String) { self.verifier = verifier }
        func passwordForUsername(username: String) -> String? { verifier }
        func passwordSaltForUsername(username: String) -> String? { nil }
        func isLegacyUser(username: String) -> Bool { false }
    }

    private var garden: IntegrationServerRuntime!
    private var gardener: TestClient!
    private var listener: Socket!
    private var identity: ServerIdentity!
    private var server: LinkedServer!
    private let branch = "Shared by Hostile"

    override func setUpWithError() throws {
        try super.setUpWithError()
        FederationTiming.current = FederationTiming(connect: 3, reply: 5, linking: 20, firstRetry: 0.2, longestRetry: 0.5, refusedRetry: 3600,
                                                    ping: 1, silence: 5, grace: 0.3, thread: 1)
        garden = try IntegrationServerRuntime()
        try garden.start()
        garden.ensurePrivilegedUser(username: "gardener", password: "secret")
        gardener = try TestClient(port: garden.port, username: "gardener", password: "secret")
        let folder = garden.rootURL.appendingPathComponent("hostile")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        identity = try XCTUnwrap(ServerIdentity(workingDirectory: folder.path))
        listener = try Socket.tcpListening(port: 0, address: "127.0.0.1")
        server = LinkedServer(id: UUID().uuidString.lowercased(), secret: Data(repeating: 9, count: 32), name: "Hostile",
                              address: try XCTUnwrap(ServerAddress(host: "127.0.0.1", port: Int(listener.port()))),
                              fingerprints: try XCTUnwrap(identity.fingerprints), shown: true, branch: LinkedServer.Branch(name: branch))
        let federation = try XCTUnwrap(App.federationController)
        XCTAssertTrue(try federation.store.add(server))
        federation.change { $0.links[server.id] = FederationController.Link(server: server) }
    }

    override func tearDownWithError() throws {
        gardener?.close()
        listener?.shutdown()
        listener?.close()
        try garden?.stop(cleanup: true)
        FederationTiming.current = FederationTiming()
        try super.tearDownWithError()
    }

    /// Lets the server connect to the hostile one, and answers its hello.
    private func acceptConnection() throws -> P7Socket {
        App.federationController.connect(server.id)
        let socket = P7Socket(socket: try listener.accept(), spec: App.spec)
        let secret = Secret(server.password.sha256())
        socket.passwordProvider = secret
        socket.identityProvider = identity
        try socket.accept(compression: .ALL, cipher: .SECURE_ONLY, checksum: .SECURE_ONLY)
        XCTAssertEqual(try socket.readMessage(timeout: 5, enforceDeadline: true).name, "wired.federation.hello")
        XCTAssertTrue(socket.write(P7Message(withName: "wired.okay", spec: App.spec)))
        withExtendedLifetime(secret) {}
        return socket
    }

    private func message(_ name: String, _ fields: [String: Any] = [:]) -> P7Message {
        let message = P7Message(withName: name, spec: App.spec)
        for (field, value) in fields { message.addParameter(field: field, value: value) }
        return message
    }

    private func header(_ name: String = "wired.federation.thread_headers", uuid: String = UUID().uuidString, board: String = "Board") -> P7Message {
        let message = message(name)
        ThreadHeader(uuid: uuid, board: board, subject: "Subject", nick: "Mallory", postDate: Date(), replies: 0, emojis: "").write(to: message, board: board)
        return message
    }

    private func announce(_ threads: [String], on socket: P7Socket) {
        _ = socket.write(message("wired.federation.shares", ["wired.federation.share_ids": [UUID().uuidString], "wired.federation.share_paths": ["Board"]]))
        threads.forEach { _ = socket.write(header(uuid: $0)) }
        _ = socket.write(message("wired.federation.thread_headers.done"))
    }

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
        let own = try XCTUnwrap(App.serverController.serverIdentity?.fingerprints)
        let socket = try LinkConnection.open(XCTUnwrap(ServerAddress("127.0.0.1:\(garden.port)")), as: .peer(server.id), password: server.password,
                                             expecting: own, spec: App.spec)
        defer { socket.disconnect() }
        let statement = try XCTUnwrap(LinkStatement(.hello, from: server.fingerprints, to: own, session: socket, details: [server.id]))
        let hello = message("wired.federation.hello")
        hello.add(try XCTUnwrap(identity.linkProof(for: statement)))
        XCTAssertTrue(socket.write(hello))
        XCTAssertEqual(try socket.readMessage(timeout: 5, enforceDeadline: true).name, "wired.okay")

        // It never reads again: the users of this server do not notice.
        let start = Date()
        for number in 0..<300 { try gardener.ask("wired.board.add_thread", ["wired.board.board": "Local", "wired.board.subject": "\(number)",
                                                                            "wired.board.text": String(repeating: "\(number) ", count: 5000)]) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
        XCTAssertEqual(try gardener.threads(in: "Local").count, 301)
    }
}
