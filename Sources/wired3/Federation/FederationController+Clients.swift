import Foundation
import WiredSwift

/// What the clients ask about the boards of other servers. They use the same messages as for the
/// boards of this one.
extension FederationController {
    // MARK: - Reading

    /// Adds the boards of other servers to the answer to `wired.board.get_boards`.
    func sendBoards(to client: Client, _ user: User, answering request: P7Message) {
        for branch in branches where branch.canRead(user) {
            for path in branch.paths {
                reply(boardMessage("wired.board.board_list", path, in: branch, for: client), to: client, request)
            }
        }
    }

    /// Adds their threads to the answer to a `wired.board.get_threads` that names no board.
    func sendThreads(to client: Client, _ user: User, answering request: P7Message) {
        for branch in branches where branch.canRead(user) {
            for board in branch.boards.boards { sendThreads(ofBoard: board.path, in: branch, to: client, request) }
        }
    }

    private func sendThreads(ofBoard board: String, in branch: Branch, to client: Client, _ request: P7Message) {
        for header in branch.boards.threads(inBoard: board) {
            reply(threadMessage("wired.board.thread_list", header, in: branch, for: client), to: client, request)
        }
    }

    /// Answers a message about a board, a thread or a post of another server.
    /// - Returns: `false` when it is about those of this one.
    func answers(_ message: P7Message, from client: Client) -> Bool {
        let branches = self.branches
        guard !branches.isEmpty, let user = client.user else { return false }

        let board = message.string(forField: "wired.board.board") ?? ""
        if let branch = branches.first(where: { $0.relativePath(of: board) != nil }), let path = branch.relativePath(of: board) {
            answer(message, path, in: branch, from: client, user)
            return true
        }
        if let thread = LinkLimits.uuid(message.uuid(forField: "wired.board.thread")),
           let branch = branches.first(where: { $0.boards.threads[thread] != nil }) {
            answer(message, thread: thread, in: branch, from: client, user)
            return true
        }
        // The posts of other servers are not listed here: one that this server does not have is theirs. To
        // change one, their thread must be named.
        if message.name == "wired.board.edit_post" || message.name == "wired.board.delete_post",
           let post = LinkLimits.uuid(message.uuid(forField: "wired.board.post")), boards.relayed(post: post) == nil {
            replyError("wired.error.permission_denied", to: client, message)
            return true
        }
        // Something of this server does not move to another one.
        if let destination = message.string(forField: "wired.board.new_board"),
           branches.contains(where: { $0.relativePath(of: destination) != nil }) {
            replyError("wired.error.permission_denied", to: client, message)
            return true
        }
        return false
    }

    private func answer(_ message: P7Message, _ path: String, in branch: Branch, from client: Client, _ user: User) {
        func isAllowed(_ privilege: String) -> Bool { user.hasPrivilege(name: "wired.account.board." + privilege) }
        let isRoot = path.isEmpty

        switch message.name {
        case "wired.board.add_thread" where isAllowed("read_boards") && isAllowed("add_threads") && branch.canRead(user):
            submitThread(message, path, in: branch, from: client, user)
        case "wired.board.get_threads" where isAllowed("read_boards") && branch.canRead(user):
            sendThreads(ofBoard: path, in: branch, to: client, message)
            reply(P7Message(withName: "wired.board.thread_list.done", spec: spec), to: client, message)
        case "wired.board.search" where isAllowed("read_boards") && isAllowed("search_boards") && branch.canRead(user):
            // The texts are on the other server: nothing to look in.
            reply(P7Message(withName: "wired.board.search_list.done", spec: spec), to: client, message)
        case "wired.board.get_board_info" where isAllowed("get_board_info"):
            replyInfo(of: branch.root + (isRoot ? "" : "/" + path), branch.board, to: client, message)
        case "wired.board.delete_board" where isAllowed("delete_boards") && isRoot:
            changeBranch(branch, message, from: client, event: .boardDeletedBoard) { _, shown in shown = false }
        case "wired.board.rename_board" where isAllowed("rename_boards") && isRoot, "wired.board.move_board" where isAllowed("move_boards") && isRoot:
            rename(branch, message, from: client)
        case "wired.board.set_board_info" where isAllowed("set_board_info") && isRoot:
            restrict(branch, message, from: client)
        case "wired.board.add_board" where isAllowed("add_boards") && isRoot:
            replyError("wired.error.board_exists", to: client, message)
        default:
            replyError("wired.error.permission_denied", to: client, message)
        }
    }

