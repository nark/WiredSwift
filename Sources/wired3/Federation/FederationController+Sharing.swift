import Foundation
import WiredSwift

/// What this server shares, and tells the servers it is linked with.
extension FederationController {
    /// What a linked server may read at this moment.
    func sharedBoards(with id: String) -> SharedBoards {
        let (shares, writable) = read { ($0.links[id]?.shares ?? [:], $0.links[id]?.writable ?? []) }
        guard !shares.isEmpty else { return SharedBoards(boards: [:], shares: [:]) }
        return SharedBoards(boards: boards.readableByAll(), shares: shares, writable: writable, writableByAll: writable.isEmpty ? [] : boards.writableByAll())
    }

    /// Numbers of the links a board is itself shared with.
    func shares(of board: String) -> [String] {
        currentLinks.filter { $0.shares[board] != nil }.map(\.server.id)
    }

    /// Whether the users of the linked servers may write in a board. While it is shared with nobody, what
    /// to propose: the same as for the users of this server.
    func isShareWritable(_ board: String) -> Bool {
        let links = currentLinks.filter { $0.shares[board] != nil }
        guard !links.isEmpty else { return boards.getBoardInfo(path: board)?.everyoneWrite == true }
        return links.contains { $0.writable.contains(board) }
    }

    /// Shares a board with these links and no other. Call in `work`.
    /// - Parameter writable: Whether their users may write in it. `nil` changes nothing for those that have it.
    /// - Returns: The links it was opened to, and those it was closed to.
    func setShares(of board: String, with links: Set<String>, writable: Bool? = nil) throws -> (opened: [LinkedServer], closed: [LinkedServer]) {
        let before = Set(shares(of: board))
        let writers = Set(currentLinks.filter { $0.writable.contains(board) }.map(\.server.id))
        try store.setShares(of: board, with: links, writable: writable)
        try reloadShares()
        let changed = before.symmetricDifference(links)
            .union(writers.symmetricDifference(currentLinks.filter { $0.writable.contains(board) }.map(\.server.id)))
        tell(.all) { changed.contains($0.server.id) }
        announceSharedWith()
        let servers = currentLinks.map(\.server)
        return (servers.filter { links.subtracting(before).contains($0.id) }, servers.filter { before.subtracting(links).contains($0.id) })
    }

    /// Stops sharing a board itself, before it stops being readable by all. Call in `work`.
    ///
    /// Nothing of it is sent from the moment this begins, even when it fails: the board must then stay
    /// as it is, for a share written on disk never to be that of a board made private since.
    /// The users are not told yet: a change of the board follows.
    /// - Returns: The links it was shared with.
    func closeShares(of board: String) throws -> [LinkedServer] {
        let concerned = currentLinks.filter { $0.shares[board] != nil }.map(\.server)
        guard !concerned.isEmpty else { return [] }
        change { state in
            for server in concerned {
                state.links[server.id]?.shares[board] = nil
                state.links[server.id]?.writable.remove(board)
            }
        }
        defer {
            tell(.all) { link in concerned.contains { $0.id == link.server.id } }
            broadcastLinksChanged()
        }
        try store.removeShares(of: board)
        return concerned
    }

    private func reloadShares() throws {
        let shares = try store.shares(), writable = try store.writableShares()
        let isChanged = change { state -> Bool in
            let before = state.links
            for id in state.links.keys {
                state.links[id]?.shares = shares[id] ?? [:]
                state.links[id]?.writable = writable[id] ?? []
            }
            return state.links.contains { before[$0.key]?.shares != $0.value.shares || before[$0.key]?.writable != $0.value.writable }
        }
        if isChanged { broadcastLinksChanged() }
    }

    func tell(_ announcement: IncomingLink.Announcement, where isConcerned: (Link) -> Bool = { !$0.shares.isEmpty }) {
        let sessions = read { state in
            state.links.values.filter { $0.incoming != nil && isConcerned($0) }.compactMap(\.incoming)
        }
        sessions.forEach { $0.announce(announcement) }
    }

    // MARK: - What the users of this server are told

    /// Names of the linked servers that can read each board, by path. Those that are away count.
    var sharedWith: [String: [String]] { read(\.sharedWith) }

    /// Works out `sharedWith` again.
    /// - Returns: The paths of the boards for which it is not the same any more.
    @discardableResult
    func updateSharedWith() -> [String] {
        sharedWithLock.lock()
        defer { sharedWithLock.unlock() }
        let links = currentLinks.filter { !$0.shares.isEmpty }
        let before = sharedWith
        guard !links.isEmpty || !before.isEmpty else { return [] }

        let readable = links.isEmpty ? [:] : boards.readableByAll()
        var names: [String: Set<String>] = [:]
        for link in links {
            for entry in SharedBoards(boards: readable, shares: link.shares).entries { names[entry.path, default: []].insert(link.server.name) }
        }
        let after = names.mapValues { $0.sorted() }
        change { $0.sharedWith = after }
        return Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
    }

    /// Tells the users when other servers can read other boards than before.
    ///
    /// The clients read all the boards again when one of them changes: each is told of one, the highest
    /// that its user may read, however many there are.
    func announceSharedWith() {
        let changed = updateSharedWith().sorted { ($0.split(separator: "/").count, $0) < ($1.split(separator: "/").count, $1) }
            .compactMap { boards.getBoardInfo(path: $0) }
        guard !changed.isEmpty, let server = App?.serverController else { return }
        server.forEachBoardSubscriber { client, user in
            // To an older client nothing has changed.
            guard Self.isRecent(client), client.socket.peerKnows(fieldNamed: "wired.federation.shared_with"),
                  let board = changed.first(where: { $0.canRead(user: user.username ?? "", group: user.group ?? "") }) else { return }
            server.sendBoardInfoChanged(board, to: client, user)
        }
    }

    // MARK: - Changes in the boards of this server

    /// A board appeared, or its permissions changed.
    func boardsChanged() { tell(.all) }

    /// Deletes a board, or gives it another path. Call in `work`.
    ///
    /// Another board may take the path at once, a private one: nothing is shared under it from the moment this
    /// begins, and nothing on disk is left there.
    /// - Parameter newPath: `nil` when it is deleted.
    /// - Parameter body: Does it, answers whoever asked, and returns whether it is done.
    func moveShares(of path: String, to newPath: String?, around body: () -> Bool) throws {
        let concerned = Set(currentLinks.filter { !$0.shares.isEmpty }.map(\.server.id))
        change { state in
            for id in concerned {
                state.links[id]?.shares[path] = nil
                state.links[id]?.writable.remove(path)
            }
        }
        defer {
            perform("read the shares") { try reloadShares() }
            // Those that have nothing left to read are told too.
            tell(.all) { concerned.contains($0.server.id) }
            announceSharedWith()
        }
        guard let newPath else {
            try store.removeShares(of: path)
            _ = body()
            return
        }
        try store.moveShares(from: path, to: newPath)
        if !body() { try store.moveShares(from: newPath, to: path) }
    }

    func threadAdded(_ uuid: String) { tell(.thread(uuid.lowercased(), isNew: true)) }

    /// Its subject, its text, its board, or the reactions to it or to its posts.
    func threadChanged(_ uuid: String) { tell(.thread(uuid.lowercased(), isNew: false)) }

    func threadDeleted(_ uuid: String) { tell(.removedThread(uuid.lowercased())) }

    func postChanged(_ uuid: String, thread: String) { tell(.post(uuid.lowercased(), thread: thread.lowercased())) }

    func postDeleted(_ uuid: String, thread: String) { tell(.removedPost(uuid.lowercased(), thread: thread.lowercased())) }
}
