//
//  WiredMigrations.swift
//  wired3
//

import Foundation
import GRDB

enum WiredMigrations {

    static func register(into migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v1_initial_schema") { db in
            try WiredMigrations.v1(db)
        }
        migrator.registerMigration("v2_fts5_file_search") { db in
            try WiredMigrations.v2(db)
        }
        migrator.registerMigration("v3_add_search_files_privilege") { db in
            try WiredMigrations.v3(db)
        }
        migrator.registerMigration("v4_add_password_salt") { db in
            try WiredMigrations.v4(db)
        }
        migrator.registerMigration("v5_add_search_boards_privilege") { db in
            try WiredMigrations.v5(db)
        }
        migrator.registerMigration("v6_banlist") { db in
            try WiredMigrations.v6(db)
        }
        migrator.registerMigration("v7_events") { db in
            try WiredMigrations.v7(db)
        }
        migrator.registerMigration("v8_add_sync_privileges") { db in
            try WiredMigrations.v8(db)
        }
        migrator.registerMigration("v9_add_attachment_upload_privilege") { db in
            try WiredMigrations.v9(db)
        }
        migrator.registerMigration("v10_add_file_metadata_privileges") { db in
            try WiredMigrations.v10(db)
        }
        migrator.registerMigration("v11_tracked_servers") { db in
            try WiredMigrations.v11(db)
        }
        migrator.registerMigration("v12_add_is_legacy") { db in
            try WiredMigrations.v12(db)
        }
        migrator.registerMigration("v13_offline_messages") { db in
            try WiredMigrations.v13(db)
        }
        migrator.registerMigration("v14_last_login_at") { db in
            try WiredMigrations.v14(db)
        }
        migrator.registerMigration("v15_last_nick") { db in
            try WiredMigrations.v15(db)
        }
        migrator.registerMigration("v16_offline_messages_encrypted") { db in
            try WiredMigrations.v16(db)
        }
        migrator.registerMigration("v17_offline_message_recipient_key") { db in
            try WiredMigrations.v17(db)
        }
        migrator.registerMigration("v18_offline_devices") { db in
            try WiredMigrations.v18(db)
        }
        migrator.registerMigration("v19_offline_device_kem_key") { db in
            try WiredMigrations.v19(db)
        }
        migrator.registerMigration("v20_no_offline_messages_for_guest") { db in
            try WiredMigrations.v20(db)
        }
        migrator.registerMigration("v21_no_limits_from_first_servers") { db in
            try WiredMigrations.v21(db)
        }
        migrator.registerMigration("v22_federation") { db in
            try WiredMigrations.v22(db)
        }
    }

    static func v2(_ db: Database) throws {
        // Add generation_id to "index" table for race-free full rebuilds.
        // Each rebuild stamps a new generation; old-generation rows are deleted
        // only after all new rows are inserted, so readers always see valid data.
        try db.alter(table: "index") { t in
            t.add(column: "generation_id", .integer).notNull().defaults(to: 0)
        }

        // FTS5 virtual table backed by the "index" content table.
        // Tokenizer: unicode61 with diacritic removal for accent-insensitive search.
        // Will fail gracefully on SQLite builds without FTS5 (e.g. some Linux distros).
        do {
            try db.execute(sql: """
                CREATE VIRTUAL TABLE IF NOT EXISTS file_search
                USING fts5(
                    name,
                    virtual_path,
                    content='index',
                    content_rowid='id',
                    tokenize='unicode61 remove_diacritics 2'
                )
            """)

            // Populate FTS5 from existing rows.
            try db.execute(sql: """
                INSERT INTO file_search(rowid, name, virtual_path)
                SELECT id, name, virtual_path FROM "index"
            """)

            // Synchronisation triggers: keep FTS5 in sync with the "index" table.
            try db.execute(sql: """
                CREATE TRIGGER IF NOT EXISTS index_ai
                AFTER INSERT ON "index" BEGIN
                    INSERT INTO file_search(rowid, name, virtual_path)
                    VALUES (new.id, new.name, new.virtual_path);
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER IF NOT EXISTS index_ad
                AFTER DELETE ON "index" BEGIN
                    INSERT INTO file_search(file_search, rowid, name, virtual_path)
                    VALUES ('delete', old.id, old.name, old.virtual_path);
                END
            """)
            try db.execute(sql: """
                CREATE TRIGGER IF NOT EXISTS index_au
                AFTER UPDATE ON "index" BEGIN
                    INSERT INTO file_search(file_search, rowid, name, virtual_path)
                    VALUES ('delete', old.id, old.name, old.virtual_path);
                    INSERT INTO file_search(rowid, name, virtual_path)
                    VALUES (new.id, new.name, new.virtual_path);
                END
            """)
        } catch {
            // FTS5 not compiled into this SQLite build.
            // IndexController detects this at runtime and falls back to LIKE-based search.
            print("[WiredMigrations] FTS5 unavailable — file search will use LIKE queries (\(error))")
        }
    }

    static func v3(_ db: Database) throws {
        // wired.account.file.search_files was defined in the spec but omitted from the
        // wired.account.privileges collection, so it was never seeded or synced for any
        // account. Backfill it now for every user and group, inheriting the value of
        // wired.account.file.get_info (the neighbouring privilege).

        try db.execute(sql: """
            INSERT OR IGNORE INTO user_privileges (name, value, user_id)
            SELECT 'wired.account.file.search_files', COALESCE(ref.value, 0), u.id
            FROM users u
            LEFT JOIN user_privileges ref
                ON ref.user_id = u.id AND ref.name = 'wired.account.file.get_info'
        """)

        try db.execute(sql: """
            INSERT OR IGNORE INTO group_privileges (name, value, group_id)
            SELECT 'wired.account.file.search_files', COALESCE(ref.value, 0), g.id
            FROM groups g
            LEFT JOIN group_privileges ref
                ON ref.group_id = g.id AND ref.name = 'wired.account.file.get_info'
        """)
    }

    static func v9(_ db: Database) throws {
        try db.execute(sql: """
            INSERT OR IGNORE INTO user_privileges (name, value, user_id)
            SELECT 'wired.account.attachment.upload', COALESCE(ref.value, 0), u.id
            FROM users u
            LEFT JOIN user_privileges ref
                ON ref.user_id = u.id AND ref.name = 'wired.account.transfer.upload_files'
        """)

        try db.execute(sql: """
            INSERT OR IGNORE INTO group_privileges (name, value, group_id)
            SELECT 'wired.account.attachment.upload', COALESCE(ref.value, 0), g.id
            FROM groups g
            LEFT JOIN group_privileges ref
                ON ref.group_id = g.id AND ref.name = 'wired.account.transfer.upload_files'
        """)
    }

    static func v10(_ db: Database) throws {
        try db.execute(sql: """
            INSERT OR IGNORE INTO user_privileges (name, value, user_id)
            SELECT 'wired.account.file.set_comment', COALESCE(ref.value, 0), u.id
            FROM users u
            LEFT JOIN user_privileges ref
                ON ref.user_id = u.id AND ref.name = 'wired.account.file.set_type'
        """)

        try db.execute(sql: """
            INSERT OR IGNORE INTO group_privileges (name, value, group_id)
            SELECT 'wired.account.file.set_comment', COALESCE(ref.value, 0), g.id
            FROM groups g
            LEFT JOIN group_privileges ref
                ON ref.group_id = g.id AND ref.name = 'wired.account.file.set_type'
        """)

        try db.execute(sql: """
            INSERT OR IGNORE INTO user_privileges (name, value, user_id)
            SELECT 'wired.account.file.set_label', COALESCE(ref.value, 0), u.id
            FROM users u
            LEFT JOIN user_privileges ref
                ON ref.user_id = u.id AND ref.name = 'wired.account.file.set_type'
        """)

        try db.execute(sql: """
            INSERT OR IGNORE INTO group_privileges (name, value, group_id)
            SELECT 'wired.account.file.set_label', COALESCE(ref.value, 0), g.id
            FROM groups g
            LEFT JOIN group_privileges ref
                ON ref.group_id = g.id AND ref.name = 'wired.account.file.set_type'
        """)
    }

    static func v11(_ db: Database) throws {
        try db.create(table: "tracked_servers", ifNotExists: true) { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("source_ip", .text).notNull().unique()
            t.column("display_ip", .text).notNull()
            t.column("port", .integer).notNull()
            t.column("url", .text).notNull()
            t.column("category", .text).notNull()
            t.column("is_tracker", .boolean).notNull()
            t.column("name", .text).notNull()
            t.column("description", .text).notNull()
            t.column("users", .integer).notNull()
            t.column("files_count", .integer).notNull()
            t.column("files_size", .integer).notNull()
            t.column("registered_at", .datetime).notNull()
            t.column("updated_at", .datetime)
            t.column("last_seen_at", .datetime).notNull()
            t.column("is_active", .boolean).notNull()
        }

        try db.create(index: "tracked_servers_last_seen_at",
                      on: "tracked_servers",
                      columns: ["last_seen_at"],
                      ifNotExists: true)
    }

    static func v12(_ db: Database) throws {
        try db.alter(table: "users") { t in
            t.add(column: "is_legacy", .boolean).notNull().defaults(to: false)
        }
        // Back-fill: any account that still has no salt and a 40-char (SHA1) hash is legacy.
        try db.execute(sql: """
            UPDATE users SET is_legacy = 1
            WHERE (password_salt IS NULL OR password_salt = '')
              AND length(password) = 40
        """)
    }

    // SECURITY (FINDING_A_004): Add password_salt column for salted SHA-256 hashing
    static func v4(_ db: Database) throws {
        try db.alter(table: "users") { t in
            t.add(column: "password_salt", .text)
        }
    }

    static func v5(_ db: Database) throws {
        try db.execute(sql: """
            INSERT OR IGNORE INTO user_privileges (name, value, user_id)
            SELECT 'wired.account.board.search_boards', COALESCE(ref.value, 0), u.id
            FROM users u
            LEFT JOIN user_privileges ref
                ON ref.user_id = u.id AND ref.name = 'wired.account.board.read_boards'
        """)

        try db.execute(sql: """
            INSERT OR IGNORE INTO group_privileges (name, value, group_id)
            SELECT 'wired.account.board.search_boards', COALESCE(ref.value, 0), g.id
            FROM groups g
            LEFT JOIN group_privileges ref
                ON ref.group_id = g.id AND ref.name = 'wired.account.board.read_boards'
        """)
    }

    static func v6(_ db: Database) throws {
        try db.create(table: "banlist", ifNotExists: true) { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("ip_pattern", .text).notNull().unique()
            t.column("expiration_date", .datetime)
        }
    }

    static func v7(_ db: Database) throws {
        try db.create(table: "events", ifNotExists: true) { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("event_code", .integer).notNull()
            t.column("parameters_text", .text)
            t.column("time", .datetime).notNull()
            t.column("nick", .text).notNull()
            t.column("login", .text).notNull()
            t.column("ip", .text).notNull()
        }

        try db.create(index: "events_time", on: "events", columns: ["time"], ifNotExists: true)
        try db.create(index: "events_nick", on: "events", columns: ["nick"], ifNotExists: true)
        try db.create(index: "events_login", on: "events", columns: ["login"], ifNotExists: true)
        try db.create(index: "events_ip", on: "events", columns: ["ip"], ifNotExists: true)
    }

    static func v8(_ db: Database) throws {
        try db.execute(sql: """
            INSERT OR IGNORE INTO user_privileges (name, value, user_id)
            SELECT 'wired.account.file.sync.sync_files', COALESCE(ref.value, 0), u.id
            FROM users u
            LEFT JOIN user_privileges ref
                ON ref.user_id = u.id AND ref.name = 'wired.account.file.get_info'
        """)

        try db.execute(sql: """
            INSERT OR IGNORE INTO group_privileges (name, value, group_id)
            SELECT 'wired.account.file.sync.sync_files', COALESCE(ref.value, 0), g.id
            FROM groups g
            LEFT JOIN group_privileges ref
                ON ref.group_id = g.id AND ref.name = 'wired.account.file.get_info'
        """)

        try db.execute(sql: """
            INSERT OR IGNORE INTO user_privileges (name, value, user_id)
            SELECT 'wired.account.file.sync.delete_remote', COALESCE(ref.value, 0), u.id
            FROM users u
            LEFT JOIN user_privileges ref
                ON ref.user_id = u.id AND ref.name = 'wired.account.file.delete_files'
        """)

        try db.execute(sql: """
            INSERT OR IGNORE INTO group_privileges (name, value, group_id)
            SELECT 'wired.account.file.sync.delete_remote', COALESCE(ref.value, 0), g.id
            FROM groups g
            LEFT JOIN group_privileges ref
                ON ref.group_id = g.id AND ref.name = 'wired.account.file.delete_files'
        """)
    }

    // swiftlint:disable:next function_body_length
    static func v1(_ db: Database) throws {

        // ── users ───────────────────────────────────────────────────────────
        try db.create(table: "users", ifNotExists: true) { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("username", .text).notNull().unique()
            t.column("password", .text).notNull()
            t.column("full_name", .text)
            t.column("identity", .text).unique()
            t.column("comment", .text)
            t.column("creation_time", .datetime)
            t.column("modification_time", .datetime)
            t.column("login_time", .datetime)
            t.column("edited_by", .text)
            t.column("downloads", .integer)
            t.column("download_transferred", .integer)
            t.column("uploads", .integer)
            t.column("upload_transferred", .integer)
            t.column("group", .text)
            t.column("groups", .text)
            t.column("color", .text)
            t.column("files", .text)
            t.column("offline_public_key", .blob)
            t.column("offline_key_id", .text)
            t.column("offline_crypto", .text)
        }

        // ── groups ──────────────────────────────────────────────────────────
        try db.create(table: "groups", ifNotExists: true) { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("name", .text).notNull().unique()
            t.column("color", .text)
        }

        // ── user_privileges ─────────────────────────────────────────────────
        try db.create(table: "user_privileges", ifNotExists: true) { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("name", .text).notNull()
            t.column("value", .boolean).notNull()
            t.column("user_id", .integer).notNull()
                .references("users", onDelete: .cascade)
            t.uniqueKey(["name", "user_id"])
        }

        // ── group_privileges ────────────────────────────────────────────────
        try db.create(table: "group_privileges", ifNotExists: true) { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("name", .text).notNull()
            t.column("value", .boolean).notNull()
            t.column("group_id", .integer).notNull()
                .references("groups", onDelete: .cascade)
            t.uniqueKey(["name", "group_id"])
        }

        // ── chats ───────────────────────────────────────────────────────────
        try db.create(table: "chats", ifNotExists: true) { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("chatID", .integer).notNull()
            t.column("name", .text)
            t.column("topic", .text).notNull()
            t.column("topicNick", .text).notNull()
            t.column("topicTime", .datetime).notNull()
            t.column("creationNick", .text).notNull()
            t.column("creationTime", .datetime).notNull()
        }

        // ── index ───────────────────────────────────────────────────────────
        try db.create(table: "index", ifNotExists: true) { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("name", .text).notNull()
            t.column("virtual_path", .text).notNull()
            t.column("real_path", .text).notNull()
            t.column("alias", .boolean).notNull()
        }

        // ── index (B-tree, real_path lookup) ────────────────────────────────
        try db.create(
            index: "index_real_path",
            on: "index",
            columns: ["real_path"],
            ifNotExists: true
        )

        // ── offline_messages ────────────────────────────────────────────────
        try db.create(table: "offline_messages", ifNotExists: true) { t in
            t.column("id", .text).primaryKey()   // UUID stocké en texte
            t.column("sender_identity", .text).notNull()
            t.column("recipient_identity", .text).notNull()
            t.column("ciphertext", .blob).notNull()
            t.column("nonce", .blob).notNull()
            t.column("wrapped_key_recipient", .blob).notNull()
            t.column("wrapped_key_sender", .blob)
            t.column("recipient_key_id", .text)
            t.column("created_at", .datetime).notNull()
            t.column("expires_at", .datetime).notNull()
            t.column("delivered_at", .datetime)
            t.column("acked_at", .datetime)
        }
        try db.create(
            index: "offline_messages_recipient_index",
            on: "offline_messages",
            columns: ["recipient_identity"],
            ifNotExists: true
        )
        try db.create(
            index: "offline_messages_expires_index",
            on: "offline_messages",
            columns: ["expires_at"],
            ifNotExists: true
        )

        // Security: per-recipient limit (100 messages) to prevent storage DoS
        try db.execute(sql: """
            CREATE TRIGGER IF NOT EXISTS offline_messages_per_recipient_limit
            BEFORE INSERT ON offline_messages
            BEGIN
                SELECT RAISE(ABORT, 'per-recipient offline message limit exceeded')
                WHERE (SELECT COUNT(*) FROM offline_messages
                       WHERE recipient_identity = NEW.recipient_identity) >= 100;
            END;
        """)
    }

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

    // v21: The first servers gave the administrator every field of an account with the value 1, its
    //      limits included. They did nothing then; applied, they would mean one byte per second. Nobody
    //      types such a speed: where both speeds are 1, the four limits come from there.
    static func v21(_ db: Database) throws {
        for (table, owner) in [("user_privileges", "user_id"), ("group_privileges", "group_id")] {
            try db.execute(sql: """
                UPDATE \(table) SET value = 0
                WHERE name IN ('wired.account.transfer.download_limit', 'wired.account.transfer.upload_limit',
                               'wired.account.transfer.download_speed_limit', 'wired.account.transfer.upload_speed_limit')
                  AND value = 1
                  AND \(owner) IN (SELECT \(owner) FROM \(table) WHERE name = 'wired.account.transfer.download_speed_limit' AND value = 1)
                  AND \(owner) IN (SELECT \(owner) FROM \(table) WHERE name = 'wired.account.transfer.upload_speed_limit' AND value = 1)
                """)
        }
    }

    // v20: Older servers accepted a key for the guest account, and v18 carried it over. Messages
    //      were still stored for it, that no session can be sent any more.
    static func v20(_ db: Database) throws {
        try OfflineDevices.deleteAll(of: "guest", db)
        try db.execute(sql: "UPDATE users SET offline_public_key = NULL, offline_key_id = NULL WHERE username = 'guest'")
    }

    // v19: A device may also have a post-quantum key (ML-KEM-768) for its offline messages.
    static func v19(_ db: Database) throws {
        try db.alter(table: "offline_devices") { t in
            t.add(column: "kem_public_key", .blob)
        }
    }

    // v18: Remember one key per device, and identify messages so that clients can confirm them.
    static func v18(_ db: Database) throws {
        try db.create(table: "offline_devices") { t in
            t.column("username", .text).notNull()
            t.column("public_key", .blob).notNull()
            t.column("last_seen_at", .real).notNull()
            t.primaryKey(["username", "public_key"])
        }
        try db.execute(sql: """
            INSERT OR IGNORE INTO offline_devices (username, public_key, last_seen_at)
            SELECT username, offline_public_key, COALESCE(last_login_at, 0) FROM users
            WHERE username IS NOT NULL AND length(offline_public_key) = 32
        """)

        try db.alter(table: "offline_messages") { t in
            t.add(column: "message_id", .text)
        }
        for id in try Int64.fetchAll(db, sql: "SELECT id FROM offline_messages") {
            try db.execute(sql: "UPDATE offline_messages SET message_id = ? WHERE id = ?",
                           arguments: [UUID().uuidString, id])
        }
    }

    // v17: Record which key a message was encrypted for, so that it waits for the device able to
    //      read it. The limit applies per key: an abandoned device must not block the account.
    static func v17(_ db: Database) throws {
        try db.alter(table: "offline_messages") { t in
            t.add(column: "recipient_key", .blob)
        }
        try db.execute(sql: "DROP TRIGGER IF EXISTS offline_messages_per_recipient_limit")
        try db.execute(sql: """
            CREATE TRIGGER offline_messages_per_recipient_limit
            BEFORE INSERT ON offline_messages
            BEGIN
                SELECT RAISE(ABORT, 'per-recipient offline message limit exceeded')
                WHERE (SELECT COUNT(*) FROM offline_messages
                       WHERE recipient_login = NEW.recipient_login
                         AND recipient_key IS NEW.recipient_key) >= 100
                   OR (SELECT COUNT(*) FROM offline_messages
                       WHERE recipient_login = NEW.recipient_login) >= 1000;
            END;
        """)
    }

    static func v16(_ db: Database) throws {
        try db.alter(table: "offline_messages") { t in
            t.add(column: "is_encrypted", .integer).notNull().defaults(to: 0)
        }
    }

    // v15: Persist the user's last known chat nick so the offline user list can show it.
    static func v15(_ db: Database) throws {
        try db.alter(table: "users") { t in
            t.add(column: "last_nick", .text)
        }
    }

    // v14: Add last_login_at to users so we can filter the offline user list to recent accounts.
    static func v14(_ db: Database) throws {
        try db.alter(table: "users") { t in
            t.add(column: "last_login_at", .real)
        }
    }

    // v13: Replace the speculative E2E-encrypted offline_messages schema (never used)
    //      with a simple plaintext table that matches our actual implementation.
    static func v13(_ db: Database) throws {
        try db.execute(sql: "DROP TRIGGER IF EXISTS offline_messages_per_recipient_limit")
        try db.execute(sql: "DROP INDEX IF EXISTS offline_messages_recipient_index")
        try db.execute(sql: "DROP INDEX IF EXISTS offline_messages_expires_index")
        try db.execute(sql: "DROP TABLE IF EXISTS offline_messages")

        try db.create(table: "offline_messages") { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("sender_login", .text).notNull()
            t.column("recipient_login", .text).notNull()
            t.column("body", .text).notNull()
            t.column("sent_at", .datetime).notNull()
        }
        try db.create(
            index: "offline_messages_recipient_index",
            on: "offline_messages",
            columns: ["recipient_login"]
        )

        // Limit: max 100 queued messages per recipient to prevent storage DoS
        try db.execute(sql: """
            CREATE TRIGGER offline_messages_per_recipient_limit
            BEFORE INSERT ON offline_messages
            BEGIN
                SELECT RAISE(ABORT, 'per-recipient offline message limit exceeded')
                WHERE (SELECT COUNT(*) FROM offline_messages
                       WHERE recipient_login = NEW.recipient_login) >= 100;
            END;
        """)
    }
}
