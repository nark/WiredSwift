import Foundation
import WiredSwift

/// The connection a linked server keeps open to this one, to read what is shared with it. Nothing
/// else can be asked here: a message that is not in `serve` is not understood.
final class IncomingLink {
    /// Something to tell. What it says is read when its turn comes: a thread that changes ten times
    /// while the other server is slow is sent once, as it is then.
    enum Announcement: Hashable {
        /// Everything again.
        case all
        case thread(String, isNew: Bool)
        case removedThread(String)
        case post(String, thread: String)
        case removedPost(String, thread: String)
        case folders
        case chats
    }

    let id = UUID()
    let server: LinkedServer
    private let socket: P7Socket
    private let controller: FederationController
    private var boards: BoardsController { controller.boards }

    /// Everything is written from here, in order.
    private let writer = DispatchQueue(label: "fr.read-write.wired3.link-in")
    private let lock = NSLock()
    private var waiting: [Announcement] = []
    private var isSending = false
    /// Threads the other server was told about. Used by `writer` only.
    private var told: Set<String> = []
    private lazy var folders = FolderAnswers(id: server.id, controller: controller, spec: socket.spec) { [weak self] message in
        guard let self else { return false }
        return self.writer.sync { self.socket.write(message) }
    }

    static let maxWaiting = 1000
    /// Messages of `tell` that wait.
    private var untold = 0

    init(server: LinkedServer, socket: P7Socket, controller: FederationController) {
        self.server = server
        self.socket = socket
        self.controller = controller
    }

    /// Serves the connection until it ends.
    func serve() {
        var pace = LinkPace(perSecond: 10, burst: 50)
        // What its users write stays here for good: some hundreds an hour.
        var writing = LinkPace(perSecond: 0.2, burst: 120)
        // What they say in the chats, and the rest of what they do there.
        var talking = LinkPace(perSecond: 2, burst: 60)
        var moving = LinkPace(perSecond: 20, burst: 500)
        while let message = try? socket.readMessage(timeout: FederationTiming.current.silence, enforceDeadline: true) {
            let isAboutChat = message.name?.hasPrefix("wired.federation.chat_") == true
            let wait = isAboutChat ? moving.spend(LinkPace.cost(of: message)) : pace.spend(1)
            if wait > 0 { Foundation.Thread.sleep(forTimeInterval: wait) }
            switch message.name {
            case "wired.federation.get_thread":
                // Waits for the answer to leave: a server that does not read cannot ask for more.
                writer.sync { sendThread(for: message) }
            case "wired.federation.submit_thread", "wired.federation.submit_post", "wired.federation.submit_edit", "wired.federation.submit_delete",
                 "wired.federation.submit_reaction":
                guard writing.accepts(LinkPace.cost(of: message)) else {
                    Logger.warning("Linked server \(server.name) writes too much")
                    writer.sync { replyError("wired.error.link_busy", to: message) }
                    break
                }
                receiveSubmission(message)
            case "wired.federation.chat_say", "wired.federation.chat_me", "wired.federation.chat_reaction":
                guard talking.accepts(LinkPace.cost(of: message)) else {
                    writer.sync { replyError("wired.error.link_busy", to: message) }
                    break
                }
                receiveChat(message)
            case _ where isAboutChat:
                receiveChat(message)
            case "wired.federation.unlink":
                controller.peerUnlinked(server.id)
                return
            case "wired.send_ping":
                writer.sync { reply(P7Message(withName: "wired.ping", spec: socket.spec), to: message) }
            case "wired.ping", "wired.okay", "wired.error":
                break
            case _ where folders.answers(message):
                break
            default:
                writer.sync { replyError("wired.error.unrecognized_message", to: message) }
            }
        }
    }

    /// The other server is answered once what it sends is recorded, and before anybody is told of it.
    private func receiveSubmission(_ message: P7Message) {
        switch controller.record(message, from: server) {
        case .success(let announce):
            writer.sync { reply(P7Message(withName: "wired.okay", spec: socket.spec), to: message) }
            announce()
        case .failure(let refusal):
            writer.sync { replyError(refusal.name, to: message) }
        }
    }

    private func receiveChat(_ message: P7Message) {
        // What needs no answer gets none.
        let isRequest = message.uint32(forField: "wired.transaction") != nil
        switch controller.receiveChat(message, from: self) {
        case .success(let announce):
            if isRequest { writer.sync { reply(P7Message(withName: "wired.okay", spec: socket.spec), to: message) } }
            announce()
        case .failure(let refusal):
            if isRequest {
                writer.sync { replyError(refusal.name, to: message) }
            } else if message.name == "wired.federation.chat_join", let chat = LinkLimits.uuid(message.uuid(forField: "wired.federation.chat")),
                      let number = message.uint32(forField: "wired.federation.person") {
                // Somebody who was there before a cut may not come back.
                tell { [FederationController.kick(number, "", chat, self.controller.spec)] }
            }
        }
    }

