import Crypto
import Foundation
import GRDB

/// What a user of this server wrote in a board of a linked one.
///
/// The other server gives back what it was sent, with the identifier of the author. It could put that
/// identifier under anything: only what is found here bears the name of a user of this server. An older version
/// does not: only the last one the other server said it recorded, and those sent since whose fate is unknown.
struct WrittenText {
    enum Part: String, CaseIterable {
        case subject, text, icon
    }

    /// One part of what was sent at once.
    private struct Entry {
        let part: UInt8
        /// Of the sending, greater than those before it.
        let number: UInt32
        let digest: Data
    }

    /// Number of the account.
    let user: Int64
    /// Theirs when they wrote it.
    let nick: String
    /// In the order they were sent. The first of each part is the last version known to be recorded.
    private var entries: [Entry] = []

    private static let digestLength = 16
    private static let entryLength = 5 + digestLength
    /// More changes than anybody makes without an answer.
    private static let limit = 256

    init(user: Int64, nick: String, data: Data = Data()) {
        (self.user, self.nick) = (user, nick)
        let bytes = [UInt8](data)
        entries = stride(from: 0, to: bytes.count - bytes.count % Self.entryLength, by: Self.entryLength).map { start in
            Entry(part: bytes[start], number: bytes[start + 1..<start + 5].reduce(0) { $0 << 8 | UInt32($1) },
                  digest: Data(bytes[start + 5..<start + Self.entryLength]))
        }
    }

    var data: Data {
        entries.reduce(into: Data()) { data, entry in
            data.append(entry.part)
            data.append(contentsOf: stride(from: 24, through: 0, by: -8).map { UInt8(truncatingIfNeeded: entry.number >> UInt32($0)) })
            data.append(entry.digest)
        }
    }

    /// What was kept before versions were told apart: digests alone. That of a part is never that of another.
    static func converted(_ digests: Data) -> Data {
        let bytes = [UInt8](digests)
        var written = WrittenText(user: 0, nick: "")
        for start in stride(from: 0, to: bytes.count - bytes.count % digestLength, by: digestLength) {
            for part in Part.allCases { written.entries.append(Entry(part: code(part), number: 0, digest: Data(bytes[start..<start + digestLength]))) }
        }
        return written.data
    }

    private static func code(_ part: Part) -> UInt8 { UInt8(Part.allCases.firstIndex(of: part) ?? 0) }

    private static func digest(_ part: Part, _ content: Data) -> Data {
        Data(SHA256.hash(data: Data(part.rawValue.utf8) + [0] + content).prefix(digestLength))
    }

    mutating func add(_ part: Part, _ content: Data) {
        entries.append(Entry(part: Self.code(part), number: 0, digest: Self.digest(part, content)))
    }

    func holds(_ part: Part, _ content: Data) -> Bool {
        let digest = Self.digest(part, content), code = Self.code(part)
        return entries.contains { $0.part == code && $0.digest == digest }
    }

    func holds(_ part: Part, _ content: String) -> Bool { holds(part, Data(content.utf8)) }

    var isEmpty: Bool { entries.isEmpty }

    /// Adds what is about to be sent.
    /// - Returns: The number of the sending.
    mutating func append(_ other: WrittenText) -> UInt32 {
        let number = (entries.map(\.number).max() ?? 0) + 1
        entries += other.entries.map { Entry(part: $0.part, number: number, digest: $0.digest) }
        while entries.count > Self.limit, let index = entries.indices.first(where: { index in entries[..<index].contains { $0.part == entries[index].part } }) {
            entries.remove(at: index)
        }
        return number
    }

    /// The other server has recorded this sending: what came before is an older version.
    mutating func confirm(_ number: UInt32) {
        let parts = Set(entries.filter { $0.number == number }.map(\.part))
        entries.removeAll { $0.number < number && parts.contains($0.part) }
    }

    /// The other server has refused it, or it never left.
    mutating func withdraw(_ number: UInt32) { entries.removeAll { $0.number == number } }
}

extension FederationStore {
    /// Remembers what a user is about to send.
    /// - Parameter isNew: A thread or a post that this server names. Otherwise a change, of something they wrote.
    /// - Returns: The number of the sending, `nil` when it is not remembered.
    func noteWritten(_ uuid: String, on fingerprint: String, _ written: WrittenText, isNew: Bool) throws -> UInt32? {
        try queue.write { db in
            let former = try Self.written(db, uuid, fingerprint)
            guard former == nil ? isNew : former?.user == written.user else { return nil }
            var all = former ?? WrittenText(user: written.user, nick: written.nick)
            let number = all.append(written)
            try db.execute(sql: """
                INSERT OR REPLACE INTO federation_written (fingerprint, uuid, user_id, nick, digests, written_at) VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: [fingerprint, uuid, all.user, all.nick, all.data, Date().timeIntervalSince1970])
            return number
        }
    }

    /// The other server said what became of a sending.
    func settleWritten(_ uuid: String, on fingerprint: String, _ number: UInt32, isRecorded: Bool) throws {
        try queue.write { db in
            guard var written = try Self.written(db, uuid, fingerprint) else { return }
            if isRecorded { written.confirm(number) } else { written.withdraw(number) }
            // A new thread or post that was refused each time.
            guard !written.isEmpty else { return try Self.forgetWritten(db, uuid, fingerprint) }
            try db.execute(sql: "UPDATE federation_written SET digests = ? WHERE fingerprint = ? AND uuid = ?", arguments: [written.data, fingerprint, uuid])
        }
    }

    private static func written(_ db: Database, _ uuid: String, _ fingerprint: String) throws -> WrittenText? {
        try Row.fetchOne(db, sql: "SELECT user_id, nick, digests FROM federation_written WHERE fingerprint = ? AND uuid = ?", arguments: [fingerprint, uuid])
            .map { WrittenText(user: $0["user_id"], nick: $0["nick"], data: $0["digests"]) }
    }

    /// Those that are known among these threads and posts, by identifier.
    func written(_ uuids: [String], on fingerprint: String) throws -> [String: WrittenText] {
        guard !uuids.isEmpty else { return [:] }
        return try queue.read { db in
            try uuids.reduce(into: [:]) { $0[$1] = try Self.written(db, $1, fingerprint) }
        }
    }

    func forgetWritten(_ uuid: String, on fingerprint: String) throws {
        try queue.write { try Self.forgetWritten($0, uuid, fingerprint) }
    }

    private static func forgetWritten(_ db: Database, _ uuid: String, _ fingerprint: String) throws {
        try db.execute(sql: "DELETE FROM federation_written WHERE fingerprint = ? AND uuid = ?", arguments: [fingerprint, uuid])
    }
}
