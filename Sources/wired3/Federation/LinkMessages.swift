import Foundation
import WiredSwift

/// What is accepted from a linked server, and sent to it. Its administrator is trusted to share
/// boards, not to be harmless: everything it sends is cut to a size and cleaned here.
enum LinkLimits {
    static let message: UInt32 = 2 * 1024 * 1024
    static let text = 1024 * 1024
    static let icon = 128 * 1024
    static let subject = 1024
    static let name = 128
    static let fileName = 255
    static let boards = SharedBoards.limit
    static let threads = 5000
    static let threadsPerShare = 1000
    static let posts = 2000
    static let threadSize = 8 * 1024 * 1024
    /// All that is received for one thread: the names, the dates and the reactions too.
    static let threadAnswer = 2 * threadSize
    static let cachedThreads = 32
    static let cacheSize = 8 * 1024 * 1024
    static let reactions = 32
    static let reactionAuthors = 200
    /// In one chat: the nicks known for all the reactions, and the reactions of the users of one server.
    static let chatReactions = 2000
    static let boardDepth = 16
    static let boardPath = 1024
    static let chats = 100
    /// Something said in a chat.
    static let chatText = 32 * 1024
    static let status = 256
    /// People of one server in the chats of another, and the size of all their icons.
    static let people = 2000
    static let icons = 8 * 1024 * 1024
    /// Previews being made, for all links.
    static let previews = 16
    /// What one user may have of the downloads of a link, and of the previews: the others need some too.
    static let placesPerPerson = 3
    /// The same for the questions that wait for an answer, each kind apart.
    static let questions = 64
    static let questionsPerPerson = 16
    /// Addresses that one invitation makes this server call.
    static let callbacks = 5

    /// The beginning of `text`, `limit` bytes of UTF-8 at most, whole characters only.
    static func clip(_ text: String, _ limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var end = text.utf8.index(text.startIndex, offsetBy: limit)
        while end > text.startIndex {
            if let index = end.samePosition(in: text.unicodeScalars) { return String(text[..<index]) }
            end = text.utf8.index(before: end)
        }
        return ""
    }

    /// A name on one line: without what does not show, or turns the text around it.
    static func line(_ text: String, _ limit: Int = name) -> String {
        let kept = clip(text, limit * 2).unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .surrogate, .unassigned: return false
            // Joins the parts of an emoji; the others of its kind hide or reverse text.
            case .format: return scalar == "\u{200D}" || (0xE0020...0xE007F).contains(scalar.value)
            default: return true
            }
        }
        return clip(String(String.UnicodeScalarView(kept)), limit).trimmingCharacters(in: .whitespaces)
    }

    static func icon(_ data: Data?) -> Data {
        guard let data, data.count <= icon else { return Data() }
        return data
    }

    static func uuid(_ text: String?) -> String? {
        text.flatMap(UUID.init(uuidString:))?.uuidString.lowercased()
    }

    /// Dates no thread can have would put it first for ever, or make a client fail.
    static func date(_ date: Date?) -> Date? {
        guard let seconds = date?.timeIntervalSince1970, seconds.isFinite, seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: min(seconds, Date().timeIntervalSince1970 + 86400))
    }

    /// Path of a board, relative to the branch, or `nil` when it is no path.
    static func boardPath(_ path: String) -> String? {
        guard path.utf8.count <= boardPath else { return nil }
        let names = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard names.count <= boardDepth, names.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && line($0, boardPath) == $0 }) else { return nil }
        return path
    }
}

extension ThreadHeader {
    /// - Parameter board: How the other server knows the board.
    func write(to message: P7Message, board: String) {
        message.addParameter(field: "wired.board.board", value: board)
        message.addParameter(field: "wired.board.thread", value: uuid)
        message.addParameter(field: "wired.board.subject", value: LinkLimits.clip(subject, LinkLimits.subject))
        message.addParameter(field: "wired.board.post_date", value: postDate)
        if let editDate { message.addParameter(field: "wired.board.edit_date", value: editDate) }
        writeReplies(to: message)
        if !emojis.isEmpty { message.addParameter(field: "wired.board.reaction.emojis", value: LinkLimits.clip(emojis, LinkLimits.subject)) }
        message.addParameter(field: "wired.user.nick", value: LinkLimits.line(nick))
    }

