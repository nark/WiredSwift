import Foundation
import WiredSwift

/// The folders of this server that linked servers can read.
///
/// What may be sent is decided at each request, on the disk as it is then (`SharedFolder`). What is done
/// here when a folder changes keeps the list of shares tidy, tells the other servers, and ends the downloads
/// of what is not shared any more.
extension FederationController {
    private var files: FilesController? { App?.filesController }

    // MARK: - What may be read

    /// What a linked server may read at this moment.
    func sharedFolders(with id: String) -> SharedFolders {
        let shares = folderShares(with: id)
        guard !shares.isEmpty, let files else { return SharedFolders() }
        return SharedFolders(shares, files: files)
    }

    /// One of them, or `nil` when it must not be read any more.
    func sharedFolder(_ share: String, with id: String) -> SharedFolder? {
        guard let files, let share = folderShares(with: id).first(where: { $0.id == share }) else { return nil }
        return SharedFolder(share, files: files)
    }

    func isShared(folder share: String, with id: String) -> Bool { folderShares(with: id).contains { $0.id == share } }

    func folderShares(with id: String) -> [FolderShare] {
        read { state in
            guard let link = state.links[id], link.server.status == .active else { return [] }
            return link.folders.shares
        }
    }

    // MARK: - Choosing what is shared

    /// Numbers of the links a folder is itself shared with.
    func folderShares(of path: String) -> [String] {
        currentLinks.filter { link in link.folders.shares.contains { $0.path == path } }.map(\.server.id)
    }

    /// Shares a folder with these links and no other. Call in `work`.
    /// - Parameter isRestricted: Whether some users cannot read it: whoever ticks it knows.
    /// - Returns: The links it was opened to, and those it was closed to.
    func setFolderShares(of path: String, isRestricted: Bool, with links: Set<String>) throws -> (opened: [LinkedServer], closed: [LinkedServer]) {
        var opened: [LinkedServer] = [], closed: [LinkedServer] = []
        for link in currentLinks {
            let id = link.server.id
            let known = link.folders.shares.first { $0.path == path }
            if links.contains(id) {
                // Ticking it again, now that it is restricted, is a decision too.
                let share = FolderShare(id: known?.id ?? UUID().uuidString.lowercased(), path: path, isRestricted: isRestricted)
                guard share != known else { continue }
                try store.changeFolderShares(writing: [(id, share)])
                change { state in
                    state.links[id]?.folders.shares.removeAll { $0.id == share.id }
                    state.links[id]?.folders.shares.append(share)
                }
                if known == nil { opened.append(link.server) }
            } else if let known {
                change { $0.links[id]?.folders.shares.removeAll { $0.id == known.id } }
                try store.changeFolderShares(removing: [known.id])
                closed.append(link.server)
            }
        }
        tellFolders(to: Set((opened + closed).map(\.id)))
        if !opened.isEmpty || !closed.isEmpty { broadcastLinksChanged() }
        return (opened, closed)
    }

    // MARK: - Changes in the files of this server

    private var sharesNoFolder: Bool { read { state in state.links.values.allSatisfy(\.folders.shares.isEmpty) } }

    /// The path of a folder as it is written on the disk: a Mac finds it whatever the case. Ask before it moves.
    func storedPath(of path: String) -> String {
        guard !sharesNoFolder else { return path }
        return files?.storedVirtualPath(of: path) ?? path
    }

    /// A file or a folder was moved or renamed: the shares follow.
    /// - Parameter path: From `storedPath(of:)`.
    func fileMoved(from path: String, to newPath: String, by client: Client?) {
        changeFolders(by: client) { share in
            // Whatever was there before is gone: it does not come back with the same name.
            guard !share.isIn(newPath) || share.isIn(path) else { return nil }
            guard share.isIn(path) else { return share }
            var moved = share
            moved.path = "/" + (DiskPath.names(newPath) + DiskPath.names(share.path).dropFirst(DiskPath.names(path).count)).joined(separator: "/")
            return moved
        }
    }

    /// - Parameter path: From `storedPath(of:)`.
    func fileDeleted(_ path: String, by client: Client?) {
        changeFolders(by: client) { $0.isIn(path) ? nil : $0 }
    }

    /// A folder was made: it is not the one that had this name and was shared.
    func folderCreated(_ path: String) {
        changeFolders(by: nil) { $0.isIn(path) ? nil : $0 }
    }

    /// Somebody changed who may read a folder, or its kind.
    /// - Parameter path: The folder, unless those who watch it are told in another way.
    func folderAccessChanged(at path: String? = nil, by client: Client?) {
        changeFolders(by: client, at: path) { $0 }
    }

