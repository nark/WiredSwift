//
//  IndexController.swift
//  wired3
//

import Foundation
import GRDB
import WiredSwift

/// Maintains the SQLite-backed file search index and handles `wired.file.search_files` requests.
///
/// Runs full filesystem traversals on a serial `indexQueue` and supports periodic reindexing,
/// cooperative cancellation, and FTS5-accelerated search with a LIKE-based fallback.
public class IndexController: TableController {

    let filesController: FilesController

    // ── Public stats (read from any thread; written only from indexQueue) ──
    public private(set) var totalFilesSize: UInt64        = 0
    public private(set) var totalFilesCount: UInt64       = 0
    public private(set) var totalDirectoriesCount: UInt64 = 0

    // ── FTS5 availability (set once in init, read-only afterwards) ──────────
    public internal(set) var hasFTS5: Bool = false

    /// The most items one search answers with.
    static let maximumResults = 1000

    // ── Private state (accessed only from indexQueue) ───────────────────────
    // Serial queue: serialises rebuilds and unit updates (addIndex/removeIndex).
    private let indexQueue = DispatchQueue(label: "wired3.index", qos: .utility)
    private var currentGeneration: Int64 = 0
    private var isIndexing: Bool = false
    private var startupCheckDone = false
    // When a rebuild is running and another request arrives, set this flag so
    // exactly one extra rebuild is scheduled after the current one finishes.
    private var pendingRebuild: Bool = false

    // ── Retry after a failed rebuild (accessed only from indexQueue) ─────────
    // Delays before each successive retry; the last one repeats until a rebuild
    // succeeds. Avoids a busy loop when the database stays unwritable (disk full…).
    var rebuildRetryDelays: [TimeInterval] = [5, 30, 300]
    private var consecutiveFailures = 0
    private var retryWorkItem: DispatchWorkItem?

    // ── Cancellation flag — may be written from any thread (signal handler),
    //    read from indexQueue inside the traversal loop.
    //    Protected by cancelLock so there is no data race.
    private let cancelLock = NSLock()
    private var _cancelCurrentRebuild = false
    private var cancelCurrentRebuild: Bool {
        get { cancelLock.withLock { _cancelCurrentRebuild } }
        set { cancelLock.withLock { _cancelCurrentRebuild = newValue } }
    }

    // ── Periodic reindex timer (accessed only from indexQueue) ───────────────
    // Fires every `reindexInterval` seconds. 0 = disabled.
    private var reindexTimer: DispatchSourceTimer?
    private var reindexInterval: TimeInterval = 0

    // ── Init ─────────────────────────────────────────────────────────────────

    /// Creates a new `IndexController` and probes for FTS5 availability.
    ///
    /// - Parameters:
    ///   - databaseController: The shared database controller.
    ///   - filesController: The files controller providing the root path and virtual-path mapping.
    public init(databaseController: DatabaseController, filesController: FilesController) {
        self.filesController = filesController
        super.init(databaseController: databaseController)
        self.hasFTS5 = detectFTS5()
        if hasFTS5 {
            Logger.info("IndexController: FTS5 search index available")
        } else {
            Logger.warning("IndexController: FTS5 not available — using LIKE-based search")
        }
    }

    // MARK: - Public API

    /// Configure the automatic periodic reindex interval.
    /// Pass 0 to disable. Thread-safe; safe to call from any thread including reloadConfig().
    /// The new interval takes effect immediately (the existing timer is cancelled and a new
    /// one is armed with a fresh `interval`-second countdown).
    public func configure(reindexInterval interval: TimeInterval) {
        indexQueue.async { [weak self] in
            self?.schedulePeriodicReindex(interval: interval)
        }
    }

    /// Schedule a full filesystem rebuild. Thread-safe; deduplicates concurrent calls.
    public func indexFiles() {
        indexQueue.async { [weak self] in
            guard let self else { return }
            if self.isIndexing {
                // A rebuild is running — note that one more is needed after it.
                self.pendingRebuild = true
                return
            }
            self.performFullRebuild()
        }
    }

