import Crypto
import Foundation
import GRDB
import WiredSwift

/// The two kinds of names a server, and never a user, gives when it opens a session. What follows
/// the colon is a public number; the password is a secret that goes with it.
enum ReservedIdentifier: Equatable {
    /// "link:<number of an invitation>"
    case link(String)
    /// "peer:<number of a link>"
    case peer(String)

    private static let prefixes = ["link:", "peer:"]

    /// Whether no account may have this name.
    static func isReserved(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return prefixes.contains { name.hasPrefix($0) }
    }

    init?(_ name: String) {
        guard let number = UUID(uuidString: String(name.dropFirst(5)))?.uuidString.lowercased() else { return nil }
        switch name.prefix(5) {
        case "link:": self = .link(number)
        case "peer:": self = .peer(number)
        default: return nil
        }
    }

    var name: String {
        switch self {
        case .link(let number): return "link:" + number
        case .peer(let number): return "peer:" + number
        }
    }
}

/// Another server this one is linked with.
struct LinkedServer: Equatable {
    enum Status: String {
        case active
        /// Undone here. Kept a while, to tell the other server when it comes back.
        case unlinked
    }

    /// The branch of the boards where what this server shares appears. It belongs to the
    /// administrator of this one, who names it and says who reads it.
    struct Branch: Equatable {
        var name: String
        var owner = ""
        var group = ""
        var ownerRead = true
        var groupRead = true
        var everyoneRead = true

        func canRead(_ user: User) -> Bool {
            Board(path: name, owner: owner, group: group, ownerRead: ownerRead, groupRead: groupRead, everyoneRead: everyoneRead)
                .canRead(user: user.username ?? "", group: user.group ?? "")
        }
    }

    let id: String
    let secret: Data
    let name: String
    let address: ServerAddress
    let fingerprints: ServerFingerprints
    var status = Status.active
    var createdAt = Date()
    /// Whether what it shares is shown to the users.
    var shown: Bool
    /// Whether an administrator hid it. Not shown without that: a link of when the server that invited had to
    /// show it first.
    var isHidden = false
    /// How many boards it shares, as last known: tells a branch that is away from one that is empty.
    var offered = 0
    /// How many folders.
    var offeredFolders = 0
    var branch: Branch

    static let secretLength = 32

    /// The secret as the password of a session.
    var password: String { secret.linkPassword }
}

struct StoredInvitation: Equatable {
    enum Status: String {
        case pending, used, cancelled
    }

    let id: String
    /// What P7 compares: the SHA-256 of the token as a password. It is enough to open a session.
    let verifier: String
    /// What the token given in the session is compared with. The token itself is in the code alone.
    let tokenDigest: Data
    let address: ServerAddress
    var status = Status.pending
    let createdAt: Date
    let expiresAt: Date

    /// Another one than P7 makes, from which nothing can be found of this one.
    static func digest(of token: Data) -> Data { Data(SHA256.hash(data: Data("wired-federation-token\u{0}".utf8) + token)) }
}

/// The tables of the links.
final class FederationStore {
    /// How long an undone link and a dead invitation are remembered.
    static let memory: TimeInterval = 30 * 86400

    private let database: DatabaseController
    var queue: DatabaseQueue {
        LeafLock.checkNoneIsHeld()
        return database.dbQueue
    }

    init(database: DatabaseController) {
        self.database = database
    }

    // MARK: - Linked servers

