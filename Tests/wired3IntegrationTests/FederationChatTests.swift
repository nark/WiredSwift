import Foundation
import XCTest
import GRDB
import WiredSwift
@testable import wired3Lib

/// Public chats shared between The Workshop, in a process of its own, and Shared Garden, in this one.
final class FederationChatTests: SerializedIntegrationTestCase {
    private var garden: IntegrationServerRuntime!
    private var workshop: ServerProcess!
    private var gardener: TestClient!
    private var worker: TestClient!
    private let gardenName = "Integration Test Server"

    override func setUpWithError() throws {
        try super.setUpWithError()
        FederationTiming.current = FederationTiming(connect: 3, reply: 5, linking: 20, firstRetry: 0.2, longestRetry: 0.5, refusedRetry: 3600,
                                                    ping: 1, silence: 5, grace: 1, thread: 3)
        garden = try IntegrationServerRuntime()
        workshop = try ServerProcess(name: "The Workshop")
        try garden.start()
        try workshop.start()
        garden.ensurePrivilegedUser(username: "gardener", password: "secret")
        gardener = try signIn()
        worker = try workshop.signIn()
    }

    override func tearDownWithError() throws {
        gardener?.close()
        worker?.close()
        try garden?.stop(cleanup: true)
        workshop?.remove()
        FederationTiming.current = FederationTiming()
        try super.tearDownWithError()
    }

    private func signIn(_ name: String = "gardener", _ password: String = "secret", specPath: String? = nil) throws -> TestClient {
        try TestClient(port: garden.port, username: name, password: password, specPath: specPath)
    }

    @discardableResult
    private func link(_ server: ServerProcess? = nil, _ admin: TestClient? = nil) throws -> String {
        let server = server ?? workshop!, admin = admin ?? worker!
        let code = try XCTUnwrap(admin.invite(address: server.address).string(forField: "wired.federation.code"))
        try gardener.ask("wired.federation.accept_invitation", ["wired.federation.code": code, "wired.federation.address": "127.0.0.1:\(garden.port)"])
        try eventually("both servers are connected") { try gardener.links().last?.state == 0 && admin.links().first?.state == 0 }
        return try XCTUnwrap(admin.links().first?.uuid(forField: "wired.federation.link"))
    }

    /// Links the servers and shares the public chat of The Workshop.
    /// - Returns: The number of the link, and that of the chat at Shared Garden.
    private func share(writable: Bool? = nil) throws -> (link: String, chat: UInt32) {
        let link = try self.link()
        try worker.share(chat: 1, with: [link], writable: writable)
        let created = try gardener.hear("wired.chat.public_chat_created")
        return (link, try XCTUnwrap(created.uint32(forField: "wired.chat.id")))
    }

    private func say(_ text: String, _ client: TestClient, _ chat: UInt32, me: Bool = false) throws -> String? {
        try client.refusal(me ? "wired.chat.send_me" : "wired.chat.send_say", ["wired.chat.id": chat, me ? "wired.chat.me" : "wired.chat.say": text])
    }

    // MARK: - Talking