    /// Something changed on the disk, not through this server.
    func diskChanged(_ paths: Set<String>) {
        guard !sharesNoFolder else { return }
        let isConcerned = read { state in
            state.links.values.contains { link in link.folders.shares.contains { share in paths.contains(where: share.isIn) } }
        }
        guard isConcerned else { return }
        // One that is gone from a folder that is there was deleted. A disk that is not mounted takes the folder
        // above along with it.
        changeFolders(by: nil) { share in self.files?.isDeleted(share.path) == true ? nil : share }
    }

    /// Changes the shares, then drops those of folders that some users cannot read any more.
    /// - Parameter body: What becomes of a share: `nil` when its folder is gone.
    private func changeFolders(by client: Client?, at path: String? = nil, _ body: @escaping (FolderShare) -> FolderShare?) {
        guard !sharesNoFolder else { return }
        work.async {
            var concerned: Set<String> = []
            for link in self.currentLinks where !link.folders.shares.isEmpty {
                concerned.insert(link.server.id)
                let (kept, closed) = self.reviewed(link.folders.shares.compactMap(body))
                self.write(kept, in: link)
                for share in closed {
                    let parameters = [share.path, link.server.name, link.server.address.description]
                    if let client {
                        App?.serverController?.recordEvent(.federationClosedShare, client: client, parameters: parameters)
                    } else {
                        App?.serverController?.recordEvent(.federationClosedShare, nick: nil, login: nil, ip: "", parameters: parameters)
                    }
                }
            }
            self.tellFolders(to: concerned)
            self.announceFolderReaders(changedAt: path)
        }
    }

    /// Parts those that stay from those that were for all to read, and are not any more.
    private func reviewed(_ shares: [FolderShare]) -> (kept: [FolderShare], closed: [FolderShare]) {
        var kept: [FolderShare] = [], closed: [FolderShare] = []
        for share in shares {
            var share = share
            switch files?.readers(ofFolder: share.path)?.readers {
            case .everyone:
                // From now on, closing it to some is a change.
                share.isRestricted = false
                kept.append(share)
            case .restricted where share.isRestricted: kept.append(share)
            case .restricted, .dropBox: closed.append(share)
            // Not there: nothing is sent, and it may come back with its disk.
            case nil: kept.append(share)
            }
        }
        return (kept, closed)
    }

    private func write(_ shares: [FolderShare], in link: Link) {
        let before = link.folders.shares
        guard shares != before else { return }
        change { $0.links[link.server.id]?.folders.shares = shares }
        let removed = before.map(\.id).filter { id in !shares.contains { $0.id == id } }
        perform("change the shared folders") {
            try store.changeFolderShares(removing: removed, writing: shares.filter { !before.contains($0) }.map { (link.server.id, $0) })
        }
        broadcastLinksChanged()
    }

    private func tellFolders(to links: Set<String>) {
        guard !links.isEmpty else { return }
        let (sessions, downloads) = read { state in
            let concerned = state.links.filter { links.contains($0.key) }
            return (concerned.values.compactMap(\.incoming), concerned.flatMap { id, link in link.folders.downloads.map { (id, $0) } })
        }
        sessions.forEach { $0.announce(.folders) }
        for (id, client) in downloads where (client.transfer?.source as? SharedFileSource)?.isStillShared(with: id) != true {
            client.socket.abort()
        }
    }
}

extension FolderShare {
    /// Whether the folder is `path`, or inside it.
    func isIn(_ path: String) -> Bool { Self.isPath(self.path, in: path) }
}

extension FilesController {
    /// The path as it is written on the disk, for a file that exists: links are kept, the case is that of the disk.
    func storedVirtualPath(of path: String) -> String? {
        guard var current = DiskPath.canonical(rootPath) else { return nil }
        var stored = ""
        for name in DiskPath.names(normalizeVirtualPath(path)) {
            guard let next = canonicalPath(of: name, in: current) else { return nil }
            let last = (next as NSString).lastPathComponent
            let isPlain = (next as NSString).deletingLastPathComponent == current && last.lowercased() == name.lowercased()
            stored += "/" + (isPlain ? last : name)
            current = next
        }
        return stored.isEmpty ? "/" : stored
    }

    /// Whether nothing has this path in a folder that does exist.
    func isDeleted(_ path: String) -> Bool {
        let parent = resolvedVirtualPath(for: (path as NSString).deletingLastPathComponent).resolvedRealPath
        let name = storedName(for: (path as NSString).lastPathComponent, inDirectory: parent)
        var info = stat()
        return FileManager.default.fileExists(atPath: parent) && lstat(parent + "/" + name, &info) != 0 && errno == ENOENT
    }

    /// Whether something at the top of the files has this name, a broken link included.
    func hasTopLevelItem(named name: String) -> Bool {
        var info = stat()
        return lstat(rootPath + "/" + storedName(for: name, inDirectory: rootPath), &info) == 0
    }
}
