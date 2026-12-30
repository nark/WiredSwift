import Foundation
import WiredSwift

/// What a linked server shares, as the users of this one see it: a board that holds the others.
struct Branch: Equatable {
    /// Number of the link.
    let id: String
    /// Name of the server.
    let origin: String
    let board: LinkedServer.Branch
    let boards: RemoteBoards
    let isAvailable: Bool
    /// Whether it shares boards, or folders. The name is the same for both, and is kept for them everywhere.
    let hasBoards: Bool
    let hasFolders: Bool
    let folders: RemoteFolders

    var root: String { board.name }

    /// The root, then its boards, parents first.
    var paths: [String] { hasBoards ? [root] + boards.boards.map { path(of: $0.path) } : [] }

    func path(of board: String) -> String { root + "/" + board }

    /// Path in the branch of a board, "" for the root, or `nil` when it is not in the branch.
    func relativePath(of path: String) -> String? {
        if path == root { return "" }
        return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : nil
    }

    /// Name of the server of whoever wrote something in the branch, `nil` for a user of this one. What they wrote
    /// and was changed since is no longer their word: it is that of the server that has it.
    func server(of author: RemoteAuthor) -> String? {
        guard author.user != nil else { return author.server ?? origin }
        return author.isChanged ? origin : nil
    }

    func canRead(_ user: User) -> Bool { board.canRead(user) }
}

/// Boards shared by other servers, towards the clients of this one.
extension FederationController {
    // MARK: - Branches

    private static func branch(_ link: Link) -> Branch? {
        guard link.server.shown, link.server.offered > 0 || link.server.offeredFolders > 0, link.server.status != .unlinked else { return nil }
        return Branch(id: link.server.id, origin: link.server.name, board: link.server.branch, boards: link.boards, isAvailable: link.isAvailable,
                      hasBoards: link.server.offered > 0, hasFolders: link.server.offeredFolders > 0, folders: link.folders.offered)
    }

    /// The branch of a link, or `nil` when the users do not see it.
    func branch(_ id: String) -> Branch? { read { $0.links[id].flatMap(Self.branch) } }

    /// The branches that are shown.
    var branches: [Branch] {
        read { state in state.links.isEmpty ? [] : state.links.values.compactMap(Self.branch).sorted { $0.root < $1.root } }
    }

    /// Name of a new branch: no board nor file has it, nor another branch.
    func freeBranchName(for server: LinkedServer) -> String {
        let others = read { state in Set(state.links.values.filter { $0.server.id != server.id && $0.server.status != .unlinked }.map(\.server.branch.name)) }
        func isFree(_ name: String) -> Bool { !others.contains(name) && !isNameTaken(name) }
        // "/" would make a board inside another one.
        let base = "Shared by " + server.name.replacingOccurrences(of: "/", with: "-")
        if isFree(base) { return base }
        let withAddress = "\(base) (\(server.address))"
        if isFree(withAddress) { return withAddress }
        return (2...).lazy.map { "\(withAddress) \($0)" }.first(where: isFree) ?? withAddress
    }

    // MARK: - What a linked server says

