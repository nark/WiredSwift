import Foundation
import WiredSwift

/// The people of other servers in the chats, those of this server and those it shows from others, as the
/// users of this one see them.
extension FederationController {
    /// Somebody who is in a chat here, and connected to another server.
    func person(_ id: UInt32) -> RemotePerson? { read { $0.chat.people[id] } }

    /// Those of other servers, to complete the list of who is in a chat of this one.
    func people(inChat chat: UInt32) -> [RemotePerson] { read { $0.chat.people.people(in: chat) } }

    /// The users of this server who are in a chat, wherever it comes from.
    func forEachMember(ofChat chat: UInt32, _ body: (Client) -> Void) {
        if let remote = read({ $0.chat.remote[chat] }) {
            remote.members.forEach(body)
        } else {
            App?.chatsController?.chat(withID: chat)?.withClients(body)
        }
    }

    // MARK: - Announcements to clients

    /// `wired.chat.user_list`, `wired.chat.user_join` or `wired.chat.user_status`.
    func message(_ name: String, about person: RemotePerson, withIcon: Bool = true, for client: Client) -> P7Message {
        let message = P7Message(withName: name, spec: spec)
        message.addParameter(field: "wired.chat.id", value: person.chat)
        message.addParameter(field: "wired.user.id", value: person.id)
        message.addParameter(field: "wired.user.idle", value: person.card.isIdle)
        message.addParameter(field: "wired.user.status", value: person.card.status)
        if withIcon { message.addParameter(field: "wired.user.icon", value: person.icon) }
        message.addParameter(field: "wired.account.color", value: UInt32(0))
        Self.sign(message, nick: person.card.nick, of: person.server, for: client)
        return message
    }

    func announceArrival(of person: RemotePerson) {
        forEachMember(ofChat: person.chat) { _ = $0.send(self.message("wired.chat.user_join", about: person, for: $0)) }
    }

    func announceChange(of person: RemotePerson, withIcon: Bool) {
        forEachMember(ofChat: person.chat) { _ = $0.send(self.message("wired.chat.user_status", about: person, withIcon: withIcon, for: $0)) }
    }

    func announceDeparture(of id: UInt32, from chat: UInt32) {
        // They no longer write either.
        if App?.chatsController?.updateTypingState(chatID: chat, userID: id, isTyping: false) == true { showTyping(false, by: id, inChat: chat) }
        let message = P7Message(withName: "wired.chat.user_leave", spec: spec)
        message.addParameter(field: "wired.chat.id", value: chat)
        message.addParameter(field: "wired.user.id", value: id)
        forEachMember(ofChat: chat) { _ = $0.send(message) }
    }

    /// Shows to those who are in a chat that somebody writes, themselves excepted.
    func showTyping(_ isTyping: Bool, by id: UInt32, inChat chat: UInt32) {
        let message = P7Message(withName: "wired.chat.typing", spec: spec)
        message.addParameter(field: "wired.chat.id", value: chat)
        message.addParameter(field: "wired.user.id", value: id)
        message.addParameter(field: "wired.chat.typing", value: isTyping)
        forEachMember(ofChat: chat) { if $0.userID != id { _ = $0.send(message) } }
    }

    /// `wired.chat.user_kick` or, without `actor`, `wired.chat.user_ban`.
    func announceRemoval(of id: UInt32, from chat: UInt32, by actor: UInt32?, _ text: String) {
        let message = P7Message(withName: actor == nil ? "wired.chat.user_ban" : "wired.chat.user_kick", spec: spec)
        message.addParameter(field: "wired.chat.id", value: chat)
        if let actor { message.addParameter(field: "wired.user.id", value: actor) }
        message.addParameter(field: "wired.user.disconnected_id", value: id)
        message.addParameter(field: "wired.user.disconnect_message", value: text)
        forEachMember(ofChat: chat) { _ = $0.send(message) }
    }

    // MARK: - What the clients ask about somebody