    func testTalkingInASharedChat() throws {
        let link = try self.link()
        XCTAssertEqual(try worker.chatShares(1)?.bool(forField: "wired.federation.writable"), true, "what is proposed")
        XCTAssertNil(try worker.chat(1)?.stringList(forField: "wired.federation.shared_with"))
        try worker.ask("wired.chat.join_chat", ["wired.chat.id": UInt32(1)])
        try worker.share(chat: 1, with: [link])
        XCTAssertEqual(try worker.chatShares(1)?.stringList(forField: "wired.federation.links"), [link])
        XCTAssertEqual(try worker.hear("wired.chat.public_chat_changed").stringList(forField: "wired.federation.shared_with"), [gardenName])
        XCTAssertEqual(try worker.chat(1)?.stringList(forField: "wired.federation.shared_with"), [gardenName])
        XCTAssertEqual(try worker.links().first?.stringList(forField: "wired.federation.shared_chats"), ["Public Chat"])

        // It appears by itself, and is in the list.
        let created = try gardener.hear("wired.chat.public_chat_created")
        let chat = try XCTUnwrap(created.uint32(forField: "wired.chat.id"))
        for message in [created, try XCTUnwrap(gardener.chat(chat))] {
            XCTAssertEqual(message.string(forField: "wired.chat.name"), "Public Chat")
            XCTAssertEqual(message.string(forField: "wired.federation.origin"), "The Workshop")
            XCTAssertEqual(message.bool(forField: "wired.chat.writable"), true)
        }
        XCTAssertEqual(try gardener.links().first?.stringList(forField: "wired.federation.offered_chats"), ["Public Chat"])
        XCTAssertEqual(try gardener.chats().count, 2)
        XCTAssertEqual(try say("x", gardener, chat), "not_on_chat")

        let others = try gardener.join(chat)
        XCTAssertEqual(others.map { $0.string(forField: "wired.federation.author") }, [nil, "The Workshop"])
        let there = try XCTUnwrap(others.last?.uint32(forField: "wired.user.id"))
        XCTAssertNil(App.clientsController.user(withID: there), "nobody of this server has the number")
        XCTAssertEqual(try gardener.refusal("wired.chat.join_chat", ["wired.chat.id": chat]), "already_on_chat")
        let arrival = try worker.hear("wired.chat.user_join")
        XCTAssertEqual(arrival.string(forField: "wired.user.nick"), "Inès")
        XCTAssertEqual(arrival.string(forField: "wired.federation.author"), gardenName)
        let guest = try XCTUnwrap(arrival.uint32(forField: "wired.user.id"))

        // Both ways, with the same number for the same message.
        XCTAssertNil(try say("Hello from the garden", gardener, chat))
        let heard = try worker.hear("wired.chat.say"), echo = try gardener.hear("wired.chat.say")
        XCTAssertEqual(heard.string(forField: "wired.chat.say"), "Hello from the garden")
        XCTAssertEqual(heard.uint32(forField: "wired.user.id"), guest)
        XCTAssertEqual(echo.uint32(forField: "wired.user.id"), gardener.id)
        XCTAssertEqual(echo.uint32(forField: "wired.chat.id"), chat)
        let messageID = try XCTUnwrap(heard.string(forField: "wired.chat.message.id"))
        XCTAssertEqual(echo.string(forField: "wired.chat.message.id"), messageID)
        XCTAssertNil(try say("waves", worker, 1, me: true))
        let me = try gardener.hear("wired.chat.me")
        XCTAssertEqual(me.string(forField: "wired.chat.me"), "waves")
        XCTAssertEqual(me.uint32(forField: "wired.user.id"), there)

        // Reactions, counted there.
        func reactions(_ client: TestClient, _ chat: UInt32) throws -> [String] {
            try client.ask("wired.chat.get_reactions", ["wired.chat.id": chat, "wired.chat.message.id": messageID]).map {
                "\($0.string(forField: "wired.chat.reaction.emoji") ?? "") \($0.uint32(forField: "wired.chat.reaction.count") ?? 0) "
                    + "\($0.bool(forField: "wired.chat.reaction.is_own") == true) \($0.string(forField: "wired.chat.reaction.nicks") ?? "")"
            }
        }
        let fields: [String: Any] = ["wired.chat.message.id": messageID, "wired.chat.reaction.emoji": "👍"]
        try gardener.ask("wired.chat.add_reaction", fields.merging(["wired.chat.id": chat]) { $1 })
        XCTAssertEqual(try worker.hear("wired.chat.reaction_added").string(forField: "wired.chat.reaction.nick"), "Inès · \(gardenName)")
        try worker.ask("wired.chat.add_reaction", fields.merging(["wired.chat.id": UInt32(1)]) { $1 })
        XCTAssertEqual(try gardener.hear("wired.chat.reaction_added") { $0.uint32(forField: "wired.chat.reaction.count") == 2 }
            .string(forField: "wired.chat.reaction.nick"), "Inès · The Workshop")
        XCTAssertEqual(try reactions(gardener, chat), ["👍 2 true Inès|Inès · The Workshop"])
        try gardener.ask("wired.chat.remove_reaction", fields.merging(["wired.chat.id": chat]) { $1 })
        _ = try gardener.hear("wired.chat.reaction_removed")
        XCTAssertEqual(try reactions(gardener, chat), ["👍 1 false Inès · The Workshop"])
        XCTAssertEqual(try reactions(worker, 1), ["👍 1 true Inès"])
        XCTAssertEqual(try gardener.refusal("wired.chat.add_reaction", ["wired.chat.id": chat, "wired.chat.message.id": UUID().uuidString,
                                                                        "wired.chat.reaction.emoji": "👍"]), "invalid_message")

        // What else is seen of the others.
        try gardener.ask("wired.chat.send_typing", ["wired.chat.id": chat, "wired.chat.typing": true])
        XCTAssertEqual(try worker.hear("wired.chat.typing").uint32(forField: "wired.user.id"), guest)
        try gardener.ask("wired.chat.send_typing", ["wired.chat.id": chat, "wired.chat.typing": false])
        _ = try worker.hear("wired.chat.typing") { $0.bool(forField: "wired.chat.typing") == false }
        try worker.ask("wired.chat.send_typing", ["wired.chat.id": UInt32(1), "wired.chat.typing": true])
        XCTAssertEqual(try gardener.hear("wired.chat.typing").uint32(forField: "wired.user.id"), there)
        try worker.ask("wired.chat.set_topic", ["wired.chat.id": UInt32(1), "wired.chat.topic.topic": "Wood"])
        let topic = try gardener.hear("wired.chat.topic") { $0.string(forField: "wired.chat.topic.topic") == "Wood" }
        XCTAssertEqual(topic.string(forField: "wired.federation.author"), "The Workshop")
        try gardener.ask("wired.user.set_nick", ["wired.user.nick": "Zoé"])
        let status = try worker.hear("wired.chat.user_status") { $0.uint32(forField: "wired.user.id") == guest }
        XCTAssertEqual(status.string(forField: "wired.user.nick"), "Zoé")
        XCTAssertEqual(status.string(forField: "wired.federation.author"), gardenName)
        try worker.ask("wired.user.set_nick", ["wired.user.nick": "Max"])
        XCTAssertEqual(try gardener.hear("wired.chat.user_status") { $0.uint32(forField: "wired.user.id") == there }.string(forField: "wired.user.nick"), "Max")

        // Those who come later see who is there, on both sides.
        let second = try signIn(), third = try workshop.signIn()
        defer { second.close(); third.close() }
        XCTAssertEqual(try second.join(chat).compactMap { $0.string(forField: "wired.user.nick") }, ["Zoé", "Inès", "Max"])
        XCTAssertEqual(second.lastTopic, "Wood")
        XCTAssertEqual(try third.join(1).compactMap { $0.string(forField: "wired.user.nick") }, ["Max", "Inès", "Zoé", "Inès"])
        try eventually("everybody knows") { App.federationController.people(inChat: chat).count == 2 }

        try gardener.ask("wired.chat.leave_chat", ["wired.chat.id": chat])
        XCTAssertEqual(try worker.hear("wired.chat.user_leave").uint32(forField: "wired.user.id"), guest)
        second.close()
        _ = try worker.hear("wired.chat.user_leave")
        // Nobody follows it any more: nothing is known of it, nor sent.
        try eventually("it is forgotten") { App.federationController.people(inChat: chat).isEmpty }
        XCTAssertNil(try say("Anyone?", worker, 1))
        Foundation.Thread.sleep(forTimeInterval: 0.3)
        gardener.forget()
        XCTAssertEqual(try gardener.join(chat).count, 3)
        XCTAssertFalse(gardener.heard.contains { $0.name == "wired.chat.say" })
    }

