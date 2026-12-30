import Foundation
import WiredSwift

/// The public chats of this server that linked ones join. This server alone says who is there and what is
/// said: it tells each of the others once, and they tell their users.
extension FederationController {
    /// Reactions are known by who put them. For those of this server, only their nick is told.
    struct ChatReaction {
        let chat: UInt32
        let messageID: String
        let emoji: String
        let count: Int
        let nick: String
        let author: RemoteAuthor
        let added: Bool
    }

    // MARK: - Shares

    /// Numbers of the links a chat is shared with.
    func shares(ofChat chat: UInt32) -> [String] { currentLinks.filter { $0.chats[chat] != nil }.map(\.server.id) }

    /// Whether the users of the linked servers may write in a chat, or what to propose while it is shared
    /// with nobody.
    func isShareWritable(chat: UInt32) -> Bool {
        let shares = currentLinks.compactMap { $0.chats[chat] }
        return shares.isEmpty || shares.contains(where: \.isWritable)
    }

    /// Names of the linked servers a chat can be joined from. Those that are away count.
    func servers(readingChat chat: UInt32) -> [String] { currentLinks.filter { $0.chats[chat] != nil }.map(\.server.name).sorted() }

    /// Shares a chat with these links and no other. Call in `work`.
    /// - Returns: The links it was opened to, and those it was closed to.
    func setShares(ofChat chat: UInt32, with links: Set<String>, writable: Bool?) throws -> (opened: [LinkedServer], closed: [LinkedServer]) {
        let before = currentLinks.filter { $0.chats[chat] != nil }
        try store.setShares(ofChat: chat, with: links, writable: writable)
        try reloadChatShares()
        let after = currentLinks.filter { $0.chats[chat] != nil }
        let formerShares = before.reduce(into: [:]) { $0[$1.server.id] = $1.chats[chat] }
        let shares = after.reduce(into: [:]) { $0[$1.server.id] = $1.chats[chat] }
        guard shares != formerShares else { return ([], []) }

        let closed = before.map(\.server).filter { shares[$0.id] == nil }
        for server in closed { dismiss { $0.chat == chat && $0.key.peer == server.fingerprints.identity } }
        tell(.chats) { shares[$0.server.id] != formerShares[$0.server.id] }
        broadcastLinksChanged()
        announceReaders(ofChat: chat)
        return (after.map(\.server).filter { formerShares[$0.id] == nil }, closed)
    }

    private func reloadChatShares() throws {
        let chats = try store.chatShares()
        change { state in for id in state.links.keys { state.links[id]?.chats = chats[id] ?? [:] } }
    }

    func chatDeleted(_ chat: UInt32) {
        guard currentLinks.contains(where: { $0.chats[chat] != nil }) else { return }
        work.async {
            self.perform("remove the shares of a chat") { _ = try self.setShares(ofChat: chat, with: [], writable: nil) }
        }
    }

    /// Tells the users of this server which others read a chat, now that it is not the same any more.
    private func announceReaders(ofChat chat: UInt32) {
        guard let chat = App?.chatsController?.chat(withID: chat) else { return }
        let message = P7Message(withName: "wired.chat.public_chat_changed", spec: spec)
        message.addParameter(field: "wired.chat.id", value: chat.chatID)
        message.addParameter(field: "wired.chat.name", value: chat.name)
        message.addParameter(field: "wired.federation.shared_with", value: servers(readingChat: chat.chatID))
        for client in App?.clientsController?.broadcastRecipients() ?? [] where Self.knowsSharedChats(client) { _ = client.send(message) }
    }

    /// Whether a client shows which chats go to other servers.
    static func knowsSharedChats(_ client: Client) -> Bool { isRecent(client) && client.socket.peerKnows(fieldNamed: "wired.chat.writable") }

