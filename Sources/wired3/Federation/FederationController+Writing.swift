import Crypto
import Foundation
import WiredSwift

/// Why something is not accepted from a linked server: the name of an error.
struct LinkRefusal: Error, Equatable {
    let name: String

    init(_ name: String) { self.name = "wired.error." + name }
}

/// What users write in the boards of another server than their own. The one that has the board decides:
/// the other only asks, in the name of its user.
extension FederationController {
    // MARK: - On the server of the author

    static func isOwn(_ author: RemoteAuthor, _ user: User) -> Bool { author.user.map { isOwn($0, user) } == true }

    static func isOwn(_ author: Int64, _ user: User) -> Bool { author == user.id && BoardOwnership.hasRights(user.username ?? "") }

    /// Whether this user can write to other servers at all: several people share the account of the
    /// visitors, and an older client would not show where it goes.
    func mayWrite(_ user: User, from client: Client) -> Bool {
        user.id != nil && BoardOwnership.hasRights(user.username ?? "") && Self.isRecent(client)
            && client.socket.peerKnows(fieldNamed: "wired.federation.writable")
    }

    func submitThread(_ message: P7Message, _ board: String, in branch: Branch, from client: Client, _ user: User) {
        guard let subject = message.string(forField: "wired.board.subject"), let text = message.string(forField: "wired.board.text") else {
            return replyError("wired.error.invalid_message", to: client, message)
        }
        submit(message, "submit_thread", ["wired.board.board": board, "wired.board.subject": subject, "wired.board.text": text],
               to: Place(branch: branch, board: board, client: client, user: user)) { server in
            server.recordEvent(.boardAddedThread, client: client, parameters: [subject, branch.path(of: board)])
        }
    }

    /// Anything a user does to a thread of another server, or to one of its posts.
    func submit(_ message: P7Message, thread: String, in branch: Branch, from client: Client, _ user: User) {
        guard let header = branch.boards.threads[thread] else { return replyError("wired.error.thread_not_found", to: client, message) }
        let deed: Deed
        switch message.name {
        case "wired.board.add_post": deed = Deed("submit_post", needs: "add_posts", ["text"], event: .boardAddedPost)
        case "wired.board.edit_thread": deed = Deed("submit_edit", needs: "edit_own_threads_and_posts", ["subject", "text"], event: .boardEditedThread)
        case "wired.board.edit_post": deed = Deed("submit_edit", needs: "edit_own_threads_and_posts", ["text"], ofPost: true, event: .boardEditedPost)
        case "wired.board.delete_thread": deed = Deed("submit_delete", needs: "delete_own_threads_and_posts", event: .boardDeletedThread)
        case "wired.board.delete_post": deed = Deed("submit_delete", needs: "delete_own_threads_and_posts", ofPost: true, event: .boardDeletedPost)
        case "wired.board.add_reaction": deed = Deed("submit_reaction", needs: "add_reactions", ["reaction.emoji"])
        // Moving is for those who look after the other server.
        default: return replyError("wired.error.permission_denied", to: client, message)
        }
        // A user moderates nothing there: only what they wrote.
        let isAboutThread = message.name == "wired.board.edit_thread" || message.name == "wired.board.delete_thread"
        guard user.hasPrivilege(name: "wired.account.board." + deed.privilege), !isAboutThread || Self.isOwn(header.author, user) else {
            return replyError("wired.error.permission_denied", to: client, message)
        }
        var fields: [String: Any] = ["wired.board.thread": thread]
        for field in deed.texts.map({ "wired.board." + $0 }) {
            guard let text = message.string(forField: field) else { return replyError("wired.error.invalid_message", to: client, message) }
            fields[field] = text
        }
        if let post = message.uuid(forField: "wired.board.post"), deed.isOfPost || message.name == "wired.board.add_reaction" {
            guard let post = LinkLimits.uuid(post) else { return replyError("wired.error.invalid_message", to: client, message) }
            fields["wired.board.post"] = post
        }
        guard !deed.isOfPost || fields["wired.board.post"] != nil else { return replyError("wired.error.invalid_message", to: client, message) }
        submit(message, deed.message, fields, to: Place(branch: branch, board: header.board, client: client, user: user)) { server in
            guard let event = deed.event else { return }
            server.recordEvent(event, client: client, parameters: [header.subject, branch.path(of: header.board)])
        }
    }

