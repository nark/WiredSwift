import Foundation
import GRDB

/// The public chats shared with linked servers.
extension FederationStore {
    /// By number of link, then of chat.
    func chatShares() throws -> [String: [UInt32: ChatShare]] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM federation_chats").reduce(into: [:]) { shares, row in
                guard let chat = UInt32(exactly: row["chat_id"] as Int64) else { return }
                shares[row["peer_id"], default: [:]][chat] = ChatShare(id: row["id"], isWritable: row["writable"])
            }
        }
    }

    /// - Parameter writable: `nil` leaves the shares that exist as they are; people may write in the others.
    func setShares(ofChat chat: UInt32, with links: Set<String>, writable: Bool?) throws {
        try queue.write { db in
            let current = Set(try String.fetchAll(db, sql: "SELECT peer_id FROM federation_chats WHERE chat_id = ?", arguments: [Int64(chat)]))
            for link in current.subtracting(links) {
                try db.execute(sql: "DELETE FROM federation_chats WHERE peer_id = ? AND chat_id = ?", arguments: [link, Int64(chat)])
            }
            for link in links.subtracting(current) {
                try db.execute(sql: "INSERT INTO federation_chats (id, peer_id, chat_id, writable) VALUES (?, ?, ?, ?)",
                               arguments: [UUID().uuidString.lowercased(), link, Int64(chat), writable ?? true])
            }
            if let writable {
                try db.execute(sql: "UPDATE federation_chats SET writable = ? WHERE chat_id = ?", arguments: [writable, Int64(chat)])
            }
        }
    }

    // MARK: - Bans

    /// Keeps somebody of a linked server out of the shared chats.
    /// - Parameter name: What the administrator reads in the list of bans. Nobody is recognised by it.
    func ban(_ author: Data, of fingerprint: String, name: String, until date: Date?) throws {
        try queue.write { db in
            try db.execute(sql: "DELETE FROM federation_bans WHERE fingerprint = ? AND author = ?", arguments: [fingerprint, author])
            let taken = Set(try String.fetchAll(db, sql: "SELECT name FROM federation_bans"))
            let free = taken.contains(name) ? (2...).lazy.map { "\(name) (\($0))" }.first { !taken.contains($0) } ?? name : name
            try db.execute(sql: "INSERT INTO federation_bans (name, fingerprint, author, expiration_date) VALUES (?, ?, ?, ?)",
                           arguments: [free, fingerprint, author, date])
        }
    }

    func isBanned(_ author: Data, of fingerprint: String, now: Date = Date()) throws -> Bool {
        try queue.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM federation_bans WHERE fingerprint = ? AND author = ? AND (expiration_date IS NULL OR expiration_date > ?))
                """, arguments: [fingerprint, author, now]) ?? false
        }
    }

    /// Those that are not over.
    func bans(now: Date = Date()) throws -> [(name: String, until: Date?)] {
        try queue.write { db in
            try db.execute(sql: "DELETE FROM federation_bans WHERE expiration_date <= ?", arguments: [now])
            return try Row.fetchAll(db, sql: "SELECT name, expiration_date FROM federation_bans ORDER BY name").map { ($0["name"], $0["expiration_date"]) }
        }
    }

    /// - Returns: `false` when there is no such ban.
    func liftBan(_ name: String, until date: Date?) throws -> Bool {
        try queue.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT expiration_date FROM federation_bans WHERE name = ?", arguments: [name]) else { return false }
            if let date, (row["expiration_date"] as Date?).map({ abs($0.timeIntervalSince(date)) < 1 }) != true { return false }
            try db.execute(sql: "DELETE FROM federation_bans WHERE name = ?", arguments: [name])
            return true
        }
    }
}
