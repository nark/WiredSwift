import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import XCTest
import WiredSwift
@testable import wired3Lib
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A server in a process of its own, as a linked server really is.
final class ServerProcess {
    let root: URL
    let port: Int
    let name: String
    private var process: Process?
    private(set) var password = ""

    var address: String { "127.0.0.1:\(port)" }
    var log: String { (try? String(contentsOf: root.appendingPathComponent("output.txt"), encoding: .utf8)) ?? "" }

    init(name: String, port: Int? = nil) throws {
        self.name = name
        self.port = try port ?? findAvailableLoopbackPort()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("wired3-linked-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("files"), withIntermediateDirectories: true)
        try """
        [server]
        files = \(root.path)/files
        name = \(name)
        description = Linked server of the integration tests
        port = \(self.port)
        listen_address = 127.0.0.1
        [settings]
        reindex_interval = 0
        register_with_trackers = no
        trackers =
        [advanced]
        compression = ALL
        cipher = SECURE_ONLY
        checksum = SECURE_ONLY
        [security]
        strict_identity = yes
        """.write(to: root.appendingPathComponent("config.ini"), atomically: true, encoding: .utf8)
    }

    func start() throws {
        let process = Process()
        process.executableURL = try Self.executable()
        process.arguments = ["--working-directory", root.path, "--db", root.appendingPathComponent("wired3.sqlite").path,
                             "--root", root.appendingPathComponent("files").path, "--config", root.appendingPathComponent("config.ini").path,
                             "--spec", integrationPackageRoot().appendingPathComponent("Sources/WiredSwift/Resources/wired.xml").path]
        let output = root.appendingPathComponent("output.txt")
        if !FileManager.default.fileExists(atPath: output.path) { _ = FileManager.default.createFile(atPath: output.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: output)
        handle.seekToEndOfFile()
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        self.process = process
        try waitForLoopbackPort(port, timeout: 20)
        if password.isEmpty {
            let start = try XCTUnwrap(log.range(of: "INITIAL ADMIN PASSWORD: "), "No password in the log")
            password = String(log[start.upperBound...].prefix { $0 != " " })
        }
    }

    func stop() {
        guard let process, process.isRunning else { return }
        process.terminate()
        // Not `waitUntilExit()`: it runs a run loop, which now and then does not wake up on Linux.
        let end = Date().addingTimeInterval(15)
        while process.isRunning, Date() < end { Foundation.Thread.sleep(forTimeInterval: 0.02) }
        if process.isRunning {
            XCTFail("\(name) does not stop")
            kill(process.processIdentifier, SIGKILL)
        }
        self.process = nil
    }

    func remove() {
        stop()
        try? FileManager.default.removeItem(at: root)
    }

    func signIn() throws -> TestClient {
        try TestClient(port: port, username: "admin", password: password)
    }

    private static func executable() throws -> URL {
        #if canImport(Darwin)
        let folder = Bundle(for: ServerProcess.self).bundleURL.deletingLastPathComponent()
        #else
        let folder = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        #endif
        let url = folder.appendingPathComponent("wired3")
        guard FileManager.default.isExecutableFile(atPath: url.path) else { throw XCTSkip("wired3 was not built: \(url.path)") }
        return url
    }
}

/// A client that asks one thing at a time, and keeps what the server says meanwhile.
final class TestClient {
    struct Refusal: Error, Equatable { let name: String }

    let socket: P7Socket
    private(set) var heard: [P7Message] = []
    private let countLock = NSLock()
    private var count = 0
    /// How many messages came while waiting for answers. From any thread.
    var received: Int { countLock.withLock { count } }
    private var transaction: UInt32 = 1000
    /// Told of all that is received.
    var listener: ((P7Message) -> Void)?
    /// Number of the session.
    private(set) var id: UInt32 = 0
    /// Topic of the chat joined last.
    var lastTopic: String?

    init(port: Int, username: String, password: String, nick shown: String? = "Inès", specPath: String? = nil) throws {
        let spec = P7Spec(withPath: specPath ?? integrationPackageRoot().appendingPathComponent("Sources/WiredSwift/Resources/wired.xml").path)
        socket = P7Socket(hostname: "127.0.0.1", port: port, spec: spec)
        socket.cipherType = .ECDH_CHACHA20_POLY1305
        socket.checksum = .HMAC_256
        socket.compression = .LZ4
        socket.username = username
        socket.password = password
        try socket.connect()
        try sendClientInfoAndExpectServerInfo(socket: socket)
        if let shown {
            let nick = P7Message(withName: "wired.user.set_nick", spec: socket.spec)
            nick.addParameter(field: "wired.user.nick", value: shown)
            XCTAssertTrue(socket.write(nick))
        }
        id = try sendLoginAndExpectSuccess(socket: socket, username: username, password: password).uint32(forField: "wired.user.id") ?? 0
        if username != "guest" { XCTAssertNil(try ask("wired.board.subscribe_boards").first) }
    }

    func close() { socket.disconnect() }

    /// Drops what was heard so far.
    func forget() { heard = [] }

    /// Sends a message and returns the answers, without the one that only says that it is over.
    @discardableResult
    func ask(_ name: String, _ fields: [String: Any] = [:], timeout: TimeInterval = 40) throws -> [P7Message] {
        transaction += 1
        let message = P7Message(withName: name, spec: socket.spec)
        message.addParameter(field: "wired.transaction", value: transaction)
        for (field, value) in fields { message.addParameter(field: field, value: value) }
        guard socket.write(message) else { throw Refusal(name: "cut") }
        var answers: [P7Message] = []
        let single = ["wired.federation.invitation", "wired.federation.board_shares", "wired.board.board_info", "wired.federation.folder_shares",
                      "wired.file.info", "wired.file.preview", "wired.federation.chat_shares", "wired.user.info", "wired.chat.chat_created"]
        while true {
            let reply = try socket.readMessage(timeout: timeout, enforceDeadline: true)
            countLock.withLock { count += 1 }
            listener?(reply)
            guard reply.uint32(forField: "wired.transaction") == transaction else {
                heard.append(reply)
                continue
            }
            let replyName = reply.name ?? ""
            if replyName == "wired.error" { throw Refusal(name: reply.errorName ?? "?") }
            if replyName == "wired.okay" || replyName.hasSuffix(".done") { return answers }
            answers.append(reply)
            if single.contains(replyName) { return answers }
        }
    }

    /// What the server refuses with, or `nil`.
    func refusal(_ name: String, _ fields: [String: Any] = [:]) throws -> String? {
        do {
            try ask(name, fields)
            return nil
        } catch let refusal as Refusal {
            return refusal.name.replacingOccurrences(of: "wired.error.", with: "")
        }
    }

    /// Waits for a message that the server sends by itself.
    func hear(_ name: String, timeout: TimeInterval = 15, where isRight: (P7Message) -> Bool = { _ in true }) throws -> P7Message {
        if let index = heard.firstIndex(where: { $0.name == name && isRight($0) }) { return heard.remove(at: index) }
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            guard let message = try? socket.readMessage(timeout: 0.5, enforceDeadline: true) else {
                guard socket.connected else { break }
                continue
            }
            listener?(message)
            if message.name == name, isRight(message) { return message }
            heard.append(message)
        }
        XCTFail("Did not hear \(name). Heard: \(heard.compactMap(\.name))")
        throw Refusal(name: "silence")
    }

    // MARK: - Boards

    func addBoard(_ path: String, everyone: Bool = true) throws {
        try ask("wired.board.add_board", Self.permissions(path, everyone: everyone))
    }

    static func permissions(_ path: String, everyone: Bool, group: String = "admin") -> [String: Any] {
        ["wired.board.board": path, "wired.board.owner": "admin", "wired.board.owner.read": true, "wired.board.owner.write": true,
         "wired.board.group": group, "wired.board.group.read": true, "wired.board.group.write": true,
         "wired.board.everyone.read": everyone, "wired.board.everyone.write": everyone]
    }

    /// - Returns: The identifier of the thread.
    @discardableResult
    func addThread(_ subject: String, in board: String, text: String = "Text") throws -> String {
        try ask("wired.board.add_thread", ["wired.board.board": board, "wired.board.subject": subject, "wired.board.text": text])
        return try XCTUnwrap(threads(in: board).last { $0.string(forField: "wired.board.subject") == subject }?.uuid(forField: "wired.board.thread"))
    }

    /// Attaches a small file to a new thread, or to a new post.
    func addFile(_ name: String, to message: String, _ fields: [String: Any], target: [String: Any]) throws {
        let data = Data((name + UUID().uuidString).utf8)
        let file = try uploadAttachment(socket: socket, name: name, mediaType: "text/plain", data: data) { create in
            target.forEach { create.addParameter(field: $0.key, value: $0.value) }
        }
        try ask(message, fields.merging(["wired.attachment.ids": [file]]) { $1 })
    }

    /// How many times the server recorded what this text says.
    func events(_ text: String) throws -> Int {
        try ask("wired.event.get_events", ["wired.event.last_event_count": UInt32(500)]).compactMap(WiredServerEventRecord.init(message:))
            .filter { $0.messageText == text }.count
    }

    func boards() throws -> [String] { try ask("wired.board.get_boards").compactMap { $0.string(forField: "wired.board.board") } }

    func threads(in board: String) throws -> [P7Message] { try ask("wired.board.get_threads", ["wired.board.board": board]) }

    func subjects(in board: String) throws -> [String] { try threads(in: board).compactMap { $0.string(forField: "wired.board.subject") } }

    func board(_ path: String) throws -> P7Message? {
        try ask("wired.board.get_boards").first { $0.string(forField: "wired.board.board") == path }
    }

    /// The posts of a thread.
    func posts(_ thread: String) throws -> [P7Message] {
        try ask("wired.board.get_thread", ["wired.board.thread": thread]).filter { $0.name == "wired.board.post_list" }
    }

    /// The text of a thread, then those of its posts.
    func texts(_ thread: String) throws -> [String] {
        try ask("wired.board.get_thread", ["wired.board.thread": thread]).compactMap { $0.string(forField: "wired.board.text") }
    }

    // MARK: - Links

    func invite(address: String) throws -> P7Message {
        try XCTUnwrap(ask("wired.federation.create_invitation", ["wired.federation.address": address]).first)
    }

    func links() throws -> [P7Message] { try ask("wired.federation.list_links") }

    func share(_ board: String, with links: [String], writable: Bool? = nil) throws {
        var fields: [String: Any] = ["wired.board.board": board, "wired.federation.links": links]
        if let writable { fields["wired.federation.writable"] = writable }
        try ask("wired.federation.set_shares", fields)
    }
}

/// Repeats `condition` until it is true.
func eventually(_ what: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line, _ condition: () throws -> Bool) rethrows {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if try condition() { return }
        usleep(50_000)
    }
    XCTFail("Not in time: \(what)", file: file, line: line)
}

/// Writes the protocol specification as it was in an earlier version.
func olderSpecification(_ version: String, without removed: [String], in folder: URL) throws -> String {
    let document = try XMLDocument(contentsOf: integrationPackageRoot().appendingPathComponent("Sources/WiredSwift/Resources/wired.xml"))
    for old in removed {
        for node in try document.nodes(forXPath: "//*[@version='\(old)']") where node !== document.rootElement() { node.detach() }
    }
    document.rootElement()?.attribute(forName: "version")?.stringValue = version
    let url = folder.appendingPathComponent("wired-\(version).xml")
    try document.xmlData.write(to: url)
    return url.path
}