    func close() {
        socket.abort()
    }

    /// Tells the other server that the link is undone, then ends the connection.
    func sayGoodbye() {
        writer.async { _ = self.socket.write(P7Message(withName: "wired.federation.unlink", spec: self.socket.spec)) }
        // Not from the queue that writes, which waits when the other server does not read.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { self.socket.abort() }
    }

    // MARK: - Announcements

    /// Sends what `messages` returns when its turn comes. A server that does not read is not waited for.
    func tell(_ messages: @escaping () -> [P7Message]) {
        LeafLock.checkNoneIsHeld()
        let isDeaf = lock.withLock { () -> Bool in
            guard untold < Self.maxWaiting else { return true }
            untold += 1
            writer.async {
                for message in messages() where self.socket.connected { _ = self.socket.write(message) }
                self.lock.withLock { self.untold -= 1 }
            }
            return false
        }
        guard isDeaf else { return }
        Logger.warning("Linked server \(server.name) does not read what it is sent: closing the connection")
        socket.abort()
    }

    func announce(_ announcement: Announcement) {
        LeafLock.checkNoneIsHeld()
        lock.lock()
        defer { lock.unlock() }
        guard !waiting.contains(.all), !waiting.contains(announcement) else { return }
        // Everything again is shorter than a long list of changes, and says as much.
        if announcement == .all || waiting.count >= Self.maxWaiting { waiting = [.all] } else { waiting.append(announcement) }
        guard !isSending else { return }
        isSending = true
        writer.async { self.sendNext() }
    }

    /// One at a time: the answers to the other server take their turn in between.
    private func sendNext() {
        lock.lock()
        guard !waiting.isEmpty, socket.connected else {
            isSending = false
            lock.unlock()
            return
        }
        let next = waiting.removeFirst()
        lock.unlock()
        send(next)
        writer.async { self.sendNext() }
    }

    private func send(_ announcement: Announcement) {
        switch announcement {
        case .folders:
            _ = socket.write(FolderAnswers.announcement(controller.sharedFolders(with: server.id), spec: socket.spec))
            return
        case .chats:
            _ = socket.write(controller.chatsMessage(for: server.id))
            return
        default: break
        }
        let shared = controller.sharedBoards(with: server.id)
        switch announcement {
        case .all:
            sendAll(shared)
        case .thread(let uuid, let isNew):
            sendThread(uuid, isNew: isNew, shared)
        case .removedThread(let uuid):
            sendRemoval(uuid)
        case .post(let uuid, let thread):
            guard let header = boards.header(ofThread: thread), shared.shownPath(of: header.board) != nil else { return sendRemoval(thread) }
            if !told.contains(thread) { sendThread(thread, isNew: false, shared) }
            guard let post = boards.relayed(post: uuid) else { return }
            let message = P7Message(withName: "wired.federation.post_put", spec: socket.spec)
            post.write(to: message, thread: thread)
            post.author.write(to: message, for: server.fingerprints.identity)
            header.writeReplies(to: message)
            if !post.icon.isEmpty { message.addParameter(field: "wired.user.icon", value: LinkLimits.icon(post.icon)) }
            _ = socket.write(message)
        case .removedPost(let uuid, let thread):
            guard let header = boards.header(ofThread: thread), shared.shownPath(of: header.board) != nil else { return sendRemoval(thread) }
            if !told.contains(thread) { sendThread(thread, isNew: false, shared) }
            let message = P7Message(withName: "wired.federation.post_removed", spec: socket.spec)
            message.addParameter(field: "wired.board.thread", value: thread)
            message.addParameter(field: "wired.board.post", value: uuid)
            header.writeReplies(to: message)
            _ = socket.write(message)
        case .folders, .chats:
            break
        }
    }

    private func sendAll(_ shared: SharedBoards) {
        _ = socket.write(FolderAnswers.announcement(controller.sharedFolders(with: server.id), spec: socket.spec))
        _ = socket.write(controller.chatsMessage(for: server.id))
        let shares = P7Message(withName: "wired.federation.shares", spec: socket.spec)
        shares.addParameter(field: "wired.federation.share_ids", value: shared.entries.map(\.share))
        shares.addParameter(field: "wired.federation.share_paths", value: shared.entries.map(\.shownPath))
        let writable = shared.entries.filter(\.isWritable).map(\.shownPath)
        if !writable.isEmpty { shares.addParameter(field: "wired.federation.writable_paths", value: writable) }
        _ = socket.write(shares)

        told = []
        for header in Self.headers(of: shared, in: boards) {
            guard socket.connected, let path = shared.shownPath(of: header.board) else { continue }
            let message = P7Message(withName: "wired.federation.thread_headers", spec: socket.spec)
            header.write(to: message, board: path)
            header.author.write(to: message, for: server.fingerprints.identity)
            _ = socket.write(message)
            told.insert(header.uuid)
        }
        _ = socket.write(P7Message(withName: "wired.federation.thread_headers.done", spec: socket.spec))
    }

