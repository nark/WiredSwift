import Foundation
import WiredSwift
#if os(Linux)
import CSQLite
#else
import SQLite3
#endif

/// Which boards a linked server may read, and the names it is given for them.
///
/// A board is shared when it was ticked itself, or when it is below a ticked one and every
/// connected user of this server may read it, as well as each board in between.
struct SharedBoards: Equatable {
    struct Entry: Equatable {
        /// Path here. It never leaves the server.
        let path: String
        /// Identifier of the share it belongs to.
        let share: String
        /// Path as the other server is told: the boards above the shared one are nobody's business.
        let shownPath: String
        /// Whether its users may write in it.
        var isWritable = false
    }

    /// Parents before children.
    private(set) var entries: [Entry] = []
    private var shownPaths: [String: String] = [:]
    private var writablePaths: Set<String> = []

    static let limit = 500

    /// - Parameters:
    ///   - boards: Whether every connected user may read each board, by path.
    ///   - shares: The identifier of the share of each ticked board, by path.
    ///   - writable: The ticked boards where the users of the other server may write.
    ///   - writableByAll: The boards where every connected user may. One below a ticked board must be
    ///     among them, for nobody to write from elsewhere where the users of this server cannot.
    init(boards: [String: Bool], shares: [String: String], writable: Set<String> = [], writableByAll: Set<String> = []) {
        guard !shares.isEmpty else { return }
        let paths = boards.keys.sorted { ($0.split(separator: "/").count, $0) < ($1.split(separator: "/").count, $1) }
        var used: Set<String> = []
        for path in paths where entries.count < Self.limit {
            guard let share = Self.share(of: path, boards: boards, shares: shares) else { continue }
            let name = path.split(separator: "/").last.map(String.init) ?? path
            let prefix = Self.parent(of: path).flatMap { shownPaths[$0] }.map { $0 + "/" } ?? ""
            // Two shared boards may have the same name in different places.
            var shown = prefix + name, number = 2
            while !used.insert(shown).inserted {
                shown = "\(prefix)\(name) (\(number))"
                number += 1
            }
            shownPaths[path] = shown
            let isWritable = shares[path] != nil ? writable.contains(path)
                : writableByAll.contains(path) && Self.parent(of: path).map(writablePaths.contains) == true
            if isWritable { writablePaths.insert(path) }
            entries.append(Entry(path: path, share: share, shownPath: shown, isWritable: isWritable))
        }
    }

    /// Whether the users of the other server may write in a board, by its path here.
    func isWritable(_ board: String) -> Bool { writablePaths.contains(board) }

    /// The name the other server knows a board by, or `nil` when it is not shared.
    func shownPath(of board: String) -> String? { shownPaths[board] }

    private static func share(of path: String, boards: [String: Bool], shares: [String: String]) -> String? {
        var current = path
        while true {
            // A path without a board, left by a parent that was renamed, stops here too.
            guard let readableByAll = boards[current] else { return nil }
            if let share = shares[current] { return share }
            guard readableByAll, let above = parent(of: current) else { return nil }
            current = above
        }
    }

    private static func parent(of path: String) -> String? {
        path.lastIndex(of: "/").map { String(path[..<$0]) }
    }
}

/// A thread as it goes from one server to another: all but its text.
struct ThreadHeader: Equatable {
    let uuid: String
    /// Here, the path of the board on this server; once received, relative to the branch.
    var board: String
    var subject: String
    var nick: String
    var postDate: Date
    var editDate: Date?
    var replies: Int
    var latestReply: String?
    var latestReplyDate: Date?
    /// Emojis put on the thread, separated by "|".
    var emojis: String
    var author = RemoteAuthor()

    var lastActivity: Date { max(postDate, latestReplyDate ?? postDate) }
}

/// A post as it goes from one server to another.
struct RelayedPost: Equatable {
    let uuid: String
    var text: String
    var nick: String
    var icon: Data
    var postDate: Date
    var editDate: Date?
    /// Emoji and how many times.
    var reactions: [Reaction] = []
    var author = RemoteAuthor()

