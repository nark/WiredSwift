import Foundation
import WiredSwift

/// What a linked server shares with this one, as it last said: its boards and the headers of their
/// threads. In memory only: it comes again with each connection.
struct RemoteBoards: Equatable {
    struct Entry: Equatable {
        /// Relative to the branch.
        let path: String
        /// Identifier of the share it belongs to.
        let share: String
        /// Whether the users of this server may write in it.
        var isWritable = false
    }

    private(set) var boards: [Entry] = []
    private(set) var threads: [String: ThreadHeader] = [:]
    private var paths: Set<String> = []

    init() {}

    /// Reads `wired.federation.shares`.
    init(from message: P7Message) {
        let ids = message.stringList(forField: "wired.federation.share_ids") ?? []
        let shown = message.stringList(forField: "wired.federation.share_paths") ?? []
        guard ids.count == shown.count else { return }
        let writable = Set((message.stringList(forField: "wired.federation.writable_paths") ?? []).prefix(LinkLimits.boards))
        for (id, path) in zip(ids, shown).prefix(LinkLimits.boards) {
            guard let share = LinkLimits.uuid(id), let path = LinkLimits.boardPath(path), paths.insert(path).inserted else { continue }
            boards.append(Entry(path: path, share: share, isWritable: writable.contains(path)))
        }
    }

    /// Reads one of `wired.federation.thread_headers`.
    /// - Returns: `false` when there are more than any server lists.
    mutating func add(_ message: P7Message, seal: AuthorSeal? = nil) -> Bool {
        guard threads.count < LinkLimits.threads else { return false }
        if let header = ThreadHeader(from: message, seal: seal) { put(header) }
        return true
    }

    /// Those that are inside no other.
    var topLevel: [String] { boards.map(\.path).filter { !$0.contains("/") } }

    func contains(board: String) -> Bool { paths.contains(board) }

    func isWritable(_ board: String) -> Bool { boards.contains { $0.path == board && $0.isWritable } }

    var writable: [String] { boards.filter(\.isWritable).map(\.path) }

    /// Adds a thread or replaces it. The one that was quiet for longest leaves when there are too many.
    /// - Returns: `false` when it is in no shared board.
    @discardableResult
    mutating func put(_ header: ThreadHeader) -> Bool {
        guard paths.contains(header.board) else { return false }
        threads[header.uuid] = header
        if threads.count > LinkLimits.threads, let oldest = threads.values.min(by: { $0.lastActivity < $1.lastActivity }) {
            threads[oldest.uuid] = nil
        }
        return threads[header.uuid] != nil
    }

    mutating func changeThreads(_ body: (inout ThreadHeader) -> Void) {
        for uuid in threads.keys {
            guard var header = threads[uuid] else { continue }
            body(&header)
            threads[uuid] = header
        }
    }

    mutating func remove(thread: String) -> Bool { threads.removeValue(forKey: thread) != nil }

    /// Leaves out threads that `isTaken` says exist elsewhere: a server cannot take the place of
    /// a thread that is not its own.
    mutating func removeThreads(where isTaken: (String) -> Bool) {
        threads = threads.filter { !isTaken($0.key) }
    }

    func threads(inBoard path: String) -> [ThreadHeader] {
        threads.values.filter { $0.board == path }.sorted { ($0.postDate, $0.uuid) < ($1.postDate, $1.uuid) }
    }
}

/// The texts of the threads read last.
struct ThreadCache {
    private var threads: [String: RelayedThread] = [:]
    /// The least recently used first.
    private var order: [String] = []
    private var size = 0

    mutating func thread(_ uuid: String) -> RelayedThread? {
        guard let thread = threads[uuid] else { return nil }
        order.removeAll { $0 == uuid }
        order.append(uuid)
        return thread
    }

    mutating func put(_ thread: RelayedThread, for uuid: String) {
        remove(uuid)
        guard thread.size <= LinkLimits.cacheSize else { return }
        threads[uuid] = thread
        order.append(uuid)
        size += thread.size
        while size > LinkLimits.cacheSize || order.count > LinkLimits.cachedThreads { remove(order[0]) }
    }

    mutating func remove(_ uuid: String) {
        guard let thread = threads.removeValue(forKey: uuid) else { return }
        size -= thread.size
        order.removeAll { $0 == uuid }
    }

    var count: Int { order.count }
}