    private struct Deed {
        let message: String
        let privilege: String
        let texts: [String]
        let isOfPost: Bool
        let event: WiredServerEvent?

        init(_ message: String, needs privilege: String, _ texts: [String] = [], ofPost isOfPost: Bool = false, event: WiredServerEvent? = nil) {
            (self.message, self.privilege, self.texts, self.isOfPost, self.event) = (message, privilege, texts, isOfPost, event)
        }
    }

    /// Where a user writes.
    private struct Place {
        let branch: Branch
        let board: String
        let client: Client
        let user: User
    }

    /// Sends what a user wrote, and answers them once the other server has it, or has not.
    private func submit(_ request: P7Message, _ name: String, _ fields: [String: Any], to place: Place, then record: @escaping (ServerController) -> Void) {
        let branch = place.branch, client = place.client, user = place.user
        guard mayWrite(user, from: client), let number = user.id, branch.boards.isWritable(place.board),
              // The files would stay here: better none than a thread that names some nobody can open.
              App?.attachmentsController?.attachmentIDsFromMessage(request)?.isEmpty != false else {
            return replyError("wired.error.permission_denied", to: client, request)
        }
        // Nothing is cut: what does not fit is refused, and stays in the hands of who wrote it.
        guard fields["wired.board.text"].map({ ($0 as? String ?? "").utf8.count <= LinkLimits.text }) != false else {
            return replyError("wired.error.invalid_message", to: client, request)
        }
        guard let outgoing = read({ $0.links[branch.id]?.outgoing }), let seal = outgoing.seal, let own = identity?.fingerprints?.identity else {
            return replyError("wired.error.link_unreachable", to: client, request)
        }
        let message = P7Message(withName: "wired.federation." + name, spec: spec)
        fields.forEach { message.addParameter(field: $0.key, value: $0.value) }
        message.addParameter(field: "wired.federation.author_id", value: seal.id(of: number))
        // Never the login, even without a nick: it is for this server only.
        message.addParameter(field: "wired.user.nick", value: PersonCard(client).nick)

        let isNew = name == "submit_thread" || name == "submit_post"
        if isNew, let icon = client.icon, !LinkLimits.icon(icon).isEmpty { message.addParameter(field: "wired.user.icon", value: icon) }
        guard accepts(LinkPace.cost(of: message), from: number) else { return replyError("wired.error.link_busy", to: client, request) }
        let key = isNew ? Self.key(number, fields) : nil
        let submission = key.map { self.submission($0, to: branch.id) }
        if let submission { message.addParameter(field: "wired.federation.submission", value: submission) }
        // Before it leaves: when it comes back, it is known to be theirs.
        let peer = outgoing.server.fingerprints.identity
        let uuid = submission.map { SubmissionIdentifier.derived(from: $0, of: own) } ?? (fields["wired.board.post"] ?? fields["wired.board.thread"]) as? String
        var sending: UInt32?
        if isNew || name == "submit_edit", let uuid {
            do {
                sending = try store.noteWritten(uuid, on: peer, Self.written(by: number, message), isNew: isNew)
            } catch {
                Logger.error("Cannot remember what a user writes on a linked server: \(error)")
                return replyError("wired.error.internal_error", to: client, request)
            }
        }

        outgoing.submit(message) { [sending] answer in
            if let uuid { self.settle(uuid, name, sending, answer, on: peer, link: branch.id) }
            // Lost: the same text sent again will carry the same identifier, and be there once.
            if let key, answer != .lost { self.change { $0.links[branch.id]?.unanswered[key] = nil } }
            switch answer {
            case .recorded:
                if let thread = fields["wired.board.thread"] as? String { self.change { $0.links[branch.id]?.cache.remove(thread) } }
                self.reply(P7Message(withName: "wired.okay", spec: self.spec), to: client, request)
                if let server = App?.serverController { record(server) }
            case .refused(let error):
                self.replyError(Self.writingErrors.contains(error) ? error : "wired.error.internal_error", to: client, request)
            case .lost:
                self.replyError("wired.error.link_unreachable", to: client, request)
            }
        }
    }