    private func answer(_ message: P7Message, thread: String, in branch: Branch, from client: Client, _ user: User) {
        let isReading = message.name == "wired.board.get_thread" || message.name == "wired.board.get_reactions"
        guard user.hasPrivilege(name: "wired.account.board.read_boards"), branch.canRead(user) else {
            return replyError("wired.error.permission_denied", to: client, message)
        }
        guard isReading else { return submit(message, thread: thread, in: branch, from: client, user) }
        read(thread, in: branch, for: client) { content in
            if message.name == "wired.board.get_thread" {
                self.send(content, thread, in: branch, to: client, message)
            } else {
                self.sendReactions(of: content, thread, to: client, message)
            }
        }
    }

    // MARK: - Threads

    /// `completion` is called with `nil` when the other server cannot be reached. The thread that serves
    /// the client goes on meanwhile.
    func read(_ thread: String, in branch: Branch, for client: Client, completion: @escaping (RelayedThread?) -> Void) {
        let (cached, outgoing) = change { state -> (RelayedThread?, OutgoingLink?) in
            (state.links[branch.id]?.cache.thread(thread), state.links[branch.id]?.outgoing)
        }
        if let cached {
            completion(cached)
        } else if let outgoing {
            outgoing.read(thread: thread, for: Self.person(client), completion: completion)
        } else {
            completion(nil)
        }
    }

    private func send(_ content: RelayedThread?, _ thread: String, in branch: Branch, to client: Client, _ request: P7Message) {
        guard let content else { return replyAway(to: client, request) }
        let message = P7Message(withName: "wired.board.thread", spec: spec)
        message.addParameter(field: "wired.board.thread", value: thread)
        message.addParameter(field: "wired.board.text", value: content.text)
        message.addParameter(field: "wired.user.icon", value: content.icon)
        // An older client does not know the field: it is left out.
        if content.isChanged { message.addParameter(field: "wired.federation.author", value: branch.origin) }
        reply(message, to: client, request)

        for post in content.posts {
            let message = P7Message(withName: "wired.board.post_list", spec: spec)
            post.write(to: message, thread: thread)
            message.addParameter(field: "wired.user.icon", value: post.icon)
            message.addParameter(field: "wired.board.own_post", value: client.user.map { Self.isOwn(post.author, $0) } == true)
            Self.sign(message, nick: post.nick, of: branch.server(of: post.author), for: client)
            reply(message, to: client, request)
        }
        let done = P7Message(withName: "wired.board.post_list.done", spec: spec)
        done.addParameter(field: "wired.board.thread", value: thread)
        reply(done, to: client, request)
    }

    private func sendReactions(of content: RelayedThread?, _ thread: String, to client: Client, _ request: P7Message) {
        guard let content else { return replyAway(to: client, request) }
        let post = LinkLimits.uuid(request.uuid(forField: "wired.board.post"))
        let reactions = post == nil ? content.reactions : content.posts.first { $0.uuid == post }?.reactions ?? []
        for reaction in reactions {
            let message = P7Message(withName: "wired.board.reaction_list", spec: spec)
            message.addParameter(field: "wired.board.thread", value: thread)
            if let post { message.addParameter(field: "wired.board.post", value: post) }
            message.addParameter(field: "wired.board.reaction.emoji", value: reaction.emoji)
            message.addParameter(field: "wired.board.reaction.count", value: reaction.count)
            let isOwn = client.user.map { user in reaction.users.contains { Self.isOwn($0, user) } } == true
            message.addParameter(field: "wired.board.reaction.is_own", value: isOwn)
            reply(message, to: client, request)
        }
        reply(P7Message(withName: "wired.okay", spec: spec), to: client, request)
    }

    func replyAway(to client: Client, _ request: P7Message) {
        guard !Self.isRecent(client) else { return replyError("wired.error.link_unreachable", to: client, request) }
        // The number would mean nothing to it: one it knows, with words.
        let error = Self.error("wired.error.internal_error", spec: spec)
        error.addParameter(field: "wired.error.string", value: "The server this comes from cannot be reached at the moment.")
        reply(error, to: client, request)
    }

    // MARK: - The branch, which belongs to the administrator of this server

