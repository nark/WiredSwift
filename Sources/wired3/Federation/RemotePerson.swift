import Foundation
import WiredSwift

/// What the others see of somebody in a chat, the icon apart.
struct PersonCard: Equatable {
    var nick: String
    var status = ""
    var isIdle = false

    init(nick: String, status: String = "", isIdle: Bool = false) {
        (self.nick, self.status, self.isIdle) = (nick, status, isIdle)
    }

    init(_ client: Client) {
        let nick = LinkLimits.line(client.nick ?? "")
        self.init(nick: nick.isEmpty ? "?" : nick, status: LinkLimits.line(client.status ?? "", LinkLimits.status), isIdle: client.idle)
    }

    /// `nil` without a nick.
    init?(from message: P7Message) {
        let nick = LinkLimits.line(message.string(forField: "wired.user.nick") ?? "")
        guard !nick.isEmpty else { return nil }
        self.init(nick: nick, status: LinkLimits.line(message.string(forField: "wired.user.status") ?? "", LinkLimits.status),
                  isIdle: message.bool(forField: "wired.user.idle") ?? false)
    }

    func write(to message: P7Message, icon: Data? = nil) {
        message.addParameter(field: "wired.user.nick", value: nick)
        message.addParameter(field: "wired.user.status", value: status)
        message.addParameter(field: "wired.user.idle", value: isIdle)
        if let icon { message.addParameter(field: "wired.user.icon", value: LinkLimits.icon(icon)) }
    }
}

/// Somebody who is in a chat of this server, or in one it shows, and is connected to another server.
///
/// They have a number here like a user, given by the same counter: no session ever has it, so that
/// nothing meant for a user of this server can reach them, nor the other way round.
struct RemotePerson {
    /// Who somebody is to the server that speaks of them.
    struct Key: Hashable {
        /// Fingerprint of the server that speaks of them: it stays when the link is made again.
        let peer: String
        let chat: UInt32
        /// The number that server gave them.
        let number: UInt32
    }

    let id: UInt32
    let key: Key
    /// Name of the server they are connected to.
    let server: String
    var card: PersonCard
    var icon: Data
    /// What stands for their account, towards the server that has the chat only.
    var author: Data?
    /// The connection between the servers through which they are there.
    var session: UUID
    let arrivedAt = Date()

    var chat: UInt32 { key.chat }
}

/// The people of other servers, in all chats.
struct RemotePeople {
    private var people: [UInt32: RemotePerson] = [:]
    private var ids: [RemotePerson.Key: UInt32] = [:]

    subscript(id: UInt32) -> RemotePerson? { people[id] }

    subscript(key: RemotePerson.Key) -> RemotePerson? { ids[key].flatMap { people[$0] } }

    /// In the order they arrived.
    func people(where isRight: (RemotePerson) -> Bool) -> [RemotePerson] {
        people.isEmpty ? [] : people.values.filter(isRight).sorted { $0.id < $1.id }
    }

    func people(in chat: UInt32) -> [RemotePerson] { people { $0.chat == chat } }

    func contains(where isRight: (RemotePerson) -> Bool) -> Bool { people.values.contains(where: isRight) }

    func count(of peer: String) -> Int { people.values.reduce(0) { $0 + ($1.key.peer == peer ? 1 : 0) } }

    /// Adds somebody, or changes who has their place. An icon too many is left out.
    mutating func put(_ person: RemotePerson) {
        var person = person
        let size = people.values.reduce(0) { $0 + ($1.key.peer == person.key.peer && $1.id != person.id ? $1.icon.count : 0) }
        if size + person.icon.count > LinkLimits.icons { person.icon = Data() }
        people[person.id] = person
        ids[person.key] = person.id
    }

    @discardableResult
    mutating func remove(_ id: UInt32) -> RemotePerson? {
        guard let person = people.removeValue(forKey: id) else { return nil }
        ids[person.key] = nil
        return person
    }

    /// - Returns: Those who were removed.
    mutating func remove(where isRight: (RemotePerson) -> Bool) -> [RemotePerson] {
        let removed = people(where: isRight)
        removed.forEach { remove($0.id) }
        return removed
    }
}