    /// Keeps the proof of what was written there in step with what the other server answers.
    private func settle(_ uuid: String, _ name: String, _ sending: UInt32?, _ answer: OutgoingLink.Answer, on peer: String, link: String) {
        let isRecorded = answer == .recorded
        if name == "submit_delete", isRecorded {
            perform("forget what a user wrote") { try store.forgetWritten(uuid, on: peer) }
        }
        // A new one sent again is the same: the other server may have the first, with another icon.
        guard let sending, answer != .lost, name == "submit_edit" || !isRecorded else { return }
        perform("remember what a user wrote") { try store.settleWritten(uuid, on: peer, sending, isRecorded: isRecorded) }
        if isRecorded { verifyAgain(uuid, from: link) }
    }

    /// The subject of a thread, not its posts, is held here: one that stays as it was, though its author has changed it, is not
    /// theirs any more. The other server is given time to show the new one.
    private func verifyAgain(_ thread: String, from id: String) {
        work.asyncAfter(deadline: .now() + FederationTiming.current.thread) { [weak self] in
            guard let self, let server = self.link(id)?.server, let held = self.read({ $0.links[id]?.boards.threads[thread] }) else { return }
            var header = held
            self.verify(&header, from: server.fingerprints.identity)
            if header != held { _ = self.put(header, nil, from: id) }
        }
    }

    private static func written(by user: Int64, _ message: P7Message) -> WrittenText {
        var written = WrittenText(user: user, nick: message.string(forField: "wired.user.nick") ?? "")
        // As the other server gives it back.
        if let subject = message.string(forField: "wired.board.subject") { written.add(.subject, Data(LinkLimits.line(subject, LinkLimits.subject).utf8)) }
        if let text = message.string(forField: "wired.board.text") { written.add(.text, Data(text.utf8)) }
        if let icon = message.data(forField: "wired.user.icon") { written.add(.icon, icon) }
        return written
    }

    /// The other server's word is taken for these errors only.
    private static let writingErrors: Set<String> = Set(["permission_denied", "board_not_found", "thread_not_found", "post_not_found", "invalid_message",
                                                         "link_busy", "link_unreachable"].map { "wired.error." + $0 })

    /// One user must not use up what the other server accepts from all.
    func accepts(_ cost: Double, from user: Int64) -> Bool {
        change { state in
            if state.writers.count >= 1000 { state.writers = [:] }
            var pace = state.writers[user] ?? LinkPace(perSecond: 0.5, burst: 80)
            defer { state.writers[user] = pace }
            return pace.accepts(cost)
        }
    }

    /// What a new thread or post is submitted with, the same as long as nobody said what became of it.
    private func submission(_ key: String, to link: String) -> String {
        change { state in
            if let known = state.links[link]?.unanswered[key] { return known }
            if state.links[link]?.unanswered.count ?? 0 >= 500 { state.links[link]?.unanswered = [:] }
            let new = UUID().uuidString.lowercased()
            state.links[link]?.unanswered[key] = new
            return new
        }
    }

    private static func key(_ user: Int64, _ fields: [String: Any]) -> String {
        let text = "\(user)" + fields.sorted { $0.key < $1.key }.map { "\u{0}\($0.key)\u{0}\($0.value)" }.joined()
        return Data(SHA256.hash(data: Data(text.utf8))).hexadecimal
    }

    // MARK: - On the server that has the board

