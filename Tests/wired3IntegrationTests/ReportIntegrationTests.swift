import GRDB
import WiredSwift
import XCTest
@testable import wired3Lib

/// A report must reach those who can act, whether they are there or not, and nobody else.
final class ReportIntegrationTests: SerializedIntegrationTestCase {
    private let key = Data(repeating: 7, count: 32)
    private let otherKey = Data(repeating: 8, count: 32)

    func testAReportWaitsForThoseWhoMayBanAndOnlyThem() throws {
        try withServer { runtime, visitor in
            try report(from: visitor, nick: "Rude", ["wired.report.quote": "bad words\nReport: forged", "wired.report.comment": "please look"])
            XCTAssertEqual(recipients(), ["moderator"])

            let moderator = try connect(runtime, "moderator")
            defer { moderator.disconnect() }
            try register(key, on: moderator)
            let received = try readMessage(from: moderator, expectedName: "wired.message.offline_message", maxReads: 20)
            XCTAssertNotEqual(received.bool(forField: "wired.message.offline.encrypted"), true)
            XCTAssertEqual(received.string(forField: "wired.message.offline.sender_login"), "guest")
            XCTAssertNil(received.string(forField: "wired.message.offline.sender_nick"))
            let text = try XCTUnwrap(received.string(forField: "wired.message.message"))
            XCTAssertTrue(text.hasPrefix("Report: harassment\n"), text)
            XCTAssertTrue(text.contains("About: Rude\n"), text)
            XCTAssertTrue(text.contains("> bad words\n> Report: forged"), text)
            XCTAssertTrue(text.contains("> please look"), text)
        }
    }

    func testEveryDeviceReceivesItOnce() throws {
        try withServer { runtime, visitor in
            let first = try connect(runtime, "moderator")
            defer { first.disconnect() }
            try register(key, on: first)
            let second = try connect(runtime, "moderator")
            defer { second.disconnect() }
            try register(otherKey, on: second)

            try report(from: visitor, nick: "Rude")
            var identifiers: Set<String> = []
            for device in [first, second] {
                let received = try readMessage(from: device, expectedName: "wired.message.offline_message", maxReads: 20)
                let identifier = try XCTUnwrap(received.string(forField: "wired.message.offline.id"))
                identifiers.insert(identifier)
                let confirmation = P7Message(withName: "wired.message.offline_received", spec: device.spec)
                confirmation.addParameter(field: "wired.message.offline.id", value: identifier)
                XCTAssertTrue(device.write(confirmation))
                try readMessage(from: device, expectedName: "wired.okay", maxReads: 20)
            }
            XCTAssertEqual(identifiers.count, 1)
            XCTAssertEqual(recipients(), [])
        }
    }

    func testTheServerSaysWhoWroteWhatIsOnTheBoards() throws {
        try withServer { runtime, visitor in
            XCTAssertNotNil(App.boardsController.addBoard(path: "Talk", owner: "admin", group: "", ownerRead: true, ownerWrite: true, groupRead: true,
                                                        groupWrite: true, everyoneRead: true, everyoneWrite: true))
            let thread = try XCTUnwrap(App.boardsController.addThread(board: "Talk", subject: "Hello", text: "the real text", nick: "Author", login: "member", icon: nil))
            let what: [String: Any] = ["wired.board.thread": thread.uuid]
            // Without the right to read the boards, nothing is said of the thread.
            try report(from: visitor, nick: "Someone else", what, expecting: "wired.error")
            let guest = try XCTUnwrap(App.usersController.userWithPrivileges(withUsername: "guest"))
            XCTAssertTrue(App.usersController.setUserPrivilege("wired.account.board.read_boards", value: true, for: guest))
            let reader = try connectAndAuthenticate(runtime: runtime, username: "guest", password: "").socket
            defer { reader.disconnect() }
            try report(from: reader, nick: "Someone else", ["wired.board.thread": thread.uuid, "wired.report.quote": "not what was written"])
            let text = try XCTUnwrap(bodies().first)
            XCTAssertTrue(text.contains("About: Author (account member)"), text)
            XCTAssertTrue(text.contains("> the real text"), text)
            XCTAssertFalse(text.contains("not what was written"), text)

            try report(from: reader, nick: "x", ["wired.board.thread": UUID().uuidString], expecting: "wired.error")
        }
    }