    /// The visitors all have the same account: they are not the same person.
    func testVisitorsAreKnownBySession() throws {
        let (_, chat) = try share()
        try worker.join(1)
        let first = try signIn("guest", ""), second = try signIn("guest", "")
        defer { first.close(); second.close() }
        for client in [first, second] { try client.join(chat) }
        let numbers = try (0..<2).map { _ in try XCTUnwrap(worker.hear("wired.chat.user_join").uint32(forField: "wired.user.id")) }
        XCTAssertNil(try say("I am a visitor", first, chat))
        XCTAssertEqual(try worker.hear("wired.chat.say").uint32(forField: "wired.user.id"), numbers[0])
        try worker.ask("wired.user.ban_user", ["wired.user.id": numbers[0], "wired.user.disconnect_message": ""])
        _ = try first.hear("wired.chat.user_kick")
        XCTAssertEqual(try first.refusal("wired.chat.join_chat", ["wired.chat.id": chat]), "permission_denied")
        XCTAssertNil(try say("I am another one", second, chat))
    }

    // MARK: - Who is who

    /// Every message that names somebody by number.
    func testPeopleOfOtherServersAreNotUsersOfThisOne() throws {
        let (_, chat) = try share()
        try worker.join(1)
        let there = try XCTUnwrap(gardener.join(chat).last?.uint32(forField: "wired.user.id"))
        let guest = try XCTUnwrap(worker.hear("wired.chat.user_join").uint32(forField: "wired.user.id"))
        let file: [String: Any] = ["wired.attachment.name": "a", "wired.attachment.media_type": "text/plain", "wired.attachment.size": UInt64(1),
                                   "wired.attachment.sha256": Data("a".utf8).sha256().toHexString()]
        for (client, number, server) in [(gardener!, there, "The Workshop"), (worker!, guest, gardenName)] {
            let id: [String: Any] = ["wired.user.id": number]
            let info = try XCTUnwrap(client.ask("wired.user.get_info", id).first)
            XCTAssertEqual(info.string(forField: "wired.user.nick"), "Inès")
            XCTAssertEqual(info.string(forField: "wired.federation.author"), server)
            for field in ["login", "ip", "host"] { XCTAssertEqual(info.string(forField: "wired.user." + field), "", field) }
            XCTAssertNil(info.string(forField: "wired.info.application.name"))
            XCTAssertEqual(try client.refusal("wired.message.send_message", id.merging(["wired.message.message": "Psst"]) { $1 }), "permission_denied")
            XCTAssertEqual(try client.refusal("wired.user.disconnect_user", id.merging(["wired.user.disconnect_message": ""]) { $1 }), "permission_denied")
            let own = try XCTUnwrap(client.ask("wired.chat.create_chat").first?.uint32(forField: "wired.chat.id"))
            try client.join(own)
            XCTAssertEqual(try client.refusal("wired.chat.invite_user", id.merging(["wired.chat.id": own]) { $1 }), "permission_denied")
            XCTAssertNotNil(try client.refusal("wired.chat.decline_invitation", id.merging(["wired.chat.id": own]) { $1 }))
            XCTAssertNotNil(try client.refusal("wired.chat.kick_user", id.merging(["wired.chat.id": own, "wired.user.disconnect_message": ""]) { $1 }))
            XCTAssertNotNil(try client.refusal("wired.attachment.create", file.merging(id) { $1 }))
            // They are in no list of the users of the server.
            XCTAssertFalse(try client.ask("wired.user.get_users").contains { $0.uint32(forField: "wired.user.id") == number })
        }
        // Only the server that has the chat decides what happens in it.
        let member: [String: Any] = ["wired.chat.id": chat, "wired.user.id": there]
        XCTAssertEqual(try gardener.refusal("wired.chat.kick_user", member.merging(["wired.user.disconnect_message": ""]) { $1 }), "permission_denied")
        XCTAssertEqual(try gardener.refusal("wired.user.ban_user", ["wired.user.id": there, "wired.user.disconnect_message": ""]), "permission_denied")
        XCTAssertEqual(try gardener.refusal("wired.chat.set_topic", ["wired.chat.id": chat, "wired.chat.topic.topic": "Mine"]), "permission_denied")
        XCTAssertEqual(try gardener.refusal("wired.chat.delete_public_chat", ["wired.chat.id": chat]), "permission_denied")
        XCTAssertEqual(try gardener.refusal("wired.chat.invite_user", member), "permission_denied")
        XCTAssertNotNil(try gardener.refusal("wired.attachment.create", file.merging(["wired.chat.id": chat]) { $1 }))
        // It is not shared further.
        XCTAssertEqual(try gardener.refusal("wired.federation.get_shares", ["wired.chat.id": chat]), "permission_denied")
        XCTAssertEqual(try gardener.refusal("wired.federation.set_shares", ["wired.chat.id": chat, "wired.federation.links": [String]()]), "permission_denied")
        XCTAssertNil(try say("Still here", gardener, chat))
        XCTAssertEqual(try worker.hear("wired.chat.say").uint32(forField: "wired.user.id"), guest)
    }