    func writeReplies(to message: P7Message) {
        message.addParameter(field: "wired.board.replies", value: UInt32(clamping: replies))
        if let latestReply { message.addParameter(field: "wired.board.latest_reply", value: latestReply) }
        if let latestReplyDate { message.addParameter(field: "wired.board.latest_reply_date", value: latestReplyDate) }
    }

    init?(from message: P7Message, seal: AuthorSeal? = nil) {
        guard let uuid = LinkLimits.uuid(message.uuid(forField: "wired.board.thread")),
              let board = message.string(forField: "wired.board.board").flatMap(LinkLimits.boardPath(_:)),
              let subject = message.string(forField: "wired.board.subject"),
              let nick = message.string(forField: "wired.user.nick"),
              let postDate = LinkLimits.date(message.date(forField: "wired.board.post_date")) else { return nil }
        let emojis = (message.string(forField: "wired.board.reaction.emojis") ?? "").split(separator: "|")
            .prefix(LinkLimits.reactions).map { LinkLimits.line(String($0), 64) }.filter { !$0.isEmpty }
        self.init(uuid: uuid, board: board, subject: LinkLimits.line(subject, LinkLimits.subject), nick: LinkLimits.line(nick), postDate: postDate,
                  editDate: LinkLimits.date(message.date(forField: "wired.board.edit_date")), replies: 0, emojis: emojis.joined(separator: "|"),
                  author: RemoteAuthor(from: message, seal: seal))
        readReplies(from: message)
    }

    mutating func readReplies(from message: P7Message) {
        replies = Int(min(message.uint32(forField: "wired.board.replies") ?? 0, 1_000_000))
        latestReply = LinkLimits.uuid(message.uuid(forField: "wired.board.latest_reply"))
        latestReplyDate = LinkLimits.date(message.date(forField: "wired.board.latest_reply_date"))
    }
}

extension RelayedPost {
    /// All but the icon and the reactions, which are not sent in the same way everywhere.
    func write(to message: P7Message, thread: String) {
        message.addParameter(field: "wired.board.thread", value: thread)
        message.addParameter(field: "wired.board.post", value: uuid)
        message.addParameter(field: "wired.board.text", value: LinkLimits.clip(text, LinkLimits.text))
        message.addParameter(field: "wired.board.post_date", value: postDate)
        if let editDate { message.addParameter(field: "wired.board.edit_date", value: editDate) }
        message.addParameter(field: "wired.user.nick", value: LinkLimits.line(nick))
    }

    init?(from message: P7Message, icon: Data, seal: AuthorSeal? = nil) {
        guard let uuid = LinkLimits.uuid(message.uuid(forField: "wired.board.post")),
              let text = message.string(forField: "wired.board.text"),
              let nick = message.string(forField: "wired.user.nick"),
              let postDate = LinkLimits.date(message.date(forField: "wired.board.post_date")) else { return nil }
        self.init(uuid: uuid, text: LinkLimits.clip(text, LinkLimits.text), nick: LinkLimits.line(nick), icon: icon, postDate: postDate,
                  editDate: LinkLimits.date(message.date(forField: "wired.board.edit_date")), reactions: Reaction.read(from: message, seal: seal),
                  author: RemoteAuthor(from: message, seal: seal))
    }
}

extension RelayedPost.Reaction {
    /// - Parameter authors: Which users of the server this is for reacted, and how.
    static func write(_ reactions: [RelayedPost.Reaction], by authors: [String]? = nil, to message: P7Message) {
        guard !reactions.isEmpty else { return }
        message.addParameter(field: "wired.federation.reactions", value: reactions.prefix(LinkLimits.reactions).map { "\($0.count) \($0.emoji)" })
        if let authors { message.addParameter(field: "wired.federation.reaction_authors", value: Array(authors.prefix(LinkLimits.reactionAuthors))) }
    }

