//
//  TransferLimits.swift
//  wired3
//

import Foundation
import GRDB

/// How many transfers may run at once, and how fast they may go together. Zero means no limit.
///
/// Speeds are in bytes per second, and count the bytes of the files: neither the encryption nor the
/// protocol around them.
struct TransferLimits: Equatable {
    var downloads: UInt32 = 0
    var uploads: UInt32 = 0
    var downloadSpeed: UInt32 = 0
    var uploadSpeed: UInt32 = 0

    static let none = TransferLimits()

    /// The fields of an account that hold its limits.
    static let accountFields: [String: WritableKeyPath<TransferLimits, UInt32>] = [
        "wired.account.transfer.download_limit": \.downloads,
        "wired.account.transfer.upload_limit": \.uploads,
        "wired.account.transfer.download_speed_limit": \.downloadSpeed,
        "wired.account.transfer.upload_speed_limit": \.uploadSpeed
    ]

    func count(of type: Transfer.TransferType) -> Int {
        Int(type == .download ? downloads : uploads)
    }

    func speed(of type: Transfer.TransferType) -> UInt32 {
        type == .download ? downloadSpeed : uploadSpeed
    }

    /// Lowers each limit to `value` when it is stricter.
    mutating func restrict(_ limit: WritableKeyPath<TransferLimits, UInt32>, to value: UInt32) {
        guard value > 0 else { return }
        self[keyPath: limit] = self[keyPath: limit] == 0 ? value : min(self[keyPath: limit], value)
    }

    /// Reads the limits kept in the table of privileges of a user or a group.
    static func read(from table: String, owner column: String, id: Int64, _ db: Database) throws -> TransferLimits {
        var limits = TransferLimits.none
        // `table` and `column` are constants of this program.
        let rows = try Row.fetchAll(db, sql: "SELECT name, value FROM \(table) WHERE \(column) = ? AND name LIKE ?",
                                    arguments: [id, "wired.account.transfer.%_limit"])
        for row in rows {
            guard let name = row["name"] as String?, let field = accountFields[name],
                  let value = Int64.fromDatabaseValue(row["value"]) else { continue }
            limits.restrict(field, to: UInt32(clamping: value))
        }
        return limits
    }
}
