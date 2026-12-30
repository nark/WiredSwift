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
}