    /// The most recently active threads: so many for one share, so many for all.
    static func headers(of shared: SharedBoards, in boards: BoardsController) -> [ThreadHeader] {
        func latest(_ headers: [ThreadHeader], _ limit: Int) -> [ThreadHeader] {
            headers.count <= limit ? headers : Array(headers.sorted { $0.lastActivity > $1.lastActivity }.prefix(limit))
        }
        let byShare = Dictionary(grouping: shared.entries, by: \.share).values.flatMap { entries in
            latest(boards.headers(inBoards: entries.map(\.path), limit: LinkLimits.threadsPerShare), LinkLimits.threadsPerShare)
        }
        return latest(byShare, LinkLimits.threads)
    }

    private func sendThread(_ uuid: String, isNew: Bool, _ shared: SharedBoards) {
        guard let header = boards.header(ofThread: uuid), let path = shared.shownPath(of: header.board) else { return sendRemoval(uuid) }
        let message = P7Message(withName: "wired.federation.thread_put", spec: socket.spec)
        header.write(to: message, board: path)
        header.author.write(to: message, for: server.fingerprints.identity)
        if isNew, let thread = boards.relayed(thread: uuid, posts: 0) {
            message.addParameter(field: "wired.board.text", value: LinkLimits.clip(thread.text, LinkLimits.text))
            if !thread.icon.isEmpty { message.addParameter(field: "wired.user.icon", value: LinkLimits.icon(thread.icon)) }
        }
        _ = socket.write(message)
        told.insert(uuid)
    }

    private func sendRemoval(_ uuid: String) {
        guard told.remove(uuid) != nil else { return }
        let message = P7Message(withName: "wired.federation.thread_removed", spec: socket.spec)
        message.addParameter(field: "wired.board.thread", value: uuid)
        _ = socket.write(message)
    }

    // MARK: - Answers

    private func sendThread(for request: P7Message) {
        // The same answer for a thread that does not exist and for one that is not shared.
        guard let uuid = LinkLimits.uuid(request.uuid(forField: "wired.board.thread")), let header = boards.header(ofThread: uuid),
              controller.sharedBoards(with: server.id).shownPath(of: header.board) != nil,
              let thread = boards.relayed(thread: uuid, posts: LinkLimits.posts) else {
            return replyError("wired.error.thread_not_found", to: request)
        }
        let authors = boards.reactions(inThread: uuid, from: server.fingerprints.identity)
        var icons = IconWriter()
        let message = P7Message(withName: "wired.federation.thread", spec: socket.spec)
        message.addParameter(field: "wired.board.thread", value: uuid)
        message.addParameter(field: "wired.board.text", value: LinkLimits.clip(thread.text, LinkLimits.text))
        icons.write(thread.icon, to: message)
        RelayedPost.Reaction.write(thread.reactions, by: authors[uuid], to: message)
        reply(message, to: request)

        for post in Self.latest(thread.posts.filter(\.isValid), within: LinkLimits.threadSize, reactedBy: authors) {
            guard socket.connected else { return }
            let message = P7Message(withName: "wired.federation.post_list", spec: socket.spec)
            post.write(to: message, thread: uuid)
            post.author.write(to: message, for: server.fingerprints.identity)
            icons.write(post.icon, to: message)
            RelayedPost.Reaction.write(post.reactions, by: authors[post.uuid], to: message)
            reply(message, to: request)
        }
        let done = P7Message(withName: "wired.federation.post_list.done", spec: socket.spec)
        done.addParameter(field: "wired.board.thread", value: uuid)
        reply(done, to: request)
    }

    /// The last posts, as many as `size` holds. Their reactions may take half as much again: the other server
    /// refuses the whole thread beyond twice this size.
    static func latest(_ posts: [RelayedPost], within size: Int, reactedBy authors: [String: [String]] = [:]) -> ArraySlice<RelayedPost> {
        var left = size, leftForReactions = size / 2
        let count = posts.reversed().prefix { post in
            left -= min(post.text.utf8.count, LinkLimits.text) + min(post.icon.count, LinkLimits.icon) + 256
            leftForReactions -= post.reactions.prefix(LinkLimits.reactions).reduce(0) { $0 + $1.emoji.utf8.count + 16 }
            leftForReactions -= (authors[post.uuid] ?? []).prefix(LinkLimits.reactionAuthors).reduce(0) { $0 + $1.utf8.count + 4 }
            return left >= 0 && leftForReactions >= 0
        }.count
        return posts.suffix(count)
    }

    private func reply(_ reply: P7Message, to message: P7Message) {
        if let transaction = message.uint32(forField: "wired.transaction") {
            reply.addParameter(field: "wired.transaction", value: transaction)
        }
        _ = socket.write(reply)
    }

    private func replyError(_ name: String, to message: P7Message) {
        reply(FederationController.error(name, spec: socket.spec), to: message)
    }
}