    private func rename(_ branch: Branch, _ message: P7Message, from client: Client) {
        guard let name = message.string(forField: "wired.board.new_board"), !name.isEmpty else {
            return replyError("wired.error.invalid_message", to: client, message)
        }
        // It stays at the top: inside a board that is itself shared, it would be shared again.
        guard LinkLimits.boardPath(name) != nil, !name.contains("/") else { return replyError("wired.error.permission_denied", to: client, message) }
        let isTaken = isNameTaken(name) || currentLinks.contains { $0.server.branch.name == name }
        guard !isTaken else { return replyError("wired.error.board_exists", to: client, message) }
        changeBranch(branch, message, from: client, event: .boardRenamedBoard, parameters: [branch.root, name]) { board, _ in board.name = name }
    }

    private func restrict(_ branch: Branch, _ message: P7Message, from client: Client) {
        guard let owner = message.string(forField: "wired.board.owner"), let group = message.string(forField: "wired.board.group"),
              let ownerRead = message.bool(forField: "wired.board.owner.read"), let groupRead = message.bool(forField: "wired.board.group.read"),
              let everyoneRead = message.bool(forField: "wired.board.everyone.read") else {
            return replyError("wired.error.invalid_message", to: client, message)
        }
        // Whoever may write is for the other server to say: nobody, for now.
        changeBranch(branch, message, from: client, event: .boardSetBoardInfo) { board, _ in
            board.owner = owner
            board.group = group
            board.ownerRead = ownerRead
            board.groupRead = groupRead
            board.everyoneRead = everyoneRead
        }
    }

    private func changeBranch(_ branch: Branch, _ message: P7Message, from client: Client, event: WiredServerEvent, parameters: [String]? = nil,
                              _ body: @escaping (inout LinkedServer.Branch, inout Bool) -> Void) {
        work.async {
            guard var server = self.link(branch.id)?.server else { return self.replyError("wired.error.board_not_found", to: client, message) }
            body(&server.branch, &server.shown)
            do {
                try self.store.setBranch(server.branch, shown: server.shown, of: server.id)
            } catch {
                Logger.error("Cannot change the branch of a linked server: \(error)")
                return self.replyError("wired.error.internal_error", to: client, message)
            }
            self.reply(P7Message(withName: "wired.okay", spec: self.spec), to: client, message)
            self.show(server)
            App?.serverController?.recordEvent(event, client: client, parameters: parameters ?? [branch.root])
        }
    }

    /// Makes the branch what `server` says it is. Call in `work`.
    private func show(_ server: LinkedServer) {
        let before = branch(server.id)
        change { state in
            state.links[server.id]?.server.shown = server.shown
            state.links[server.id]?.server.isHidden = !server.shown
            state.links[server.id]?.server.branch = server.branch
        }
        announce(from: before, to: branch(server.id))
        announceChats(of: server.fingerprints.identity)
        broadcastLinksChanged()
    }

    /// Shows what a linked server shares, or hides it. Call in `work`.
    /// - Returns: `false` when there is no such link.
    func show(_ id: String, _ isShown: Bool = true) throws -> Bool {
        guard var server = link(id)?.server else { return false }
        guard server.shown != isShown || server.isHidden == isShown else { return true }
        server.shown = isShown
        guard isShown else {
            try store.setBranch(server.branch, shown: false, of: id)
            show(server)
            return true
        }
        // A board or a file may have taken the name while the branch was hidden.
        if isNameTaken(server.branch.name) { server.branch.name = freeBranchName(for: server) }
        try store.setBranch(server.branch, shown: true, of: id)
        show(server)
        return true
    }

    private func replyInfo(of path: String, _ board: LinkedServer.Branch, to client: Client, _ request: P7Message) {
        let message = P7Message(withName: "wired.board.board_info", spec: spec)
        message.addParameter(field: "wired.board.board", value: path)
        message.addParameter(field: "wired.board.owner", value: board.owner)
        message.addParameter(field: "wired.board.owner.read", value: board.ownerRead)
        message.addParameter(field: "wired.board.owner.write", value: false)
        message.addParameter(field: "wired.board.group", value: board.group)
        message.addParameter(field: "wired.board.group.read", value: board.groupRead)
        message.addParameter(field: "wired.board.group.write", value: false)
        message.addParameter(field: "wired.board.everyone.read", value: board.everyoneRead)
        message.addParameter(field: "wired.board.everyone.write", value: false)
        reply(message, to: client, request)
    }

    // MARK: - Replies

    func reply(_ reply: P7Message, to client: Client, _ request: P7Message) {
        if let transaction = request.uint32(forField: "wired.transaction") { reply.addParameter(field: "wired.transaction", value: transaction) }
        _ = client.send(reply)
    }

    func replyError(_ name: String, to client: Client, _ request: P7Message) {
        reply(Self.error(name, spec: spec), to: client, request)
    }
}