    /// All that a linked server shares, at each connection and each change.
    /// - Returns: How many messages each client was sent.
    func received(_ received: RemoteBoards, from id: String) -> Int {
        var received = received
        let told = work.sync { () -> Int in
            guard let link = link(id), link.server.status == .active else { return 0 }
            takeThreadsBack(from: link.server)
            verify(&received, from: link.server.fingerprints.identity)
            let sent = received.threads.count
            let others = olderLinks(than: id).map(\.boards.threads)
            received.removeThreads { uuid in boards.getThread(uuid: uuid) != nil || others.contains { $0[uuid] != nil } }
            if received.threads.count < sent { noteConflict(sent - received.threads.count, of: link.server) }
            let claimed = claim(Set(received.threads.keys), for: id)
            let lacksThreads = received.threads.count < sent
            let count = received.boards.count
            if count != link.server.offered {
                perform("record what a linked server shares") { try store.setOffered(count, of: id) }
            }
            let before = branch(id)
            // While there was nothing to show, something of this server may have taken the name.
            if before == nil, count > 0 { renameBranchIfTaken(id) }
            change { state in
                state.links[id]?.server.offered = count
                state.links[id]?.boards = received
                state.links[id]?.lacksThreads = lacksThreads
                state.links[id]?.isAvailable = true
                // What was announced during a cut was missed.
                state.links[id]?.cache = ThreadCache()
            }
            let told = claimed + announce(from: before, to: branch(id)) + announceChats(of: link.server.fingerprints.identity)
            guard count != link.server.offered || received.topLevel != link.boards.topLevel else { return told }
            broadcastLinksChanged()
            return told + 1
        }
        linkChanged(id, to: .connected)
        return told
    }

    /// A server that was linked again with new keys has two links, until an administrator undoes the
    /// former. It is `server` that answers at that address now: the threads are in its branch, once.
    private func takeThreadsBack(from server: LinkedServer) {
        let former = currentLinks.filter { $0.server.id != server.id && $0.server.address == server.address && $0.state != .connected }
        for link in former where !link.boards.threads.isEmpty {
            let before = branch(link.server.id)
            change { state in
                state.links[link.server.id]?.boards.removeThreads { _ in true }
                state.links[link.server.id]?.cache = ThreadCache()
            }
            announce(from: before, to: branch(link.server.id))
        }
    }

    /// Whether a thread with this identifier is here, or in the branch of any link.
    func isKnown(_ thread: String) -> Bool {
        boards.getThread(uuid: thread) != nil || read { state in state.links.contains { $0.value.boards.threads[thread] != nil } }
    }

    /// The clients know a thread by its identifier: two servers may not both have it. The one linked first is
    /// right, whichever spoke first.
    private func olderLinks(than id: String) -> ArraySlice<Link> { currentLinks.prefix { $0.server.id != id } }

    /// Takes threads from the links made after that of `id`, which has them.
    /// - Returns: How many messages each client was sent.
    private func claim(_ threads: Set<String>, for id: String) -> Int {
        var told = 0
        for link in currentLinks.drop(while: { $0.server.id != id }).dropFirst() {
            let taken = threads.filter { link.boards.threads[$0] != nil }
            guard !taken.isEmpty else { continue }
            noteConflict(taken.count, of: link.server)
            let before = branch(link.server.id)
            change { state in
                state.links[link.server.id]?.boards.removeThreads(where: taken.contains)
                state.links[link.server.id]?.lacksThreads = true
                taken.forEach { state.links[link.server.id]?.cache.remove($0) }
            }
            told += announce(from: before, to: branch(link.server.id))
        }
        return told
    }

    private func noteConflict(_ count: Int, of server: LinkedServer) {
        Logger.warning("\(server.name) (\(server.address)) says that it has \(count) thread(s) of this server or of one linked before it: left out")
    }

