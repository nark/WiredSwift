//
//  OfflineDevices.swift
//  wired3
//

import Foundation
import GRDB

/// Public keys of the devices on which each user receives offline messages.
enum OfflineDevices {
    /// Devices kept for one account. The least recently used ones are forgotten first.
    static let maxPerAccount = 10
    /// An unused device is forgotten after this delay, unless it is the last one of the account.
    static let unusedLifetime: TimeInterval = 90 * 24 * 3600

    /// Records that `username` uses the device owning `key`, then forgets its outdated devices.
    static func register(_ key: Data, of username: String, at date: Date = Date(), _ db: Database) throws {
        try db.execute(sql: """
            INSERT INTO offline_devices (username, public_key, last_seen_at) VALUES (?, ?, ?)
            ON CONFLICT (username, public_key) DO UPDATE SET last_seen_at = excluded.last_seen_at
        """, arguments: [username, key, date.timeIntervalSince1970])

        let devices = try Row.fetchAll(db, sql: """
            SELECT public_key, last_seen_at FROM offline_devices
            WHERE username = ? ORDER BY last_seen_at DESC, rowid DESC
        """, arguments: [username])
        let oldest = date.addingTimeInterval(-unusedLifetime).timeIntervalSince1970

        for (index, device) in devices.enumerated() where index > 0 {
            let lastSeen: Double = device["last_seen_at"]
            guard index >= maxPerAccount || lastSeen < oldest else { continue }
            let key: Data = device["public_key"]
            try db.execute(sql: "DELETE FROM offline_devices WHERE username = ? AND public_key = ?",
                           arguments: [username, key])
            // Nobody can read these copies any more.
            try db.execute(sql: "DELETE FROM offline_messages WHERE recipient_login = ? AND recipient_key = ?",
                           arguments: [username, key])
        }
    }

    /// Marks a device as used now.
    static func touch(_ key: Data, of username: String, _ db: Database) throws {
        try db.execute(sql: "UPDATE offline_devices SET last_seen_at = ? WHERE username = ? AND public_key = ?",
                       arguments: [Date().timeIntervalSince1970, username, key])
    }

    /// Returns the keys of `username`, most recently used first.
    static func keys(of username: String, _ db: Database) throws -> [Data] {
        try Data.fetchAll(db, sql: """
            SELECT public_key FROM offline_devices WHERE username = ? ORDER BY last_seen_at DESC, rowid DESC
        """, arguments: [username])
    }

    static func deleteAll(of username: String, _ db: Database) throws {
        try db.execute(sql: "DELETE FROM offline_devices WHERE username = ?", arguments: [username])
        try db.execute(sql: "DELETE FROM offline_messages WHERE recipient_login = ?", arguments: [username])
    }

    static func rename(_ username: String, to newName: String, _ db: Database) throws {
        try deleteAll(of: newName, db)
        try db.execute(sql: "UPDATE offline_devices SET username = ? WHERE username = ?", arguments: [newName, username])
        try db.execute(sql: "UPDATE offline_messages SET recipient_login = ? WHERE recipient_login = ?",
                       arguments: [newName, username])
        try db.execute(sql: "UPDATE offline_messages SET sender_login = ? WHERE sender_login = ?",
                       arguments: [newName, username])
    }
}
