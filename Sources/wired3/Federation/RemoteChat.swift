import Crypto
import Foundation
import WiredSwift

/// A public chat of this server, shared with a linked one.
struct ChatShare: Equatable {
    /// How the other server knows the chat.
    let id: String
    var isWritable: Bool
}

/// The public chats a linked server says it shares.
struct OfferedChats {
    struct Entry: Equatable {
        let share: String
        let name: String
        let isWritable: Bool
    }

    private(set) var entries: [Entry] = []

    /// Reads `wired.federation.chats`.
    init(from message: P7Message) {
        let ids = message.stringList(forField: "wired.federation.chat_ids") ?? []
        let names = message.stringList(forField: "wired.federation.chat_names") ?? []
        guard ids.count == names.count else { return }
        let writable = Set((message.stringList(forField: "wired.federation.writable_chats") ?? []).prefix(LinkLimits.chats).compactMap { LinkLimits.uuid($0) })
        for (id, name) in zip(ids, names).prefix(LinkLimits.chats) {
            let name = LinkLimits.line(name)
            guard let id = LinkLimits.uuid(id), !name.isEmpty, !entries.contains(where: { $0.share == id }) else { continue }
            entries.append(Entry(share: id, name: name, isWritable: writable.contains(id)))
        }
    }
}

/// A public chat of a linked server, as the users of this one join it.
struct RemoteChat {
    /// Fingerprint of the server that has it.
    let peer: String
    let share: String
    var name: String
    var isWritable: Bool

    /// The users of this server who are in it, in the order they arrived.
    var members: [Client] = []
    /// Those who asked to join it, until the other server answers.
    var joining: [UInt32: Client] = [:]
    var topic = Topic()
    var reactions = MirroredReactions()
    /// What each member said and did that the other server has not told everybody yet, the oldest first.
    var pending: [UInt32: [Data]] = [:]
    /// Who is there according to the list being received.
    var listed: Set<UInt32>?

    struct Topic: Equatable {
        var text = ""
        var nick = ""
        var date = Date()
    }

    var isDeserted: Bool { members.isEmpty && joining.isEmpty }

    func member(_ id: UInt32) -> Client? { members.first { $0.userID == id } }

    private static let maxPending = 64

    /// Something a member does there: only that will bear their name, once.
    static func deed(_ kind: String, _ content: String...) -> Data {
        Data(SHA256.hash(data: Data(([kind] + content).joined(separator: "\u{0}").utf8)))
    }

    mutating func note(_ deed: Data, by member: UInt32) { pending[member] = (pending[member, default: []] + [deed]).suffix(Self.maxPending) }

    /// - Returns: `false` when they did not do it, or not again.
    mutating func take(_ deed: Data, by member: UInt32) -> Bool {
        guard let index = pending[member]?.firstIndex(of: deed) else { return false }
        pending[member]?.remove(at: index)
        return true
    }

    /// Forgets everybody and what they saw.
    mutating func empty() {
        self = RemoteChat(peer: peer, share: share, name: name, isWritable: isWritable)
    }

    /// The number of a chat of another server: far from those of this one, and the same each time this
    /// server starts, for what the clients remember of it.
    static func number(peer: String, share: String, isTaken: (UInt32) -> Bool) -> UInt32 {
        let digest = SHA256.hash(data: Data((peer + " " + share).utf8))
        var number = digest.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) } & 0x3FFF_FFFF | 0x4000_0000
        while isTaken(number) { number = (number &+ 1) & 0x3FFF_FFFF | 0x4000_0000 }
        return number
    }
}

/// What the users are told of the chats of a linked server.
struct ChatOffer: Equatable {
    struct Entry: Equatable {
        let name: String
        let isWritable: Bool
    }

    /// Name of the server.
    let origin: String
    let readers: LinkedServer.Branch
    let isAvailable: Bool
    /// By number.
    let chats: [UInt32: Entry]
}

/// The reactions to what was said last in a chat of another server, which counts them.
struct MirroredReactions {
    struct Reaction: Equatable {
        var count: UInt32
        var nicks: [String]
        /// What stands for the users of this server who are among them.
        var own: Set<Data> = []
    }

    static let limit = ChatReactionsStore.defaultBufferSize

    private var messages: [String: [String: Reaction]] = [:]
    /// The oldest first.
    private var order: [String] = []
    /// Of all the reactions.
    private(set) var nickCount = 0

    mutating func register(_ message: String) {
        guard messages[message] == nil else { return }
        messages[message] = [:]
        order.append(message)
        guard order.count > Self.limit, let forgotten = messages.removeValue(forKey: order.removeFirst()) else { return }
        nickCount -= forgotten.values.reduce(0) { $0 + $1.nicks.count }
    }

    func reactions(to message: String) -> [(emoji: String, reaction: Reaction)]? {
        messages[message].map { $0.sorted { $0.key < $1.key }.map { ($0.key, $0.value) } }
    }

    /// - Parameter own: What stands for the user of this server who reacted, if it is one.
    /// - Returns: `false` for something that was not said here.
    mutating func note(_ emoji: String, on message: String, added: Bool, count: UInt32, nick: String, own: Data?) -> Bool {
        guard var known = messages[message] else { return false }
        let former = known[emoji]?.nicks.count ?? 0
        guard count > 0 else {
            known[emoji] = nil
            nickCount -= former
            messages[message] = known
            return true
        }
        guard known[emoji] != nil || known.count < LinkLimits.reactions else { return false }
        var reaction = known[emoji] ?? Reaction(count: 0, nicks: [])
        reaction.count = count
        if added {
            if !reaction.nicks.contains(nick), reaction.nicks.count < LinkLimits.reactionAuthors, nickCount < LinkLimits.chatReactions {
                reaction.nicks.append(nick)
            }
            if let own { reaction.own.insert(own) }
        } else {
            reaction.nicks.removeAll { $0 == nick }
            if let own { reaction.own.remove(own) }
        }
        nickCount += reaction.nicks.count - former
        known[emoji] = reaction
        messages[message] = known
        return true
    }
}

/// The chats between servers, and who is in them.
struct ChatState {
    var people = RemotePeople()
    /// The chats of the linked servers, by number here.
    var remote: [UInt32: RemoteChat] = [:]
    /// What the users were last told of them, by fingerprint of the server.
    var offers: [String: ChatOffer] = [:]
    /// What the linked servers were last told of the users of this one.
    var cards: [UInt32: PersonCard] = [:]
    /// How fast each user of this server speaks to others, and how fast they change their nick or status.
    var talking: [UInt32: LinkPace] = [:]
    var changing: [UInt32: LinkPace] = [:]

    func number(peer: String, share: String) -> UInt32? { remote.first { $0.value.peer == peer && $0.value.share == share }?.key }

    /// Forgets a chat of another server, and who was in it.
    mutating func remove(_ chat: UInt32) {
        remote[chat] = nil
        _ = people.remove { $0.chat == chat }
    }

    /// Forgets the session of a user.
    mutating func forget(_ user: UInt32) {
        cards[user] = nil
        talking[user] = nil
        changing[user] = nil
    }
}
