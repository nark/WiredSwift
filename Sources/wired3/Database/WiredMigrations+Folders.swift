import GRDB

extension WiredMigrations {
    // Folders shared with linked servers. How many a linked server shares, and what it downloaded here.
    static func addSharedFolders(_ db: Database) throws {
        try db.create(table: "federation_folders") { t in
            t.column("id", .text).primaryKey()
            t.column("peer_id", .text).notNull().references("federation_peers", onDelete: .cascade, onUpdate: .cascade)
            t.column("path", .text).notNull()
            t.column("restricted", .boolean).notNull()
            t.uniqueKey(["peer_id", "path"])
        }
        try db.alter(table: "federation_peers") { t in
            t.add(column: "offered_folders", .integer).notNull().defaults(to: 0)
            t.add(column: "downloads", .integer).notNull().defaults(to: 0)
            t.add(column: "downloaded", .integer).notNull().defaults(to: 0)
        }
    }
}