    func testReportingSomebodyOfAnotherServer() throws {
        let (_, chat) = try share()
        try worker.join(1)
        garden.ensurePrivilegedUser(username: "keeper", password: "secret")
        let there = try XCTUnwrap(gardener.join(chat).last?.uint32(forField: "wired.user.id"))
        try gardener.ask("wired.report.send", ["wired.user.nick": "Inès", "wired.user.id": there, "wired.chat.id": chat, "wired.report.reason": UInt32(1),
                                               "wired.report.quote": "Buy this"])
        let report = try XCTUnwrap(App.databaseController.dbQueue.read { db in
            try String.fetchOne(db, sql: "SELECT body FROM offline_messages WHERE recipient_login = 'keeper'")
        })
        XCTAssertTrue(report.contains("About: Inès, of linked server The Workshop\n"), report)
        XCTAssertTrue(report.contains("Where: chat “Public Chat · The Workshop”"), report)
    }

    // MARK: - Moderation

    func testTheOriginModerates() throws {
        let (link, chat) = try share()
        try worker.join(1)
        try gardener.join(chat)
        var guest = try XCTUnwrap(worker.hear("wired.chat.user_join").uint32(forField: "wired.user.id"))
        func moderation(_ fields: [String: Any] = [:]) -> [String: Any] {
            ["wired.user.id": guest, "wired.user.disconnect_message": "Enough"].merging(fields) { $1 }
        }
        try worker.ask("wired.chat.kick_user", moderation(["wired.chat.id": UInt32(1)]))
        XCTAssertEqual(try worker.hear("wired.chat.user_kick").uint32(forField: "wired.user.disconnected_id"), guest)
        let kick = try gardener.hear("wired.chat.user_kick")
        XCTAssertEqual(kick.uint32(forField: "wired.user.disconnected_id"), gardener.id)
        XCTAssertEqual(kick.string(forField: "wired.user.disconnect_message"), "Enough")
        XCTAssertEqual(try say("x", gardener, chat), "not_on_chat")
        XCTAssertEqual(try worker.refusal("wired.chat.kick_user", moderation(["wired.chat.id": UInt32(1)])), "user_not_found")

        // They may come back, until they are banned; whatever they call themselves then.
        try gardener.join(chat)
        guest = try XCTUnwrap(worker.hear("wired.chat.user_join").uint32(forField: "wired.user.id"))
        let end = Date().addingTimeInterval(3600)
        try worker.ask("wired.user.ban_user", moderation(["wired.banlist.expiration_date": end]))
        _ = try gardener.hear("wired.chat.user_kick")
        _ = try worker.hear("wired.chat.user_ban")
        try gardener.ask("wired.user.set_nick", ["wired.user.nick": "Somebody else"])
        XCTAssertEqual(try gardener.refusal("wired.chat.join_chat", ["wired.chat.id": chat]), "permission_denied")
        let again = try signIn()
        defer { again.close() }
        XCTAssertEqual(try again.refusal("wired.chat.join_chat", ["wired.chat.id": chat]), "permission_denied")
        garden.ensurePrivilegedUser(username: "other", password: "secret")
        let other = try signIn("other")
        defer { other.close() }
        try other.join(chat)

        // The ban is in the list, and is lifted from there.
        let ban = try XCTUnwrap(worker.ask("wired.banlist.get_bans").first)
        let name = "Inès · \(gardenName)"
        XCTAssertEqual(ban.string(forField: "wired.banlist.ip"), name)
        XCTAssertEqual(try XCTUnwrap(ban.date(forField: "wired.banlist.expiration_date")).timeIntervalSince(end), 0, accuracy: 1)
        XCTAssertEqual(try worker.refusal("wired.banlist.delete_ban", ["wired.banlist.ip": name + "x"]), "ban_not_found")
        try worker.ask("wired.banlist.delete_ban", ["wired.banlist.ip": name, "wired.banlist.expiration_date": try XCTUnwrap(ban.date(forField: "wired.banlist.expiration_date"))])
        XCTAssertEqual(try worker.ask("wired.banlist.get_bans").count, 0)
        try gardener.join(chat)

        // The writing of a whole server can be cut.
        try worker.share(chat: 1, with: [link], writable: false)
        XCTAssertEqual(try gardener.hear("wired.chat.public_chat_changed").bool(forField: "wired.chat.writable"), false)
        XCTAssertEqual(try say("x", gardener, chat), "permission_denied")
        XCTAssertNil(try say("Only me", worker, 1))
        _ = try gardener.hear("wired.chat.say")
    }

