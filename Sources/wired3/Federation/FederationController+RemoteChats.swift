import Foundation
import WiredSwift

/// The public chats of linked servers, for the users of this one. The server that has a chat decides who
/// enters and what is said; it says each thing once, and this server tells its users.
extension FederationController {
    static func outgoing(_ peer: String, _ state: State) -> OutgoingLink? {
        state.links.values.first { $0.server.fingerprints.identity == peer && $0.server.status == .active }?.outgoing
    }

    // MARK: - What a linked server says

    /// All the chats a linked server shares, at each connection and each change.
    /// - Returns: How many messages each client was sent.
    func received(_ offered: OfferedChats, from server: LinkedServer, isNewSession: Bool) -> Int {
        let peer = server.fingerprints.identity
        return work.sync {
            guard link(server.id)?.server.status == .active else { return 0 }
            let own = App?.chatsController?.chatIDs ?? []
            let isChanged = change { state -> Bool in
                let known = state.chat.remote.filter { $0.value.peer == peer }
                for (number, chat) in known where !offered.entries.contains(where: { $0.share == chat.share }) { state.chat.remove(number) }
                for entry in offered.entries {
                    let number = state.chat.number(peer: peer, share: entry.share)
                        ?? RemoteChat.number(peer: peer, share: entry.share) { state.chat.remote[$0] != nil || own.contains($0) }
                    var chat = state.chat.remote[number] ?? RemoteChat(peer: peer, share: entry.share, name: entry.name, isWritable: entry.isWritable)
                    (chat.name, chat.isWritable) = (entry.name, entry.isWritable)
                    // A list that a cut left without its end.
                    if isNewSession { chat.listed = nil }
                    state.chat.remote[number] = chat
                }
                return Set(known.values.map(\.name)) != Set(offered.entries.map(\.name))
            }
            let told = announceChats(of: peer)
            if isNewSession { comeBack(to: peer) }
            if isChanged { broadcastLinksChanged() }
            return told + (isChanged ? 1 : 0)
        }
    }

    /// After a cut, the other server is told again who is in its chats.
    private func comeBack(to peer: String) {
        change { state in
            guard let link = Self.outgoing(peer, state) else { return }
            for (number, chat) in state.chat.remote where chat.peer == peer {
                for client in chat.members {
                    let card = PersonCard(client)
                    state.chat.cards[client.userID] = card
                    later { link.tell(self.entry(of: client, card, number, chat, link.seal)) }
                }
            }
        }
    }

    private func entry(of client: Client, _ card: PersonCard, _ number: UInt32, _ chat: RemoteChat, _ seal: AuthorSeal?) -> P7Message {
        message("chat_join", chat.share) { message in
            message.addParameter(field: "wired.federation.person", value: client.userID)
            card.write(to: message, icon: client.icon ?? Data())
            if let id = Self.author(client, seal) { message.addParameter(field: "wired.federation.author_id", value: id) }
        }
    }

    /// What stands for a user towards the other server: their account or, when several people share it, their
    /// session.
    private static func author(_ client: Client, _ seal: AuthorSeal?) -> Data? {
        if let user = client.user, let number = user.id, BoardOwnership.hasRights(user.username ?? "") { return seal?.id(of: number) }
        return seal?.visitor(client.userID)
    }

