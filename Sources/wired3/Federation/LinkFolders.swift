import Foundation
import WiredSwift

/// What a link holds about folders, in both directions.
struct LinkFolders {
    // MARK: Those of this server

    /// Folders of this server shared with the other one.
    var shares: [FolderShare] = []
    /// Files of this server that the other one is downloading.
    var downloads: [Client] = []

    // MARK: Those of the other server

    /// Stays when it is away.
    var offered = RemoteFolders()
    var cache = RemoteFileCache()
    /// Files that users of this server are downloading from the other one, or wait to: in order of arrival.
    var relays: [Relay] = []

    /// Ends every download, in both directions.
    func stopDownloads() {
        downloads.forEach { $0.socket.abort() }
        relays.forEach { $0.stop() }
    }

    /// What stays when the same server is linked again.
    var kept: LinkFolders {
        var kept = LinkFolders()
        kept.shares = shares
        kept.offered = offered
        return kept
    }
}

/// The folders that a linked server shares with this one, as it last said. Where they are there is not known here.
struct RemoteFolders: Equatable {
    struct Entry: Equatable {
        /// Identifier of the share.
        let id: String
        let name: String
    }

    private(set) var entries: [Entry] = []

    init() {}

    /// Reads `wired.federation.folders`.
    init(from message: P7Message) {
        let ids = message.stringList(forField: "wired.federation.folder_ids") ?? []
        let names = message.stringList(forField: "wired.federation.folder_names") ?? []
        guard ids.count == names.count else { return }
        var used: Set<String> = []
        for (id, name) in zip(ids, names).prefix(LinkLimits.folders) {
            guard let id = LinkLimits.uuid(id), LinkLimits.fileNames(name)?.count == 1, !entries.contains(where: { $0.id == id }),
                  used.insert(name.lowercased()).inserted else { continue }
            entries.append(Entry(id: id, name: name))
        }
    }

    /// Whatever the case, as on a Mac.
    func entry(named name: String) -> Entry? {
        entries.first { $0.name == name } ?? entries.first { $0.name.lowercased() == name.lowercased() }
    }
}

/// What was asked to a linked server about its files.
enum RemoteFileQuery: Hashable {
    /// The shared folders themselves.
    case folders
    case list(share: String, path: String, recursive: Bool)
    case info(share: String, path: String)
    case preview(share: String, path: String)
}

/// The last answers. For a short time only: this server is not told when a file changes on another.
struct RemoteFileCache {
    enum Answer {
        case files([SharedFile])
        case data(Data)

        var size: Int {
            switch self {
            case .files(let files): return files.reduce(0) { $0 + $1.path.utf8.count + $1.comment.utf8.count + 128 }
            case .data(let data): return data.count
            }
        }
    }

    static let duration: TimeInterval = 10
    static let limit = 64
    private struct Entry {
        let query: RemoteFileQuery
        let answer: Answer
        let date: Date
    }
    private var answers: [Entry] = []

    func answer(to query: RemoteFileQuery, now: Date = Date()) -> Answer? {
        answers.last { $0.query == query && abs(now.timeIntervalSince($0.date)) < Self.duration }?.answer
    }

    mutating func put(_ answer: Answer, to query: RemoteFileQuery, now: Date = Date()) {
        answers.removeAll { $0.query == query || abs(now.timeIntervalSince($0.date)) >= Self.duration }
        // Not worth pushing all the others out.
        guard answer.size <= LinkLimits.cacheSize / 4 else { return }
        answers.append(Entry(query: query, answer: answer, date: now))
        while answers.count > Self.limit || answers.reduce(0, { $0 + $1.answer.size }) > LinkLimits.cacheSize { answers.removeFirst() }
    }

    var count: Int { answers.count }
}