    struct Reaction: Equatable {
        let emoji: String
        let count: UInt32
        /// On the server that reads: numbers of the accounts of its users who reacted so.
        var users: Set<Int64> = []

        static func size(_ reactions: [Reaction]) -> Int { reactions.reduce(0) { $0 + $1.emoji.utf8.count + $1.users.count * 16 + 64 } }
    }

    var size: Int { text.utf8.count + icon.count + Reaction.size(reactions) + 256 }

    /// Whether the other server can read it: it refuses the whole thread otherwise.
    var isValid: Bool { LinkLimits.uuid(uuid) != nil && LinkLimits.date(postDate) != nil }

    /// A text with the names of the files attached to it, which stay on this server: one line each, at
    /// the end. A long text is cut before them, for them not to be what is lost.
    static func text(_ text: String, files: [String]) -> String {
        guard !files.isEmpty else { return text }
        let lines = files.prefix(AttachmentsController.maxAttachmentsPerMessage).map { "📎 " + LinkLimits.line($0, LinkLimits.fileName) }
            .joined(separator: "\n")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return lines }
        return LinkLimits.clip(text, LinkLimits.text - lines.utf8.count - 2) + "\n\n" + lines
    }
}

/// The text of a thread and its posts.
struct RelayedThread: Equatable {
    var text: String
    /// Whether it was changed by somebody else than the user of this server who wrote it.
    var isChanged = false
    var icon: Data
    var reactions: [RelayedPost.Reaction] = []
    var posts: [RelayedPost] = []

    var size: Int { posts.reduce(text.utf8.count + icon.count + RelayedPost.Reaction.size(reactions) + 256) { $0 + $1.size } }
}

/// Copies taken at once: the other threads of the server change boards, threads and posts meanwhile.
extension BoardsController {
    func readableByAll() -> [String: Bool] {
        withLock { boards.mapValues(\.everyoneRead) }
    }

    func writableByAll() -> Set<String> {
        withLock { Set(boards.values.filter(\.everyoneWrite).map(\.path)) }
    }

    /// The reactions of the users of a linked server to a thread and its posts: author and emoji, by
    /// identifier of what they are about.
    func reactions(inThread uuid: String, from server: String) -> [String: [String]] {
        let prefix = RemoteLogin.prefix(server)
        // A fingerprint is made of digits and letters: nothing that LIKE would take for something else.
        let rows = rows("""
            SELECT target_uuid, substr(login, \(prefix.count + 1)) || ' ' || emoji, 0 FROM board_reactions
            WHERE login LIKE '\(prefix)%' AND (target_uuid = ?1 OR target_uuid IN (SELECT uuid FROM board_posts WHERE thread_uuid = ?1));
            """, uuid)
        return Dictionary(grouping: rows, by: \.target).mapValues { $0.map(\.text) }
    }

    /// The threads of each of `paths`, the most recently active first, `limit` at most for one board.
    func headers(inBoards paths: [String], limit: Int) -> [ThreadHeader] {
        let emojis = threadEmojis()
        return withLock {
            paths.flatMap { path in
                (boardThreads[path] ?? []).compactMap { threads[$0] }.map { Self.header($0, emojis: emojis[$0.uuid] ?? "") }
                    .sorted { $0.lastActivity > $1.lastActivity }.prefix(limit)
            }
        }
    }

    func header(ofThread uuid: String) -> ThreadHeader? {
        let emojis = getThreadReactionEmojis(threadUUID: uuid)
        return withLock { threads[uuid.lowercased()].map { Self.header($0, emojis: emojis) } }
    }

    /// - Parameter posts: How many posts at most, the latest ones.
    func relayed(thread uuid: String, posts limit: Int) -> RelayedThread? {
        let uuid = uuid.lowercased()
        let reactions = limit > 0 ? reactionCounts(inThread: uuid) : [:]
        let files = attachmentNames("thread_uuid", uuid)
        return withLock {
            guard let thread = threads[uuid] else { return nil }
            return RelayedThread(text: RelayedPost.text(thread.text, files: files[uuid] ?? []), icon: thread.icon ?? Data(), reactions: reactions[uuid] ?? [],
                                 posts: thread.posts.suffix(limit).map {
                                     Self.relayed($0, files: files[$0.uuid] ?? [], reactions: reactions[$0.uuid] ?? [])
                                 })
        }
    }