    /// Something happened in a chat of a linked server.
    /// - Returns: How many messages those who are in it were sent.
    func receivedChat(_ message: P7Message, from server: LinkedServer, seal: AuthorSeal?) -> Int {
        let peer = server.fingerprints.identity
        guard let share = LinkLimits.uuid(message.uuid(forField: "wired.federation.chat")),
              let number = read({ $0.chat.number(peer: peer, share: share) }) else { return 0 }
        let key = message.uint32(forField: "wired.federation.person").map { RemotePerson.Key(peer: peer, chat: number, number: $0) }
        switch message.name {
        case "wired.federation.chat_join", "wired.federation.chat_users":
            return key.map { appeared($0, message, server, isListed: message.name == "wired.federation.chat_users") } == true ? 1 : 0
        case "wired.federation.chat_users.done":
            return listed(number)
        case "wired.federation.chat_leave":
            let gone = change { state -> RemotePerson? in
                guard let person = key.flatMap({ state.chat.people[$0] }) else { return nil }
                state.chat.remote[number]?.listed?.remove(person.id)
                return state.chat.people.remove(person.id)
            }
            if let gone { announceDeparture(of: gone.id, from: number) }
        case "wired.federation.chat_user_changed":
            if let key { changed(key, message) }
        case "wired.federation.chat_say", "wired.federation.chat_me":
            receivedSaying(message, number, key)
        case "wired.federation.chat_typing":
            guard let person = key.flatMap({ key in read { $0.chat.people[key] } }), let isTyping = message.bool(forField: "wired.chat.typing"),
                  App?.chatsController?.updateTypingState(chatID: number, userID: person.id, isTyping: isTyping) == true else { return 0 }
            showTyping(isTyping, by: person.id, inChat: number)
        case "wired.federation.chat_topic":
            receivedTopic(message, number, server)
        case "wired.federation.chat_reaction":
            receivedReaction(message, number, server, seal)
        case "wired.federation.chat_kick":
            receivedKick(message, number, key)
        default:
            return 0
        }
        return isSeen(number) ? 1 : 0
    }

    /// The list of who is in a chat is complete: the others left during a cut.
    private func listed(_ number: UInt32) -> Int {
        let gone = change { state -> [RemotePerson] in
            guard let listed = state.chat.remote[number]?.listed else { return [] }
            state.chat.remote[number]?.listed = nil
            return state.chat.people.remove { $0.chat == number && !listed.contains($0.id) }
        }
        gone.forEach { announceDeparture(of: $0.id, from: number) }
        return gone.count
    }

    private func changed(_ key: RemotePerson.Key, _ message: P7Message) {
        guard let card = PersonCard(from: message) else { return }
        let icon = message.data(forField: "wired.user.icon").map { LinkLimits.icon($0) }
        let person = change { state -> RemotePerson? in
            guard var person = state.chat.people[key] else { return nil }
            person.card = card
            if let icon { person.icon = icon }
            state.chat.people.put(person)
            return state.chat.people[key]
        }
        if let person { announceChange(of: person, withIcon: icon != nil) }
    }

    private func receivedTopic(_ message: P7Message, _ number: UInt32, _ server: LinkedServer) {
        let topic = RemoteChat.Topic(text: LinkLimits.clip(message.string(forField: "wired.chat.topic.topic") ?? "", LinkLimits.subject),
                                     nick: LinkLimits.line(message.string(forField: "wired.user.nick") ?? ""),
                                     date: LinkLimits.date(message.date(forField: "wired.chat.topic.time")) ?? Date())
        let isNew = change { state -> Bool in
            defer { state.chat.remote[number]?.topic = topic }
            return state.chat.remote[number]?.topic != topic
        }
        if isNew { forEachMember(ofChat: number) { _ = $0.send(self.topicMessage(topic, number, of: server.name, for: $0)) } }
    }

    /// - Returns: Whether those who are in the chat were told.
    private func appeared(_ key: RemotePerson.Key, _ message: P7Message, _ server: LinkedServer, isListed: Bool) -> Bool {
        guard let card = PersonCard(from: message), let id = App?.usersController?.nextUserID() else { return false }
        let icon = LinkLimits.icon(message.data(forField: "wired.user.icon"))
        let origin = originName(message.string(forField: "wired.federation.author")) ?? server.name
        let (former, current) = change { state -> (RemotePerson?, RemotePerson?) in
            // Nobody is there to see them.
            guard let chat = state.chat.remote[key.chat], !chat.isDeserted else { return (nil, nil) }
            let former = state.chat.people[key]
            guard former != nil || state.chat.people.count(of: key.peer) < LinkLimits.people else { return (nil, nil) }
            var person = former ?? RemotePerson(id: id, key: key, server: origin, card: card, icon: icon,
                                                session: UUID())
            (person.card, person.icon) = (card, icon)
            state.chat.people.put(person)
            if isListed { state.chat.remote[key.chat]?.listed = (chat.listed ?? []).union([person.id]) }
            return (former, state.chat.people[key])
        }
        guard let current else { return false }
        if let former {
            guard former.card != current.card || former.icon != current.icon else { return false }
            announceChange(of: current, withIcon: former.icon != current.icon)
        } else {
            announceArrival(of: current)
        }
        return isSeen(key.chat)
    }