    /// Cancel any in-progress rebuild and start a fresh one immediately.
    /// Thread-safe; safe to call from a signal handler via DispatchSource.
    ///
    /// Cancellation is cooperative: the running traversal loop checks
    /// `cancelCurrentRebuild` between directory entries and exits early.
    /// A new rebuild is queued on `indexQueue` and starts as soon as the
    /// cancelled one has cleaned up.
    public func forceReindex() {
        // Signal the traversal loop to stop. This write is visible to the
        // loop because both sides go through cancelLock.
        cancelCurrentRebuild = true

        // Queue the fresh rebuild on indexQueue. It will execute after the
        // cancelled rebuild's defer block runs (isIndexing reset etc.).
        indexQueue.async { [weak self] in
            guard let self else { return }
            // Reset the cancellation flag so the new rebuild runs normally.
            self.cancelCurrentRebuild = false
            // Discard any stacked pending rebuild — we're doing it right now.
            self.pendingRebuild = false
            self.performFullRebuild()
        }
    }

    /// Index a single newly-created file or directory. Thread-safe.
    public func addIndex(forPath realPath: String) {
        indexQueue.async { [weak self] in
            guard let self else { return }
            self.indexPath(realPath: realPath, generation: self.currentGeneration)
        }
    }

    /// Remove a single entry from the index. Thread-safe.
    public func removeIndex(forPath realPath: String) {
        indexQueue.async { [weak self] in
            guard let self else { return }
            do {
                try self.databaseController.dbQueue.write { db in
                    try WiredIndex
                        .filter(Column("real_path") == realPath)
                        .deleteAll(db)
                }
            } catch {
                Logger.error("Cannot remove index for \(realPath): \(error)")
            }
        }
    }

