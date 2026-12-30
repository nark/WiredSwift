import Foundation
import WiredSwift

/// What this server shares, and tells the servers it is linked with.
extension FederationController {
    /// What a linked server may read at this moment.
    func sharedBoards(with id: String) -> SharedBoards {
        let shares = read { $0.links[id]?.shares ?? [:] }
        return SharedBoards(boards: shares.isEmpty ? [:] : boards.readableByAll(), shares: shares)
    }

    /// Numbers of the links a board is itself shared with.
    func shares(of board: String) -> [String] {
        currentLinks.filter { $0.shares[board] != nil }.map(\.server.id)
    }

    /// Shares a board with these links and no other. Call in `work`.
    /// - Returns: The links it was opened to, and those it was closed to.
    func setShares(of board: String, with links: Set<String>) throws -> (opened: [LinkedServer], closed: [LinkedServer]) {
        let before = Set(shares(of: board))
        try store.setShares(of: board, with: links)
        try reloadShares()
        let changed = before.symmetricDifference(links)
        tell(.all) { changed.contains($0.server.id) }
        let servers = currentLinks.map(\.server)
        return (servers.filter { links.subtracting(before).contains($0.id) }, servers.filter { before.subtracting(links).contains($0.id) })
    }

    /// Stops sharing a board itself, before it stops being readable by all. Call in `work`.
    ///
    /// Nothing of it is sent from the moment this begins, even when it fails: the board must then stay
    /// as it is, for a share written on disk never to be that of a board made private since.
    /// - Returns: The links it was shared with.
    func closeShares(of board: String) throws -> [LinkedServer] {
        let concerned = currentLinks.filter { $0.shares[board] != nil }.map(\.server)
        guard !concerned.isEmpty else { return [] }
        change { state in
            for server in concerned { state.links[server.id]?.shares[board] = nil }
        }
        defer {
            tell(.all) { link in concerned.contains { $0.id == link.server.id } }
            broadcastLinksChanged()
        }
        try store.removeShares(of: board)
        return concerned
    }

    private func reloadShares() throws {
        let shares = try store.shares()
        let isChanged = change { state -> Bool in
            let before = state.links.mapValues(\.shares)
            for id in state.links.keys { state.links[id]?.shares = shares[id] ?? [:] }
            return state.links.contains { before[$0.key] != $0.value.shares }
        }
        if isChanged { broadcastLinksChanged() }
    }

    private func tell(_ announcement: IncomingLink.Announcement, where isConcerned: (Link) -> Bool = { !$0.shares.isEmpty }) {
        let sessions = read { state in
            state.links.values.filter { $0.incoming != nil && isConcerned($0) }.compactMap(\.incoming)
        }
        sessions.forEach { $0.announce(announcement) }
    }

    private var sharesNothing: Bool { read { state in state.links.values.allSatisfy(\.shares.isEmpty) } }

    // MARK: - Changes in the boards of this server

    /// A board appeared, or its permissions changed.
    func boardsChanged() { tell(.all) }

    func boardMoved(from path: String, to newPath: String) {
        guard !sharesNothing else { return }
        work.async {
            self.perform("move the shares of a board") {
                try self.store.moveShares(from: path, to: newPath)
                try self.reloadShares()
            }
            self.tell(.all)
        }
    }

    func boardDeleted(_ path: String) {
        guard !sharesNothing else { return }
        work.async {
            let concerned = Set(self.read { state in state.links.filter { !$0.value.shares.isEmpty }.map(\.key) })
            self.perform("remove the shares of a board") {
                try self.store.removeShares(of: path)
                try self.reloadShares()
            }
            // Those that have nothing left to read are told too.
            self.tell(.all) { concerned.contains($0.server.id) }
        }
    }

    func threadAdded(_ uuid: String) { tell(.thread(uuid.lowercased(), isNew: true)) }

    /// Its subject, its text, its board, or the reactions to it or to its posts.
    func threadChanged(_ uuid: String) { tell(.thread(uuid.lowercased(), isNew: false)) }

    func threadDeleted(_ uuid: String) { tell(.removedThread(uuid.lowercased())) }

    func postChanged(_ uuid: String, thread: String) { tell(.post(uuid.lowercased(), thread: thread.lowercased())) }

    func postDeleted(_ uuid: String, thread: String) { tell(.removedPost(uuid.lowercased(), thread: thread.lowercased())) }
}
