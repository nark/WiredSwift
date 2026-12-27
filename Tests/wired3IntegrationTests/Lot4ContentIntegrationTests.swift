import Foundation
import XCTest
import WiredSwift
@testable import wired3Lib
@testable import wired3Lib

final class Lot4ContentIntegrationTests: SerializedIntegrationTestCase {
    func testDirectMessageAttachmentDeliveryAndFetch() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
        runtime.ensurePrivilegedUser(username: "it_admin_2", password: "secret2")
        defer { try? runtime.stop() }

        let (sender, senderID) = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")
        defer { sender.disconnect() }
        let (recipient, recipientID) = try connectAndAuthenticate(runtime: runtime, username: "it_admin_2", password: "secret2")
        defer { recipient.disconnect() }

        let imageData = try XCTUnwrap(Data(base64Encoded: Self.inlinePNGBase64))
        let attachmentID = try uploadAttachment(
            socket: sender,
            name: "pixel.png",
            mediaType: "image/png",
            data: imageData
        ) { message in
            message.addParameter(field: "wired.user.id", value: recipientID)
        }

        let body = "direct-with-attachment-\(UUID().uuidString.prefix(8))"
        let direct = P7Message(withName: "wired.message.send_message", spec: sender.spec)
        direct.addParameter(field: "wired.user.id", value: recipientID)
        direct.addParameter(field: "wired.message.message", value: body)
        direct.addParameter(field: "wired.attachment.ids", value: [attachmentID])
        XCTAssertTrue(sender.write(direct))
        _ = try readMessage(from: sender, expectedName: "wired.okay", maxReads: 20)

        let directReceived = try readMessage(from: recipient, expectedName: "wired.message.message", maxReads: 40)
        XCTAssertEqual(directReceived.uint32(forField: "wired.user.id"), senderID)
        XCTAssertEqual(directReceived.string(forField: "wired.message.message"), body)

        let descriptors = try decodeAttachmentDescriptors(from: directReceived)
        XCTAssertEqual(descriptors.count, 1)
        XCTAssertEqual(descriptors[0].id, attachmentID)
        XCTAssertEqual(descriptors[0].name, "pixel.png")
        XCTAssertEqual(descriptors[0].mediaType, "image/png")
        XCTAssertEqual(descriptors[0].size, UInt64(imageData.count))
        XCTAssertTrue(descriptors[0].inlinePreview)

        let getPreview = P7Message(withName: "wired.attachment.get_preview", spec: recipient.spec)
        getPreview.addParameter(field: "wired.attachment.id", value: attachmentID)
        XCTAssertTrue(recipient.write(getPreview))
        let preview = try readMessage(from: recipient, expectedName: "wired.attachment.preview", maxReads: 20)
        XCTAssertEqual(preview.data(forField: "wired.attachment.data"), imageData)