    // MARK: - Older clients

    func testOlderClientReadsAndDoesNotWrite() throws {
        let path = try olderSpecification("3.5", without: ["3.6"], in: garden.rootURL)
        let (_, chat) = try share()
        try worker.join(1)
        let older = try signIn(specPath: path)
        defer { older.close() }
        XCTAssertEqual(try older.chats().compactMap { $0.string(forField: "wired.chat.name") }, ["Public Chat", "Public Chat · The Workshop"])
        XCTAssertEqual(try older.join(chat).compactMap { $0.string(forField: "wired.user.nick") }, ["Inès", "Inès · The Workshop"])
        XCTAssertNil(try say("Hello", worker, 1))
        XCTAssertEqual(try older.hear("wired.chat.say").string(forField: "wired.chat.say"), "Hello")
        XCTAssertEqual(try say("x", older, chat), "permission_denied")
        XCTAssertNil(try older.refusal("wired.chat.send_typing", ["wired.chat.id": chat, "wired.chat.typing": true]))
        XCTAssertFalse(worker.heard.contains { $0.name == "wired.chat.typing" })
        try worker.ask("wired.chat.leave_chat", ["wired.chat.id": UInt32(1)])
        _ = try older.hear("wired.chat.user_leave")
        try worker.share(chat: 1, with: [])
        XCTAssertEqual(try older.hear("wired.chat.public_chat_deleted").uint32(forField: "wired.chat.id"), chat)
    }

