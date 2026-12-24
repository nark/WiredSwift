import XCTest
import WiredSwift
@testable import wired3Lib

/// How long the files of a chat are kept, and how much of them.
final class ChatFilesIntegrationTests: SerializedIntegrationTestCase {
    private var runtime: IntegrationServerRuntime!

    override func setUpWithError() throws {
        try super.setUpWithError()
        runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
    }

    override func tearDownWithError() throws {
        try? runtime.stop(cleanup: true)
        try super.tearDownWithError()
    }

    private func enter() throws -> SyncUserClient {
        let one = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")
        let join = P7Message(withName: "wired.chat.join_chat", spec: one.socket.spec)
        join.addParameter(field: "wired.chat.id", value: UInt32(1))
        XCTAssertTrue(one.socket.write(join))
        _ = try readMessage(from: one.socket, expectedName: "wired.chat.user_list.done", maxReads: 40)
        drainMessages(socket: one.socket)
        return one
    }

    private func send(_ one: SyncUserClient, _ byte: UInt8, chatID: UInt32 = 1) throws -> String {
        try uploadAttachment(socket: one.socket, name: "\(byte).bin", mediaType: "application/octet-stream", data: Data(repeating: byte, count: 200_000)) {
            $0.addParameter(field: "wired.chat.id", value: chatID)
        }
    }

    private func isThere(_ id: String, for one: SyncUserClient) throws -> Bool {
        let ask = P7Message(withName: "wired.attachment.get_data", spec: one.socket.spec)
        ask.addParameter(field: "wired.attachment.id", value: id)
        ask.addParameter(field: "wired.attachment.offset", value: UInt64(0))
        XCTAssertTrue(one.socket.write(ask))
        return try readMessage(from: one.socket, expectedNames: ["wired.attachment.data", "wired.error"], maxReads: 40).name == "wired.attachment.data"
    }