    /// Whether somebody is in a chat, and not only about to enter.
    private func isSeen(_ chat: UInt32) -> Bool {
        read { $0.chat.remote[chat]?.members.isEmpty } == false
    }

    private func receivedSaying(_ message: P7Message, _ number: UInt32, _ key: RemotePerson.Key?) {
        let field = message.name == "wired.federation.chat_say" ? "wired.chat.say" : "wired.chat.me"
        guard let text = message.string(forField: field), text.utf8.count <= LinkLimits.chatText else { return }
        let messageID = message.string(forField: "wired.chat.message.id").flatMap(UUID.init(uuidString:))?.uuidString
        let own = message.uint32(forField: "wired.federation.own_person")
        let deed = RemoteChat.deed(field, text)
        let author = change { state -> UInt32? in
            // The other server does not make a user of this one say what they did not.
            guard let author = own.map({ state.chat.remote[number]?.take(deed, by: $0) == true ? $0 : nil }) ?? key.flatMap({ state.chat.people[$0]?.id }),
                  own == nil || state.chat.remote[number]?.member(author) != nil else { return nil }
            if let messageID { state.chat.remote[number]?.reactions.register(messageID) }
            return author
        }
        guard let author else { return }
        let said = P7Message(withName: field, spec: spec)
        said.addParameter(field: "wired.chat.id", value: number)
        said.addParameter(field: "wired.user.id", value: author)
        said.addParameter(field: field, value: text)
        if let messageID { said.addParameter(field: "wired.chat.message.id", value: messageID) }
        forEachMember(ofChat: number) { _ = $0.send(said) }
    }

    private func receivedReaction(_ message: P7Message, _ number: UInt32, _ server: LinkedServer, _ seal: AuthorSeal?) {
        guard let messageID = message.string(forField: "wired.chat.message.id").flatMap(UUID.init(uuidString:))?.uuidString,
              let emoji = message.string(forField: "wired.chat.reaction.emoji"), !emoji.isEmpty, LinkLimits.line(emoji, 64) == emoji,
              let count = message.uint32(forField: "wired.chat.reaction.count"), let added = message.bool(forField: "wired.federation.added") else { return }
        let origin = originName(message.string(forField: "wired.federation.author")) ?? server.name
        // Nobody passes for a user of this server but them, for what they did: then it is told with their nick.
        let author = message.data(forField: "wired.federation.author_id")
        let candidates = author == nil ? [] : read { $0.chat.remote[number]?.members ?? [] }.filter { Self.author($0, seal) == author }.map(\.userID)
        let deed = RemoteChat.deed(added ? "+" : "-", messageID, emoji)
        let own = change { state -> PersonCard? in
            candidates.first { state.chat.remote[number]?.take(deed, by: $0) == true }.flatMap { state.chat.cards[$0] }
        }
        let nick = LinkLimits.line(message.string(forField: "wired.user.nick") ?? "")
        let shown = (own?.nick ?? Self.fullNick(nick, of: origin)).replacingOccurrences(of: "|", with: "-")
        let isNoted = change { state in
            state.chat.remote[number]?.reactions.note(emoji, on: messageID, added: added, count: count, nick: shown, own: own == nil ? nil : author) ?? false
        }
        guard isNoted else { return }
        let name = added ? "wired.chat.reaction_added" : "wired.chat.reaction_removed"
        let reaction = P7Message(withName: name, spec: spec)
        reaction.addParameter(field: "wired.chat.id", value: number)
        reaction.addParameter(field: "wired.chat.message.id", value: messageID)
        reaction.addParameter(field: "wired.chat.reaction.emoji", value: emoji)
        reaction.addParameter(field: "wired.chat.reaction.count", value: count)
        if added { reaction.addParameter(field: "wired.chat.reaction.nick", value: shown) }
        forEachMember(ofChat: number) { if $0.socket.peerKnows(messageNamed: name) { _ = $0.send(reaction) } }
    }