    // MARK: - What ends

    func testCutAndReturn() throws {
        let (_, chat) = try share()
        try worker.join(1)
        try gardener.join(chat)
        gardener.forget()
        worker.close()
        workshop.stop()
        XCTAssertEqual(try gardener.hear("wired.chat.public_chat_changed").bool(forField: "wired.federation.available"), false)
        _ = try gardener.hear("wired.chat.user_leave")
        XCTAssertEqual(try say("x", gardener, chat), "link_unreachable")
        let late = try signIn()
        defer { late.close() }
        XCTAssertEqual(try late.chat(chat)?.bool(forField: "wired.federation.available"), false)
        XCTAssertEqual(try late.refusal("wired.chat.join_chat", ["wired.chat.id": chat]), "link_unreachable")

        // Those who were in it are in it again, without doing anything.
        try workshop.start()
        worker = try workshop.signIn()
        try worker.join(1)
        XCTAssertEqual(try gardener.hear("wired.chat.public_chat_changed").bool(forField: "wired.federation.available"), true)
        try eventually("they see each other") { App.federationController.people(inChat: chat).count == 1 }
        XCTAssertNil(try say("Back", gardener, chat))
        XCTAssertEqual(try worker.hear("wired.chat.say").string(forField: "wired.chat.say"), "Back")

        // A short cut is not seen.
        gardener.forget()
        worker.forget()
        App.federationController.currentLinks.forEach { $0.incoming?.close() }
        App.federationController.read { $0.links.values.compactMap(\.outgoing) }.forEach { $0.stop() }
        App.federationController.connect(try XCTUnwrap(App.federationController.currentLinks.first?.server.id))
        try eventually("the link is back") { try say("Again", gardener, chat) == nil }
        _ = try worker.hear("wired.chat.say")
        Foundation.Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(try gardener.chats().count, 2)
        XCTAssertEqual(try worker.chats().count, 1)
        for client in [gardener!, worker!] { XCTAssertFalse(client.heard.contains { ["wired.chat.user_leave", "wired.chat.user_join"].contains($0.name) }) }
    }