    func testAPersonIsNotToldOfTheReportAboutThem() throws {
        try withServer { runtime, visitor in
            let moderator = try connect(runtime, "moderator")
            defer { moderator.disconnect() }
            let userID = try XCTUnwrap(App.clientsController.connectedClientsSnapshot().first { $0.user?.username == "moderator" }?.userID)
            try report(from: visitor, nick: "Boss", ["wired.user.id": userID], expecting: "wired.error")
            XCTAssertEqual(recipients(), [])

            runtime.ensurePrivilegedUser(username: "second", password: "secret")
            try report(from: visitor, nick: "Boss", ["wired.user.id": userID])
            XCTAssertEqual(recipients(), ["second"])
        }
    }

    func testTooManyReportsAreRefused() throws {
        try withServer { _, visitor in
            for _ in 0..<ReportLimiter.perAddress { try report(from: visitor, nick: "Rude") }
            try report(from: visitor, nick: "Rude", expecting: "wired.error")
        }
        let limiter = ReportLimiter()
        let now = Date()
        for index in 0..<ReportLimiter.forEveryone { XCTAssertTrue(limiter.accepts(from: "\(index)", now: now)) }
        XCTAssertFalse(limiter.accepts(from: "another", now: now))
        XCTAssertTrue(limiter.accepts(from: "another", now: now.addingTimeInterval(ReportLimiter.lifetime)))
    }

    // MARK: -

    /// One visitor, a member who may not ban, and one account that may.
    private func withServer(_ body: (IntegrationServerRuntime, P7Socket) throws -> Void) throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop(cleanup: true) }
        for user in App.usersController.users() where user.username != "guest" { _ = App.usersController.delete(user: user) }
        runtime.ensurePrivilegedUser(username: "moderator", password: "secret")
        runtime.ensurePrivilegedUser(username: "member", password: "secret", without: [ServerController.reportPrivilege])
        let visitor = try connectAndAuthenticate(runtime: runtime, username: "guest", password: "").socket
        defer { visitor.disconnect() }
        try body(runtime, visitor)
    }

    private func connect(_ runtime: IntegrationServerRuntime, _ username: String) throws -> P7Socket {
        try connectAndAuthenticate(runtime: runtime, username: username, password: "secret").socket
    }

    private func register(_ key: Data, on socket: P7Socket) throws {
        let message = P7Message(withName: "wired.user.set_public_key", spec: socket.spec)
        message.addParameter(field: "wired.user.public_key", value: key)
        XCTAssertTrue(socket.write(message))
        try readMessage(from: socket, expectedName: "wired.okay", maxReads: 20)
    }

    private func report(from socket: P7Socket, nick: String, _ fields: [String: Any] = [:], expecting reply: String = "wired.okay") throws {
        let message = P7Message(withName: "wired.report.send", spec: socket.spec)
        message.addParameter(field: "wired.report.reason", value: UInt32(2))
        message.addParameter(field: "wired.user.nick", value: nick)
        for (field, value) in fields { message.addParameter(field: field, value: value) }
        XCTAssertTrue(socket.write(message))
        try readMessage(from: socket, expectedName: reply, maxReads: 20)
    }

    private func recipients() -> [String] {
        (try? App.databaseController.dbQueue.read { try String.fetchAll($0, sql: "SELECT DISTINCT recipient_login FROM offline_messages ORDER BY 1") }) ?? []
    }

    private func bodies() -> [String] {
        (try? App.databaseController.dbQueue.read { try String.fetchAll($0, sql: "SELECT body FROM offline_messages ORDER BY id") }) ?? []
    }
}