    /// `wired.federation.chats`.
    func chatsMessage(for id: String) -> P7Message {
        let shares = (link(id)?.chats ?? [:]).sorted { $0.key < $1.key }.compactMap { number, share in
            App?.chatsController?.chat(withID: number).map { (share: share, name: LinkLimits.line($0.name ?? "")) }
        }.prefix(LinkLimits.chats)
        let message = P7Message(withName: "wired.federation.chats", spec: spec)
        message.addParameter(field: "wired.federation.chat_ids", value: shares.map(\.share.id))
        // A list cannot hold an empty name.
        message.addParameter(field: "wired.federation.chat_names", value: shares.map { $0.name.isEmpty ? "Chat" : $0.name })
        let writable = shares.map(\.share).filter(\.isWritable).map(\.id)
        if !writable.isEmpty { message.addParameter(field: "wired.federation.writable_chats", value: writable) }
        return message
    }

    // MARK: - What happens here, for the linked servers

    /// Tells the linked servers whose people are in a chat.
    /// - Parameter peer: Fingerprint of one that is not told.
    func tellVisitors(ofChat chat: UInt32, except peer: String? = nil, _ name: String, _ fill: (P7Message, LinkedServer) -> Void) {
        let visitors = read { state in
            state.links.values.compactMap { link -> (session: IncomingLink, share: String)? in
                guard let share = link.chats[chat], let session = link.incoming, link.server.fingerprints.identity != peer,
                      state.chat.people.contains(where: { $0.session == session.id && $0.chat == chat }) else { return nil }
                return (session, share.id)
            }
        }
        for (session, share) in visitors {
            let message = self.message(name, share) { fill($0, session.server) }
            session.tell { [message] }
        }
    }

    func userEntered(_ client: Client, _ chat: Chat) {
        guard isShared(chat) else { return }
        let card = PersonCard(client)
        change { $0.chat.cards[client.userID] = card }
        tellVisitors(ofChat: chat.chatID, "chat_join") { message, _ in
            message.addParameter(field: "wired.federation.person", value: client.userID)
            card.write(to: message, icon: client.icon ?? Data())
        }
    }

    func userLeft(_ id: UInt32, _ chat: Chat) {
        guard isShared(chat) else { return }
        tellDeparture(of: id, from: chat.chatID)
    }

    private func tellDeparture(of id: UInt32, from chat: UInt32, except peer: String? = nil) {
        tellVisitors(ofChat: chat, except: peer, "chat_leave") { message, _ in message.addParameter(field: "wired.federation.person", value: id) }
    }

    /// - Parameter id: Number of who said it: a user of this server or not.
    func relay(_ text: String, isSay: Bool, messageID: String?, by id: UInt32, _ chat: Chat) {
        // What another server would refuse is not cut: half of it could say something else.
        guard isShared(chat), text.utf8.count <= LinkLimits.chatText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let person = self.person(id)
        tellVisitors(ofChat: chat.chatID, isSay ? "chat_say" : "chat_me") { message, server in
            if let person, person.key.peer == server.fingerprints.identity {
                message.addParameter(field: "wired.federation.own_person", value: person.key.number)
            } else {
                message.addParameter(field: "wired.federation.person", value: id)
            }
            message.addParameter(field: isSay ? "wired.chat.say" : "wired.chat.me", value: text)
            if let messageID { message.addParameter(field: "wired.chat.message.id", value: messageID) }
        }
    }

    func relayTyping(_ isTyping: Bool, by id: UInt32, _ chat: Chat) {
        guard isShared(chat) else { return }
        tellVisitors(ofChat: chat.chatID, except: person(id)?.key.peer, "chat_typing") { message, _ in
            message.addParameter(field: "wired.federation.person", value: id)
            message.addParameter(field: "wired.chat.typing", value: isTyping)
        }
    }

    func relayTopic(_ chat: Chat) {
        guard isShared(chat) else { return }
        tellVisitors(ofChat: chat.chatID, "chat_topic") { message, _ in Self.write(chat, to: message) }
    }

    private static func write(_ chat: Chat, to message: P7Message) {
        message.addParameter(field: "wired.user.nick", value: LinkLimits.line(chat.topicNick))
        message.addParameter(field: "wired.chat.topic.topic", value: LinkLimits.clip(chat.topic, LinkLimits.subject))
        message.addParameter(field: "wired.chat.topic.time", value: chat.topicTime)
    }