    /// - Returns: How many messages each client was sent.
    func receivedAnnouncement(_ message: P7Message, from id: String, seal: AuthorSeal? = nil) -> Int {
        if message.name == "wired.federation.folders" { return received(RemoteFolders(from: message), from: id) }
        guard let uuid = LinkLimits.uuid(message.uuid(forField: "wired.board.thread")), let peer = link(id)?.server.fingerprints.identity else { return 0 }
        return work.sync {
            switch message.name {
            case "wired.federation.thread_put":
                guard var header = ThreadHeader(from: message, seal: seal) else { return 0 }
                verify(&header, from: peer)
                guard boards.getThread(uuid: uuid) == nil, !olderLinks(than: id).contains(where: { $0.boards.threads[uuid] != nil }) else {
                    // Said once, not at each change of the thread.
                    if change({ state in
                        defer { state.links[id]?.lacksThreads = true }
                        return state.links[id]?.lacksThreads == false
                    }), let server = link(id)?.server { noteConflict(1, of: server) }
                    return 0
                }
                let claimed = claim([uuid], for: id)
                guard let text = message.string(forField: "wired.board.text") else { return claimed + put(header, nil, from: id) }
                var thread = RelayedThread(text: LinkLimits.clip(text, LinkLimits.text), icon: LinkLimits.icon(message.data(forField: "wired.user.icon")))
                verify(&thread, of: header, from: peer)
                return claimed + put(header, thread, from: id)
            case "wired.federation.thread_removed":
                let isKnown = change { state -> Bool in
                    state.links[id]?.cache.remove(uuid)
                    return state.links[id]?.boards.remove(thread: uuid) ?? false
                }
                guard isKnown, let branch = branch(id) else { return 0 }
                announceRemoval(of: uuid, in: branch)
            case "wired.federation.post_put", "wired.federation.post_removed":
                let header = change { state -> ThreadHeader? in
                    guard var header = state.links[id]?.boards.threads[uuid] else { return nil }
                    header.readReplies(from: message)
                    state.links[id]?.boards.put(header)
                    state.links[id]?.cache.remove(uuid)
                    return header
                }
                guard let header, let branch = branch(id) else { return 0 }
                var posts = [RelayedPost(from: message, icon: LinkLimits.icon(message.data(forField: "wired.user.icon")), seal: seal)].compactMap { $0 }
                verify(&posts, from: peer)
                announceChange(of: header, post: message.name == "wired.federation.post_put" ? posts.first : nil, in: branch)
            default:
                return 0
            }
            return 1
        }
    }

    private func put(_ header: ThreadHeader, _ thread: RelayedThread?, from id: String) -> Int {
        let (former, isKept) = change { state -> (ThreadHeader?, Bool) in
            let former = state.links[id]?.boards.threads[header.uuid]
            state.links[id]?.cache.remove(header.uuid)
            return (former, state.links[id]?.boards.put(header) ?? false)
        }
        guard isKept, let branch = branch(id) else { return 0 }
        guard let former else {
            announceNew(header, thread, in: branch)
            return 1
        }
        if former.board != header.board { announceMove(of: header, in: branch) }
        announceChange(of: header, post: nil, in: branch)
        return former.board == header.board ? 1 : 2
    }

    /// The text of a thread has come.
    /// - Returns: The same, once it is known who wrote what.
    func receivedText(_ thread: RelayedThread, of uuid: String, from id: String) -> RelayedThread? {
        guard let link = link(id), let header = link.boards.threads[uuid] else { return nil }
        var thread = thread
        verify(&thread, of: header, from: link.server.fingerprints.identity)
        change { state in
            guard state.links[id]?.boards.threads[uuid] != nil else { return }
            state.links[id]?.cache.put(thread, for: uuid)
        }
        return thread
    }

    /// Call in `work`.
    func setAvailable(_ isAvailable: Bool, _ id: String) {
        let before = branch(id)
        change { $0.links[id]?.isAvailable = isAvailable }
        announce(from: before, to: branch(id))
        if let peer = link(id)?.server.fingerprints.identity { availabilityChanged(isAvailable, of: peer) }
    }

    // MARK: - Announcements to clients