    /// Somebody who is in the chat loses what let them see it, then has it back.
    func testLosingTheRightToSeeAChat() throws {
        let (link, chat) = try share()
        try worker.addBoard("Tools")
        try worker.share("Tools", with: [link])
        let root = "Shared by The Workshop"
        try eventually("the board is there") { try gardener.boards().contains(root + "/Tools") }
        try gardener.ask("wired.account.create_group", ["wired.account.name": "singers"])
        try gardener.ask("wired.account.create_user", ["wired.account.name": "reader", "wired.account.password": "reader".sha256(),
                                                       "wired.account.group": "singers", "wired.account.board.read_boards": true])
        try gardener.ask("wired.board.set_board_info", TestClient.permissions(root, everyone: false, group: "singers"))
        let reader = try signIn("reader", "reader")
        defer { reader.close() }
        try reader.join(chat)
        XCTAssertEqual(App.federationController.read { $0.chat.remote[chat]?.members.count }, 1)
        try gardener.ask("wired.account.edit_user", ["wired.account.name": "reader", "wired.account.group": "",
                                                     "wired.account.board.read_boards": true])
        XCTAssertEqual(try reader.hear("wired.chat.public_chat_deleted").uint32(forField: "wired.chat.id"), chat)
        XCTAssertEqual(App.federationController.read { $0.chat.remote[chat]?.members.count ?? 0 }, 0)
        try gardener.ask("wired.account.edit_user", ["wired.account.name": "reader", "wired.account.group": "singers",
                                                     "wired.account.board.read_boards": true])
        XCTAssertEqual(try reader.hear("wired.chat.public_chat_created").uint32(forField: "wired.chat.id"), chat)
    }

    func testHidingUnlinkingAndDeleting() throws {
        let (link, chat) = try share()
        let created = try worker.refusal("wired.chat.create_public_chat", ["wired.chat.name": "Second"])
        XCTAssertNil(created)
        let second = try XCTUnwrap(worker.chats().last?.uint32(forField: "wired.chat.id"))
        try worker.share(chat: second, with: [link], writable: false)
        let there = try XCTUnwrap(gardener.hear("wired.chat.public_chat_created").uint32(forField: "wired.chat.id"))
        XCTAssertEqual(try gardener.chat(there)?.bool(forField: "wired.chat.writable"), false)
        try worker.join(1)
        try gardener.join(chat)
        _ = try worker.hear("wired.chat.user_join")

        // Hidden here, all that the other server shares goes; the other one is not told why.
        let own = try XCTUnwrap(gardener.links().first?.uuid(forField: "wired.federation.link"))
        try gardener.ask("wired.federation.show_link", ["wired.federation.link": own, "wired.federation.shown": false])
        for _ in 0..<2 { _ = try gardener.hear("wired.chat.public_chat_deleted") }
        XCTAssertEqual(try gardener.chats().count, 1)
        XCTAssertEqual(try gardener.refusal("wired.chat.join_chat", ["wired.chat.id": chat]), "chat_not_found")
        _ = try worker.hear("wired.chat.user_leave")
        try gardener.ask("wired.federation.show_link", ["wired.federation.link": own])
        XCTAssertEqual(try gardener.chats().count, 3)
        try gardener.join(chat)
        _ = try worker.hear("wired.chat.user_join")

        gardener.forget()
        try worker.ask("wired.chat.delete_public_chat", ["wired.chat.id": second])
        XCTAssertEqual(try gardener.hear("wired.chat.public_chat_deleted").uint32(forField: "wired.chat.id"), there)
        try worker.share(chat: 1, with: [])
        XCTAssertEqual(try gardener.hear("wired.chat.public_chat_deleted").uint32(forField: "wired.chat.id"), chat)
        _ = try worker.hear("wired.chat.user_leave")
        XCTAssertEqual(try say("x", gardener, chat), "chat_not_found")

        // The same chat has the same number when it is there again only if it is the same share.
        try worker.share(chat: 1, with: [link])
        let new = try XCTUnwrap(gardener.hear("wired.chat.public_chat_created").uint32(forField: "wired.chat.id"))
        try gardener.join(new)
        _ = try worker.hear("wired.chat.user_join")
        try worker.ask("wired.federation.unlink", ["wired.federation.link": link])
        XCTAssertEqual(try gardener.hear("wired.chat.public_chat_deleted").uint32(forField: "wired.chat.id"), new)
        _ = try worker.hear("wired.chat.user_leave")
        XCTAssertNil(try worker.chat(1)?.stringList(forField: "wired.federation.shared_with"))
        XCTAssertTrue(App.federationController.read { $0.chat.remote.isEmpty && $0.chat.people.people { _ in true }.isEmpty })
    }