    func relayed(post uuid: String) -> RelayedPost? {
        let uuid = uuid.lowercased()
        let files = attachmentNames("post_uuid", uuid)
        return withLock { posts[uuid].map { Self.relayed($0, files: files[uuid] ?? [], reactions: []) } }
    }

    private static func header(_ thread: Thread, emojis: String) -> ThreadHeader {
        ThreadHeader(uuid: thread.uuid, board: thread.board, subject: thread.subject, nick: thread.nick, postDate: thread.postDate,
                     editDate: thread.editDate, replies: thread.replies, latestReply: thread.latestReplyUUID,
                     latestReplyDate: thread.latestReplyDate, emojis: emojis, author: RemoteAuthor(server: thread.origin, login: thread.login))
    }

    private static func relayed(_ post: Post, files: [String], reactions: [RelayedPost.Reaction]) -> RelayedPost {
        RelayedPost(uuid: post.uuid, text: RelayedPost.text(post.text, files: files), nick: post.nick, icon: post.icon ?? Data(), postDate: post.postDate,
                    editDate: post.editDate, reactions: reactions, author: RemoteAuthor(server: post.origin, login: post.login))
    }

    /// The names of the files attached to a thread and to its posts, by identifier of the one they belong to.
    /// - Parameter column: "thread_uuid" for a thread and its posts, "post_uuid" for a post alone.
    private func attachmentNames(_ column: String, _ uuid: String) -> [String: [String]] {
        // The identifiers were written in capitals as well as in small letters.
        let rows = rows("""
            SELECT COALESCE(post_uuid, thread_uuid), name, 0 FROM board_attachments
            WHERE \(column) IN (?1, upper(?1)) ORDER BY created_at, rowid;
            """, uuid)
        return Dictionary(grouping: rows, by: \.target).mapValues { $0.map(\.text) }
    }

    /// The emojis put on the text of each thread, the first used first, without the threads that have none.
    func threadEmojis() -> [String: String] {
        let rows = rows("""
            SELECT target_uuid, emoji, COUNT(*) FROM board_reactions WHERE target_type = 'thread'
            GROUP BY target_uuid, emoji ORDER BY MIN(reaction_date);
            """)
        return Dictionary(grouping: rows, by: \.target).mapValues { $0.map(\.text).joined(separator: "|") }
    }

    private func reactionCounts(inThread uuid: String) -> [String: [RelayedPost.Reaction]] {
        let rows = rows("""
            SELECT target_uuid, emoji, COUNT(*) FROM board_reactions
            WHERE target_uuid = ?1 OR target_uuid IN (SELECT uuid FROM board_posts WHERE thread_uuid = ?1)
            GROUP BY target_uuid, emoji ORDER BY MIN(reaction_date);
            """, uuid)
        return Dictionary(grouping: rows, by: \.target).mapValues { $0.map { RelayedPost.Reaction(emoji: $0.text, count: $0.count) } }
    }

    private struct TargetRow {
        let target: String
        let text: String
        let count: UInt32
    }

    /// The rows of a request that gives an identifier, a text and a number.
    private func rows(_ sql: String, _ argument: String? = nil) -> [TargetRow] {
        withDatabase { db in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
            defer { sqlite3_finalize(statement) }
            // The text is copied by SQLite: the last argument says that it will not outlive the call.
            if let argument { sqlite3_bind_text(statement, 1, argument, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            var rows: [TargetRow] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let target = sqlite3_column_text(statement, 0), let text = sqlite3_column_text(statement, 1) else { continue }
                rows.append(TargetRow(target: String(cString: target).lowercased(), text: String(cString: text),
                                      count: UInt32(clamping: sqlite3_column_int64(statement, 2))))
            }
            return rows
        } ?? []
    }
}
