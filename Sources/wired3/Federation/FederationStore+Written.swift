import Crypto
import Foundation
import GRDB

/// What a user of this server wrote in a board of a linked one.
///
/// The other server gives back what it was sent, with the identifier of the author. It could put that
/// identifier under anything: only what is found here bears the name of a user of this server.
struct WrittenText {
    /// Number of the account.
    let user: Int64
    /// Theirs when they wrote it.
    let nick: String
    /// What they sent under this identifier, one time after the other.
    fileprivate(set) var digests: Data

    enum Part: String {
        case subject, text, icon
    }

    private static let digestLength = 16
    /// Enough for a new thread and the last changes.
    private static let limit = 64

    init(user: Int64, nick: String, digests: Data = Data()) {
        (self.user, self.nick, self.digests) = (user, nick, digests)
    }

    private static func digest(_ part: Part, _ content: Data) -> Data {
        Data(SHA256.hash(data: Data(part.rawValue.utf8) + [0] + content).prefix(digestLength))
    }

    mutating func add(_ part: Part, _ content: Data) {
        guard !holds(part, content) else { return }
        digests = (digests + Self.digest(part, content)).suffix(Self.limit * Self.digestLength)
    }

    func holds(_ part: Part, _ content: Data) -> Bool {
        let digest = Self.digest(part, content), bytes = Data(digests)
        return stride(from: 0, to: bytes.count, by: Self.digestLength).contains { bytes.dropFirst($0).prefix(Self.digestLength) == digest }
    }

    func holds(_ part: Part, _ content: String) -> Bool { holds(part, Data(content.utf8)) }
}

extension FederationStore {
    /// Remembers what a user is about to send.
    /// - Parameter isNew: A thread or a post that this server names. Otherwise a change, of something they wrote.
    func noteWritten(_ uuid: String, on fingerprint: String, _ written: WrittenText, isNew: Bool) throws {
        try queue.write { db in
            let former = try Self.written(db, uuid, fingerprint)
            guard former == nil ? isNew : former?.user == written.user else { return }
            let digests = Data(((former?.digests ?? Data()) + written.digests).suffix(1024))
            try db.execute(sql: """
                INSERT OR REPLACE INTO federation_written (fingerprint, uuid, user_id, nick, digests, written_at) VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: [fingerprint, uuid, written.user, former?.nick ?? written.nick, digests, Date().timeIntervalSince1970])
        }
    }

    private static func written(_ db: Database, _ uuid: String, _ fingerprint: String) throws -> WrittenText? {
        try Row.fetchOne(db, sql: "SELECT user_id, nick, digests FROM federation_written WHERE fingerprint = ? AND uuid = ?", arguments: [fingerprint, uuid])
            .map { WrittenText(user: $0["user_id"], nick: $0["nick"], digests: $0["digests"]) }
    }

    /// Those that are known among these threads and posts, by identifier.
    func written(_ uuids: [String], on fingerprint: String) throws -> [String: WrittenText] {
        guard !uuids.isEmpty else { return [:] }
        return try queue.read { db in
            try uuids.reduce(into: [:]) { $0[$1] = try Self.written(db, $1, fingerprint) }
        }
    }

    func forgetWritten(_ uuid: String, on fingerprint: String) throws {
        try queue.write { try $0.execute(sql: "DELETE FROM federation_written WHERE fingerprint = ? AND uuid = ?", arguments: [fingerprint, uuid]) }
    }
}