    /// Clients remember chats by their number.
    func testNumberStaysAfterARestart() throws {
        let (_, chat) = try share()
        gardener.close()
        try garden.stop()
        garden = try IntegrationServerRuntime(existingRoot: garden.rootURL, port: garden.port)
        try garden.start()
        gardener = try signIn()
        try eventually("the chat is back") { try gardener.chat(chat) != nil }
    }

    // MARK: - Three servers

    /// The server that has the chat tells each of the others about all; the others pass nothing on.
    func testThreeServers() throws {
        let harbor = try ServerProcess(name: "Harbor")
        try harbor.start()
        defer { harbor.remove() }
        let sailor = try harbor.signIn()
        defer { sailor.close() }
        let ids = [try link(), try link(harbor, sailor)]
        try gardener.share(chat: 1, with: ids)
        let chats = try [worker!, sailor].map { try XCTUnwrap($0.hear("wired.chat.public_chat_created").uint32(forField: "wired.chat.id")) }
        try gardener.join(1)
        try worker.join(chats[0])
        XCTAssertEqual(try sailor.join(chats[1]).map { $0.string(forField: "wired.federation.author") }, [nil, gardenName, "The Workshop"])
        XCTAssertEqual(try worker.hear("wired.chat.user_join").string(forField: "wired.federation.author"), "Harbor")
        for client in [gardener!, worker!, sailor] { client.forget() }

        XCTAssertNil(try say("Ahoy", sailor, chats[1]))
        for client in [gardener!, worker!, sailor] {
            XCTAssertEqual(try client.hear("wired.chat.say").string(forField: "wired.chat.say"), "Ahoy")
        }
        Foundation.Thread.sleep(forTimeInterval: 0.5)
        for client in [gardener!, worker!, sailor] {
            _ = try client.chats()
            XCTAssertFalse(client.heard.contains { $0.name == "wired.chat.say" }, "said once")
        }
        sailor.close()
        for client in [gardener!, worker!] { _ = try client.hear("wired.chat.user_leave") }
    }
}

extension P7Message {
    var state: UInt32? { enumeration(forField: "wired.federation.state") }
}

extension TestClient {
    func share(chat: UInt32, with links: [String], writable: Bool? = nil) throws {
        var fields: [String: Any] = ["wired.chat.id": chat, "wired.federation.links": links]
        if let writable { fields["wired.federation.writable"] = writable }
        try ask("wired.federation.set_shares", fields)
    }

    func chatShares(_ chat: UInt32) throws -> P7Message? { try ask("wired.federation.get_shares", ["wired.chat.id": chat]).first }

    func chats() throws -> [P7Message] { try ask("wired.chat.get_chats") }

    func chat(_ id: UInt32) throws -> P7Message? { try chats().first { $0.uint32(forField: "wired.chat.id") == id } }

    /// - Returns: Who is there.
    @discardableResult
    func join(_ chat: UInt32) throws -> [P7Message] {
        let people = try ask("wired.chat.join_chat", ["wired.chat.id": chat])
        lastTopic = try hear("wired.chat.topic").string(forField: "wired.chat.topic.topic")
        return people
    }
}
