import Foundation
import GRDB

/// The shared folders in the database.
extension FederationStore {
    /// By number of link.
    func folderShares() throws -> [String: [FolderShare]] {
        try queue.read { db in
            var shares: [String: [FolderShare]] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT id, peer_id, path, restricted FROM federation_folders ORDER BY path") {
                shares[row["peer_id"], default: []].append(FolderShare(id: row["id"], path: row["path"], isRestricted: row["restricted"]))
            }
            return shares
        }
    }

    /// Removes some shares, adds or changes others, together.
    func changeFolderShares(removing removed: [String] = [], writing written: [(link: String, share: FolderShare)] = []) throws {
        try queue.write { db in
            // Those that move give their path away first: one may take that of another.
            for id in removed + written.map(\.share.id) { try db.execute(sql: "DELETE FROM federation_folders WHERE id = ?", arguments: [id]) }
            for (link, share) in written {
                try db.execute(sql: "INSERT INTO federation_folders (id, peer_id, path, restricted) VALUES (?, ?, ?, ?)",
                               arguments: [share.id, link, share.path, share.isRestricted])
            }
        }
    }

    func setOfferedFolders(_ count: Int, of id: String) throws {
        try queue.write { try $0.execute(sql: "UPDATE federation_peers SET offered_folders = ? WHERE id = ?", arguments: [count, id]) }
    }

    // MARK: - Downloads

    /// - Parameter isComplete: Whether the file went to its end: only then is it counted. Its bytes always are.
    func noteDownload(by id: String, bytes: UInt64, isComplete: Bool) throws {
        try queue.write { db in
            try db.execute(sql: "UPDATE federation_peers SET downloads = downloads + ?, downloaded = downloaded + ? WHERE id = ?",
                           arguments: [isComplete ? 1 : 0, Int64(clamping: bytes), id])
        }
    }

    func downloads(by id: String) throws -> (files: UInt64, bytes: UInt64) {
        try queue.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT downloads, downloaded FROM federation_peers WHERE id = ?", arguments: [id])
            return (UInt64(clamping: row?["downloads"] as Int64? ?? 0), UInt64(clamping: row?["downloaded"] as Int64? ?? 0))
        }
    }
}
