//
//  HiddenPeople.swift
//  WiredSwift
//

import Foundation

/// The people somebody chose not to see on one server. It stays on the device: neither the server
/// nor they are told. One rule for every client, told case by case in
/// `Tests/WiredSwiftTests/Fixtures/hidden-people.json`.
///
/// - Others are only known by their nickname, so a nickname is what is hidden, whatever its case and
///   the spaces around it. Accents count: "Rene" may be somebody else than "René".
/// - Somebody of a linked server is known by their nickname and the name of that server
///   (`wired.federation.author`): "Paul" of The Workshop is not the "Paul" of this server.
/// - Somebody hidden who takes another nickname stays hidden until they leave (`follow`).
/// - An account is remembered too when it is known, except `guest`, which visitors share.
public struct HiddenPeople: Codable, Equatable, Sendable {
    public struct Person: Codable, Equatable, Sendable {
        /// As it was written when it was hidden.
        public var nick: String
        public var login: String?
        /// Name of the linked server they come from. `nil` for those of the server itself.
        public var origin: String?
    }

    /// What tells somebody from another.
    private struct Key: Hashable, Sendable {
        let nick: String
        let origin: String?

        init(_ nick: String, _ origin: String?) {
            self.nick = Self.simplified(nick)
            self.origin = origin.map(Self.simplified).flatMap { $0.isEmpty ? nil : $0 }
        }

        private static func simplified(_ text: String) -> String {
            text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.lowercased()
        }
    }

    /// In the order they were hidden.
    public private(set) var people: [Person] = []
    /// Those connected now, as they were hidden. Numbers are given again to others: they are not saved.
    private var present: [UInt32: Key] = [:]

    private enum CodingKeys: String, CodingKey { case people }

    public init() {}

    /// Hides somebody. False when the nickname is empty, or is that of the user.
    @discardableResult
    public mutating func hide(nick: String, origin: String? = nil, login: String? = nil, userID: UInt32? = nil, ownNick: String? = nil) -> Bool {
        let key = Key(nick, origin)
        guard !key.nick.isEmpty, key != ownNick.map({ Key($0, nil) }) else { return false }
        let login = Self.known(login, key)
        if let index = people.firstIndex(where: { Self.key($0) == key }) {
            if let login { people[index].login = login }
        } else {
            people.append(Person(nick: nick.trimmingCharacters(in: .whitespacesAndNewlines), login: login,
                                 origin: key.origin == nil ? nil : origin?.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        if let userID { present[userID] = key }
        return true
    }

    /// Shows them again, with what they wrote.
    public mutating func show(nick: String, origin: String? = nil, login: String? = nil, userID: UInt32? = nil) {
        // They may have another nickname now than the one they were hidden by.
        let key = Key(nick, origin)
        var keys: Set<Key> = [key]
        if let userID, let key = present.removeValue(forKey: userID) { keys.insert(key) }
        if let login = Self.known(login, key) { keys.formUnion(people.filter { $0.login == login }.map(Self.key)) }
        people.removeAll { keys.contains(Self.key($0)) }
        present = present.filter { !keys.contains($0.value) }
    }

    public func hides(nick: String, origin: String? = nil, login: String? = nil, userID: UInt32? = nil) -> Bool {
        if let userID, present[userID] != nil { return true }
        return person(Key(nick, origin), login: login) != nil
    }

    private func person(_ key: Key, login: String?) -> Person? {
        guard !people.isEmpty else { return nil }
        let login = Self.known(login, key)
        return people.first { Self.key($0) == key || (login != nil && $0.login == login) }
    }

    /// To call when somebody comes, and when they change their nickname.
    public mutating func follow(userID: UInt32, nick: String, origin: String? = nil) {
        if present[userID] == nil, let person = person(Key(nick, origin), login: nil) { present[userID] = Self.key(person) }
    }

    /// To call when somebody leaves.
    public mutating func forget(userID: UInt32) { present[userID] = nil }

    /// To call when the connection ends.
    public mutating func forgetEverybodyPresent() { present.removeAll() }

    private static func key(_ person: Person) -> Key { Key(person.nick, person.origin) }

    /// The accounts of another server are not told, and would not be those of this one.
    private static func known(_ login: String?, _ key: Key) -> String? {
        guard let login, !login.isEmpty, login != "guest", key.origin == nil else { return nil }
        return login
    }
}