    func relay(_ reaction: ChatReaction) {
        tellVisitors(ofChat: reaction.chat, "chat_reaction") { message, server in
            message.addParameter(field: "wired.chat.message.id", value: reaction.messageID)
            message.addParameter(field: "wired.chat.reaction.emoji", value: reaction.emoji)
            message.addParameter(field: "wired.chat.reaction.count", value: UInt32(clamping: reaction.count))
            message.addParameter(field: "wired.federation.added", value: reaction.added)
            message.addParameter(field: "wired.user.nick", value: LinkLimits.line(reaction.nick))
            reaction.author.write(to: message, for: server.fingerprints.identity)
        }
    }

    private func isShared(_ chat: Chat) -> Bool {
        !(chat is PrivateChat) && read { state in state.links.contains { $0.value.chats[chat.chatID] != nil } }
    }

    // MARK: - What the people of a linked server do here

    /// The chat a message is about.
    private struct Place {
        let chat: UInt32
        let isWritable: Bool
        /// Who does something there. `nil` for somebody who is not in the chat.
        let person: RemotePerson?
    }

    private func place(_ message: P7Message, _ share: String, from link: IncomingLink) -> Place? {
        read { state in
            // A connection that another one replaced says nothing any more.
            guard let current = state.links[link.server.id], current.incoming === link, let (chat, share) = current.chats.first(where: { $0.value.id == share })
            else { return nil }
            let key = message.uint32(forField: "wired.federation.person").map {
                RemotePerson.Key(peer: link.server.fingerprints.identity, chat: chat, number: $0)
            }
            return Place(chat: chat, isWritable: share.isWritable, person: key.flatMap { state.chat.people[$0] }.flatMap { $0.session == link.id ? $0 : nil })
        }
    }

    /// Receives a message about a shared chat.
    /// - Returns: What to do once the other server was answered: tell everybody.
    func receiveChat(_ message: P7Message, from link: IncomingLink) -> Result<() -> Void, LinkRefusal> {
        guard let share = LinkLimits.uuid(message.uuid(forField: "wired.federation.chat")) else { return .failure(LinkRefusal("invalid_message")) }
        guard let place = place(message, share, from: link), let chat = App?.chatsController?.chat(withID: place.chat), !(chat is PrivateChat) else {
            return .failure(LinkRefusal("chat_not_found"))
        }
        if message.name == "wired.federation.chat_join" { return enter(message, chat, from: link) }
        guard let person = place.person else { return .failure(LinkRefusal("not_on_chat")) }
        switch message.name {
        case "wired.federation.chat_leave":
            change { $0.chat.people.remove(person.id) }
            return .success { self.tellGone(person) }
        case "wired.federation.chat_user_changed":
            return changed(person, message)
        default:
            return place.isWritable ? write(message, person, chat) : .failure(LinkRefusal("permission_denied"))
        }
    }