    /// Records what a user of a linked server wrote.
    /// - Returns: What to do once that server was answered: tell everybody.
    func record(_ message: P7Message, from server: LinkedServer) -> Result<() -> Void, LinkRefusal> {
        guard let author = message.data(forField: "wired.federation.author_id"), (16...64).contains(author.count),
              let nick = message.string(forField: "wired.user.nick").map({ LinkLimits.line($0) }), !nick.isEmpty,
              (message.string(forField: "wired.board.text") ?? "").utf8.count <= LinkLimits.text else { return .failure(LinkRefusal("invalid_message")) }
        let writer = Writer(login: RemoteLogin(server: server.fingerprints.identity, author: author).login, nick: nick, server: server.name,
                            fingerprint: server.fingerprints.identity, icon: LinkLimits.icon(message.data(forField: "wired.user.icon")))
        // In turn with the changes of the shares: nothing comes in once one is closed.
        return work.sync {
            guard link(server.id) != nil else { return .failure(LinkRefusal("permission_denied")) }
            let shared = sharedBoards(with: server.id)
            if message.name == "wired.federation.submit_thread" { return recordThread(message, by: writer, shared) }

            // The same answer for a thread that does not exist and for one that is not shared.
            guard let uuid = LinkLimits.uuid(message.uuid(forField: "wired.board.thread")), let thread = boards.getThread(uuid: uuid),
                  shared.shownPath(of: thread.board) != nil else { return .failure(LinkRefusal("thread_not_found")) }
            guard shared.isWritable(thread.board) else { return .failure(LinkRefusal("permission_denied")) }
            switch message.name {
            case "wired.federation.submit_post": return recordPost(message, by: writer, in: thread)
            case "wired.federation.submit_edit": return recordEdit(message, by: writer, in: thread)
            case "wired.federation.submit_delete": return recordRemoval(message, by: writer, in: thread)
            case "wired.federation.submit_reaction": return recordReaction(message, by: writer, in: thread)
            default: return .failure(LinkRefusal("unrecognized_message"))
            }
        }
    }

    private struct Writer {
        let login: String
        let nick: String
        let server: String
        let fingerprint: String
        let icon: Data

        var fullNick: String { FederationController.fullNick(nick, of: server) }
    }

    private static let failure = Result<() -> Void, LinkRefusal>.failure(LinkRefusal("internal_error"))

    /// The identifier of a new thread or post: the same each time it is sent.
    private func identifier(of message: P7Message, by writer: Writer) -> String? {
        LinkLimits.uuid(message.uuid(forField: "wired.federation.submission")).map { SubmissionIdentifier.derived(from: $0, of: writer.fingerprint) }
    }

    /// Whether something here has this identifier, and who wrote it.
    private func author(of uuid: String) -> String? {
        boards.getThread(uuid: uuid)?.login ?? boards.post(uuid)?.login
    }

    private func recordThread(_ message: P7Message, by writer: Writer, _ shared: SharedBoards) -> Result<() -> Void, LinkRefusal> {
        guard let uuid = identifier(of: message, by: writer), let shown = message.string(forField: "wired.board.board"),
              let subject = message.string(forField: "wired.board.subject"), let text = message.string(forField: "wired.board.text") else {
            return .failure(LinkRefusal("invalid_message"))
        }
        guard let board = shared.entries.first(where: { $0.shownPath == shown }) else { return .failure(LinkRefusal("board_not_found")) }
        guard board.isWritable else { return .failure(LinkRefusal("permission_denied")) }
        if let author = author(of: uuid) { return author == writer.login ? .success({}) : .failure(LinkRefusal("invalid_message")) }
        guard !isKnown(uuid) else { return .failure(LinkRefusal("invalid_message")) }
        guard let thread = boards.addThread(board: board.path, subject: LinkLimits.line(subject, LinkLimits.subject), text: text, nick: writer.nick,
                                            login: writer.login, icon: writer.icon, uuid: uuid, origin: writer.server) else { return Self.failure }
        return .success {
            App?.serverController?.broadcastThreadAdded(thread: thread)
            self.threadAdded(uuid)
            self.recordEvent(.boardAddedThread, writer, thread)
        }
    }

    private func recordPost(_ message: P7Message, by writer: Writer, in thread: Thread) -> Result<() -> Void, LinkRefusal> {
        guard let uuid = identifier(of: message, by: writer), let text = message.string(forField: "wired.board.text") else {
            return .failure(LinkRefusal("invalid_message"))
        }
        if let author = author(of: uuid) { return author == writer.login ? .success({}) : .failure(LinkRefusal("invalid_message")) }
        guard let post = boards.addPost(threadUUID: thread.uuid, text: text, nick: writer.nick, login: writer.login, icon: writer.icon, uuid: uuid,
                                        origin: writer.server) else { return Self.failure }
        return .success {
            App?.serverController?.broadcastThreadChanged(thread: thread, appendedPost: post)
            self.postChanged(uuid, thread: thread.uuid)
            self.recordEvent(.boardAddedPost, writer, thread)
        }
    }