    /// Tells the clients what changed in a branch: that it appeared, went, or anything in between.
    /// - Returns: How many messages each of them was sent at most, or what they count for.
    @discardableResult
    func announce(from before: Branch?, to after: Branch?) -> Int {
        guard before != after else { return 0 }
        let files = announceFiles(from: before, to: after)
        let old = before?.paths ?? [], new = after?.paths ?? []
        let kept = Set(old).intersection(new), gone = old.reversed().filter { !kept.contains($0) }, added = new.filter { !kept.contains($0) }
        if let after, after.hasBoards {
            let isSame = before?.root == after.root && before?.hasBoards == true
            let threads = isSame ? before.map { changes(from: $0, to: after, in: kept) } ?? [] : []
            // Told in detail, a server that changes everything without end would fill the clients.
            guard gone.count + added.count + threads.count <= Self.longestList else {
                if !isSame { gone.forEach(announceRemoval(ofBoard:)) }
                if !kept.contains(after.root) { announceNew([after.root], in: after) }
                announceRoot(after, from: before, reload: true)
                return files + Self.longestList + (isSame ? 0 : gone.count)
            }
            gone.forEach(announceRemoval(ofBoard:))
            announceNew(added, in: after)
            if isSame { announceRoot(after, from: before, reload: false) }
            threads.forEach { $0() }
            return files + gone.count + added.count + threads.count + 1
        }
        gone.forEach(announceRemoval(ofBoard:))
        return files + gone.count
    }

    private func announceRemoval(ofBoard path: String) {
        App?.serverController?.forEachBoardSubscriber { client, _ in
            let message = P7Message(withName: "wired.board.board_deleted", spec: self.spec)
            message.addParameter(field: "wired.board.board", value: path)
            _ = client.send(message)
        }
    }

    private func announceNew(_ paths: [String], in branch: Branch) {
        for path in paths {
            forEachReader(of: branch) { client, _ in _ = client.send(self.boardMessage("wired.board.board_added", path, in: branch, for: client)) }
        }
    }

    /// Beyond this many changes, clients are told once to read everything again, which counts for as much.
    static let longestList = 200

    /// The clients read the boards again when one of them changes: only the root is said to, for all.
    private func announceRoot(_ after: Branch, from before: Branch?, reload: Bool) {
        let isRestricted = before.map { $0.board != after.board } == true
        guard isRestricted || reload || before?.isAvailable != after.isAvailable || before?.boards.writable != after.boards.writable else { return }
        App?.serverController?.forEachBoardSubscriber { client, user in
            // An older client does not know what "available" is, and would read everything again for nothing.
            guard isRestricted || (after.canRead(user) && (reload || Self.isRecent(client))) else { return }
            let message = self.boardMessage("wired.board.board_info_changed", after.root, in: after, for: client)
            message.addParameter(field: "wired.board.readable", value: after.canRead(user))
            _ = client.send(message)
        }
    }

    private func changes(from before: Branch, to after: Branch, in paths: Set<String>) -> [() -> Void] {
        var changes: [() -> Void] = []
        for uuid in before.boards.threads.keys where after.boards.threads[uuid] == nil {
            changes.append { self.announceRemoval(of: uuid, in: after) }
        }
        for (uuid, header) in after.boards.threads where paths.contains(after.path(of: header.board)) {
            guard let former = before.boards.threads[uuid] else {
                changes.append { self.announceNew(header, nil, in: after) }
                continue
            }
            if former.board != header.board { changes.append { self.announceMove(of: header, in: after) } }
            if former != header { changes.append { self.announceChange(of: header, post: nil, in: after) } }
        }
        return changes
    }

    private func forEachReader(of branch: Branch, _ body: (Client, User) -> Void) {
        App?.serverController?.forEachBoardSubscriber { client, user in
            if branch.canRead(user) { body(client, user) }
        }
    }

    private func announceNew(_ header: ThreadHeader, _ thread: RelayedThread?, in branch: Branch) {
        var header = header
        header.emojis = ""
        if thread?.isChanged == true { header.author.isChanged = true }
        forEachReader(of: branch) { [header] client, _ in
            let message = self.threadMessage("wired.board.thread_added", header, in: branch, for: client)
            message.addParameter(field: "wired.board.text", value: thread?.text ?? "")
            message.addParameter(field: "wired.user.icon", value: thread?.icon ?? Data())
            _ = client.send(message)
        }
    }