    /// Answers `wired.user.get_info`: this server knows no more than the other users of the chat.
    /// - Returns: `false` when there is nobody with this number.
    func answersInfo(_ message: P7Message, from client: Client) -> Bool {
        guard let person = message.uint32(forField: "wired.user.id").flatMap(person) else { return false }
        guard sees(person, client) else {
            replyError("wired.error.user_not_found", to: client, message)
            return true
        }
        let info = P7Message(withName: "wired.user.info", spec: spec)
        info.addParameter(field: "wired.user.id", value: person.id)
        info.addParameter(field: "wired.user.status", value: person.card.status)
        info.addParameter(field: "wired.user.idle", value: person.card.isIdle)
        info.addParameter(field: "wired.user.icon", value: person.icon)
        // Clients of every version wait for these.
        for field in ["login", "ip", "host"] { info.addParameter(field: "wired.user." + field, value: "") }
        for field in ["login_time", "idle_time"] { info.addParameter(field: "wired.user." + field, value: person.arrivedAt) }
        Self.sign(info, nick: person.card.nick, of: person.server, for: client)
        reply(info, to: client, message)
        return true
    }

    /// Whether somebody is in a chat that this client may see.
    private func sees(_ person: RemotePerson, _ client: Client) -> Bool {
        guard read({ $0.chat.remote[person.chat] }) != nil else { return true }
        return client.user.map { canSee(person.chat, $0) } == true
    }

    // MARK: - The users of this server, towards the others

    /// A user changed their nick, their status or their icon, or became idle: the other servers whose people
    /// see them are told.
    func userChanged(_ client: Client, withIcon: Bool) {
        let id = client.userID, card = PersonCard(client)
        let chats = change { state -> [UInt32: RemoteChat]? in
            // Unknown to the other servers, or known as they are.
            guard let known = state.chat.cards[id], known != card || withIcon else { return nil }
            var pace = state.chat.changing[id] ?? LinkPace(perSecond: 0.5, burst: 20)
            defer { state.chat.changing[id] = pace }
            guard pace.accepts(1) else { return nil }
            state.chat.cards[id] = card
            let chats = state.chat.remote.filter { $0.value.member(id) != nil }
            for chat in chats.values {
                guard let link = Self.outgoing(chat.peer, state) else { continue }
                later {
                    link.tell(self.message("chat_user_changed", chat.share) { message in
                        message.addParameter(field: "wired.federation.person", value: id)
                        card.write(to: message, icon: withIcon ? client.icon ?? Data() : nil)
                    })
                }
            }
            return chats
        }
        guard let chats else { return }
        for (number, chat) in chats {
            let message = Self.message("wired.chat.user_status", about: client, inChat: number, withIcon: withIcon, spec)
            chat.members.forEach { _ = $0.send(message) }
        }
        for chat in App?.chatsController?.chats(containingUserID: id) ?? [] where !(chat is PrivateChat) {
            tellVisitors(ofChat: chat.chatID, "chat_user_changed") { message, _ in
                message.addParameter(field: "wired.federation.person", value: id)
                card.write(to: message, icon: withIcon ? client.icon ?? Data() : nil)
            }
        }
    }

    /// The session of a user is over.
    func userLeft(_ client: Client) {
        for chat in read({ state in state.chat.remote.filter { $0.value.member(client.userID) != nil || $0.value.joining[client.userID] != nil }.map(\.key) }) {
            leave(chat, client)
        }
        change { $0.chat.forget(client.userID) }
    }

    /// `wired.chat.user_list`, `wired.chat.user_join` or `wired.chat.user_status` for a user of this server.
    static func message(_ name: String, about user: Client, inChat chat: UInt32, withIcon: Bool = true, _ spec: P7Spec) -> P7Message {
        let message = P7Message(withName: name, spec: spec)
        message.addParameter(field: "wired.chat.id", value: chat)
        message.addParameter(field: "wired.user.id", value: user.userID)
        message.addParameter(field: "wired.user.idle", value: user.idle)
        message.addParameter(field: "wired.user.nick", value: user.nick)
        message.addParameter(field: "wired.user.status", value: user.status)
        if withIcon { message.addParameter(field: "wired.user.icon", value: user.icon) }
        message.addParameter(field: "wired.account.color", value: user.accountColor)
        return message
    }

    /// A message between servers about a shared chat.
    func message(_ name: String, _ share: String, _ fill: (P7Message) -> Void = { _ in }) -> P7Message {
        let message = P7Message(withName: "wired.federation." + name, spec: spec)
        message.addParameter(field: "wired.federation.chat", value: share)
        fill(message)
        return message
    }
}