        let getData = P7Message(withName: "wired.attachment.get_data", spec: recipient.spec)
        getData.addParameter(field: "wired.attachment.id", value: attachmentID)
        getData.addParameter(field: "wired.attachment.offset", value: UInt64(0))
        getData.addParameter(field: "wired.attachment.length", value: UInt32(imageData.count))
        XCTAssertTrue(recipient.write(getData))
        let dataReply = try readMessage(from: recipient, expectedName: "wired.attachment.data", maxReads: 20)
        XCTAssertEqual(dataReply.data(forField: "wired.attachment.data"), imageData)
        XCTAssertEqual(dataReply.bool(forField: "wired.attachment.complete"), true)
    }

    func testBoardsLifecycleAddThreadPostSearchAndDelete() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
        defer { try? runtime.stop() }

        let (socket, _) = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")
        defer { socket.disconnect() }

        let boardPath = "integration-board-\(UUID().uuidString.prefix(8))"
        let subject = "Subject \(UUID().uuidString.prefix(6))"
        let body = "Thread body"
        let replyText = "Post body \(UUID().uuidString.prefix(6))"
        let query = "needle-\(UUID().uuidString.prefix(8))"

        let addBoard = P7Message(withName: "wired.board.add_board", spec: socket.spec)
        addBoard.addParameter(field: "wired.board.board", value: boardPath)
        addBoard.addParameter(field: "wired.board.owner", value: "admin")
        addBoard.addParameter(field: "wired.board.owner.read", value: true)
        addBoard.addParameter(field: "wired.board.owner.write", value: true)
        addBoard.addParameter(field: "wired.board.group", value: "admin")
        addBoard.addParameter(field: "wired.board.group.read", value: true)
        addBoard.addParameter(field: "wired.board.group.write", value: true)
        addBoard.addParameter(field: "wired.board.everyone.read", value: true)
        addBoard.addParameter(field: "wired.board.everyone.write", value: false)
        XCTAssertTrue(socket.write(addBoard))
        _ = try readMessage(from: socket, expectedName: "wired.okay", maxReads: 20)

        let addThread = P7Message(withName: "wired.board.add_thread", spec: socket.spec)
        addThread.addParameter(field: "wired.board.board", value: boardPath)
        addThread.addParameter(field: "wired.board.subject", value: subject)
        addThread.addParameter(field: "wired.board.text", value: "\(body) \(query)")
        XCTAssertTrue(socket.write(addThread))
        _ = try readMessage(from: socket, expectedName: "wired.okay", maxReads: 20)

        let getThreads = P7Message(withName: "wired.board.get_threads", spec: socket.spec)
        getThreads.addParameter(field: "wired.board.board", value: boardPath)
        XCTAssertTrue(socket.write(getThreads))

        var threadID: String?
        var sawThreadListDone = false
        for _ in 0..<60 {
            let message = try socket.readMessage(timeout: 1, enforceDeadline: true)
            if message.name == "wired.board.thread_list",
               message.string(forField: "wired.board.subject") == subject {
                threadID = message.uuid(forField: "wired.board.thread")
            }
            if message.name == "wired.board.thread_list.done" {
                sawThreadListDone = true
                break
            }
        }
        XCTAssertTrue(sawThreadListDone)
        let createdThreadID = try XCTUnwrap(threadID)

        let addPost = P7Message(withName: "wired.board.add_post", spec: socket.spec)
        addPost.addParameter(field: "wired.board.thread", value: createdThreadID)
        addPost.addParameter(field: "wired.board.text", value: replyText)
        XCTAssertTrue(socket.write(addPost))
        _ = try readMessage(from: socket, expectedName: "wired.okay", maxReads: 20)

        let search = P7Message(withName: "wired.board.search", spec: socket.spec)
        search.addParameter(field: "wired.board.query", value: query)
        search.addParameter(field: "wired.board.board", value: boardPath)
        XCTAssertTrue(socket.write(search))

        var sawSearchResult = false
        for _ in 0..<80 {
            let message = try socket.readMessage(timeout: 1, enforceDeadline: true)
            if message.name == "wired.board.search_list",
               message.uuid(forField: "wired.board.thread") == createdThreadID {
                sawSearchResult = true
            }
            if message.name == "wired.board.search_list.done" {
                break
            }
        }
        XCTAssertTrue(sawSearchResult)

        let getThread = P7Message(withName: "wired.board.get_thread", spec: socket.spec)
        getThread.addParameter(field: "wired.board.thread", value: createdThreadID)
        XCTAssertTrue(socket.write(getThread))

        var sawThreadHeader = false
        var sawReplyPost = false
        for _ in 0..<80 {
            let message = try socket.readMessage(timeout: 1, enforceDeadline: true)
            if message.name == "wired.board.thread",
               message.uuid(forField: "wired.board.thread") == createdThreadID {
                sawThreadHeader = true
            }
            if message.name == "wired.board.post_list",
               message.string(forField: "wired.board.text") == replyText {
                sawReplyPost = true
            }
            if message.name == "wired.board.post_list.done" {
                break
            }
        }
        XCTAssertTrue(sawThreadHeader)
        XCTAssertTrue(sawReplyPost)

        let deleteThread = P7Message(withName: "wired.board.delete_thread", spec: socket.spec)
        deleteThread.addParameter(field: "wired.board.thread", value: createdThreadID)
        XCTAssertTrue(socket.write(deleteThread))
        _ = try readMessage(from: socket, expectedName: "wired.okay", maxReads: 20)

        let deleteBoard = P7Message(withName: "wired.board.delete_board", spec: socket.spec)
        deleteBoard.addParameter(field: "wired.board.board", value: boardPath)
        XCTAssertTrue(socket.write(deleteBoard))
        _ = try readMessage(from: socket, expectedName: "wired.okay", maxReads: 20)
    }

    func testDirectMessageRejectsUnknownAttachmentReference() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
        runtime.ensurePrivilegedUser(username: "it_admin_2", password: "secret2")
        defer { try? runtime.stop() }

        let (sender, _) = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")
        defer { sender.disconnect() }
        let (recipient, recipientID) = try connectAndAuthenticate(runtime: runtime, username: "it_admin_2", password: "secret2")
        defer { recipient.disconnect() }

        let direct = P7Message(withName: "wired.message.send_message", spec: sender.spec)
        direct.addParameter(field: "wired.user.id", value: recipientID)
        direct.addParameter(field: "wired.message.message", value: "invalid attachment")
        direct.addParameter(field: "wired.attachment.ids", value: [UUID().uuidString.uppercased()])
        XCTAssertTrue(sender.write(direct))

        let error = try readMessage(from: sender, expectedName: "wired.error", maxReads: 20)
        XCTAssertEqual(error.string(forField: "wired.error.string"), "wired.error.invalid_message")
        XCTAssertNil(tryReadMessage(from: recipient, expectedNames: ["wired.message.message"], maxReads: 20, timeout: 0.1))
    }

    func testGuestCannotAddBoard() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop() }

        let (guest, _) = try connectAndAuthenticate(runtime: runtime, username: "guest", password: "")
        defer { guest.disconnect() }

        let addBoard = P7Message(withName: "wired.board.add_board", spec: guest.spec)
        addBoard.addParameter(field: "wired.board.board", value: "guest-denied-\(UUID().uuidString.prefix(6))")
        addBoard.addParameter(field: "wired.board.owner", value: "admin")
        addBoard.addParameter(field: "wired.board.owner.read", value: true)
        addBoard.addParameter(field: "wired.board.owner.write", value: true)
        addBoard.addParameter(field: "wired.board.group", value: "admin")
        addBoard.addParameter(field: "wired.board.group.read", value: true)
        addBoard.addParameter(field: "wired.board.group.write", value: true)
        addBoard.addParameter(field: "wired.board.everyone.read", value: true)
        addBoard.addParameter(field: "wired.board.everyone.write", value: false)
        XCTAssertTrue(guest.write(addBoard))
        let denied = try readMessage(from: guest, expectedName: "wired.error", maxReads: 20)
        XCTAssertEqual(denied.string(forField: "wired.error.string"), "wired.error.permission_denied")
    }

    func testBoardAttachmentPersistsAcrossRestart() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wired3-board-attachment-\(UUID().uuidString)", isDirectory: true)
        let runtime1 = try IntegrationServerRuntime(existingRoot: rootURL)
        try runtime1.start()
        runtime1.ensurePrivilegedUser(username: "it_admin", password: "secret")

        let (client1, _) = try connectAndAuthenticate(runtime: runtime1, username: "it_admin", password: "secret")
        defer { client1.disconnect() }

        let boardPath = "attachment-board-\(UUID().uuidString.prefix(8))"
        let subject = "Attachment subject \(UUID().uuidString.prefix(6))"
        let body = "Attachment thread body"
        let imageData = try XCTUnwrap(Data(base64Encoded: Self.inlinePNGBase64))

        let addBoard = P7Message(withName: "wired.board.add_board", spec: client1.spec)
        addBoard.addParameter(field: "wired.board.board", value: boardPath)
        addBoard.addParameter(field: "wired.board.owner", value: "admin")
        addBoard.addParameter(field: "wired.board.owner.read", value: true)
        addBoard.addParameter(field: "wired.board.owner.write", value: true)
        addBoard.addParameter(field: "wired.board.group", value: "admin")
        addBoard.addParameter(field: "wired.board.group.read", value: true)
        addBoard.addParameter(field: "wired.board.group.write", value: true)
        addBoard.addParameter(field: "wired.board.everyone.read", value: true)
        addBoard.addParameter(field: "wired.board.everyone.write", value: false)
        XCTAssertTrue(client1.write(addBoard))
        _ = try readMessage(from: client1, expectedName: "wired.okay", maxReads: 20)

        let attachmentID = try uploadAttachment(
            socket: client1,
            name: "persisted.png",
            mediaType: "image/png",
            data: imageData
        ) { message in
            message.addParameter(field: "wired.board.board", value: boardPath)
        }

        let addThread = P7Message(withName: "wired.board.add_thread", spec: client1.spec)
        addThread.addParameter(field: "wired.board.board", value: boardPath)
        addThread.addParameter(field: "wired.board.subject", value: subject)
        addThread.addParameter(field: "wired.board.text", value: body)
        addThread.addParameter(field: "wired.attachment.ids", value: [attachmentID])
        XCTAssertTrue(client1.write(addThread))
        _ = try readMessage(from: client1, expectedName: "wired.okay", maxReads: 20)

        let getThreads = P7Message(withName: "wired.board.get_threads", spec: client1.spec)
        getThreads.addParameter(field: "wired.board.board", value: boardPath)
        XCTAssertTrue(client1.write(getThreads))

        var threadID: String?
        for _ in 0..<60 {
            let message = try client1.readMessage(timeout: 1, enforceDeadline: true)
            if message.name == "wired.board.thread_list",
               message.string(forField: "wired.board.subject") == subject {
                threadID = message.uuid(forField: "wired.board.thread")
            }
            if message.name == "wired.board.thread_list.done" {
                break
            }
        }
        let createdThreadID = try XCTUnwrap(threadID)

        try runtime1.stop(cleanup: false)

        let runtime2 = try IntegrationServerRuntime(existingRoot: rootURL)
        try runtime2.start()
        defer { try? runtime2.stop(cleanup: true) }

        let (client2, _) = try connectAndAuthenticate(runtime: runtime2, username: "it_admin", password: "secret")
        defer { client2.disconnect() }

        let getThread = P7Message(withName: "wired.board.get_thread", spec: client2.spec)
        getThread.addParameter(field: "wired.board.thread", value: createdThreadID)
        XCTAssertTrue(client2.write(getThread))

        var threadMessage: P7Message?
        for _ in 0..<80 {
            let message = try client2.readMessage(timeout: 1, enforceDeadline: true)
            if message.name == "wired.board.thread",
               message.uuid(forField: "wired.board.thread") == createdThreadID {
                threadMessage = message
            }
            if message.name == "wired.board.post_list.done" {
                break
            }
        }

        let persistedThread = try XCTUnwrap(threadMessage)
        let descriptors = try decodeAttachmentDescriptors(from: persistedThread)
        XCTAssertEqual(descriptors.count, 1)
        XCTAssertEqual(descriptors[0].id, attachmentID)
        XCTAssertEqual(descriptors[0].name, "persisted.png")

        let getData = P7Message(withName: "wired.attachment.get_data", spec: client2.spec)
        getData.addParameter(field: "wired.attachment.id", value: attachmentID)
        getData.addParameter(field: "wired.attachment.offset", value: UInt64(0))
        getData.addParameter(field: "wired.attachment.length", value: UInt32(imageData.count))
        XCTAssertTrue(client2.write(getData))
        let dataReply = try readMessage(from: client2, expectedName: "wired.attachment.data", maxReads: 20)
        XCTAssertEqual(dataReply.data(forField: "wired.attachment.data"), imageData)
        XCTAssertEqual(dataReply.bool(forField: "wired.attachment.complete"), true)

        // Renamed, a board keeps the files of its threads.
        func ask(_ name: String, _ fields: [String: Any], expect: String = "wired.okay") throws -> P7Message {
            let message = P7Message(withName: name, spec: client2.spec)
            for (field, value) in fields { message.addParameter(field: field, value: value) }
            XCTAssertTrue(client2.write(message))
            return try readMessage(from: client2, expectedName: expect, maxReads: 40)
        }
        let renamed = boardPath + "-renamed"
        _ = try ask("wired.board.rename_board", ["wired.board.board": boardPath, "wired.board.new_board": renamed])
        _ = try ask("wired.attachment.get_data", ["wired.attachment.id": attachmentID, "wired.attachment.offset": UInt64(0)], expect: "wired.attachment.data")

        // A second file beside the one it has: that one was not recognised, and the change refused.
        let second = try uploadAttachment(socket: client2, name: "second.png", mediaType: "image/png", data: imageData + Data([0])) {
            $0.addParameter(field: "wired.board.thread", value: createdThreadID)
        }
        for ids in [[attachmentID, second], [attachmentID]] {
            _ = try ask("wired.board.edit_thread", [
                "wired.board.thread": createdThreadID, "wired.board.subject": subject, "wired.board.text": body, "wired.attachment.ids": ids
            ])
            let now = App.attachmentsController.descriptorsForBoardThread(createdThreadID).map { $0.id.lowercased() }
            XCTAssertEqual(Set(now), Set(ids.map { $0.lowercased() }))
        }

        // Edited without a word on its files, a thread keeps them; an empty list takes them out.
        for (ids, expected) in [(nil, 1), ([], 0)] as [([String]?, Int)] {
            let edit = P7Message(withName: "wired.board.edit_thread", spec: client2.spec)
            edit.addParameter(field: "wired.board.thread", value: createdThreadID)
            edit.addParameter(field: "wired.board.subject", value: subject)
            edit.addParameter(field: "wired.board.text", value: body)
            if let ids { edit.addParameter(field: "wired.attachment.ids", value: ids) }
            XCTAssertTrue(client2.write(edit))
            _ = try readMessage(from: client2, expectedName: "wired.okay", maxReads: 20)
            XCTAssertTrue(client2.write(getThread))
            let edited = try readMessage(from: client2, expectedName: "wired.board.thread", maxReads: 20)
            XCTAssertEqual(try decodeAttachmentDescriptors(from: edited).count, expected)
        }

        // Deleted, a thread takes its files with it, and so does a board.
        func stored() -> Int {
            FileManager.default.enumerator(at: rootURL.appendingPathComponent("attachments"), includingPropertiesForKeys: [.isRegularFileKey])?
                .compactMap { $0 as? URL }.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true }.count ?? -1
        }
        XCTAssertEqual(stored(), 0)
        for deletesBoard in [false, true] {
            let file = try uploadAttachment(socket: client2, name: "again.png", mediaType: "image/png", data: imageData) {
                $0.addParameter(field: "wired.board.board", value: renamed)
            }
            _ = try ask("wired.board.add_thread", ["wired.board.board": renamed, "wired.board.subject": "Again", "wired.board.text": body, "wired.attachment.ids": [file]])
            XCTAssertEqual(stored(), 1)
            if deletesBoard {
                _ = try ask("wired.board.delete_board", ["wired.board.board": renamed])
            } else {
                let thread = try XCTUnwrap(App.boardsController.getThreads(forBoard: renamed).first { $0.subject == "Again" })
                _ = try ask("wired.board.delete_thread", ["wired.board.thread": thread.uuid])
            }
            XCTAssertEqual(stored(), 0)
        }
    }

    /// Issue 121: a file added by an edit was stored, and never shown.
    func testFileAddedByEditingAThreadOrAPostIsShown() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
        defer { try? runtime.stop() }
        let (client, _) = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")
        defer { client.disconnect() }

        func ask(_ name: String, _ fields: [String: Any], expect: String = "wired.okay") throws -> P7Message {
            let message = P7Message(withName: name, spec: client.spec)
            for (field, value) in fields { message.addParameter(field: field, value: value) }
            XCTAssertTrue(client.write(message))
            return try readMessage(from: client, expectedName: expect, maxReads: 40)
        }
        let board = "edited-\(UUID().uuidString.prefix(8))"
        _ = try ask("wired.board.add_board", [
            "wired.board.board": board, "wired.board.owner": "admin", "wired.board.owner.read": true, "wired.board.owner.write": true,
            "wired.board.group": "admin", "wired.board.group.read": true, "wired.board.group.write": true,
            "wired.board.everyone.read": true, "wired.board.everyone.write": true
        ])
        _ = try ask("wired.board.add_thread", ["wired.board.board": board, "wired.board.subject": "Plain", "wired.board.text": "No file"])
        let thread = try XCTUnwrap(App.boardsController.getThreads(forBoard: board).first).uuid.uppercased()
        _ = try ask("wired.board.add_post", ["wired.board.thread": thread, "wired.board.text": "No file either"])
        let post = try XCTUnwrap(App.boardsController.posts.values.first { $0.thread.uppercased() == thread }).uuid.uppercased()

        let image = try XCTUnwrap(Data(base64Encoded: Self.inlinePNGBase64))
        for (kind, id) in [("thread", thread), ("post", post)] {
            let file = try uploadAttachment(socket: client, name: "\(kind).png", mediaType: "image/png", data: image) {
                $0.addParameter(field: "wired.board.\(kind)", value: id)
            }
            var edit: [String: Any] = ["wired.board.\(kind)": id, "wired.board.text": "Now with a file", "wired.attachment.ids": [file]]
            if kind == "thread" { edit["wired.board.subject"] = "Plain" }
            _ = try ask("wired.board.edit_\(kind)", edit)

            let shown = try ask("wired.board.get_thread", ["wired.board.thread": thread],
                                expect: kind == "thread" ? "wired.board.thread" : "wired.board.post_list")
            XCTAssertEqual(try decodeAttachmentDescriptors(from: shown).map(\.name), ["\(kind).png"])
        }
    }

    func testTheAnnouncementOfAThreadHoldsItsText() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
        defer { try? runtime.stop() }
        let (client, _) = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")
        defer { client.disconnect() }
        func ask(_ name: String, _ fields: [String: Any] = [:]) {
            let message = P7Message(withName: name, spec: client.spec)
            for (field, value) in fields { message.addParameter(field: field, value: value) }
            XCTAssertTrue(client.write(message))
        }
        ask("wired.board.add_board", [
            "wired.board.board": "News", "wired.board.owner": "admin", "wired.board.owner.read": true, "wired.board.owner.write": true,
            "wired.board.group": "admin", "wired.board.group.read": true, "wired.board.group.write": true,
            "wired.board.everyone.read": true, "wired.board.everyone.write": true
        ])
        _ = try readMessage(from: client, expectedName: "wired.okay", maxReads: 20)
        ask("wired.board.subscribe_boards")
        _ = try readMessage(from: client, expectedName: "wired.okay", maxReads: 20)
        ask("wired.board.add_thread", ["wired.board.board": "News", "wired.board.subject": "Garden", "wired.board.text": "Ask @Alice"])
        let announcement = try readMessage(from: client, expectedName: "wired.board.thread_added", maxReads: 40)
        XCTAssertEqual(announcement.string(forField: "wired.board.text"), "Ask @Alice")
    }

    func testDirectMessageAndBroadcastDelivery() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
        runtime.ensurePrivilegedUser(username: "it_admin_2", password: "secret2")
        defer { try? runtime.stop() }

        let (sender, senderID) = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")
        defer { sender.disconnect() }
        let (recipient, recipientID) = try connectAndAuthenticate(runtime: runtime, username: "it_admin_2", password: "secret2")
        defer { recipient.disconnect() }

        let body = "direct-\(UUID().uuidString.prefix(8))"
        let direct = P7Message(withName: "wired.message.send_message", spec: sender.spec)
        direct.addParameter(field: "wired.user.id", value: recipientID)
        direct.addParameter(field: "wired.message.message", value: body)
        XCTAssertTrue(sender.write(direct))
        _ = try readMessage(from: sender, expectedName: "wired.okay", maxReads: 20)

        let directReceived = try readMessage(from: recipient, expectedName: "wired.message.message", maxReads: 40)
        XCTAssertEqual(directReceived.uint32(forField: "wired.user.id"), senderID)
        XCTAssertEqual(directReceived.string(forField: "wired.message.message"), body)

        let broadcastText = "broadcast-\(UUID().uuidString.prefix(8))"
        let broadcast = P7Message(withName: "wired.message.send_broadcast", spec: sender.spec)
        broadcast.addParameter(field: "wired.message.broadcast", value: broadcastText)
        XCTAssertTrue(sender.write(broadcast))
        _ = try readMessage(from: sender, expectedName: "wired.okay", maxReads: 20)

        let receivedBroadcast = try readMessage(from: recipient, expectedName: "wired.message.broadcast", maxReads: 60)
        XCTAssertEqual(receivedBroadcast.string(forField: "wired.message.broadcast"), broadcastText)
    }

    func testGuestBroadcastIsDenied() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop() }

        let (guest, _) = try connectAndAuthenticate(runtime: runtime, username: "guest", password: "")
        defer { guest.disconnect() }

        let broadcast = P7Message(withName: "wired.message.send_broadcast", spec: guest.spec)
        broadcast.addParameter(field: "wired.message.broadcast", value: "guest message")
        XCTAssertTrue(guest.write(broadcast))
        let denied = try readMessage(from: guest, expectedName: "wired.error", maxReads: 20)
        XCTAssertEqual(denied.string(forField: "wired.error.string"), "wired.error.permission_denied")
    }

    func testFilesTypePermissionsAndInfoRoundTrip() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
        defer { try? runtime.stop() }

        let (socket, _) = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")
        defer { socket.disconnect() }

        let directoryPath = "/dropbox-\(UUID().uuidString.prefix(8))"

        let create = P7Message(withName: "wired.file.create_directory", spec: socket.spec)
        create.addParameter(field: "wired.file.path", value: directoryPath)
        XCTAssertTrue(socket.write(create))
        _ = try readMessage(from: socket, expectedName: "wired.okay", maxReads: 20)

        let setType = P7Message(withName: "wired.file.set_type", spec: socket.spec)
        setType.addParameter(field: "wired.file.path", value: directoryPath)
        setType.addParameter(field: "wired.file.type", value: UInt32(File.FileType.dropbox.rawValue))
        XCTAssertTrue(socket.write(setType))
        _ = try readMessage(from: socket, expectedName: "wired.okay", maxReads: 20)

        let setPermissions = P7Message(withName: "wired.file.set_permissions", spec: socket.spec)
        setPermissions.addParameter(field: "wired.file.path", value: directoryPath)
        setPermissions.addParameter(field: "wired.file.owner", value: "admin")
        setPermissions.addParameter(field: "wired.file.group", value: "admin")
        setPermissions.addParameter(field: "wired.file.owner.read", value: UInt8(1))
        setPermissions.addParameter(field: "wired.file.owner.write", value: UInt8(1))
        setPermissions.addParameter(field: "wired.file.group.read", value: UInt8(1))
        setPermissions.addParameter(field: "wired.file.group.write", value: UInt8(1))
        setPermissions.addParameter(field: "wired.file.everyone.read", value: UInt8(0))
        setPermissions.addParameter(field: "wired.file.everyone.write", value: UInt8(0))
        XCTAssertTrue(socket.write(setPermissions))
        _ = try readMessage(from: socket, expectedName: "wired.okay", maxReads: 20)

        let getInfo = P7Message(withName: "wired.file.get_info", spec: socket.spec)
        getInfo.addParameter(field: "wired.file.path", value: directoryPath)
        XCTAssertTrue(socket.write(getInfo))
        let info = try readMessage(from: socket, expectedName: "wired.file.info", maxReads: 20)
        XCTAssertEqual(info.string(forField: "wired.file.path"), directoryPath)
        XCTAssertEqual(info.enumeration(forField: "wired.file.type"), UInt32(File.FileType.dropbox.rawValue))

        let syncPath = "/sync-\(UUID().uuidString.prefix(8))"
        let createSync = P7Message(withName: "wired.file.create_directory", spec: socket.spec)
        createSync.addParameter(field: "wired.file.path", value: syncPath)
        XCTAssertTrue(socket.write(createSync))
        _ = try readMessage(from: socket, expectedName: "wired.okay", maxReads: 20)

        let setSyncType = P7Message(withName: "wired.file.set_type", spec: socket.spec)
        setSyncType.addParameter(field: "wired.file.path", value: syncPath)
        setSyncType.addParameter(field: "wired.file.type", value: UInt32(File.FileType.sync.rawValue))
        XCTAssertTrue(socket.write(setSyncType))
        _ = try readMessage(from: socket, expectedName: "wired.okay", maxReads: 20)

        let syncInfo = P7Message(withName: "wired.file.get_info", spec: socket.spec)
        syncInfo.addParameter(field: "wired.file.path", value: syncPath)
        XCTAssertTrue(socket.write(syncInfo))
        let syncReply = try readMessage(from: socket, expectedName: "wired.file.info", maxReads: 20)
        XCTAssertEqual(syncReply.enumeration(forField: "wired.file.type"), UInt32(File.FileType.sync.rawValue))
    }

    func testSyncDirectoryCountIsHiddenWhenDirectoryIsNotReadable() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
        runtime.ensurePrivilegedUser(username: "it_bob", password: "secret2")
        defer { try? runtime.stop() }

        let (admin, _) = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")
        defer { admin.disconnect() }
        let (bob, _) = try connectAndAuthenticate(runtime: runtime, username: "it_bob", password: "secret2")
        defer { bob.disconnect() }

        let syncPath = "/sync-private-\(UUID().uuidString.prefix(8))"
        try createSyncDirectory(
            socket: admin,
            path: syncPath,
            owner: "it_admin",
            group: "admin",
            userMode: "bidirectional",
            groupMode: "disabled",
            everyoneMode: "client_to_server"
        )
        try createDirectory(socket: admin, path: "\(syncPath)/child")

        let setPermissions = P7Message(withName: "wired.file.set_permissions", spec: admin.spec)
        setPermissions.addParameter(field: "wired.file.path", value: syncPath)
        setPermissions.addParameter(field: "wired.file.owner", value: "it_admin")
        setPermissions.addParameter(field: "wired.file.group", value: "admin")
        setPermissions.addParameter(field: "wired.file.owner.read", value: true)
        setPermissions.addParameter(field: "wired.file.owner.write", value: true)
        setPermissions.addParameter(field: "wired.file.group.read", value: false)
        setPermissions.addParameter(field: "wired.file.group.write", value: false)
        setPermissions.addParameter(field: "wired.file.everyone.read", value: false)
        setPermissions.addParameter(field: "wired.file.everyone.write", value: false)
        XCTAssertTrue(admin.write(setPermissions))
        _ = try readMessage(from: admin, expectedName: "wired.okay", maxReads: 20)

        let listRoot = P7Message(withName: "wired.file.list_directory", spec: bob.spec)
        listRoot.addParameter(field: "wired.file.path", value: "/")
        XCTAssertTrue(bob.write(listRoot))

        var listedSyncCount: UInt32?
        for _ in 0..<40 {
            let message = try readMessage(
                from: bob,
                expectedNames: ["wired.file.file_list", "wired.file.file_list.done"],
                maxReads: 20
            )
            if message.name == "wired.file.file_list",
               message.string(forField: "wired.file.path") == syncPath {
                listedSyncCount = message.uint32(forField: "wired.file.directory_count")
            }
            if message.name == "wired.file.file_list.done" {
                break
            }
        }
        XCTAssertEqual(listedSyncCount, 0)

        let info = P7Message(withName: "wired.file.get_info", spec: bob.spec)
        info.addParameter(field: "wired.file.path", value: syncPath)
        XCTAssertTrue(bob.write(info))
        let reply = try readMessage(from: bob, expectedName: "wired.file.info", maxReads: 20)
        XCTAssertEqual(reply.uint32(forField: "wired.file.directory_count"), 0)
        XCTAssertEqual(reply.bool(forField: "wired.file.readable"), false)
    }

    func testTransfersUploadDirectoryAndErrorPaths() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
        defer { try? runtime.stop() }

        let (admin, _) = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")
        defer { admin.disconnect() }

        let createdDir = "/uploaded-dir-\(UUID().uuidString.prefix(8))"
        let uploadDirectory = P7Message(withName: "wired.transfer.upload_directory", spec: admin.spec)
        uploadDirectory.addParameter(field: "wired.file.path", value: createdDir)
        XCTAssertTrue(admin.write(uploadDirectory))
        _ = try readMessage(from: admin, expectedName: "wired.okay", maxReads: 20)

        let createdOnDisk = runtime.filesURL.appendingPathComponent(String(createdDir.dropFirst())).path
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: createdOnDisk, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)

        let fixturePath = runtime.filesURL.appendingPathComponent("fixture.txt")
        try "fixture".write(to: fixturePath, atomically: true, encoding: .utf8)

        let missingOffsets = P7Message(withName: "wired.transfer.download_file", spec: admin.spec)
        missingOffsets.addParameter(field: "wired.file.path", value: "/fixture.txt")
        XCTAssertTrue(admin.write(missingOffsets))
        let invalid = try readMessage(from: admin, expectedName: "wired.error", maxReads: 20)
        XCTAssertEqual(invalid.string(forField: "wired.error.string"), "wired.error.invalid_message")

        let (guest, _) = try connectAndAuthenticate(runtime: runtime, username: "guest", password: "")
        defer { guest.disconnect() }

        let guestUploadDir = P7Message(withName: "wired.transfer.upload_directory", spec: guest.spec)
        guestUploadDir.addParameter(field: "wired.file.path", value: "/guest-upload-dir")
        XCTAssertTrue(guest.write(guestUploadDir))
        let deniedUploadDir = try readMessage(from: guest, expectedName: "wired.error", maxReads: 20)
        XCTAssertEqual(deniedUploadDir.string(forField: "wired.error.string"), "wired.error.permission_denied")

        let guestDownload = P7Message(withName: "wired.transfer.download_file", spec: guest.spec)
        guestDownload.addParameter(field: "wired.file.path", value: "/fixture.txt")
        guestDownload.addParameter(field: "wired.transfer.data_offset", value: UInt64(0))
        guestDownload.addParameter(field: "wired.transfer.rsrc_offset", value: UInt64(0))
        XCTAssertTrue(guest.write(guestDownload))
        let deniedDownload = try readMessage(from: guest, expectedName: "wired.error", maxReads: 20)
        XCTAssertEqual(deniedDownload.string(forField: "wired.error.string"), "wired.error.permission_denied")
    }

    func testTransferUploadFileRoundTripWritesExpectedBytes() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
        defer { try? runtime.stop() }

        let (admin, _) = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")
        defer { admin.disconnect() }

        let remotePath = "/upload-\(UUID().uuidString.prefix(8)).bin"
        let payload = Data((0..<1024).map { UInt8($0 % 251) })

        let uploadFile = P7Message(withName: "wired.transfer.upload_file", spec: admin.spec)
        uploadFile.addParameter(field: "wired.file.path", value: remotePath)
        uploadFile.addParameter(field: "wired.transfer.data_size", value: UInt64(payload.count))
        uploadFile.addParameter(field: "wired.transfer.rsrc_size", value: UInt64(0))
        XCTAssertTrue(admin.write(uploadFile))

        let uploadReady = try readMessage(from: admin, expectedName: "wired.transfer.upload_ready", maxReads: 40)
        XCTAssertEqual(uploadReady.string(forField: "wired.file.path"), remotePath)
        XCTAssertEqual(uploadReady.uint64(forField: "wired.transfer.data_offset"), UInt64(0))
        XCTAssertEqual(uploadReady.uint64(forField: "wired.transfer.rsrc_offset"), UInt64(0))

        let uploadGo = P7Message(withName: "wired.transfer.upload", spec: admin.spec)
        uploadGo.addParameter(field: "wired.transfer.data", value: UInt64(payload.count))
        uploadGo.addParameter(field: "wired.transfer.rsrc", value: UInt64(0))
        XCTAssertTrue(admin.write(uploadGo))
        try admin.writeOOB(data: payload, timeout: 3)

        // Barrier: force a follow-up request so transfer processing has completed on server side.
        let getInfo = P7Message(withName: "wired.file.get_info", spec: admin.spec)
        getInfo.addParameter(field: "wired.file.path", value: remotePath)
        XCTAssertTrue(admin.write(getInfo))
        _ = try readMessage(from: admin, expectedNames: ["wired.file.info", "wired.error"], maxReads: 30)

        let finalPath = runtime.filesURL.appendingPathComponent(String(remotePath.dropFirst())).path
        let partialPath = "\(finalPath).WiredTransfer"

        let receivedPath = try XCTUnwrap(waitForExistingPath([finalPath, partialPath], timeout: 3))
        let received = try Data(contentsOf: URL(fileURLWithPath: receivedPath))
        XCTAssertEqual(received, payload)

        // The account keeps its last login and the totals of what it sent, as the list of accounts gives them.
        XCTAssertTrue(accountTotalsSettle { ($0.uploads ?? 0) == 1 })
        let account = try XCTUnwrap(App.usersController.user(withUsername: "it_admin"))
        XCTAssertEqual(account.uploads, 1)
        XCTAssertEqual(account.uploadTransferred, Int64(payload.count))
        XCTAssertNotNil(account.loginTime)
    }

    func testTransferUploadRejectsInvalidFollowUpMessage() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
        defer { try? runtime.stop() }

        let (admin, _) = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")
        defer { admin.disconnect() }

        let remotePath = "/upload-invalid-\(UUID().uuidString.prefix(8)).bin"
        let uploadFile = P7Message(withName: "wired.transfer.upload_file", spec: admin.spec)
        uploadFile.addParameter(field: "wired.file.path", value: remotePath)
        uploadFile.addParameter(field: "wired.transfer.data_size", value: UInt64(8))
        uploadFile.addParameter(field: "wired.transfer.rsrc_size", value: UInt64(0))
        XCTAssertTrue(admin.write(uploadFile))
        _ = try readMessage(from: admin, expectedName: "wired.transfer.upload_ready", maxReads: 40)

        let invalid = P7Message(withName: "wired.chat.get_chats", spec: admin.spec)
        XCTAssertTrue(admin.write(invalid))

        var sawInvalidMessageError = false
        var disconnected = false
        for _ in 0..<12 {
            do {
                let reply = try admin.readMessage(timeout: 0.5, enforceDeadline: true)
                if reply.name == "wired.error",
                   reply.string(forField: "wired.error.string") == "wired.error.invalid_message" {
                    sawInvalidMessageError = true
                    break
                }
            } catch {
                disconnected = true
                break
            }
        }

        XCTAssertTrue(
            sawInvalidMessageError || disconnected,
            "Expected wired.error.invalid_message or disconnect after invalid upload follow-up message"
        )
    }

    func testTransferDownloadStreamsExpectedBytes() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
        defer { try? runtime.stop() }

        let fixturePath = runtime.filesURL.appendingPathComponent("download-\(UUID().uuidString.prefix(8)).bin")
        let payload = Data((0..<2048).map { UInt8($0 % 247) })
        try payload.write(to: fixturePath)

        let (admin, _) = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")
        defer { admin.disconnect() }

        let request = P7Message(withName: "wired.transfer.download_file", spec: admin.spec)
        request.addParameter(field: "wired.file.path", value: "/\(fixturePath.lastPathComponent)")
        request.addParameter(field: "wired.transfer.data_offset", value: UInt64(0))
        request.addParameter(field: "wired.transfer.rsrc_offset", value: UInt64(0))
        XCTAssertTrue(admin.write(request))

        let header = try readMessage(from: admin, expectedName: "wired.transfer.download", maxReads: 40)
        let expectedSize = try XCTUnwrap(header.uint64(forField: "wired.transfer.data"))
        XCTAssertEqual(expectedSize, UInt64(payload.count))

        var received = Data()
        while received.count < Int(expectedSize) {
            let chunk = try admin.readOOB(timeout: 3)
            received.append(chunk)
        }

        XCTAssertEqual(received.prefix(Int(expectedSize)), payload)

        XCTAssertTrue(accountTotalsSettle { ($0.downloads ?? 0) == 1 })
        let account = try XCTUnwrap(App.usersController.user(withUsername: "it_admin"))
        XCTAssertEqual(account.downloadTransferred, Int64(payload.count))
    }

    private func accountTotalsSettle(_ condition: (User) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        repeat {
            if let account = App.usersController.user(withUsername: "it_admin"), condition(account) { return true }
            Thread.sleep(forTimeInterval: 0.05)
        } while Date() < deadline
        return false
    }

    func testUserSetNickStatusIconIdleBroadcastsChatUserStatus() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
        runtime.ensurePrivilegedUser(username: "it_admin_2", password: "secret2")
        defer { try? runtime.stop() }

        let (actor, actorID) = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")
        defer { actor.disconnect() }
        let (observer, _) = try connectAndAuthenticate(runtime: runtime, username: "it_admin_2", password: "secret2")
        defer { observer.disconnect() }

        let create = P7Message(withName: "wired.chat.create_public_chat", spec: actor.spec)
        create.addParameter(field: "wired.chat.name", value: "Status Room")
        XCTAssertTrue(actor.write(create))
        _ = try readMessage(from: actor, expectedName: "wired.okay", maxReads: 40)

        let getChats = P7Message(withName: "wired.chat.get_chats", spec: actor.spec)
        XCTAssertTrue(actor.write(getChats))
        var chatID: UInt32?
        for _ in 0..<60 {
            let message = try actor.readMessage(timeout: 1, enforceDeadline: true)
            if message.name == "wired.chat.chat_list",
               message.string(forField: "wired.chat.name") == "Status Room" {
                chatID = message.uint32(forField: "wired.chat.id")
            }
            if message.name == "wired.chat.chat_list.done" {
                break
            }
        }
        let roomID = try XCTUnwrap(chatID)

        let joinActor = P7Message(withName: "wired.chat.join_chat", spec: actor.spec)
        joinActor.addParameter(field: "wired.chat.id", value: roomID)
        XCTAssertTrue(actor.write(joinActor))
        _ = try readMessage(from: actor, expectedName: "wired.chat.user_list.done", maxReads: 20)
        _ = try readMessage(from: actor, expectedName: "wired.chat.topic", maxReads: 20)

        let joinObserver = P7Message(withName: "wired.chat.join_chat", spec: observer.spec)
        joinObserver.addParameter(field: "wired.chat.id", value: roomID)
        XCTAssertTrue(observer.write(joinObserver))
        _ = try readMessage(from: observer, expectedName: "wired.chat.user_list.done", maxReads: 20)
        _ = try readMessage(from: observer, expectedName: "wired.chat.topic", maxReads: 20)
        _ = try readMessage(from: actor, expectedName: "wired.chat.user_join", maxReads: 20)

        let setNick = P7Message(withName: "wired.user.set_nick", spec: actor.spec)
        setNick.addParameter(field: "wired.user.nick", value: "Captain Integration")
        XCTAssertTrue(actor.write(setNick))
        _ = try readMessage(from: actor, expectedName: "wired.okay", maxReads: 20)
        let nickStatus = try waitForUserStatusUpdate(from: observer, userID: actorID) { status in
            status.string(forField: "wired.user.nick") == "Captain Integration"
        }
        XCTAssertEqual(nickStatus.string(forField: "wired.user.nick"), "Captain Integration")

        let setStatus = P7Message(withName: "wired.user.set_status", spec: actor.spec)
        setStatus.addParameter(field: "wired.user.status", value: "On duty")
        XCTAssertTrue(actor.write(setStatus))
        _ = try readMessage(from: actor, expectedName: "wired.okay", maxReads: 20)
        let statusUpdate = try waitForUserStatusUpdate(from: observer, userID: actorID) { status in
            status.string(forField: "wired.user.status") == "On duty"
        }
        XCTAssertEqual(statusUpdate.string(forField: "wired.user.status"), "On duty")
        // The icon did not change: it is not sent again.
        XCTAssertNil(statusUpdate.data(forField: "wired.user.icon"))

        let setIcon = P7Message(withName: "wired.user.set_icon", spec: actor.spec)
        setIcon.addParameter(field: "wired.user.icon", value: Data([0x01, 0x02, 0x03]))
        XCTAssertTrue(actor.write(setIcon))
        _ = try readMessage(from: actor, expectedName: "wired.okay", maxReads: 20)
        let iconUpdate = try waitForUserStatusUpdate(from: observer, userID: actorID) { status in
            status.data(forField: "wired.user.icon") == Data([0x01, 0x02, 0x03])
        }
        XCTAssertEqual(iconUpdate.data(forField: "wired.user.icon"), Data([0x01, 0x02, 0x03]))

        let setIdle = P7Message(withName: "wired.user.set_idle", spec: actor.spec)
        XCTAssertTrue(actor.write(setIdle))
        _ = try readMessage(from: actor, expectedName: "wired.okay", maxReads: 20)
        let idleUpdate = try waitForUserStatusUpdate(from: observer, userID: actorID) { status in
            status.bool(forField: "wired.user.idle") == true
        }
        XCTAssertEqual(idleUpdate.bool(forField: "wired.user.idle"), true)
    }

    func testBoardReactionsLifecycleWithBroadcastAndList() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "it_admin", password: "secret")
        runtime.ensurePrivilegedUser(username: "it_admin_2", password: "secret2")
        defer { try? runtime.stop() }

        let (actor, _) = try connectAndAuthenticate(runtime: runtime, username: "it_admin", password: "secret")
        defer { actor.disconnect() }
        let (observer, _) = try connectAndAuthenticate(runtime: runtime, username: "it_admin_2", password: "secret2")
        defer { observer.disconnect() }

        let boardPath = "reaction-board-\(UUID().uuidString.prefix(8))"
        let addBoard = P7Message(withName: "wired.board.add_board", spec: actor.spec)
        addBoard.addParameter(field: "wired.board.board", value: boardPath)
        addBoard.addParameter(field: "wired.board.owner", value: "admin")
        addBoard.addParameter(field: "wired.board.owner.read", value: true)
        addBoard.addParameter(field: "wired.board.owner.write", value: true)
        addBoard.addParameter(field: "wired.board.group", value: "admin")
        addBoard.addParameter(field: "wired.board.group.read", value: true)
        addBoard.addParameter(field: "wired.board.group.write", value: true)
        addBoard.addParameter(field: "wired.board.everyone.read", value: true)
        addBoard.addParameter(field: "wired.board.everyone.write", value: false)
        XCTAssertTrue(actor.write(addBoard))
        _ = try readMessage(from: actor, expectedName: "wired.okay", maxReads: 20)

        let subscribeObserver = P7Message(withName: "wired.board.subscribe_boards", spec: observer.spec)
        XCTAssertTrue(observer.write(subscribeObserver))
        _ = try readMessage(from: observer, expectedName: "wired.okay", maxReads: 20)

        let addThread = P7Message(withName: "wired.board.add_thread", spec: actor.spec)
        addThread.addParameter(field: "wired.board.board", value: boardPath)
        addThread.addParameter(field: "wired.board.subject", value: "Reaction thread")
        addThread.addParameter(field: "wired.board.text", value: "react here")
        XCTAssertTrue(actor.write(addThread))
        _ = try readMessage(from: actor, expectedName: "wired.okay", maxReads: 20)

        let getThreads = P7Message(withName: "wired.board.get_threads", spec: actor.spec)
        getThreads.addParameter(field: "wired.board.board", value: boardPath)
        XCTAssertTrue(actor.write(getThreads))
        var threadID: String?
        for _ in 0..<60 {
            let message = try actor.readMessage(timeout: 1, enforceDeadline: true)
            if message.name == "wired.board.thread_list" {
                threadID = message.uuid(forField: "wired.board.thread")
            }
            if message.name == "wired.board.thread_list.done" {
                break
            }
        }
        let createdThread = try XCTUnwrap(threadID)

        let addReaction = P7Message(withName: "wired.board.add_reaction", spec: actor.spec)
        addReaction.addParameter(field: "wired.board.thread", value: createdThread)
        addReaction.addParameter(field: "wired.board.reaction.emoji", value: ":+1:")
        XCTAssertTrue(actor.write(addReaction))
        _ = try readMessage(from: actor, expectedName: "wired.okay", maxReads: 20)

        let broadcastAdded = try readMessage(from: observer, expectedName: "wired.board.reaction_added", maxReads: 40)
        XCTAssertEqual(broadcastAdded.uuid(forField: "wired.board.thread"), createdThread)
        XCTAssertEqual(broadcastAdded.string(forField: "wired.board.reaction.emoji"), ":+1:")
        XCTAssertEqual(broadcastAdded.uint32(forField: "wired.board.reaction.count"), UInt32(1))

        let getReactions = P7Message(withName: "wired.board.get_reactions", spec: actor.spec)
        getReactions.addParameter(field: "wired.board.thread", value: createdThread)
        XCTAssertTrue(actor.write(getReactions))

        var sawList = false
        for _ in 0..<40 {
            let message = try actor.readMessage(timeout: 1, enforceDeadline: true)
            if message.name == "wired.board.reaction_list" {
                sawList = true
                XCTAssertEqual(message.string(forField: "wired.board.reaction.emoji"), ":+1:")
                XCTAssertEqual(message.uint32(forField: "wired.board.reaction.count"), UInt32(1))
            }
            if message.name == "wired.okay" {
                break
            }
        }
        XCTAssertTrue(sawList)

        let toggleOff = P7Message(withName: "wired.board.add_reaction", spec: actor.spec)
        toggleOff.addParameter(field: "wired.board.thread", value: createdThread)
        toggleOff.addParameter(field: "wired.board.reaction.emoji", value: ":+1:")
        XCTAssertTrue(actor.write(toggleOff))
        _ = try readMessage(from: actor, expectedName: "wired.okay", maxReads: 20)

        let removed = try readMessage(from: observer, expectedName: "wired.board.reaction_removed", maxReads: 40)
        XCTAssertEqual(removed.uuid(forField: "wired.board.thread"), createdThread)
        XCTAssertEqual(removed.string(forField: "wired.board.reaction.emoji"), ":+1:")
        XCTAssertEqual(removed.uint32(forField: "wired.board.reaction.count"), UInt32(0))
    }

    private func waitForExistingPath(_ candidates: [String], timeout: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            for path in candidates where FileManager.default.fileExists(atPath: path) {
                return path
            }
            usleep(50_000)
        }
        return nil
    }

    private func waitForUserStatusUpdate(
        from socket: P7Socket,
        userID: UInt32,
        timeout: TimeInterval = 3,
        predicate: (P7Message) -> Bool
    ) throws -> P7Message {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            do {
                let message = try socket.readMessage(timeout: 0.5, enforceDeadline: true)
                guard message.name == "wired.chat.user_status" else { continue }
                guard message.uint32(forField: "wired.user.id") == userID else { continue }
                if predicate(message) {
                    return message
                }
            } catch {
                continue
            }
        }

        XCTFail("Expected matching wired.chat.user_status before timeout")
        return P7Message(withName: "wired.error", spec: socket.spec)
    }

    /// Everyone without an account is `guest`: what one writes is not the other's.
    func testWhatAGuestWritesBelongsToThatGuestAlone() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        let all: Set<String> = ["wired.account.board.edit_all_threads_and_posts", "wired.account.board.delete_all_threads_and_posts"]
        runtime.ensurePrivilegedUser(username: "guest", password: "", without: all)
        runtime.ensurePrivilegedUser(username: "alice", password: "secret", without: all)
        defer { try? runtime.stop() }

        func connect(_ username: String, _ password: String, nick: String) throws -> P7Socket {
            let (socket, _) = try connectAndAuthenticate(runtime: runtime, username: username, password: password)
            try ask(socket, "wired.user.set_nick", ["wired.user.nick": nick])
            return socket
        }
        func ask(_ socket: P7Socket, _ name: String, _ fields: [String: Any] = [:], expecting answer: String = "wired.okay") throws {
            let message = P7Message(withName: name, spec: socket.spec)
            for (field, value) in fields { message.addParameter(field: field, value: value) }
            XCTAssertTrue(socket.write(message))
            _ = try readMessage(from: socket, expectedName: answer, maxReads: 40)
        }
        func thread(_ socket: P7Socket, announced name: String) throws -> P7Message { try readMessage(from: socket, expectedName: name, maxReads: 40) }

        let marc = try connect("guest", "", nick: "Marc"), lea = try connect("guest", "", nick: "Lea")
        let alice = try connect("alice", "secret", nick: "Alice"), aliceElsewhere = try connect("alice", "secret", nick: "Alice (phone)")
        defer { for socket in [marc, lea, alice, aliceElsewhere] { socket.disconnect() } }
        try ask(alice, "wired.board.add_board", [
            "wired.board.board": "News", "wired.board.owner": "alice", "wired.board.owner.read": true, "wired.board.owner.write": true,
            "wired.board.group": "", "wired.board.group.read": true, "wired.board.group.write": true,
            "wired.board.everyone.read": true, "wired.board.everyone.write": true
        ])
        for socket in [marc, lea, alice, aliceElsewhere] { try ask(socket, "wired.board.subscribe_boards") }

        // A thread of a guest: theirs for them alone.
        let post = P7Message(withName: "wired.board.add_thread", spec: marc.spec)
        for (field, value) in ["wired.board.board": "News", "wired.board.subject": "Seeds", "wired.board.text": "Hello @Lea"] { post.addParameter(field: field, value: value) }
        XCTAssertTrue(marc.write(post))
        let forMarc = try thread(marc, announced: "wired.board.thread_added"), forLea = try thread(lea, announced: "wired.board.thread_added")
        XCTAssertEqual(forMarc.bool(forField: "wired.board.own_thread"), true)
        XCTAssertEqual(forLea.bool(forField: "wired.board.own_thread"), false)
        let uuid = try XCTUnwrap(forLea.uuid(forField: "wired.board.thread"))

        // A reply, announced then listed.
        try ask(marc, "wired.board.add_post", ["wired.board.thread": uuid, "wired.board.text": "And you, @Lea?"])
        XCTAssertEqual(try thread(lea, announced: "wired.board.thread_changed").bool(forField: "wired.board.own_post"), false)
        for (socket, isOwn) in [(marc, true), (lea, false)] {
            try ask(socket, "wired.board.get_thread", ["wired.board.thread": uuid], expecting: "wired.board.thread")
            XCTAssertEqual(try thread(socket, announced: "wired.board.post_list").bool(forField: "wired.board.own_post"), isOwn)
            try ask(socket, "wired.board.get_threads", ["wired.board.board": "News"], expecting: "wired.board.thread_list.done")
        }

        // The right over one's own gives a guest nothing: a nickname can be taken by anyone.
        let edit: [String: Any] = ["wired.board.thread": uuid, "wired.board.subject": "Changed", "wired.board.text": "Changed"]
        for socket in [lea, marc] {
            try ask(socket, "wired.board.edit_thread", edit, expecting: "wired.error")
            try ask(socket, "wired.board.delete_thread", ["wired.board.thread": uuid], expecting: "wired.error")
        }

        // An account is one person, whatever the nickname.
        let own = P7Message(withName: "wired.board.add_thread", spec: alice.spec)
        for (field, value) in ["wired.board.board": "News", "wired.board.subject": "Tools", "wired.board.text": "Text"] { own.addParameter(field: field, value: value) }
        XCTAssertTrue(alice.write(own))
        var elsewhere = try thread(aliceElsewhere, announced: "wired.board.thread_added")
        if elsewhere.string(forField: "wired.board.subject") != "Tools" { elsewhere = try thread(aliceElsewhere, announced: "wired.board.thread_added") }
        XCTAssertEqual(elsewhere.bool(forField: "wired.board.own_thread"), true)
        let mine = try XCTUnwrap(elsewhere.uuid(forField: "wired.board.thread"))
        try ask(aliceElsewhere, "wired.board.delete_thread", ["wired.board.thread": mine])
    }

    private func connectAndAuthenticate(
        runtime: IntegrationServerRuntime,
        username: String,
        password: String
    ) throws -> (P7Socket, UInt32) {
        let socket = try runtime.connectClient(username: username, password: password)
        try sendClientInfoAndExpectServerInfo(socket: socket)
        let login = try sendLoginAndExpectSuccess(socket: socket, username: username, password: password)
        drainMessages(socket: socket)
        let userID = try XCTUnwrap(login.uint32(forField: "wired.user.id"))
        return (socket, userID)
    }
}

private extension Lot4ContentIntegrationTests {
    static let inlinePNGBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a0X8AAAAASUVORK5CYII="
}