    private func receivedKick(_ message: P7Message, _ number: UInt32, _ key: RemotePerson.Key?) {
        guard let id = message.uint32(forField: "wired.federation.own_person"), read({ $0.chat.remote[number]?.member(id) }) != nil else { return }
        // Clients wait for somebody who decided it: when nobody is named, they leave as if they had.
        let actor = key.flatMap { key in read { $0.chat.people[key]?.id } } ?? id
        announceRemoval(of: id, from: number, by: actor, LinkLimits.clip(message.string(forField: "wired.user.disconnect_message") ?? "", LinkLimits.subject))
        change { state in
            state.chat.remote[number]?.members.removeAll { $0.userID == id }
            state.chat.remote[number]?.pending[id] = nil
            Self.emptyIfDeserted(number, &state)
        }
        if App?.chatsController?.updateTypingState(chatID: number, userID: id, isTyping: false) == true { showTyping(false, by: id, inChat: number) }
    }

    private static func emptyIfDeserted(_ chat: UInt32, _ state: inout State) {
        guard state.chat.remote[chat]?.isDeserted == true else { return }
        // The other server says nothing of it any more: what is known would soon be wrong.
        state.chat.remote[chat]?.empty()
        _ = state.chat.people.remove { $0.chat == chat }
    }

    // MARK: - The list of the chats

    private func offer(of peer: String) -> ChatOffer? {
        read { state in
            guard let link = state.links.values.first(where: { $0.server.fingerprints.identity == peer }), link.server.status == .active, link.server.shown
            else { return nil }
            let chats = state.chat.remote.filter { $0.value.peer == peer }.mapValues { ChatOffer.Entry(name: $0.name, isWritable: $0.isWritable) }
            guard !chats.isEmpty else { return nil }
            return ChatOffer(origin: link.server.name, readers: link.server.branch, isAvailable: link.isAvailable, chats: chats)
        }
    }

    /// What a user sees of the chats of a linked server.
    private func canSee(_ offer: ChatOffer, _ user: User) -> Bool { offer.readers.canRead(user) }

    func canSee(_ chat: UInt32, _ user: User) -> Bool {
        guard let peer = read({ $0.chat.remote[chat]?.peer }), let offer = offer(of: peer) else { return false }
        return canSee(offer, user)
    }

    /// Completes the answer to `wired.chat.get_chats`.
    func sendChats(to client: Client, answering request: P7Message) {
        guard let user = client.user else { return }
        let offers = read { Set($0.chat.remote.values.map(\.peer)) }.compactMap(offer).sorted { $0.origin < $1.origin }
        for offer in offers where canSee(offer, user) {
            for (number, chat) in offer.chats.sorted(by: { ($0.value.name, $0.key) < ($1.value.name, $1.key) }) {
                reply(chatMessage("wired.chat.chat_list", number, chat, offer, for: client), to: client, request)
            }
        }
    }

    private func chatMessage(_ name: String, _ number: UInt32, _ chat: ChatOffer.Entry, _ offer: ChatOffer, for client: Client) -> P7Message {
        let message = P7Message(withName: name, spec: spec)
        message.addParameter(field: "wired.chat.id", value: number)
        guard Self.knowsSharedChats(client) else {
            message.addParameter(field: "wired.chat.name", value: Self.fullNick(chat.name, of: offer.origin))
            return message
        }
        message.addParameter(field: "wired.chat.name", value: chat.name)
        message.addParameter(field: "wired.federation.origin", value: offer.origin)
        message.addParameter(field: "wired.federation.available", value: offer.isAvailable)
        message.addParameter(field: "wired.chat.writable", value: chat.isWritable)
        return message
    }