    /// The post a message names, or `nil` when it names none.
    private func post(_ message: P7Message, in thread: Thread, writtenBy writer: Writer?) -> Result<Post?, LinkRefusal> {
        guard let name = message.uuid(forField: "wired.board.post") else {
            return writer.map { $0.login == thread.login } != false ? .success(nil) : .failure(LinkRefusal("permission_denied"))
        }
        guard let post = LinkLimits.uuid(name).flatMap(boards.post), post.thread == thread.uuid else { return .failure(LinkRefusal("post_not_found")) }
        return writer.map { $0.login == post.login } != false ? .success(post) : .failure(LinkRefusal("permission_denied"))
    }

    private func recordEdit(_ message: P7Message, by writer: Writer, in thread: Thread) -> Result<() -> Void, LinkRefusal> {
        guard let text = message.string(forField: "wired.board.text") else { return .failure(LinkRefusal("invalid_message")) }
        return post(message, in: thread, writtenBy: writer).flatMap { post in
            if let post {
                guard let post = boards.editPost(uuid: post.uuid, text: text) else { return Self.failure }
                return .success {
                    App?.serverController?.broadcastThreadChanged(thread: thread, appendedPost: post)
                    self.postChanged(post.uuid, thread: thread.uuid)
                    self.recordEvent(.boardEditedPost, writer, thread)
                }
            }
            let subject = message.string(forField: "wired.board.subject").map { LinkLimits.line($0, LinkLimits.subject) } ?? thread.subject
            guard let thread = boards.editThread(uuid: thread.uuid, subject: subject, text: text) else { return Self.failure }
            return .success {
                App?.serverController?.broadcastThreadChanged(thread: thread)
                self.threadChanged(thread.uuid)
                self.recordEvent(.boardEditedThread, writer, thread)
            }
        }
    }

    private func recordRemoval(_ message: P7Message, by writer: Writer, in thread: Thread) -> Result<() -> Void, LinkRefusal> {
        post(message, in: thread, writtenBy: writer).flatMap { post in
            if let post {
                guard boards.deletePost(uuid: post.uuid) else { return Self.failure }
                App?.attachmentsController?.deleteBoardAttachments(forPost: post.uuid)
                return .success {
                    App?.serverController?.broadcastThreadChanged(thread: thread)
                    self.postDeleted(post.uuid, thread: thread.uuid)
                    self.recordEvent(.boardDeletedPost, writer, thread)
                }
            }
            guard boards.deleteThread(uuid: thread.uuid) else { return Self.failure }
            App?.attachmentsController?.deleteBoardAttachments(forThread: thread.uuid)
            return .success {
                App?.serverController?.broadcastThreadDeleted(uuid: thread.uuid)
                self.threadDeleted(thread.uuid)
                self.recordEvent(.boardDeletedThread, writer, thread)
            }
        }
    }

    private func recordReaction(_ message: P7Message, by writer: Writer, in thread: Thread) -> Result<() -> Void, LinkRefusal> {
        guard let emoji = message.string(forField: "wired.board.reaction.emoji"), !emoji.isEmpty, LinkLimits.line(emoji, 64) == emoji else {
            return .failure(LinkRefusal("invalid_message"))
        }
        return post(message, in: thread, writtenBy: nil).flatMap { post in
            // Several nicks are told in one text, for clients of every version: the server is in it.
            let nick = writer.fullNick.replacingOccurrences(of: "|", with: "-")
            guard let result = boards.toggleReaction(threadUUID: thread.uuid, postUUID: post?.uuid, emoji: emoji, login: writer.login, nick: nick) else {
                return Self.failure
            }
            return .success {
                App?.serverController?.broadcastReaction(emoji, result, board: thread.board, threadUUID: thread.uuid, postUUID: post?.uuid, nick: nick)
                self.threadChanged(thread.uuid)
            }
        }
    }

    private func recordEvent(_ event: WiredServerEvent, _ writer: Writer, _ thread: Thread) {
        App?.serverController?.recordEvent(event, nick: writer.fullNick, login: nil, ip: "", parameters: [thread.subject, thread.board])
    }
}