    private func announceChange(of header: ThreadHeader, post: RelayedPost?, in branch: Branch) {
        forEachReader(of: branch) { client, user in
            let message = P7Message(withName: "wired.board.thread_changed", spec: self.spec)
            message.addParameter(field: "wired.board.board", value: branch.path(of: header.board))
            message.addParameter(field: "wired.board.thread", value: header.uuid)
            message.addParameter(field: "wired.board.subject", value: header.subject)
            if let editDate = header.editDate { message.addParameter(field: "wired.board.edit_date", value: editDate) }
            header.writeReplies(to: message)
            if let post {
                message.addParameter(field: "wired.board.post", value: post.uuid)
                message.addParameter(field: "wired.board.text", value: post.text)
                message.addParameter(field: "wired.user.icon", value: post.icon)
                message.addParameter(field: "wired.board.post_date", value: post.postDate)
                message.addParameter(field: "wired.board.own_post", value: Self.isOwn(post.author, user))
                if let editDate = post.editDate { message.addParameter(field: "wired.board.edit_date", value: editDate) }
                Self.sign(message, nick: post.nick, of: branch.server(of: post.author), for: client)
            }
            _ = client.send(message)
        }
    }

    private func announceMove(of header: ThreadHeader, in branch: Branch) {
        forEachReader(of: branch) { client, _ in
            let message = P7Message(withName: "wired.board.thread_moved", spec: self.spec)
            message.addParameter(field: "wired.board.thread", value: header.uuid)
            message.addParameter(field: "wired.board.new_board", value: branch.path(of: header.board))
            _ = client.send(message)
        }
    }

    private func announceRemoval(of uuid: String, in branch: Branch) {
        forEachReader(of: branch) { client, _ in
            let message = P7Message(withName: "wired.board.thread_deleted", spec: self.spec)
            message.addParameter(field: "wired.board.thread", value: uuid)
            _ = client.send(message)
        }
    }

    // MARK: - Messages

    /// A board of a branch, for whoever may read it.
    func boardMessage(_ name: String, _ path: String, in branch: Branch, for client: Client) -> P7Message {
        let message = P7Message(withName: name, spec: spec)
        message.addParameter(field: "wired.board.board", value: path)
        message.addParameter(field: "wired.board.readable", value: true)
        let canWrite = client.user.map { mayWrite($0, from: client) } == true && branch.relativePath(of: path).map(branch.boards.isWritable) == true
        message.addParameter(field: "wired.board.writable", value: canWrite)
        message.addParameter(field: "wired.federation.origin", value: branch.origin)
        message.addParameter(field: "wired.federation.available", value: branch.isAvailable)
        return message
    }

    /// `wired.board.thread_list` or `wired.board.thread_added`.
    func threadMessage(_ name: String, _ header: ThreadHeader, in branch: Branch, for client: Client) -> P7Message {
        let message = P7Message(withName: name, spec: spec)
        header.write(to: message, board: branch.path(of: header.board))
        message.addParameter(field: "wired.board.own_thread", value: client.user.map { Self.isOwn(header.author, $0) } == true)
        Self.sign(message, nick: header.nick, of: branch.server(of: header.author), for: client)
        return message
    }

    /// Says who wrote something. A client that does not know the field for the server reads it in the nick.
    /// - Parameter server: Name of the server they are a user of, `nil` for this one.
    static func sign(_ message: P7Message, nick: String, of server: String?, for client: Client) {
        guard let server else { return message.addParameter(field: "wired.user.nick", value: nick) }
        if isRecent(client) {
            message.addParameter(field: "wired.user.nick", value: nick)
            message.addParameter(field: "wired.federation.author", value: server)
        } else {
            message.addParameter(field: "wired.user.nick", value: Self.fullNick(nick, of: server))
        }
    }

    static func fullNick(_ nick: String, of server: String) -> String { "\(nick) · \(server)" }
}