    /// Tells the users what changed in the chats of a linked server since the last time. Call in `work`.
    /// - Returns: How many messages each client was sent at most.
    @discardableResult
    func announceChats(of peer: String) -> Int {
        let after = offer(of: peer)
        let before = change { state -> ChatOffer? in
            defer { state.chat.offers[peer] = after }
            return state.chat.offers[peer]
        }
        guard before != after else { return 0 }
        // Those who may not see a chat any more are not in it either.
        for (number, members) in read({ state in state.chat.remote.filter { $0.value.peer == peer }.mapValues { $0.members + Array($0.joining.values) } }) {
            for client in members where after == nil || client.user.map({ canSee(number, $0) }) != true { leave(number, client) }
        }
        for client in App?.clientsController?.broadcastRecipients() ?? [] {
            guard let user = client.user else { continue }
            let old = before.map { canSee($0, user) ? $0.chats : [:] } ?? [:], new = after.map { canSee($0, user) ? $0.chats : [:] } ?? [:]
            for number in old.keys.sorted() where new[number] == nil {
                let message = P7Message(withName: "wired.chat.public_chat_deleted", spec: spec)
                message.addParameter(field: "wired.chat.id", value: number)
                _ = client.send(message)
            }
            guard let after else { continue }
            for (number, chat) in new.sorted(by: { $0.key < $1.key }) {
                if old[number] == nil {
                    _ = client.send(chatMessage("wired.chat.public_chat_created", number, chat, after, for: client))
                } else if Self.knowsSharedChats(client), old[number] != chat || before?.isAvailable != after.isAvailable || before?.origin != after.origin {
                    _ = client.send(chatMessage("wired.chat.public_chat_changed", number, chat, after, for: client))
                }
            }
        }
        let old = before?.chats ?? [:], new = after?.chats ?? [:]
        guard before?.isAvailable == after?.isAvailable, before?.origin == after?.origin else { return Set(old.keys).union(new.keys).count }
        return Set(old.keys).union(new.keys).filter { old[$0] != new[$0] }.count
    }

    /// A user has other groups, or another account of the same name: the chats they may not see any more go, and
    /// those they may see now come.
    func userChanged(_ client: Client, from former: User, to user: User) {
        guard !currentLinks.isEmpty else { return }
        work.async {
            for offer in self.read({ Array($0.chat.offers.values) }) {
                let could = self.canSee(offer, former), can = self.canSee(offer, user)
                guard could != can else { continue }
                for (number, chat) in offer.chats.sorted(by: { $0.key < $1.key }) {
                    if can {
                        _ = client.send(self.chatMessage("wired.chat.public_chat_created", number, chat, offer, for: client))
                    } else {
                        self.leave(number, client)
                        let message = P7Message(withName: "wired.chat.public_chat_deleted", spec: self.spec)
                        message.addParameter(field: "wired.chat.id", value: number)
                        _ = client.send(message)
                    }
                }
            }
        }
    }

    /// A linked server is away, or back. Its people are not there meanwhile; the users of this one stay.
    /// Call in `work`.
    func availabilityChanged(_ isAvailable: Bool, of peer: String) {
        if !isAvailable {
            let gone = change { state in state.chat.people.remove { person in person.key.peer == peer && state.chat.remote[person.chat] != nil } }
            gone.forEach { announceDeparture(of: $0.id, from: $0.chat) }
        }
        announceChats(of: peer)
    }

    // MARK: - What the users do there

