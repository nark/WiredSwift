import Foundation
import GRDB

extension WiredMigrations {
    // v22: Links with other servers. A link and its secret, the boards shared through it, and the
    //      invitations: an invitation used or cancelled is kept a while, to say so if it comes back.
    static func v22(_ db: Database) throws {
        try db.create(table: "federation_peers") { t in
            t.column("id", .text).primaryKey()
            t.column("secret", .blob).notNull()
            t.column("name", .text).notNull()
            t.column("address", .text).notNull()
            t.column("fingerprint", .text).notNull().unique()
            t.column("fingerprint_pq", .text).notNull()
            t.column("status", .text).notNull()
            t.column("created_at", .real).notNull()
            t.column("unlinked_at", .real)
            t.column("shown", .boolean).notNull()
            t.column("offered", .integer).notNull().defaults(to: 0)
            t.column("branch_name", .text).notNull()
            t.column("branch_owner", .text).notNull().defaults(to: "")
            t.column("branch_group", .text).notNull().defaults(to: "")
            t.column("branch_owner_read", .boolean).notNull().defaults(to: true)
            t.column("branch_group_read", .boolean).notNull().defaults(to: true)
            t.column("branch_everyone_read", .boolean).notNull().defaults(to: true)
        }
        try db.create(table: "federation_shares") { t in
            t.column("id", .text).primaryKey()
            t.column("peer_id", .text).notNull().references("federation_peers", onDelete: .cascade, onUpdate: .cascade)
            t.column("board_path", .text).notNull()
            t.uniqueKey(["peer_id", "board_path"])
        }
        try db.create(table: "federation_invitations") { t in
            t.column("id", .text).primaryKey()
            t.column("verifier", .text).notNull()
            t.column("address", .text).notNull()
            t.column("status", .text).notNull()
            t.column("created_at", .real).notNull()
            t.column("expires_at", .real).notNull()
        }
    }

    // v24: Whether the users of a linked server may write in a board shared with it. What was shared
    //      before stays read only.
    static func v24(_ db: Database) throws {
        try db.alter(table: "federation_shares") { t in
            t.add(column: "writable", .boolean).notNull().defaults(to: false)
        }
    }

    // v25: Public chats shared with linked servers, and those of their users who may not come back in
    //      them. Somebody is known by what their server gave to stand for their account; the name is for
    //      the administrator.
    static func v25(_ db: Database) throws {
        try db.create(table: "federation_chats") { t in
            t.column("id", .text).primaryKey()
            t.column("peer_id", .text).notNull().references("federation_peers", onDelete: .cascade, onUpdate: .cascade)
            t.column("chat_id", .integer).notNull()
            t.column("writable", .boolean).notNull()
            t.uniqueKey(["peer_id", "chat_id"])
        }
        try db.create(table: "federation_bans") { t in
            t.column("name", .text).primaryKey()
            t.column("fingerprint", .text).notNull()
            t.column("author", .blob).notNull()
            t.column("expiration_date", .datetime)
            t.uniqueKey(["fingerprint", "author"])
        }
    }

    // v26: What the users of this server wrote on linked ones: the other server says who wrote what it
    //      shows, and is not believed when it names somebody of here. Only a digest of the texts is kept.
    static func v26(_ db: Database) throws {
        try db.create(table: "federation_written") { t in
            t.column("fingerprint", .text).notNull()
            t.column("uuid", .text).notNull()
            t.column("user_id", .integer).notNull()
            t.column("nick", .text).notNull()
            t.column("digests", .blob).notNull()
            t.column("written_at", .real).notNull()
            t.primaryKey(["fingerprint", "uuid"])
        }
    }

    // v27: Whether an administrator hid what a linked server shares. Links that are not shown stay so.
    static func v27(_ db: Database) throws {
        try db.alter(table: "federation_peers") { t in
            t.add(column: "hidden", .boolean).notNull().defaults(to: false)
        }
    }

    // v28: The versions of what was written on linked servers are told apart. Which is the last is not known for
    //      what is there: all of them are accepted until the next change.
    static func v28(_ db: Database) throws {
        for row in try Row.fetchAll(db, sql: "SELECT rowid, digests FROM federation_written") {
            let digests: Data = row["digests"], id: Int64 = row["rowid"]
            try db.execute(sql: "UPDATE federation_written SET digests = ? WHERE rowid = ?", arguments: [WrittenText.converted(digests), id])
        }
    }

    // v29: This right had no effect until now, and many have it without knowing. With it, somebody is seen under the
    //      name of their account, often their real one: an administrator gives it again to those it is meant for.
    static func v29(_ db: Database) throws {
        for table in ["user_privileges", "group_privileges"] {
            try db.execute(sql: "UPDATE \(table) SET value = 0 WHERE name = 'wired.account.user.cannot_set_nick'")
        }
    }

    // v30: Whoever accepts an invitation shows its token, and not only what is kept of it. What is needed for that is
    //      not known for those that are there: they are cancelled.
    static func v30(_ db: Database) throws {
        try db.alter(table: "federation_invitations") { t in
            t.add(column: "token_digest", .blob).notNull().defaults(to: Data())
        }
        try db.execute(sql: "UPDATE federation_invitations SET status = 'cancelled' WHERE status = 'pending'")
    }
}