    /// Search the file index for `query` and stream `wired.file.search_list`
    /// replies to `client`, terminating with `wired.file.search_list.done`.
    /// With `folder`, only what lies under it.
    public func search(query: String, folder: String? = nil, client: Client, message: P7Message) {
        guard let user = client.user else { return }

        guard user.hasPrivilege(name: "wired.account.file.search_files") else {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            sendSearchDone(client: client, message: message)
            App.serverController.recordEvent(.fileSearched, client: client, parameters: [trimmed])
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let results = try self.fetchResults(for: trimmed, in: folder)
                for entry in results {
                    // F_015: skip files inside dropboxes the user cannot read
                    if let priv = App.filesController.dropBoxPrivileges(forVirtualPath: entry.virtual_path),
                       !App.filesController.managedAccess(forVirtualPath: entry.virtual_path, user: user, privilege: priv).readable {
                        continue
                    }
                    self.sendSearchListEntry(entry: entry, user: user, client: client, message: message)
                }
                self.sendSearchDone(client: client, message: message)
                App.serverController.recordEvent(.fileSearched, client: client, parameters: [trimmed])
            } catch {
                Logger.error("Search failed for query '\(trimmed)': \(error)")
                self.sendSearchDone(client: client, message: message)
            }
        }
    }

    // MARK: - Private — periodic timer

    /// Arm (or re-arm) the periodic reindex timer. Always called from `indexQueue`.
    private func schedulePeriodicReindex(interval: TimeInterval) {
        // Cancel any existing timer first.
        reindexTimer?.cancel()
        reindexTimer = nil
        reindexInterval = interval

        guard interval > 0 else {
            Logger.info("IndexController: periodic reindex disabled")
            return
        }

        // Fire on a global utility queue so the timer itself is not blocked by indexQueue
        // work; it simply enqueues an indexFiles() call which does its own async dispatch.
        let timer = DispatchSource.makeTimerSource(flags: [], queue: .global(qos: .utility))
        // First fire after `interval`, then every `interval`, with up to 60s leeway to
        // allow the OS to coalesce wakeups and save power.
        timer.schedule(deadline: .now() + interval,
                       repeating: interval,
                       leeway: .seconds(60))
        timer.setEventHandler { [weak self] in
            Logger.info("IndexController: periodic reindex triggered (interval \(Int(interval))s)")
            self?.indexFiles()
        }
        timer.resume()
        reindexTimer = timer
        Logger.info("IndexController: periodic reindex armed — every \(Int(interval))s")
    }

    // MARK: - Private — rebuild

    /// Schedule a new rebuild after a failure, waiting longer after each consecutive one.
    /// Always called from `indexQueue`.
    private func scheduleRebuildRetry() {
        let delay = rebuildRetryDelays[min(consecutiveFailures, rebuildRetryDelays.count - 1)]
        consecutiveFailures += 1

        let workItem = DispatchWorkItem { [weak self] in self?.performFullRebuild() }
        retryWorkItem = workItem
        indexQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
        Logger.info("IndexController: next rebuild attempt in \(delay)s (consecutive failures: \(consecutiveFailures))")
    }

    /// Full filesystem traversal. Runs entirely on `indexQueue`.
    private func performFullRebuild() {
        // This rebuild supersedes any retry still waiting.
        retryWorkItem?.cancel()
        retryWorkItem = nil
        isIndexing = true
        let startTime = Date()
        Logger.info("IndexController: starting full rebuild of \(filesController.rootPath)")

        defer {
            let wasCancelled = cancelCurrentRebuild
            isIndexing = false
            // Only chain a pending rebuild if *we* completed normally (not cancelled).
            // If cancelled, forceReindex() has already queued a fresh rebuild via
            // indexQueue.async; letting pendingRebuild fire here too would cause a
            // redundant extra traversal immediately after the forced one.
            //
            // IMPORTANT: use indexQueue.async, not a direct recursive call.
            // A synchronous call here overflows the stack when finalisation keeps
            // failing (pendingRebuild stays true → 400+ frames → SIGBUS).
            if !wasCancelled && pendingRebuild {
                pendingRebuild = false
                indexQueue.async { [weak self] in self?.performFullRebuild() }
            }
        }

        // On the very first rebuild after startup, probe FTS5 for write-level errors
        // (e.g. SQLITE_IOERR on shadow tables) before investing time in a full traversal.
        if !startupCheckDone {
            startupCheckDone = true
            performFTS5StartupCheck()
        }

        // Above whatever the database holds: counting from zero at each start gave the entries of
        // this run the same number as those of the previous one, which were then kept.
        let newGen = max(currentGeneration, storedGeneration()) &+ 1
        var newSize: UInt64 = 0
        var newFiles: UInt64 = 0
        var newDirs: UInt64 = 0

        // Track visited canonical paths to break symlink cycles.
        var visited = Set<String>()

        // The canonical folder: an enumerator does not enter a symbolic link given as its root.
        let rootURL = URL(fileURLWithPath: filesController.canonicalRootPath, isDirectory: true)
        let sharedFolder = filesController.real(path: "/")
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [
                .isDirectoryKey,
                .isSymbolicLinkKey,
                .fileSizeKey,
                .canonicalPathKey
            ],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            Logger.error("IndexController: cannot enumerate \(filesController.rootPath)")
            return
        }

        // One transaction per file costs a disk synchronisation each: entries are written in groups,
        // small enough to let other writers in between.
        var batch: [WiredIndex] = []
        batch.reserveCapacity(Self.rebuildBatchSize)

        for case let fileURL as URL in enumerator {
            // Cooperative cancellation check — exits at the next directory entry.
            if cancelCurrentRebuild {
                let elapsed = String(format: "%.2f", Date().timeIntervalSince(startTime))
                Logger.info("IndexController: rebuild cancelled after \(elapsed)s (gen \(newGen), \(newFiles) files / \(newDirs) dirs indexed so far) — forceReindex pending")
                return
            }

            // Stored under the path the rest of the server uses, whatever the enumerator calls it.
            let virtualPath = filesController.virtual(path: fileURL.path)
            let realPath = (sharedFolder == "/" ? "" : sharedFolder) + virtualPath

            // Skip .wired metadata directories
            if realPath.contains("/.wired") { continue }

            // Resolve canonical path to detect symlink cycles
            let canonicalPath = (try? fileURL.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) ?? realPath
            guard visited.insert(canonicalPath).inserted else { continue }

            let resourceValues = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
            let isDir   = resourceValues?.isDirectory  ?? false
            let isAlias = resourceValues?.isSymbolicLink ?? false
            let size    = UInt64(resourceValues?.fileSize ?? 0)

            let filename    = fileURL.lastPathComponent

            batch.append(WiredIndex(name: filename, virtual_path: virtualPath, real_path: realPath,
                                    alias: isAlias, generation_id: newGen))
            if batch.count >= Self.rebuildBatchSize {
                insert(&batch)
            }

            if isDir {
                newDirs += 1
            } else {
                newFiles += 1
                // "totalFilesSize" intentionally excludes directory entry sizes.
                newSize += size
            }
        }

        insert(&batch)

        // Atomically remove old-generation entries now that new ones are all inserted.
        //
        // The FTS5 table uses content='index' (external content). The row-level delete
        // trigger (index_ad) sends a 'delete' command to FTS5 for every removed row.
        // If the server crashed mid-rebuild on a previous run, some rows in `index` may
        // have no corresponding FTS5 entry — causing SQLITE_IOERR (error 10) when the
        // trigger tries to delete a non-existent FTS5 rowid.
        //
        // Fix: drop the delete trigger, do the bulk delete, then call FTS5 'rebuild'
        // which re-syncs the index from the current content table in one pass.
        // The trigger is re-created afterwards for incremental addIndex/removeIndex calls.
        do {
            try databaseController.dbQueue.write { db in
                // Drop unconditionally — hasFTS5 may be false because a previous
                // recoverIndexAndFTS5() failed, but the trigger can still exist in
                // the database from an earlier session. Leaving it active causes
                // SQLITE_IOERR (10) on every bulk delete via the FTS5 shadow tables.
                try db.execute(sql: "DROP TRIGGER IF EXISTS index_ad")
                try WiredIndex
                    .filter(Column("generation_id") != newGen)
                    .deleteAll(db)
                if hasFTS5 {
                    // Rebuild the FTS5 index from the current content of the `index` table.
                    try db.execute(sql: "INSERT INTO file_search(file_search) VALUES('rebuild')")
                    // Merge all B-tree segments for faster subsequent queries.
                    try db.execute(sql: "INSERT INTO file_search(file_search) VALUES('optimize')")
                    // Restore the delete trigger for incremental updates.
                    try db.execute(sql: """
                        CREATE TRIGGER IF NOT EXISTS index_ad
                        AFTER DELETE ON "index" BEGIN
                            INSERT INTO file_search(file_search, rowid, name, virtual_path)
                            VALUES ('delete', old.id, old.name, old.virtual_path);
                        END
                    """)
                }
            }
            consecutiveFailures = 0
            currentGeneration = newGen
            totalFilesSize        = newSize
            totalFilesCount       = newFiles
            totalDirectoriesCount = newDirs

            let elapsed  = String(format: "%.2f", Date().timeIntervalSince(startTime))
            let sizeDesc = ByteCountFormatter.string(fromByteCount: Int64(newSize), countStyle: .file)
            Logger.info("IndexController: rebuild complete in \(elapsed)s — \(newFiles) files (\(sizeDesc)), \(newDirs) dirs (gen \(newGen))")
        } catch {
            let elapsed = String(format: "%.2f", Date().timeIntervalSince(startTime))
            Logger.error("IndexController: rebuild finalisation failed after \(elapsed)s: \(error) — attempting FTS5 recovery")
            // Nuclear reset: drop + recreate FTS5 and all triggers so the next rebuild
            // starts from a clean state.
            recoverIndexAndFTS5()
            scheduleRebuildRetry()
        }
    }

    /// The highest generation in the database, left by a previous run or by this one.
    private func storedGeneration() -> Int64 {
        let stored = try? databaseController.dbQueue.read { db in
            try Int64.fetchOne(db, sql: "SELECT MAX(generation_id) FROM \"index\"")
        }
        return (stored ?? nil) ?? 0
    }

    // MARK: - Private — FTS5 recovery

    /// Called when rebuild finalisation fails (e.g. SQLITE_IOERR on FTS5 shadow tables).
    /// Drops and recreates the FTS5 virtual table and all synchronisation triggers so the
    /// next rebuild starts from a fully clean state. Always called from `indexQueue`.
    private func recoverIndexAndFTS5() {
        Logger.info("IndexController: starting FTS5 recovery — clearing index and FTS5 shadow tables")
        do {
            try databaseController.dbQueue.write { db in
                // Drop triggers first so clearing the index table does not cascade
                // further FTS5 errors through the still-active delete trigger.
                try db.execute(sql: "DROP TRIGGER IF EXISTS index_ai")
                try db.execute(sql: "DROP TRIGGER IF EXISTS index_ad")
                try db.execute(sql: "DROP TRIGGER IF EXISTS index_au")
                // Drop the FTS5 virtual table (also removes all its shadow tables).
                try db.execute(sql: "DROP TABLE IF EXISTS file_search")
                // Clear the index table — no FTS5 trigger is active, so this is safe.
                try db.execute(sql: "DELETE FROM \"index\"")
                // Recreate the FTS5 table (mirrors WiredMigrations.v2).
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
                // Recreate synchronisation triggers.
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
            }
            hasFTS5 = detectFTS5()
            currentGeneration = 0
            Logger.info("IndexController: FTS5 recovery succeeded — fresh rebuild will follow")
        } catch {
            Logger.error("IndexController: FTS5 recovery failed: \(error) — FTS5 search disabled for this session")
            hasFTS5 = false
        }
    }

    /// Probes FTS5 write-path health on the first rebuild after startup.
    /// Runs `integrity-check` against the FTS5 shadow tables; if it throws
    /// (e.g. SQLITE_IOERR), triggers `recoverIndexAndFTS5()` before the
    /// expensive filesystem traversal begins. Always called from `indexQueue`.
    private func performFTS5StartupCheck() {
        guard hasFTS5 else { return }
        do {
            try databaseController.dbQueue.write { db in
                // integrity-check validates internal FTS5 B-tree consistency and,
                // for external-content tables, compares against the content table.
                // We only care whether it throws; result rows are discarded.
                try db.execute(sql: "INSERT INTO file_search(file_search) VALUES('integrity-check')")
            }
            Logger.info("IndexController: FTS5 startup check passed")
        } catch {
            Logger.warning("IndexController: FTS5 startup check failed (\(error)) — resetting before rebuild")
            recoverIndexAndFTS5()
        }
    }

    static let rebuildBatchSize = 500

    /// Writes the pending entries of a rebuild in one transaction and empties `batch`.
    private func insert(_ batch: inout [WiredIndex]) {
        guard !batch.isEmpty else { return }
        defer { batch.removeAll(keepingCapacity: true) }
        do {
            try databaseController.dbQueue.write { db in
                for var entry in batch { try entry.insert(db) }
            }
        } catch {
            Logger.error("IndexController: cannot insert \(batch.count) index entries: \(error)")
        }
    }

    /// Insert a single entry into the index. Called from `indexQueue`.
    private func indexPath(realPath: String,
                           filename: String? = nil,
                           virtualPath: String? = nil,
                           isAlias: Bool = false,
                           generation: Int64) {
        let name    = filename    ?? realPath.lastPathComponent
        let vpath   = virtualPath ?? filesController.virtual(path: realPath)
        var entry   = WiredIndex(name: name, virtual_path: vpath, real_path: realPath,
                                 alias: isAlias, generation_id: generation)
        do {
            try databaseController.dbQueue.write { db in try entry.insert(db) }
        } catch {
            Logger.error("IndexController: cannot insert index entry for \(realPath): \(error)")
        }
    }

    // MARK: - Private — search

    /// Run a database query and return matching WiredIndex rows.
    func fetchResults(for query: String, in folder: String? = nil) throws -> [WiredIndex] {
        // No path holds this character, and SQLite would read the text up to it only.
        if folder?.contains("\0") == true { return [] }
        let prefix = Self.prefix(ofFolder: folder)
        return hasFTS5 ? try fts5Search(query: query, under: prefix) : try likeSearch(query: query, under: prefix)
    }

    /// What the paths under a folder begin with, "/a/b/" for "/a/b"; nil for the whole server. The path is only
    /// ever compared as text with those of the index: it opens nothing.
    static func prefix(ofFolder folder: String?) -> String? {
        let parts = (folder ?? "").split(separator: "/")
        return parts.isEmpty ? nil : "/" + parts.joined(separator: "/") + "/"
    }

    /// The words FTS5 cuts out of a text, near enough: without case nor accents.
    private static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    private func fts5Search(query: String, under prefix: String?) throws -> [WiredIndex] {
        // Build a safe FTS5 MATCH expression:
        //   each token is double-quoted (escaping inner quotes)
        //   and suffixed with * for prefix matching.
        //   Multiple tokens are implicit AND.
        let tokens = query
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let ftsQuery = (tokens.isEmpty ? [query.trimmingCharacters(in: .whitespacesAndNewlines)] : tokens)
            .map { token -> String in
                let escaped = token.replacingOccurrences(of: "\"", with: "\"\"")
                return "\"\(escaped)\"*"
            }
            .joined(separator: " ")

        // Compared byte for byte, not with LIKE: neither wildcards nor letters of another case.
        let isUnder = prefix == nil ? "" : "AND substr(i.virtual_path, 1, length(?2)) = ?2"
        let sql = """
            SELECT i.*
            FROM "index" i
            INNER JOIN file_search ON file_search.rowid = i.id
            WHERE file_search MATCH ?1 \(isUnder)
            ORDER BY bm25(file_search)
        """
        // The index holds whole paths. When a word asked for is also in the path of the folder, everything
        // under it matches: the word must then be found again in what comes after.
        let wanted = Self.words(query)
        let ownWords = Self.words(prefix ?? "")
        let isAmbiguous = wanted.contains { word in ownWords.contains { $0.hasPrefix(word) } }

        return try databaseController.dbQueue.read { db in
            guard let prefix else {
                return try WiredIndex.fetchAll(db, sql: sql + " LIMIT \(Self.maximumResults)", arguments: [ftsQuery])
            }
            guard isAmbiguous else {
                return try WiredIndex.fetchAll(db, sql: sql + " LIMIT \(Self.maximumResults)", arguments: [ftsQuery, prefix])
            }
            var found: [WiredIndex] = []
            let entries = try WiredIndex.fetchCursor(db, sql: sql, arguments: [ftsQuery, prefix])
            while found.count < Self.maximumResults, let entry = try entries.next() {
                let own = Self.words(String(entry.virtual_path.dropFirst(prefix.count)))
                if wanted.allSatisfy({ word in own.contains { $0.hasPrefix(word) } }) { found.append(entry) }
            }
            return found
        }
    }

    private func likeSearch(query: String, under prefix: String?) throws -> [WiredIndex] {
        // Escape LIKE special characters so user input is treated as a literal string.
        var escaped = query.replacingOccurrences(of: "\\", with: "\\\\")
        escaped = escaped.replacingOccurrences(of: "%", with: "\\%")
        escaped = escaped.replacingOccurrences(of: "_", with: "\\_")
        let pattern = "%\(escaped)%"

        return try databaseController.dbQueue.read { db in
            if let prefix {
                return try WiredIndex.fetchAll(db, sql: """
                    SELECT * FROM "index"
                    WHERE substr(virtual_path, 1, length(?1)) = ?1 AND substr(virtual_path, length(?1) + 1) LIKE ?2 ESCAPE '\\'
                    LIMIT \(Self.maximumResults)
                """, arguments: [prefix, pattern])
            }
            return try WiredIndex.filter(
                Column("name").like(pattern, escape: "\\") ||
                Column("virtual_path").like(pattern, escape: "\\")
            )
            .limit(Self.maximumResults)
            .fetchAll(db)
        }
    }

    // MARK: - Private — response building

    private func sendSearchListEntry(entry: WiredIndex,
                                     user: User,
                                     client: Client,
                                     message: P7Message) {
        let realPath = entry.real_path

        // Verify the file still exists on disk before reporting it.
        guard FileManager.default.fileExists(atPath: realPath) else { return }

        guard let type = WiredSwift.File.FileType.type(path: realPath) else { return }

        let reply = P7Message(withName: "wired.file.search_list", spec: message.spec)
        reply.addParameter(field: "wired.file.path", value: entry.virtual_path)
        reply.addParameter(field: "wired.file.type", value: type.rawValue)

        let attrs = try? FileManager.default.attributesOfItem(atPath: realPath)
        reply.addParameter(field: "wired.file.creation_time",
                           value: (attrs?[.creationDate] as? Date) ?? Date(timeIntervalSince1970: 0))
        reply.addParameter(field: "wired.file.modification_time",
                           value: (attrs?[.modificationDate] as? Date) ?? Date(timeIntervalSince1970: 0))

        reply.addParameter(field: "wired.file.link", value: entry.alias)
        reply.addParameter(field: "wired.file.executable", value: WiredSwift.File.isExecutable(path: realPath))
        reply.addParameter(field: "wired.file.label", value: App.filesController.metadataStore.label(forPath: realPath).rawValue)
        reply.addParameter(field: "wired.file.volume", value: UInt32(0))

        switch type {
        case .file:
            reply.addParameter(field: "wired.file.data_size", value: WiredSwift.File.size(path: realPath))
            reply.addParameter(field: "wired.file.rsrc_size", value: UInt64(0))
        case .directory, .uploads:
            reply.addParameter(field: "wired.file.directory_count", value: WiredSwift.File.count(path: realPath))
        case .dropbox, .sync:
            if let priv = App.filesController.dropBoxPrivileges(forVirtualPath: entry.virtual_path) {
                let access = App.filesController.managedAccess(forVirtualPath: entry.virtual_path, user: user, privilege: priv)
                reply.addParameter(
                    field: "wired.file.directory_count",
                    value: access.readable ? WiredSwift.File.count(path: realPath) : 0
                )
                reply.addParameter(field: "wired.file.readable", value: access.readable)
                reply.addParameter(field: "wired.file.writable", value: access.writable)
                if type == .sync {
                    let policy = App.filesController.syncPolicy(forVirtualPath: entry.virtual_path) ?? SyncPolicy()
                    let effectiveMode = App.filesController.effectiveSyncMode(
                        forVirtualPath: entry.virtual_path,
                        user: user,
                        privilege: priv,
                        policy: policy
                    ) ?? .disabled
                    reply.addParameter(field: "wired.file.sync.user_mode", value: policy.userMode.rawValue)
                    reply.addParameter(field: "wired.file.sync.group_mode", value: policy.groupMode.rawValue)
                    reply.addParameter(field: "wired.file.sync.everyone_mode", value: policy.everyoneMode.rawValue)
                    reply.addParameter(field: "wired.file.sync.mode_effective", value: effectiveMode.rawValue)
                }
            } else {
                reply.addParameter(field: "wired.file.directory_count", value: UInt32(0))
            }
        }

        App.serverController.reply(client: client, reply: reply, message: message)
    }

    private func sendSearchDone(client: Client, message: P7Message) {
        let done = P7Message(withName: "wired.file.search_list.done", spec: message.spec)
        App.serverController.reply(client: client, reply: done, message: message)
    }

    // MARK: - Private — FTS5 detection

    private func detectFTS5() -> Bool {
        do {
            return try databaseController.dbQueue.read { db in
                try db.tableExists("file_search")
            }
        } catch {
            return false
        }
    }
}