    /// Answers a message about a chat of another server.
    /// - Returns: `false` when it is about those of this one.
    func answersChat(_ message: P7Message, from client: Client) -> Bool {
        guard let number = message.uint32(forField: "wired.chat.id"), let user = client.user, let chat = read({ $0.chat.remote[number] }) else { return false }
        guard canSee(number, user) else {
            replyError("wired.error.chat_not_found", to: client, message)
            return true
        }
        let isMember = chat.member(client.userID) != nil
        switch message.name {
        case "wired.chat.join_chat":
            join(number, chat, client, message)
        case "wired.chat.kick_user", "wired.chat.set_topic", "wired.chat.delete_public_chat", "wired.chat.invite_user",
             "wired.chat.decline_invitation":
            // These are for the other server to decide.
            replyError("wired.error.permission_denied", to: client, message)
        case _ where !isMember:
            replyError("wired.error.not_on_chat", to: client, message)
        case "wired.chat.leave_chat":
            leave(number, client)
            reply(P7Message(withName: "wired.okay", spec: spec), to: client, message)
        case "wired.chat.send_say", "wired.chat.send_me":
            say(number, chat, client, message)
        case "wired.chat.send_typing":
            type(number, chat, client, message)
        case "wired.chat.add_reaction", "wired.chat.remove_reaction":
            react(number, chat, client, user, message)
        case "wired.chat.get_reactions":
            sendReactions(number, chat, client, message)
        default:
            replyError("wired.error.permission_denied", to: client, message)
        }
        return true
    }

    private func join(_ number: UInt32, _ chat: RemoteChat, _ client: Client, _ message: P7Message) {
        let id = client.userID, card = PersonCard(client)
        let isAsked = change { state -> Bool? in
            guard let current = state.chat.remote[number], current.member(id) == nil, current.joining[id] == nil else { return false }
            guard let link = Self.outgoing(current.peer, state) else { return nil }
            state.chat.remote[number]?.joining[id] = client
            later {
                link.submit(self.entry(of: client, card, number, current, link.seal)) { self.joined(number, client, card, $0, message) }
            }
            return true
        }
        guard let isAsked else { return replyAway(to: client, message) }
        if !isAsked { replyError("wired.error.already_on_chat", to: client, message) }
    }

    private func joined(_ number: UInt32, _ client: Client, _ card: PersonCard, _ answer: OutgoingLink.Answer, _ request: P7Message) {
        let chat = change { state -> RemoteChat? in
            // They may have gone meanwhile: the other server was told.
            guard state.chat.remote[number]?.joining.removeValue(forKey: client.userID) != nil else { return nil }
            if answer == .recorded {
                state.chat.remote[number]?.members.append(client)
                state.chat.cards[client.userID] = card
            } else {
                // Without an answer, they may be there for the other server.
                if answer == .lost, let chat = state.chat.remote[number] { tellDeparture(of: client, chat, state) }
                Self.emptyIfDeserted(number, &state)
            }
            return state.chat.remote[number]
        }
        guard let chat, answer == .recorded else {
            if case .refused(let error) = answer, error != "wired.error.link_unreachable" {
                return replyError(Self.chatErrors.contains(error) ? error : "wired.error.internal_error", to: client, request)
            }
            return replyAway(to: client, request)
        }
        for member in chat.members { reply(Self.message("wired.chat.user_list", about: member, inChat: number, spec), to: client, request) }
        for person in people(inChat: number) { reply(message("wired.chat.user_list", about: person, for: client), to: client, request) }
        let done = P7Message(withName: "wired.chat.user_list.done", spec: spec)
        done.addParameter(field: "wired.chat.id", value: number)
        reply(done, to: client, request)
        let origin = read { state in state.links.values.first { $0.server.fingerprints.identity == chat.peer }?.server.name } ?? ""
        reply(topicMessage(chat.topic, number, of: origin, for: client), to: client, request)
        let arrival = Self.message("wired.chat.user_join", about: client, inChat: number, spec)
        for member in chat.members where member !== client { _ = member.send(arrival) }
        userChanged(client, withIcon: false)
    }

    /// The other server's word is taken for these errors only.
    private static let chatErrors: Set<String> = Set(["permission_denied", "chat_not_found", "not_on_chat", "invalid_message",
                                                       "link_busy"].map { "wired.error." + $0 })