    private var files: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: runtime.rootURL.appendingPathComponent("attachments/ephemeral").path)) ?? []).sorted()
    }

    /// Pictures posted in a chat were gone ten minutes later.
    func testAFileOfAChatIsKeptForADay() throws {
        let one = try enter()
        defer { one.socket.disconnect() }
        let id = try send(one, 1)
        App.attachmentsController.cleanupExpiredAttachments(now: Date().addingTimeInterval(23 * 3_600))
        XCTAssertTrue(try isThere(id, for: one))
        // Whoever comes later sees it too.
        let later = try enter()
        defer { later.socket.disconnect() }
        XCTAssertTrue(try isThere(id, for: later))
        App.attachmentsController.cleanupExpiredAttachments(now: Date().addingTimeInterval(25 * 3_600))
        XCTAssertFalse(try isThere(id, for: one))
        XCTAssertEqual(files, [])
    }

    func testAShorterTimeAppliesToWhatIsAlreadyThere() throws {
        let one = try enter()
        defer { one.socket.disconnect() }
        let id = try send(one, 1)
        App.attachmentsController.setChatLimits(retention: 600, storageBytes: .max)
        App.attachmentsController.cleanupExpiredAttachments(now: Date().addingTimeInterval(500))
        XCTAssertTrue(try isThere(id, for: one))
        App.attachmentsController.cleanupExpiredAttachments(now: Date().addingTimeInterval(700))
        XCTAssertFalse(try isThere(id, for: one))
    }

    func testTheSpaceIsLimitedAndWhoSendsTheMostPaysFirst() throws {
        App.attachmentsController.setChatLimits(retention: 86_400, storageBytes: 900_000, atLeast: 0)
        let quiet = try enter(), talkative = try enter()
        defer { quiet.socket.disconnect(); talkative.socket.disconnect() }
        let only = try send(quiet, 1)
        let many = try (2...6).map { try send(talkative, $0) }
        XCTAssertTrue(try isThere(only, for: quiet), "the oldest of all, but its owner sent one only")
        XCTAssertEqual(try many.map { try isThere($0, for: talkative) }, [false, false, true, true, true])
        XCTAssertEqual(files.count, 4)
    }

    func testTheFilesOfAPrivateChatEndWithIt() throws {
        let one = try enter()
        defer { one.socket.disconnect() }
        let create = P7Message(withName: "wired.chat.create_chat", spec: one.socket.spec)
        XCTAssertTrue(one.socket.write(create))
        let chatID = try XCTUnwrap(try readMessage(from: one.socket, expectedName: "wired.chat.chat_created", maxReads: 40).uint32(forField: "wired.chat.id"))
        let join = P7Message(withName: "wired.chat.join_chat", spec: one.socket.spec)
        join.addParameter(field: "wired.chat.id", value: chatID)
        XCTAssertTrue(one.socket.write(join))
        _ = try readMessage(from: one.socket, expectedName: "wired.chat.user_list.done", maxReads: 40)
        let kept = try send(one, 1)
        _ = try send(one, 2, chatID: chatID)
        XCTAssertEqual(files.count, 2)
        let leave = P7Message(withName: "wired.chat.leave_chat", spec: one.socket.spec)
        leave.addParameter(field: "wired.chat.id", value: chatID)
        XCTAssertTrue(one.socket.write(leave))
        _ = try readMessage(from: one.socket, expectedNames: ["wired.okay", "wired.chat.user_leave"], maxReads: 40)
        App.attachmentsController.cleanupExpiredAttachments()
        XCTAssertEqual(files.map { $0.lowercased() }, ["\(kept.lowercased()).bin"])
    }

    /// Private chats stayed in memory for ever, with the sessions of those invited.
    func testAPrivateChatEndsWithItsLastMember() throws {
        let one = try enter(), other = try enter()
        defer { other.socket.disconnect() }
        func create() throws -> UInt32 {
            XCTAssertTrue(one.socket.write(P7Message(withName: "wired.chat.create_chat", spec: one.socket.spec)))
            return try XCTUnwrap(try readMessage(from: one.socket, expectedName: "wired.chat.chat_created", maxReads: 40).uint32(forField: "wired.chat.id"))
        }
        func ask(_ name: String, _ who: SyncUserClient, _ chatID: UInt32, invited: UInt32? = nil, expect: Set<String>) throws {
            let message = P7Message(withName: name, spec: who.socket.spec)
            message.addParameter(field: "wired.chat.id", value: chatID)
            if let invited { message.addParameter(field: "wired.user.id", value: invited) }
            XCTAssertTrue(who.socket.write(message))
            _ = try readMessage(from: who.socket, expectedNames: expect, maxReads: 40)
        }
        let chatID = try create()
        try ask("wired.chat.join_chat", one, chatID, expect: ["wired.chat.user_list.done"])
        try ask("wired.chat.invite_user", one, chatID, invited: other.userID, expect: ["wired.okay"])
        try ask("wired.chat.join_chat", other, chatID, expect: ["wired.chat.user_list.done"])
        try ask("wired.chat.leave_chat", one, chatID, expect: ["wired.okay"])
        XCTAssertEqual(App.chatsController.privateChatCount, 1, "somebody is still there")
        try ask("wired.chat.leave_chat", other, chatID, expect: ["wired.okay"])
        XCTAssertEqual(App.chatsController.privateChatCount, 0)

        // Made, never entered, and its maker goes away.
        _ = try create()
        XCTAssertEqual(App.chatsController.privateChatCount, 1)
        one.socket.disconnect()
        for _ in 0..<100 where App.chatsController.privateChatCount > 0 { usleep(30_000) }
        XCTAssertEqual(App.chatsController.privateChatCount, 0)
    }

    func testWhatARestartLeavesBehindIsRemovedButNotPrivateMessages() throws {
        let sender = try enter(), recipient = try enter()
        defer { sender.socket.disconnect(); recipient.socket.disconnect() }
        _ = try send(sender, 1)
        let direct = try uploadAttachment(socket: sender.socket, name: "d.bin", mediaType: "application/octet-stream", data: Data(repeating: 9, count: 100)) {
            $0.addParameter(field: "wired.user.id", value: recipient.userID)
        }
        XCTAssertEqual(files.count, 2)
        // As the server does when it starts.
        _ = AttachmentsController(workingDirectoryPath: runtime.rootURL.path, databasePath: runtime.dbPath)
        XCTAssertEqual(files.map { $0.lowercased() }, ["\(direct.lowercased()).bin"])
    }

    /// The rights are those of the board a thread is in now, not of the one its files were sent to.
    func testTheFilesOfAMovedThreadObeyItsNewBoard() throws {
        let admin = try enter()
        defer { admin.socket.disconnect() }
        let reader = User(username: "it_reader", password: "secret".sha256())
        reader.passwordSalt = UUID().uuidString
        reader.group = "readers"
        XCTAssertTrue(App.usersController.save(user: reader))
        let one = try connectAndAuthenticate(runtime: runtime, username: "it_reader", password: "secret")
        defer { one.socket.disconnect() }

        func ask(_ name: String, _ fields: [String: Any]) throws {
            let message = P7Message(withName: name, spec: admin.socket.spec)
            for (field, value) in fields { message.addParameter(field: field, value: value) }
            XCTAssertTrue(admin.socket.write(message))
            _ = try readMessage(from: admin.socket, expectedName: "wired.okay", maxReads: 40)
        }
        for (path, isOpen) in [("Open", true), ("Closed", false)] {
            try ask("wired.board.add_board", [
                "wired.board.board": path, "wired.board.owner": "it_admin", "wired.board.owner.read": true, "wired.board.owner.write": true,
                "wired.board.group": "admin", "wired.board.group.read": true, "wired.board.group.write": true,
                "wired.board.everyone.read": isOpen, "wired.board.everyone.write": false
            ])
        }
        let file = try uploadAttachment(socket: admin.socket, name: "a.bin", mediaType: "application/octet-stream", data: Data(repeating: 1, count: 100)) {
            $0.addParameter(field: "wired.board.board", value: "Open")
        }
        try ask("wired.board.add_thread", ["wired.board.board": "Open", "wired.board.subject": "S", "wired.board.text": "T", "wired.attachment.ids": [file]])
        XCTAssertTrue(try isThere(file, for: one))
        let thread = try XCTUnwrap(App.boardsController.getThreads(forBoard: "Open").first)
        try ask("wired.board.move_thread", ["wired.board.thread": thread.uuid, "wired.board.new_board": "Closed"])
        XCTAssertFalse(try isThere(file, for: one))
        XCTAssertTrue(try isThere(file, for: admin))
    }
}