    private func write(_ message: P7Message, _ person: RemotePerson, _ chat: Chat) -> Result<() -> Void, LinkRefusal> {
        switch message.name {
        case "wired.federation.chat_say", "wired.federation.chat_me":
            let isSay = message.name == "wired.federation.chat_say"
            guard let text = message.string(forField: isSay ? "wired.chat.say" : "wired.chat.me"), text.utf8.count <= LinkLimits.chatText,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(LinkRefusal("invalid_message")) }
            return .success { App?.chatsController?.deliver(text, isSay: isSay, by: person.id, in: chat) }
        case "wired.federation.chat_typing":
            guard let isTyping = message.bool(forField: "wired.chat.typing") else { return .failure(LinkRefusal("invalid_message")) }
            return .success {
                let isNew = App?.chatsController?.updateTypingState(chatID: chat.chatID, userID: person.id, isTyping: isTyping) == true
                if isNew { App?.chatsController?.broadcastTyping(chatID: chat.chatID, userID: person.id, isTyping: isTyping) }
            }
        case "wired.federation.chat_reaction":
            return react(message, person, chat)
        default:
            return .failure(LinkRefusal("unrecognized_message"))
        }
    }

    private func enter(_ message: P7Message, _ chat: Chat, from link: IncomingLink) -> Result<() -> Void, LinkRefusal> {
        let peer = link.server.fingerprints.identity
        guard let number = message.uint32(forField: "wired.federation.person"), let card = PersonCard(from: message),
              let author = message.data(forField: "wired.federation.author_id"), (16...64).contains(author.count) else {
            return .failure(LinkRefusal("invalid_message"))
        }
        // When it cannot be known, nobody enters.
        guard (try? store.isBanned(author, of: peer)) == false else { return .failure(LinkRefusal("permission_denied")) }
        guard let id = App?.usersController?.nextUserID() else { return .failure(LinkRefusal("internal_error")) }
        let icon = LinkLimits.icon(message.data(forField: "wired.user.icon"))
        let key = RemotePerson.Key(peer: peer, chat: chat.chatID, number: number)

        let isFirst = !read { state in state.chat.people.contains { $0.session == link.id && $0.chat == chat.chatID } }
        let entry = change { state -> (former: RemotePerson?, person: RemotePerson)? in
            guard state.links[link.server.id]?.incoming === link, state.links[link.server.id]?.chats[chat.chatID] != nil else { return nil }
            let former = state.chat.people[key]
            guard former != nil || state.chat.people.count(of: peer) < LinkLimits.people else { return nil }
            // Back after a cut, they are still there. With the same number, somebody else is not them.
            var person = former?.author == author ? former : nil
            person?.card = card
            person?.icon = icon
            person?.session = link.id
            if let former, person == nil { state.chat.people.remove(former.id) }
            state.chat.people.put(person ?? RemotePerson(id: id, key: key, server: link.server.name, card: card, icon: icon, author: author,
                                                         session: link.id))
            return state.chat.people[key].map { (former, $0) }
        }
        guard let (former, person) = entry else { return .failure(LinkRefusal("link_busy")) }
        // Banned meanwhile: whoever did it may have looked for them just before they were there.
        guard (try? store.isBanned(author, of: peer)) == false else {
            if let former { takeOut(former, by: nil, "") }
            change { $0.chat.people.remove(person.id) }
            return .failure(LinkRefusal("permission_denied"))
        }
        if isFirst { link.tell { self.list(of: chat, for: link) } }
        return .success {
            if let former, former.id == person.id {
                if former.card != person.card || former.icon != person.icon { self.tellChange(of: person, withIcon: former.icon != person.icon) }
                return
            }
            if let former { self.tellGone(former) }
            self.announceArrival(of: person)
            // Taken out before it was said that they came.
            guard self.read({ $0.chat.people[person.id] != nil }) else { return self.announceDeparture(of: person.id, from: person.chat) }
            self.tellVisitors(ofChat: person.chat, except: peer, "chat_join") { message, _ in
                Self.write(person, to: message)
                message.addParameter(field: "wired.federation.author", value: LinkLimits.line(person.server))
            }
        }
    }

    private static func write(_ person: RemotePerson, to message: P7Message, withIcon: Bool = true) {
        message.addParameter(field: "wired.federation.person", value: person.id)
        person.card.write(to: message, icon: withIcon ? person.icon : nil)
    }

    /// Who is in a chat, for a server that begins to follow it. Read when its turn to be sent comes: what
    /// happens later is told after.
    private func list(of chat: Chat, for link: IncomingLink) -> [P7Message] {
        guard let share = self.link(link.server.id)?.chats[chat.chatID]?.id else { return [] }
        var messages: [P7Message] = [], iconsLeft = LinkLimits.icons / 2
        func add(_ id: UInt32, _ card: PersonCard, _ icon: Data, of server: String?) {
            let icon = LinkLimits.icon(icon).count <= iconsLeft ? LinkLimits.icon(icon) : Data()
            iconsLeft -= icon.count
            messages.append(message("chat_users", share) { message in
                message.addParameter(field: "wired.federation.person", value: id)
                card.write(to: message, icon: icon)
                if let server { message.addParameter(field: "wired.federation.author", value: LinkLimits.line(server)) }
            })
        }
        chat.withClients { client in
            let card = PersonCard(client)
            self.change { $0.chat.cards[client.userID] = card }
            add(client.userID, card, client.icon ?? Data(), of: nil)
        }
        for person in people(inChat: chat.chatID) where person.key.peer != link.server.fingerprints.identity {
            add(person.id, person.card, person.icon, of: person.server)
        }
        return Array(messages.prefix(LinkLimits.people)) + [message("chat_users.done", share), message("chat_topic", share) { Self.write(chat, to: $0) }]
    }

    private func changed(_ person: RemotePerson, _ message: P7Message) -> Result<() -> Void, LinkRefusal> {
        guard let card = PersonCard(from: message) else { return .failure(LinkRefusal("invalid_message")) }
        let icon = message.data(forField: "wired.user.icon").map { LinkLimits.icon($0) }
        var person = person
        person.card = card
        if let icon { person.icon = icon }
        let current = change { state -> RemotePerson? in
            guard state.chat.people[person.id] != nil else { return nil }
            state.chat.people.put(person)
            return state.chat.people[person.id]
        }
        return .success { if let current { self.tellChange(of: current, withIcon: icon != nil) } }
    }

    private func tellChange(of person: RemotePerson, withIcon: Bool) {
        announceChange(of: person, withIcon: withIcon)
        tellVisitors(ofChat: person.chat, except: person.key.peer, "chat_user_changed") { message, _ in
            Self.write(person, to: message, withIcon: withIcon)
        }
    }

    private func react(_ message: P7Message, _ person: RemotePerson, _ chat: Chat) -> Result<() -> Void, LinkRefusal> {
        guard let messageID = message.string(forField: "wired.chat.message.id"), let emoji = message.string(forField: "wired.chat.reaction.emoji"),
              !emoji.isEmpty, LinkLimits.line(emoji, 64) == emoji, let added = message.bool(forField: "wired.federation.added"),
              let author = person.author, let store = App?.chatsController?.reactionsStore(for: chat) else { return .failure(LinkRefusal("invalid_message")) }
        let login = RemoteLogin(server: person.key.peer, author: author).login
        // Whoever comes back under another account may react again: the number is that of their server.
        guard !added || store.count(ofLoginsWithPrefix: RemoteLogin.prefix(person.key.peer)) < LinkLimits.chatReactions else {
            return .failure(LinkRefusal("link_busy"))
        }
        // Several nicks are told in one text: the server is in it.
        let nick = Self.fullNick(person.card.nick, of: person.server).replacingOccurrences(of: "|", with: "-")
        guard let result = added ? store.add(messageID: messageID, emoji: emoji, login: login, nick: nick)
                : store.remove(messageID: messageID, emoji: emoji, login: login) else { return .failure(LinkRefusal("invalid_message")) }
        let remoteAuthor = RemoteAuthor(server: person.server, login: login)
        return .success {
            App?.serverController?.broadcastChatReaction(result, emoji, on: messageID, in: chat, nick: person.card.nick, author: remoteAuthor)
        }
    }

    // MARK: - Those who go

    private func tellGone(_ person: RemotePerson) {
        announceDeparture(of: person.id, from: person.chat)
        tellDeparture(of: person.id, from: person.chat, except: person.key.peer)
    }

    func dismiss(where isConcerned: (RemotePerson) -> Bool) {
        change { $0.chat.people.remove(where: isConcerned) }.forEach(tellGone)
    }

    /// The connection with a linked server ended. A short cut is not shown: its people leave when they have
    /// not come back after a while.
    func visitorsAreAway(of link: IncomingLink) {
        work.asyncAfter(deadline: .now() + FederationTiming.current.grace) { self.dismiss { $0.session == link.id } }
    }

    /// Everything about chats ends with a link.
    func chatsClosed(of link: Link) {
        let peer = link.server.fingerprints.identity
        dismiss { $0.key.peer == peer && $0.author != nil }
        change { state in
            for chat in state.chat.remote.filter({ $0.value.peer == peer }).keys { state.chat.remove(chat) }
        }
        announceChats(of: peer)
        link.chats.keys.sorted().forEach(announceReaders)
    }

    // MARK: - Moderation

    /// Whether somebody is in a chat of this server, which alone decides who may be there.
    private func visitor(_ message: P7Message) -> RemotePerson? {
        message.uint32(forField: "wired.user.id").flatMap(person).flatMap { $0.author == nil ? nil : $0 }
    }

    /// Answers `wired.chat.kick_user` when it is about somebody of another server.
    func kicks(_ message: P7Message, from client: Client) -> Bool {
        guard message.uint32(forField: "wired.user.id").flatMap(person) != nil else { return false }
        guard let person = visitor(message), client.user?.hasPrivilege(name: "wired.account.chat.kick_users") == true else {
            replyError("wired.error.permission_denied", to: client, message)
            return true
        }
        guard message.uint32(forField: "wired.chat.id") == person.chat, let chat = App?.chatsController?.chat(withID: person.chat),
              chat.client(withID: client.userID) != nil else {
            replyError("wired.error.not_on_chat", to: client, message)
            return true
        }
        takeOut(person, by: client.userID, message.string(forField: "wired.user.disconnect_message") ?? "")
        reply(P7Message(withName: "wired.okay", spec: spec), to: client, message)
        return true
    }

    /// Answers `wired.user.ban_user` when it is about somebody of another server: they may not come back in
    /// the shared chats. Only what stands for their account tells who they are.
    func bans(_ message: P7Message, from client: Client) -> Bool {
        guard message.uint32(forField: "wired.user.id").flatMap(person) != nil else { return false }
        guard let person = visitor(message), let author = person.author, client.user?.hasPrivilege(name: "wired.account.user.ban_users") == true else {
            replyError("wired.error.permission_denied", to: client, message)
            return true
        }
        let end = message.date(forField: "wired.banlist.expiration_date")
        guard end.map({ $0 > Date() }) != false else {
            replyError("wired.error.invalid_message", to: client, message)
            return true
        }
        let name = Self.fullNick(person.card.nick, of: person.server)
        do {
            try store.ban(author, of: person.key.peer, name: name, until: end)
        } catch {
            Logger.error("Cannot ban somebody of a linked server: \(error)")
            replyError("wired.error.internal_error", to: client, message)
            return true
        }
        let everywhere = read { state in state.chat.people.people { $0.key.peer == person.key.peer && $0.author == author } }
        for person in everywhere { takeOut(person, by: nil, message.string(forField: "wired.user.disconnect_message") ?? "") }
        reply(P7Message(withName: "wired.okay", spec: spec), to: client, message)
        App?.serverController?.recordEvent(.userBannedUser, client: client, parameters: [name])
        return true
    }

    private func takeOut(_ person: RemotePerson, by actor: UInt32?, _ text: String) {
        let link = change { state -> Link? in
            guard state.chat.people[person.id] != nil else { return nil }
            state.chat.people.remove(person.id)
            return state.links.values.first { $0.incoming?.id == person.session }
        }
        announceRemoval(of: person.id, from: person.chat, by: actor, text)
        if App?.chatsController?.updateTypingState(chatID: person.chat, userID: person.id, isTyping: false) == true {
            showTyping(false, by: person.id, inChat: person.chat)
        }
        tellDeparture(of: person.id, from: person.chat, except: person.key.peer)
        guard let link, let share = link.chats[person.chat]?.id else { return }
        let message = Self.kick(person.key.number, by: actor, text, share, spec)
        link.incoming?.tell { [message] }
    }

    /// `wired.federation.chat_kick`.
    static func kick(_ number: UInt32, by actor: UInt32? = nil, _ text: String = "", _ share: String, _ spec: P7Spec) -> P7Message {
        let message = P7Message(withName: "wired.federation.chat_kick", spec: spec)
        message.addParameter(field: "wired.federation.chat", value: share)
        message.addParameter(field: "wired.federation.own_person", value: number)
        if let actor { message.addParameter(field: "wired.federation.person", value: actor) }
        message.addParameter(field: "wired.user.disconnect_message", value: LinkLimits.clip(text, LinkLimits.subject))
        return message
    }
}