    private func topicMessage(_ topic: RemoteChat.Topic, _ number: UInt32, of origin: String, for client: Client) -> P7Message {
        let message = P7Message(withName: "wired.chat.topic", spec: spec)
        message.addParameter(field: "wired.chat.id", value: number)
        message.addParameter(field: "wired.chat.topic.topic", value: topic.text)
        message.addParameter(field: "wired.chat.topic.time", value: topic.date)
        Self.sign(message, nick: topic.nick, of: topic.nick.isEmpty ? nil : origin, for: client)
        return message
    }

    /// Call in the change that takes them out.
    private func tellDeparture(of client: Client, _ chat: RemoteChat, _ state: State) {
        guard let link = Self.outgoing(chat.peer, state) else { return }
        later { link.tell(self.message("chat_leave", chat.share) { $0.addParameter(field: "wired.federation.person", value: client.userID) }) }
    }

    /// Takes a user of this server out of a chat of another one.
    func leave(_ number: UInt32, _ client: Client) {
        let id = client.userID
        let wasMember = change { state -> Bool in
            guard let chat = state.chat.remote[number] else { return false }
            let isJoining = state.chat.remote[number]?.joining.removeValue(forKey: id) != nil
            let isMember = chat.member(id) != nil
            state.chat.remote[number]?.members.removeAll { $0.userID == id }
            state.chat.remote[number]?.pending[id] = nil
            // In the order of what happens here: somebody may be entering at the same moment.
            if isJoining || isMember { tellDeparture(of: client, chat, state) }
            Self.emptyIfDeserted(number, &state)
            return isMember
        }
        if wasMember { announceDeparture(of: id, from: number) }
    }

    /// Whether a user may write in a chat of another server now. An older client would not show where it goes.
    private func mayWrite(_ chat: RemoteChat, _ client: Client) -> Bool { chat.isWritable && Self.knowsSharedChats(client) }

    /// Asks the other server, in the name of a user.
    /// - Parameter deed: How to recognise it when the other server tells everybody.
    private func submit(_ request: P7Message, _ client: Client, _ number: UInt32, _ chat: RemoteChat, _ deed: Data, _ message: P7Message) {
        let link = change { state -> OutgoingLink?? in
            var pace = state.chat.talking[client.userID] ?? LinkPace(perSecond: 1, burst: 15)
            defer { state.chat.talking[client.userID] = pace }
            guard pace.accepts(LinkPace.cost(of: message)) else { return nil }
            state.chat.remote[number]?.note(deed, by: client.userID)
            return .some(Self.outgoing(chat.peer, state))
        }
        guard let link else { return replyError("wired.error.link_busy", to: client, request) }
        guard let link else { return replyAway(to: client, request) }
        link.submit(message) { answer in
            if case .refused = answer { self.change { _ = $0.chat.remote[number]?.take(deed, by: client.userID) } }
            switch answer {
            case .recorded: self.reply(P7Message(withName: "wired.okay", spec: self.spec), to: client, request)
            case .refused(let error) where error != "wired.error.link_unreachable":
                self.replyError(Self.chatErrors.contains(error) ? error : "wired.error.internal_error", to: client, request)
            default: self.replyAway(to: client, request)
            }
        }
    }