    static func read(from message: P7Message, seal: AuthorSeal? = nil) -> [RelayedPost.Reaction] {
        var users: [String: Set<Int64>] = [:]
        for item in (message.stringList(forField: "wired.federation.reaction_authors") ?? []).prefix(LinkLimits.reactionAuthors) {
            let parts = item.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, let user = Data(hexadecimal: String(parts[0])).flatMap({ seal?.user($0) }) else { continue }
            users[LinkLimits.line(String(parts[1]), 64), default: []].insert(user)
        }
        return (message.stringList(forField: "wired.federation.reactions") ?? []).prefix(LinkLimits.reactions).compactMap { item in
            let parts = item.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, let count = UInt32(parts[0]), count > 0 else { return nil }
            let emoji = LinkLimits.line(String(parts[1]), 64)
            return emoji.isEmpty ? nil : RelayedPost.Reaction(emoji: emoji, count: count, users: users[emoji] ?? [])
        }
    }
}

/// Icons of an answer: the same person writes many posts, their icon travels once.
struct IconWriter {
    private var numbers: [Data: UInt32] = [:]

    mutating func write(_ icon: Data, to message: P7Message) {
        guard !icon.isEmpty, icon.count <= LinkLimits.icon else { return }
        if let number = numbers[icon] {
            message.addParameter(field: "wired.federation.icon", value: number)
        } else {
            let number = UInt32(numbers.count)
            numbers[icon] = number
            message.addParameter(field: "wired.federation.icon", value: number)
            message.addParameter(field: "wired.user.icon", value: icon)
        }
    }
}

struct IconReader {
    private var icons: [UInt32: Data] = [:]

    mutating func read(from message: P7Message) -> Data {
        guard let number = message.uint32(forField: "wired.federation.icon") else { return Data() }
        if let icon = message.data(forField: "wired.user.icon") { icons[number] = LinkLimits.icon(icon) }
        return icons[number] ?? Data()
    }
}

/// Reads the answer to a question about a thread: its text, once, then its posts.
struct ThreadReader {
    private(set) var thread: RelayedThread?
    /// Each belongs to something that is kept.
    private var icons = IconReader()
    private var size = 0

    /// - Returns: `false` when no server answers so, or not at such length.
    mutating func add(_ message: P7Message, seal: AuthorSeal? = nil) -> Bool {
        size += message.size
        guard size <= LinkLimits.threadAnswer else { return false }
        let icon = icons.read(from: message)
        if message.name == "wired.federation.thread" {
            guard thread == nil else { return false }
            thread = RelayedThread(text: LinkLimits.clip(message.string(forField: "wired.board.text") ?? "", LinkLimits.text), icon: icon,
                                   reactions: RelayedPost.Reaction.read(from: message, seal: seal))
            return true
        }
        guard let count = thread?.posts.count, count < LinkLimits.posts, let post = RelayedPost(from: message, icon: icon, seal: seal) else { return false }
        thread?.posts.append(post)
        return true
    }
}

/// Slows down whoever reads for a linked server that sends too much: what it sends next waits in the
/// connection, and it alone is delayed.
struct LinkPace {
    private let perSecond: Double
    private let burst: Double
    private var available: Double
    private var last = Date()

    init(perSecond: Double, burst: Double) {
        self.perSecond = perSecond
        self.burst = burst
        self.available = burst
    }

    /// What a message counts for: more when it carries much.
    static func cost(of message: P7Message) -> Double {
        let text = message.string(forField: "wired.board.text")?.utf8.count ?? 0
        let icon = message.data(forField: "wired.user.icon")?.count ?? 0
        let said = (message.string(forField: "wired.chat.say") ?? message.string(forField: "wired.chat.me"))?.utf8.count ?? 0
        // One that was received counts for all it holds, even what is not understood.
        return 1 + Double(max(message.size, text + icon + said)) / 16384
    }

    /// `false` when it is too much for now: nothing is spent.
    mutating func accepts(_ cost: Double, now: Date = Date()) -> Bool {
        let wait = spend(cost, now: now)
        if wait > 0 { available += cost }
        return wait == 0
    }

    /// How long to wait before going on.
    mutating func spend(_ cost: Double, now: Date = Date()) -> TimeInterval {
        available = min(burst, available + max(0, now.timeIntervalSince(last)) * perSecond) - cost
        last = now
        return available < 0 ? -available / perSecond : 0
    }
}
