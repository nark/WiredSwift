import Foundation
import SocketSwift
import XCTest
import WiredSwift
@testable import wired3Lib

/// A test that plays the part of a linked server, with the identity and the secret of a link that exists.
class HostileServerTestCase: SerializedIntegrationTestCase {
    final class Secret: SocketPasswordDelegate {
        let verifier: String
        init(_ verifier: String) { self.verifier = verifier }
        func passwordForUsername(username: String) -> String? { verifier }
        func passwordSaltForUsername(username: String) -> String? { nil }
        func isLegacyUser(username: String) -> Bool { false }
    }

    private(set) var garden: IntegrationServerRuntime!
    private(set) var gardener: TestClient!
    private(set) var listener: Socket!
    private(set) var identity: ServerIdentity!
    private(set) var server: LinkedServer!
    let branch = "Shared by Hostile"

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
    func acceptConnection() throws -> P7Socket {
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

    func message(_ name: String, _ fields: [String: Any] = [:]) -> P7Message {
        let message = P7Message(withName: name, spec: App.spec)
        for (field, value) in fields { message.addParameter(field: field, value: value) }
        return message
    }

    func header(_ name: String = "wired.federation.thread_headers", uuid: String = UUID().uuidString, board: String = "Board") -> P7Message {
        let message = message(name)
        ThreadHeader(uuid: uuid, board: board, subject: "Subject", nick: "Mallory", postDate: Date(), replies: 0, emojis: "").write(to: message, board: board)
        return message
    }

    func announce(_ threads: [String], on socket: P7Socket) {
        _ = socket.write(message("wired.federation.shares", ["wired.federation.share_ids": [UUID().uuidString], "wired.federation.share_paths": ["Board"]]))
        threads.forEach { _ = socket.write(header(uuid: $0)) }
        _ = socket.write(message("wired.federation.thread_headers.done"))
    }

    /// Connects to the server, as the linked one.
    /// - Parameter prepare: Called once the session is open, before it says who it is.
    func connect(prepare: () throws -> Void = {}) throws -> P7Socket {
        let own = try XCTUnwrap(App.serverController.serverIdentity?.fingerprints)
        let socket = try LinkConnection.open(XCTUnwrap(ServerAddress("127.0.0.1:\(garden.port)")), as: .peer(server.id), password: server.password,
                                             expecting: own, spec: App.spec)
        let statement = try XCTUnwrap(LinkStatement(.hello, from: server.fingerprints, to: own, session: socket, details: [server.id]))
        let hello = message("wired.federation.hello")
        hello.add(try XCTUnwrap(identity.linkProof(for: statement)))
        try prepare()
        XCTAssertTrue(socket.write(hello))
        XCTAssertEqual(try socket.readMessage(timeout: 5, enforceDeadline: true).name, "wired.okay")
        return socket
    }
}