    private func say(_ number: UInt32, _ chat: RemoteChat, _ client: Client, _ request: P7Message) {
        // The files would stay here: nobody there could open them.
        guard mayWrite(chat, client), App?.attachmentsController?.attachmentIDsFromMessage(request)?.isEmpty != false else {
            return replyError("wired.error.permission_denied", to: client, request)
        }
        let isSay = request.name == "wired.chat.send_say", field = isSay ? "wired.chat.say" : "wired.chat.me"
        guard let text = request.string(forField: field), text.utf8.count <= LinkLimits.chatText,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return replyError("wired.error.invalid_message", to: client, request)
        }
        submit(request, client, number, chat, RemoteChat.deed(field, text), message(isSay ? "chat_say" : "chat_me", chat.share) { message in
            message.addParameter(field: "wired.federation.person", value: client.userID)
            message.addParameter(field: field, value: text)
        })
    }

    private func type(_ number: UInt32, _ chat: RemoteChat, _ client: Client, _ request: P7Message) {
        guard let isTyping = request.bool(forField: "wired.chat.typing") else { return replyError("wired.error.invalid_message", to: client, request) }
        // Clients say it by themselves: an error would show for nothing.
        reply(P7Message(withName: "wired.okay", spec: spec), to: client, request)
        guard mayWrite(chat, client), let chats = App?.chatsController,
              !chats.shouldRateLimitTypingPulse(chatID: number, userID: client.userID, now: Date()),
              chats.updateTypingState(chatID: number, userID: client.userID, isTyping: isTyping) else { return }
        typingChanged(isTyping, by: client.userID, inChat: number)
    }

    /// Somebody writes in a chat of another server, or stopped, maybe by themselves after a while.
    func typingChanged(_ isTyping: Bool, by id: UInt32, inChat number: UInt32) {
        showTyping(isTyping, by: id, inChat: number)
        change { state in
            guard let chat = state.chat.remote[number], chat.member(id) != nil, let link = Self.outgoing(chat.peer, state) else { return }
            later {
                link.tell(self.message("chat_typing", chat.share) { message in
                    message.addParameter(field: "wired.federation.person", value: id)
                    message.addParameter(field: "wired.chat.typing", value: isTyping)
                })
            }
        }
    }

    private func react(_ number: UInt32, _ chat: RemoteChat, _ client: Client, _ user: User, _ request: P7Message) {
        guard mayWrite(chat, client), user.hasPrivilege(name: "wired.account.chat.add_reactions") else {
            return replyError("wired.error.permission_denied", to: client, request)
        }
        guard let messageID = request.string(forField: "wired.chat.message.id"), chat.reactions.reactions(to: messageID) != nil,
              let emoji = request.string(forField: "wired.chat.reaction.emoji"), !emoji.isEmpty, LinkLimits.line(emoji, 64) == emoji else {
            return replyError("wired.error.invalid_message", to: client, request)
        }
        let isAdded = request.name == "wired.chat.add_reaction"
        submit(request, client, number, chat, RemoteChat.deed(isAdded ? "+" : "-", messageID, emoji), message("chat_reaction", chat.share) { message in
            message.addParameter(field: "wired.federation.person", value: client.userID)
            message.addParameter(field: "wired.chat.message.id", value: messageID)
            message.addParameter(field: "wired.chat.reaction.emoji", value: emoji)
            message.addParameter(field: "wired.federation.added", value: isAdded)
        })
    }

    private func sendReactions(_ number: UInt32, _ chat: RemoteChat, _ client: Client, _ request: P7Message) {
        guard let messageID = request.string(forField: "wired.chat.message.id") else { return replyError("wired.error.invalid_message", to: client, request) }
        let own = Self.author(client, read { Self.outgoing(chat.peer, $0) }?.seal)
        for (emoji, reaction) in chat.reactions.reactions(to: messageID) ?? [] {
            let message = P7Message(withName: "wired.chat.reaction_list", spec: spec)
            message.addParameter(field: "wired.chat.id", value: number)
            message.addParameter(field: "wired.chat.message.id", value: messageID)
            message.addParameter(field: "wired.chat.reaction.emoji", value: emoji)
            message.addParameter(field: "wired.chat.reaction.count", value: reaction.count)
            message.addParameter(field: "wired.chat.reaction.is_own", value: own.map(reaction.own.contains) == true)
            if !reaction.nicks.isEmpty { message.addParameter(field: "wired.chat.reaction.nicks", value: reaction.nicks.joined(separator: "|")) }
            reply(message, to: client, request)
        }
        reply(P7Message(withName: "wired.okay", spec: spec), to: client, request)
    }
}
