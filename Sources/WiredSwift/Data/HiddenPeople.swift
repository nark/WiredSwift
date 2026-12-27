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
/// - Somebody hidden who takes another nickname stays hidden until they leave (`follow`).
/// - An account is remembered too when it is known, except `guest`, which visitors share.
public struct HiddenPeople: Codable, Equatable, Sendable {
    public struct Person: Codable, Equatable, Sendable {
        /// As it was written when it was hidden.
        public var nick: String
        public var login: String?
    }

    /// In the order they were hidden.
    public private(set) var people: [Person] = []
    /// Those connected now, with the nickname they were hidden by. Numbers are given again to others:
    /// they are not saved.
    private var present: [UInt32: String] = [:]

    private enum CodingKeys: String, CodingKey { case people }

    public init() {}

    /// Hides somebody. False when the nickname is empty, or is that of the user.
    @discardableResult
    public mutating func hide(nick: String, login: String? = nil, userID: UInt32? = nil, ownNick: String? = nil) -> Bool {
        let key = Self.key(nick)
        guard !key.isEmpty, key != ownNick.map(Self.key) else { return false }
        let login = Self.known(login)
        if let index = people.firstIndex(where: { Self.key($0.nick) == key }) {
            if let login { people[index].login = login }
        } else {
            people.append(Person(nick: nick.trimmingCharacters(in: .whitespacesAndNewlines), login: login))
        }
        if let userID { present[userID] = key }
        return true
    }

    /// Shows them again, with what they wrote.
    public mutating func show(nick: String, login: String? = nil, userID: UInt32? = nil) {
        // They may have another nickname now than the one they were hidden by.
        var keys: Set<String> = [Self.key(nick)]
        if let userID, let key = present.removeValue(forKey: userID) { keys.insert(key) }
        if let login = Self.known(login) { keys.formUnion(people.filter { $0.login == login }.map { Self.key($0.nick) }) }
        people.removeAll { keys.contains(Self.key($0.nick)) }
        present = present.filter { !keys.contains($0.value) }
    }

    public func hides(nick: String, login: String? = nil, userID: UInt32? = nil) -> Bool {
        if let userID, present[userID] != nil { return true }
        return person(nick: nick, login: login) != nil
    }

    private func person(nick: String, login: String?) -> Person? {
        guard !people.isEmpty else { return nil }
        let key = Self.key(nick)
        let login = Self.known(login)
        return people.first { Self.key($0.nick) == key || (login != nil && $0.login == login) }
    }

    /// To call when somebody comes, and when they change their nickname.
    public mutating func follow(userID: UInt32, nick: String) {
        if present[userID] == nil, let person = person(nick: nick, login: nil) { present[userID] = Self.key(person.nick) }
    }

    /// To call when somebody leaves.
    public mutating func forget(userID: UInt32) { present[userID] = nil }

    /// To call when the connection ends.
    public mutating func forgetEverybodyPresent() { present.removeAll() }

    private static func known(_ login: String?) -> String? {
        guard let login, !login.isEmpty, login != "guest" else { return nil }
        return login
    }

    private static func key(_ nick: String) -> String {
        nick.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.lowercased()
    }
}