    func servers() throws -> [LinkedServer] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM federation_peers ORDER BY created_at, id").compactMap { row in
                guard let address = ServerAddress(row["address"]), let status = LinkedServer.Status(rawValue: row["status"]),
                      let fingerprints = ServerFingerprints(identity: row["fingerprint"], postQuantum: row["fingerprint_pq"]) else { return nil }
                return LinkedServer(
                    id: row["id"], secret: row["secret"], name: row["name"], address: address, fingerprints: fingerprints,
                    status: status, createdAt: Date(timeIntervalSince1970: row["created_at"]), shown: row["shown"], isHidden: row["hidden"],
                    offered: row["offered"], offeredFolders: row["offered_folders"],
                    branch: LinkedServer.Branch(name: row["branch_name"], owner: row["branch_owner"], group: row["branch_group"],
                                                ownerRead: row["branch_owner_read"], groupRead: row["branch_group_read"],
                                                everyoneRead: row["branch_everyone_read"]))
            }
        }
    }

    /// Records a link, and the end of the invitation it comes from, together.
    ///
    /// The same server, recognised by its identity, has one link: the new one takes the place of the
    /// former with its shares, unless that one was undone.
    /// - Returns: `false` when the invitation was used meanwhile.
    func add(_ server: LinkedServer, using invitation: String? = nil) throws -> Bool {
        try protect()
        return try queue.write { db in
            if let invitation {
                try db.execute(sql: "UPDATE federation_invitations SET status = 'used' WHERE id = ? AND status = 'pending'", arguments: [invitation])
                guard db.changesCount == 1 else { return false }
            }
            try db.execute(sql: "DELETE FROM federation_peers WHERE fingerprint = ? AND status = 'unlinked'", arguments: [server.fingerprints.identity])
            // The number changes, and that of its shares with it.
            let branch = server.branch
            let values: [String: DatabaseValueConvertible?] = [
                "id": server.id, "secret": server.secret, "name": server.name, "address": server.address.description,
                "fingerprint": server.fingerprints.identity, "fingerprint_pq": server.fingerprints.postQuantum, "status": server.status.rawValue,
                "created_at": server.createdAt.timeIntervalSince1970, "shown": server.shown, "hidden": server.isHidden, "offered": server.offered,
                "offered_folders": server.offeredFolders, "branch_name": branch.name,
                "branch_owner": branch.owner, "branch_group": branch.group, "branch_owner_read": branch.ownerRead,
                "branch_group_read": branch.groupRead, "branch_everyone_read": branch.everyoneRead
            ]
            let columns = values.keys.sorted()
            try db.execute(sql: "UPDATE federation_peers SET \(columns.map { "\($0) = :\($0)" }.joined(separator: ", ")) WHERE fingerprint = :fingerprint",
                           arguments: StatementArguments(values))
            if db.changesCount == 0 {
                let places = columns.map { ":" + $0 }.joined(separator: ", ")
                try db.execute(sql: "INSERT INTO federation_peers (\(columns.joined(separator: ", "))) VALUES (\(places))",
                               arguments: StatementArguments(values))
            }
            return true
        }
    }

    func setStatus(_ status: LinkedServer.Status, of id: String) throws {
        try queue.write { db in
            try db.execute(sql: "UPDATE federation_peers SET status = ?, unlinked_at = ? WHERE id = ?",
                           arguments: [status.rawValue, status == .unlinked ? Date().timeIntervalSince1970 : nil, id])
            if status == .unlinked {
                try db.execute(sql: "DELETE FROM federation_shares WHERE peer_id = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM federation_folders WHERE peer_id = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM federation_chats WHERE peer_id = ?", arguments: [id])
            }
        }
    }

    func setOffered(_ count: Int, of id: String) throws {
        try queue.write { try $0.execute(sql: "UPDATE federation_peers SET offered = ? WHERE id = ?", arguments: [count, id]) }
    }

    func setBranch(_ branch: LinkedServer.Branch, shown: Bool, of id: String) throws {
        try queue.write { db in
            try db.execute(sql: """
                UPDATE federation_peers SET shown = ?, hidden = ?, branch_name = ?, branch_owner = ?, branch_group = ?,
                       branch_owner_read = ?, branch_group_read = ?, branch_everyone_read = ? WHERE id = ?
                """, arguments: [shown, !shown, branch.name, branch.owner, branch.group, branch.ownerRead, branch.groupRead, branch.everyoneRead, id])
        }
    }

    func remove(_ id: String) throws {
        try queue.write { try $0.execute(sql: "DELETE FROM federation_peers WHERE id = ?", arguments: [id]) }
    }

    /// Forgets the links undone and the invitations over for long.
    func purge(now: Date = Date()) throws {
        let limit = now.addingTimeInterval(-Self.memory).timeIntervalSince1970
        try queue.write { db in
            try db.execute(sql: "DELETE FROM federation_peers WHERE status = 'unlinked' AND unlinked_at < ?", arguments: [limit])
            try db.execute(sql: "DELETE FROM federation_invitations WHERE expires_at < ?", arguments: [limit])
            try db.execute(sql: "DELETE FROM federation_written WHERE written_at < ? AND fingerprint NOT IN (SELECT fingerprint FROM federation_peers)",
                           arguments: [limit])
        }
    }

    // MARK: - Shares

    /// The identifier of each share, by number of link then path of board.
    func shares() throws -> [String: [String: String]] {
        try queue.read { db in
            var shares: [String: [String: String]] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT id, peer_id, board_path FROM federation_shares") {
                shares[row["peer_id"], default: [:]][row["board_path"]] = row["id"]
            }
            return shares
        }
    }

    /// The shared boards where the users of a linked server may write, by number of link.
    func writableShares() throws -> [String: Set<String>] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT peer_id, board_path FROM federation_shares WHERE writable").reduce(into: [:]) {
                $0[$1["peer_id"], default: []].insert($1["board_path"])
            }
        }
    }

    /// - Parameter writable: `nil` leaves the shares that exist as they are, and makes the others read only.
    func setShares(of board: String, with links: Set<String>, writable: Bool? = nil) throws {
        try queue.write { db in
            let current = Set(try String.fetchAll(db, sql: "SELECT peer_id FROM federation_shares WHERE board_path = ?", arguments: [board]))
            for link in current.subtracting(links) {
                try db.execute(sql: "DELETE FROM federation_shares WHERE peer_id = ? AND board_path = ?", arguments: [link, board])
            }
            for link in links.subtracting(current) {
                try db.execute(sql: "INSERT INTO federation_shares (id, peer_id, board_path) VALUES (?, ?, ?)",
                               arguments: [UUID().uuidString.lowercased(), link, board])
            }
            if let writable {
                try db.execute(sql: "UPDATE federation_shares SET writable = ? WHERE board_path = ?", arguments: [writable, board])
            }
        }
    }

    func moveShares(from path: String, to newPath: String) throws {
        try queue.write { db in
            try db.execute(sql: "DELETE FROM federation_shares WHERE board_path = ?", arguments: [newPath])
            try db.execute(sql: "UPDATE federation_shares SET board_path = ? WHERE board_path = ?", arguments: [newPath, path])
        }
    }

    func removeShares(of board: String) throws {
        try queue.write { try $0.execute(sql: "DELETE FROM federation_shares WHERE board_path = ?", arguments: [board]) }
    }

    // MARK: - Invitations

    func add(_ invitation: StoredInvitation) throws {
        try protect()
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO federation_invitations (id, verifier, token_digest, address, status, created_at, expires_at) VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [invitation.id, invitation.verifier, invitation.tokenDigest, invitation.address.description, invitation.status.rawValue,
                                 invitation.createdAt.timeIntervalSince1970, invitation.expiresAt.timeIntervalSince1970])
        }
    }

    func invitation(_ id: String) throws -> StoredInvitation? {
        try queue.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM federation_invitations WHERE id = ?", arguments: [id]).flatMap(Self.invitation)
        }
    }

    /// Those that can still be used.
    func pendingInvitations(now: Date = Date()) throws -> [StoredInvitation] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM federation_invitations WHERE status = 'pending' AND expires_at > ? ORDER BY created_at",
                             arguments: [now.timeIntervalSince1970]).compactMap(Self.invitation)
        }
    }

    /// - Returns: `false` when there was nothing to cancel.
    func cancelInvitation(_ id: String) throws -> Bool {
        try queue.write { db in
            try db.execute(sql: "UPDATE federation_invitations SET status = 'cancelled' WHERE id = ? AND status = 'pending' AND expires_at > ?",
                           arguments: [id, Date().timeIntervalSince1970])
            return db.changesCount == 1
        }
    }

    private static func invitation(_ row: Row) -> StoredInvitation? {
        guard let address = ServerAddress(row["address"]), let status = StoredInvitation.Status(rawValue: row["status"]) else { return nil }
        return StoredInvitation(id: row["id"], verifier: row["verifier"], tokenDigest: row["token_digest"], address: address, status: status,
                                createdAt: Date(timeIntervalSince1970: row["created_at"]), expiresAt: Date(timeIntervalSince1970: row["expires_at"]))
    }

    // MARK: - Accounts

    /// Accounts of before, whose name is now reserved: nobody can log in with them.
    func reservedAccounts() throws -> [String] {
        try queue.read { db in
            try String.fetchAll(db, sql: "SELECT username FROM users WHERE username LIKE '%link:%' OR username LIKE '%peer:%'")
        }.filter(ReservedIdentifier.isReserved)
    }

    // MARK: - Files

    /// The database holds the secrets of the links from now on: like the identity key, only the
    /// account of the server may read it. A server that has no link keeps its files as they are.
    func protect() throws {
        try database.restrictToOwner()
    }
}
