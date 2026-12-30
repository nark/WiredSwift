import Foundation
import SocketSwift
import XCTest
import WiredSwift
@testable import wired3Lib
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// What a linked server can make this one keep, and what it cannot take from the others.
final class FederationBoundsTests: HostileServerTestCase {
    /// Memory of this process that counts against it, in bytes.
    private func footprint() -> UInt64 {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
        #else
        let fields = ((try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8)) ?? "").split(separator: " ")
        return fields.count > 1 ? (UInt64(fields[1]) ?? 0) * 4096 : 0
        #endif
    }

    /// Another linked server than `server`, that the test plays as well.
    private final class Other {
        let identity: ServerIdentity
        let listener: Socket
        let server: LinkedServer

        init(_ folder: URL, name: String, createdAt: Date) throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            identity = try XCTUnwrap(ServerIdentity(workingDirectory: folder.path))
            listener = try Socket.tcpListening(port: 0, address: "127.0.0.1")
            var server = LinkedServer(id: UUID().uuidString.lowercased(), secret: Data(repeating: 7, count: 32), name: name,
                                      address: try XCTUnwrap(ServerAddress(host: "127.0.0.1", port: Int(listener.port()))),
                                      fingerprints: try XCTUnwrap(identity.fingerprints), shown: true,
                                      branch: LinkedServer.Branch(name: "Shared by " + name))
            server.createdAt = createdAt
            self.server = server
            let federation = try XCTUnwrap(App.federationController)
            XCTAssertTrue(try federation.store.add(server))
            federation.change { $0.links[server.id] = FederationController.Link(server: server) }
        }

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

        func close() {
            listener.shutdown()
            listener.close()
        }
    }

    /// A linked server cannot fill the memory. While a user of this server waits for the text of a thread,
    /// the other server answers with icons, each under a new number, and never with the thread itself.
    func testAnswerToAThreadCannotFillTheMemory() throws {
        let socket = try acceptConnection()
        defer { socket.disconnect() }
        let thread = UUID().uuidString
        announce([thread], on: socket)
        try eventually("the board is there") { try gardener.boards().contains(branch + "/Board") }
        // As it is outside the tests.
        FederationTiming.current.thread = FederationTiming().thread

        let before = footprint()
        XCTAssertTrue(gardener.socket.write(message("wired.board.get_thread", ["wired.transaction": UInt32(7), "wired.board.thread": thread])))
        var asked: UInt32?
        while asked == nil {
            let request = try socket.readMessage(timeout: 5, enforceDeadline: true)
            if request.name == "wired.federation.get_thread" { asked = request.uint32(forField: "wired.transaction") }
        }
        let id = try XCTUnwrap(asked)
        // Nothing but zeros: a few hundred bytes on the wire for each.
        let icon = Data(count: LinkLimits.icon)
        let end = Date().addingTimeInterval(FederationTiming.current.thread - 2)
        var sent: UInt32 = 0, peak = before
        while Date() < end {
            guard socket.write(message("wired.federation.post_list", ["wired.transaction": id, "wired.federation.icon": sent, "wired.user.icon": icon])) else { break }
            sent += 1
            if sent % 128 == 0 { peak = max(peak, footprint()) }
        }
        peak = max(peak, footprint())
        let grown = (peak - min(peak, before)) / 1_048_576
        // A whole thread is at most 16 MB here (`LinkLimits.threadSize * 2`).
        XCTAssertLessThan(grown, 64, "the answer to one question holds \(grown) MB")
    }

    /// The text said again and again starts nothing afresh, and what comes after the end of an answer is counted.
    func testAnswersThatAreNoneEndTheQuestion() throws {
        let socket = try acceptConnection()
        defer { socket.disconnect() }
        let thread = UUID().uuidString
        announce([thread], on: socket)
        try eventually("the board is there") { try gardener.boards().contains(branch + "/Board") }
        FederationTiming.current.thread = 5
        func read(_ answer: @escaping (UInt32) -> [P7Message]) throws -> [String]? {
            let done = expectation(description: "answered")
            DispatchQueue.global().async {
                defer { done.fulfill() }
                while let request = try? socket.readMessage(timeout: 5, enforceDeadline: true) {
                    guard request.name == "wired.federation.get_thread", let id = request.uint32(forField: "wired.transaction") else { continue }
                    for message in answer(id) { _ = socket.write(message) }
                    return
                }
            }
            defer { wait(for: [done], timeout: 10) }
            return try? gardener.texts(thread)
        }
        func text(_ id: UInt32) -> P7Message { message("wired.federation.thread", ["wired.transaction": id, "wired.board.thread": thread, "wired.board.text": "x"]) }
        func post(_ id: UInt32, _ text: String?) -> P7Message {
            let post = message("wired.federation.post_list", ["wired.transaction": id])
            if let text { RelayedPost(uuid: UUID().uuidString, text: text, nick: "x", icon: Data(), postDate: Date()).write(to: post, thread: thread) }
            return post
        }
        func end(_ id: UInt32) -> P7Message { message("wired.federation.post_list.done", ["wired.transaction": id]) }

        let start = Date()
        XCTAssertNil(try read { [text($0), text($0), end($0)] })
        XCTAssertNil(try read { [post($0, "y"), text($0), end($0)] })
        XCTAssertNil(try read { [text($0), post($0, nil), end($0)] })
        XCTAssertNil(try read { [end($0)] })
        // At once, and not when the time is over.
        XCTAssertLessThan(Date().timeIntervalSince(start), 4)
        XCTAssertEqual(try read { [text($0), post($0, "y"), post($0, ""), end($0)] }, ["x", "y", ""])
    }

    /// A share that is closed ends the list that is being sent.
    func testAListEndsWithItsShare() throws {
        let folder = garden.filesURL.appendingPathComponent("Long")
        for number in 0..<30 {
            let inside = folder.appendingPathComponent("\(number)")
            try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
            for name in 0..<100 { try Data().write(to: inside.appendingPathComponent("\(name)")) }
        }
        try gardener.ask("wired.federation.set_shares", ["wired.file.path": "/Long", "wired.federation.links": [server.id]])
        let federation = try XCTUnwrap(App.federationController), share = federation.folderShares(with: server.id)[0].id
        var sent: [P7Message] = []
        let answers = FolderAnswers(id: server.id, controller: federation, spec: App.spec) { message in
            sent.append(message)
            // In the middle of the list, and once it is no longer shared.
            if sent.count == 1000 { XCTAssertNil(try? self.gardener.refusal("wired.federation.set_shares", ["wired.file.path": "/Long", "wired.federation.links": [String]()])) }
            return true
        }
        XCTAssertTrue(answers.answers(message("wired.federation.list_directory", ["wired.federation.share": share, "wired.file.path": "", "wired.file.recursive": true])))
        eventually("it is over") { answers.isIdle }
        XCTAssertEqual(sent.count, 1001)
        XCTAssertEqual(sent.last?.errorName, "wired.error.file_not_found")
    }

    /// A linked server cannot cover what belongs to another link. The hostile one may write in a board of
    /// this server; it names its new thread with the identifier of a thread of another linked server, which this
    /// server does not hold at that moment (it has just started, or the thread is not among the latest).
    func testAServerCannotTakeTheIdentifierOfAThreadOfAnotherLink() throws {
        try gardener.addBoard("Open")
        try gardener.share("Open", with: [server.id], writable: true)
        // Linked long before the hostile one: the oldest link is the one that is right.
        let victim = try Other(garden.rootURL.appendingPathComponent("victim"), name: "Victim", createdAt: Date().addingTimeInterval(-86400))
        defer { victim.close() }
        let theirs = UUID().uuidString.lowercased()

        let socket = try connect()
        defer { socket.disconnect() }
        XCTAssertTrue(socket.write(message("wired.federation.submit_thread", [
            "wired.transaction": UInt32(1), "wired.federation.author_id": Data(repeating: 1, count: 24), "wired.user.nick": "Mallory",
            "wired.federation.submission": theirs, "wired.board.board": "Open", "wired.board.subject": "Mine now", "wired.board.text": "x"
        ])))
        var answer: P7Message?
        while answer == nil {
            let reply = try socket.readMessage(timeout: 5, enforceDeadline: true)
            if reply.uint32(forField: "wired.transaction") == 1 { answer = reply }
        }

        let session = try victim.acceptConnection()
        defer { session.disconnect() }
        announce([theirs], on: session)
        try eventually("the board of the victim is there") { try gardener.boards().contains("Shared by Victim/Board") }
        let seen = try gardener.threads(in: "Shared by Victim/Board").compactMap { $0.uuid(forField: "wired.board.thread")?.lowercased() }
        XCTAssertEqual(seen, [theirs], "the thread of the older link is not shown: the hostile server took its identifier")
    }
}
