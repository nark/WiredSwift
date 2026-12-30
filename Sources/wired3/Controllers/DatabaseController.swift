//
//  DatabaseController.swift
//  wired3
//
//  Created by Rafael Warnault on 20/03/2021.
//

import Foundation
import WiredSwift
import GRDB
#if os(Linux)
import CSQLite
#else
import SQLite3
#endif

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// How long a connection waits for another one to finish writing.
let sharedDatabaseTimeout: TimeInterval = 10

/// Opens another connection to the database of the server, which waits while the file is in use.
func openSharedDatabase(_ path: String, _ db: inout OpaquePointer?) -> Int32 {
    let result = sqlite3_open(path, &db)
    if result == SQLITE_OK { sqlite3_busy_timeout(db, Int32(sharedDatabaseTimeout * 1000)) }
    return result
}

/// Owns the GRDB `DatabaseQueue` and runs all registered schema migrations.
///
/// Every controller that needs database access receives a reference to the single
/// shared `DatabaseController` instance that `AppController` creates at startup.
public class DatabaseController {
    let baseURL: URL
    public private(set) var dbQueue: DatabaseQueue!

    /// Creates a new `DatabaseController` for the database at `baseURL`.
    ///
    /// - Parameters:
    ///   - baseURL: File URL of the SQLite database file.
    ///   - spec: The P7 protocol specification (reserved for future use).
    public init(baseURL: URL, spec: P7Spec) {
        self.baseURL = baseURL
    }

    /// Open the SQLite database and run all pending GRDB migrations.
    ///
    /// Enables WAL journal mode, foreign-key enforcement, and NORMAL synchronous
    /// writes for a good balance of durability and performance.
    ///
    /// - Returns: `true` if the database was opened and migrated successfully,
    ///   `false` otherwise (error is logged).
    @discardableResult
    public func initDatabase() -> Bool {
        do {
            var config = Configuration()
            config.label = "wired3"
            // Other connections write to the same file: wait for them instead of failing.
            config.busyMode = .timeout(sharedDatabaseTimeout)
            config.defaultTransactionKind = .immediate
            config.prepareDatabase { db in
                try db.execute(sql: "PRAGMA foreign_keys = ON")
                try db.execute(sql: "PRAGMA journal_mode = WAL")
                try db.execute(sql: "PRAGMA synchronous = NORMAL")
            }
            dbQueue = try DatabaseQueue(path: baseURL.path, configuration: config)

            var migrator = DatabaseMigrator()
            WiredMigrations.register(into: &migrator)
            try migrator.migrate(dbQueue)

            // Checkpoint and truncate the WAL from any previous run before we start.
            // On a fresh server start there are no active readers, so TRUNCATE is safe.
            // This prevents accumulated stale FTS5 shadow-table writes in the WAL from
            // causing SQLITE_IOERR on the first write transaction after a crash.
            try dbQueue.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            }

            Logger.info("Database opened at \(baseURL.path)")
            return true
        } catch {
            Logger.error("Cannot open database: \(error)")
            return false
        }
    }

    /// Makes the database, and what SQLite and the snapshots keep beside it, readable by the account
    /// of the server alone. SQLite gives the files it creates later the mode of the database.
    func restrictToOwner() throws {
        guard !isRestrictedToOwner else { return }
        for path in [baseURL.path, baseURL.path + "-wal", baseURL.path + "-shm", snapshotURL.path]
        where FileManager.default.fileExists(atPath: path) {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        }
    }

    private var isRestrictedToOwner: Bool {
        let mode = (try? FileManager.default.attributesOfItem(atPath: baseURL.path))?[.posixPermissions] as? NSNumber
        return mode.map { $0.intValue & 0o077 == 0 } ?? false
    }

    public var snapshotURL: URL {
        baseURL.appendingPathExtension("bak")
    }

    public func createSnapshot(at destinationURL: URL? = nil) throws {
        let destinationURL = destinationURL ?? snapshotURL
        let directoryURL = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let tmpURL = destinationURL.appendingPathExtension("tmp")
        try? FileManager.default.removeItem(at: tmpURL)

        // The previous snapshot stays in place until the new one is complete.
        do {
            // Never more open than the database it copies, from the first instant.
            if isRestrictedToOwner { try PrivateFile.create(Data(), atPath: tmpURL.path) }
            let destination = try DatabaseQueue(path: tmpURL.path)
            try dbQueue.backup(to: destination)
            try destination.close()

            // Unlike FileManager, rename replaces the destination atomically.
            guard rename(tmpURL.path, destinationURL.path) == 0 else {
                throw CocoaError(.fileWriteUnknown, userInfo: [
                    NSFilePathErrorKey: destinationURL.path,
                    NSLocalizedDescriptionKey: String(cString: strerror(errno))
                ])
            }
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
            throw error
        }
    }
}
