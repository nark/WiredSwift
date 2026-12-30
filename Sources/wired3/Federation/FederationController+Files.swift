import Foundation
import WiredSwift

/// The files of other servers, towards the clients of this one. They use the same messages as for the files
/// of this one: each linked server is a folder at the top, that holds what it shares.
extension FederationController {
    // MARK: - Names

    /// Whether a new branch cannot have this name: a board has it, or something at the top of the files.
    func isNameTaken(_ name: String) -> Bool {
        boards.getBoardInfo(path: name) != nil || App?.filesController?.hasTopLevelItem(named: name) == true
    }

    /// Gives another name to a branch that is about to show. Call in `work`.
    func renameBranchIfTaken(_ id: String) {
        guard var server = link(id)?.server, server.shown, isNameTaken(server.branch.name) else { return }
        server.branch.name = freeBranchName(for: server)
        perform("rename the branch of a linked server") { try store.setBranch(server.branch, shown: true, of: id) }
        change { $0.links[id]?.server.branch = server.branch }
    }

    /// A file came at the top with the name of a branch, from the disk: it is shown, and the branch takes another name.
    private func giveWay(_ branch: Branch) {
        work.async {
            let before = self.branch(branch.id)
            guard before?.root == branch.root else { return }
            self.renameBranchIfTaken(branch.id)
            self.announce(from: before, to: self.branch(branch.id))
            self.broadcastLinksChanged()
        }
    }

    /// Something in a branch.
    struct FilePlace {
        let branch: Branch
        /// As the client will know it.
        let path: String
        /// Below the folder of the branch: a shared folder, then what it holds. Empty for the branch itself.
        let names: [String]

        /// The shared folder, and the path in it.
        var remote: (share: String, path: String)? {
            guard let first = names.first, let entry = branch.folders.entry(named: first) else { return nil }
            return (entry.id, names.dropFirst().joined(separator: "/"))
        }
    }

    /// `nil` when `path` is one of this server.
    private func place(of path: String, among branches: [Branch]) -> FilePlace? {
        guard let files = App?.filesController else { return nil }
        let names = DiskPath.names(files.normalizeVirtualPath(path))
        // Whatever the case, for nobody to put a folder next to it that looks the same.
        guard let first = names.first, let branch = branches.first(where: { $0.root == first })
                ?? branches.first(where: { $0.root.lowercased() == first.lowercased() }) else { return nil }
        guard !files.hasTopLevelItem(named: first) else {
            if branch.root == first { giveWay(branch) }
            return nil
        }
        return FilePlace(branch: branch, path: "/" + ([branch.root] + names.dropFirst()).joined(separator: "/"), names: Array(names.dropFirst()))
    }

    // MARK: - Questions

    /// Answers a message about files of another server.
    /// - Returns: `false` when it is about those of this one.
    func answersFiles(_ message: P7Message, from client: Client) -> Bool {
        let branches = self.branches.filter(\.hasFolders)
        guard !branches.isEmpty, let user = client.user else { return false }
        if let place = message.string(forField: "wired.file.path").flatMap({ place(of: $0, among: branches) }) {
            answer(message, place, from: client, user)
            return true
        }
        // Nothing of this server moves to another one.
        if message.string(forField: "wired.file.new_path").flatMap({ place(of: $0, among: branches) }) != nil {
            replyError("wired.error.permission_denied", to: client, message)
            return true
        }
        return false
    }

    private func answer(_ message: P7Message, _ place: FilePlace, from client: Client, _ user: User) {
        func isAllowed(_ privilege: String) -> Bool {
            user.hasPrivilege(name: "wired.account." + privilege) && place.branch.canRead(user)
        }
        switch message.name {
        case "wired.file.list_directory" where isAllowed("file.list_files"):
            list(place, recursive: message.bool(forField: "wired.file.recursive") ?? false, to: client, message)
        case "wired.file.get_info" where isAllowed("file.get_info"):
            sendInfo(of: place, to: client, message)
        case "wired.file.preview_file" where isAllowed("transfer.download_files"):
            sendPreview(of: place, to: client, message)
        case "wired.transfer.download_file" where isAllowed("transfer.download_files"):
            guard let remote = place.remote, LinkLimits.fileNames(remote.path) != nil else {
                return replyError("wired.error.file_not_found", to: client, message)
            }
            App?.serverController?.relayDownload(place.path, client, message) { offset in
                Relay(link: place.branch.id, share: remote.share, path: remote.path, offset: offset, person: Self.person(client), controller: self)
            }
        case "wired.file.search" where isAllowed("file.search_files"):
            // What another server holds is not in the index.
            reply(P7Message(withName: "wired.file.search_list.done", spec: spec), to: client, message)
        case "wired.file.subscribe_directory" where isAllowed("file.list_files"):
            // Told when the other server comes, goes, or shares something else.
            guard let files = App?.filesController, files.addSubscription(of: client, to: place.path, at: files.watchedPath(place.path)) else {
                return replyError("wired.error.internal_error", to: client, message)
            }
            reply(P7Message(withName: "wired.okay", spec: spec), to: client, message)
        case "wired.file.unsubscribe_directory":
            guard let files = App?.filesController, files.removeSubscription(of: client, to: place.path, at: files.watchedPath(place.path)) else {
                return replyError("wired.error.not_subscribed", to: client, message)
            }
            reply(P7Message(withName: "wired.okay", spec: spec), to: client, message)
        default:
            // Read and downloaded, nothing else.
            replyError("wired.error.permission_denied", to: client, message)
        }
    }

    private func replyError(_ error: RemoteFileError, to client: Client, _ request: P7Message) {
        if case .away = error { replyAway(to: client, request) } else { replyError(error.name, to: client, request) }
    }

    // MARK: - Lists

    /// Adds the folders of other servers to the list of what is at the top.
    func sendFolders(to client: Client, answering request: P7Message) {
        guard let user = client.user, let files = App?.filesController else { return }
        for branch in branches where branch.hasFolders && branch.canRead(user) {
            guard !files.hasTopLevelItem(named: branch.root) else {
                giveWay(branch)
                continue
            }
            send(root(of: branch), at: "/" + branch.root, of: branch, to: client, request)
        }
    }

    private func root(of branch: Branch) -> SharedFile {
        var file = SharedFile(path: "", isDirectory: true)
        file.count = UInt32(clamping: branch.folders.entries.count)
        file.created = link(branch.id)?.server.createdAt
        file.modified = file.created
        return file
    }

    /// Long lists are sent from there: a client that reads slowly holds back no other.
    private static let replies = DispatchQueue(label: "fr.read-write.wired3.federation-files", attributes: .concurrent)

    private func list(_ place: FilePlace, recursive: Bool, to client: Client, _ request: P7Message) {
        // `path` is relative to the place.
        func finish(_ result: Result<[SharedFile], RemoteFileError>) {
            Self.replies.async {
                switch result {
                case .success(let files): self.sendList(files, at: place, to: client, request)
                case .failure(let error): self.replyError(error, to: client, request)
                }
            }
        }
        guard !place.names.isEmpty else {
            return folders(of: place.branch, for: client) { folders in
                guard recursive else { return finish(.success(folders)) }
                self.addContents(of: folders[...], in: place.branch, to: [], for: client, then: finish)
            }
        }
        guard let remote = place.remote, remote.path.isEmpty || LinkLimits.fileNames(remote.path) != nil else { return finish(.failure(.notFound)) }
        ask(.list(share: remote.share, path: remote.path, recursive: recursive), of: place.branch.id, for: client) { result in
            finish(result.map { files in
                let start = DiskPath.names(remote.path).count
                return files.map { file in
                    var file = file
                    file.path = DiskPath.names(file.path).dropFirst(start).joined(separator: "/")
                    return file
                }
            })
        }
    }

    /// The shared folders. What is known of them stays there when their server is away.
    private func folders(of branch: Branch, for client: Client, then completion: @escaping ([SharedFile]) -> Void) {
        ask(.folders, of: branch.id, for: client) { result in
            let described = (try? result.get()) ?? []
            completion(branch.folders.entries.map { entry in
                var file = described.first { $0.share == entry.id } ?? SharedFile(path: "", isDirectory: true)
                (file.path, file.share) = (entry.name, entry.id)
                return file
            })
        }
    }

    /// One folder after the other: the whole is no longer than a list of this server.
    private func addContents(of folders: ArraySlice<SharedFile>, in branch: Branch, to files: [SharedFile], for client: Client,
                             then completion: @escaping (Result<[SharedFile], RemoteFileError>) -> Void) {
        guard let folder = folders.first, let share = folder.share, files.count < LinkLimits.listedFiles else { return completion(.success(files)) }
        // Each list has its limit, but not all of them together.
        guard RemoteFileCache.Answer.files(files).size <= LinkLimits.listSize else { return completion(.failure(.failed)) }
        ask(.list(share: share, path: "", recursive: true), of: branch.id, for: client) { result in
            switch result {
            case .success(let contents):
                let inside = contents.map { file -> SharedFile in
                    var file = file
                    file.path = folder.path + "/" + file.path
                    return file
                }
                self.addContents(of: folders.dropFirst(), in: branch, to: files + [folder] + inside, for: client, then: completion)
            // It is not shared any more: this server will soon be told.
            case .failure(.notFound):
                self.addContents(of: folders.dropFirst(), in: branch, to: files, for: client, then: completion)
            // A list that lacks something would pass for whole.
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    private func sendList(_ files: [SharedFile], at place: FilePlace, to client: Client, _ request: P7Message) {
        for (index, file) in files.prefix(LinkLimits.listedFiles).enumerated() {
            // Many at once would pass for a client that does not read.
            if index % 500 == 499 { client.flush(timeout: 10) }
            guard client.socket.connected else { return }
            send(file, at: place.path + "/" + file.path, of: place.branch, to: client, request)
        }
        let done = P7Message(withName: "wired.file.file_list.done", spec: spec)
        done.addParameter(field: "wired.file.path", value: place.path)
        done.addParameter(field: "wired.file.available", value: UInt64(1))
        reply(done, to: client, request)
    }

    private func send(_ file: SharedFile, at path: String, of branch: Branch, to client: Client, _ request: P7Message) {
        reply(fileMessage("wired.file.file_list", file, at: path, of: branch), to: client, request)
    }

    private func fileMessage(_ name: String, _ file: SharedFile, at path: String, of branch: Branch) -> P7Message {
        let message = P7Message(withName: name, spec: spec)
        file.write(to: message, path: path)
        message.addParameter(field: "wired.federation.origin", value: branch.origin)
        message.addParameter(field: "wired.federation.available", value: branch.isAvailable)
        return message
    }

    // MARK: - One file

    private func sendInfo(of place: FilePlace, to client: Client, _ request: P7Message) {
        func send(_ file: SharedFile) {
            let message = fileMessage("wired.file.info", file, at: place.path, of: place.branch)
            message.addParameter(field: "wired.file.comment", value: file.comment)
            reply(message, to: client, request)
        }
        guard !place.names.isEmpty else { return send(root(of: place.branch)) }
        guard let remote = place.remote, remote.path.isEmpty || LinkLimits.fileNames(remote.path) != nil else {
            return replyError(.notFound, to: client, request)
        }
        ask(.info(share: remote.share, path: remote.path), of: place.branch.id, for: client) { result in
            switch result {
            case .success(let files):
                if let file = files.first { send(file) } else { self.replyError(.failed, to: client, request) }
            case .failure(let error):
                self.replyError(error, to: client, request)
            }
        }
    }

    /// Who counts as one for what users share: an account, or an address for guests.
    static func person(_ client: Client) -> String {
        client.user.map { TransfersController.person(for: $0, address: client.ip ?? client.socket.getClientIP()) } ?? ""
    }

    /// Asks the other server, unless it has just answered. `completion` is called on a thread that must not be kept.
    private func ask(_ query: RemoteFileQuery, of id: String, for client: Client, then completion: @escaping RemoteFileRequests.Completion) {
        let (cached, outgoing) = read { ($0.links[id]?.folders.cache.answer(to: query), $0.links[id]?.outgoing) }
        if case .files(let files) = cached { return completion(.success(files)) }
        guard let outgoing else { return completion(.failure(.away)) }
        outgoing.files.ask(query, for: Self.person(client)) { result in
            if case .success(let files) = result { self.change { $0.links[id]?.folders.cache.put(.files(files), to: query) } }
            completion(result)
        }
    }

    // MARK: - Previews

    private func sendPreview(of place: FilePlace, to client: Client, _ request: P7Message) {
        guard let remote = place.remote, LinkLimits.fileNames(remote.path) != nil else { return replyError(.notFound, to: client, request) }
        func send(_ data: Data) {
            let message = P7Message(withName: "wired.file.preview", spec: spec)
            message.addParameter(field: "wired.file.path", value: place.path)
            message.addParameter(field: "wired.file.preview", value: data)
            reply(message, to: client, request)
        }
        let query = RemoteFileQuery.preview(share: remote.share, path: remote.path)
        if case .data(let data) = read({ $0.links[place.branch.id]?.folders.cache.answer(to: query) }) { return send(data) }
        // Each takes a thread, and the place of a download.
        let person = Self.person(client)
        guard change({ state -> Bool in
            guard state.previews.values.reduce(0, +) < LinkLimits.previews,
                  state.previews[person, default: 0] < LinkLimits.placesPerPerson else { return false }
            state.previews[person, default: 0] += 1
            return true
        }) else { return replyError(.failed, to: client, request) }
        Self.replies.async {
            defer {
                self.change { state in
                    let left = state.previews[person, default: 1] - 1
                    state.previews[person] = left > 0 ? left : nil
                }
            }
            do {
                let data = try self.preview(remote, of: place.branch.id, for: client)
                self.change { $0.links[place.branch.id]?.folders.cache.put(.data(data), to: query) }
                send(data)
            } catch {
                self.replyError(error as? RemoteFileError ?? .away, to: client, request)
            }
        }
    }

    private func preview(_ remote: (share: String, path: String), of id: String, for client: Client) throws -> Data {
        let end = Date().addingTimeInterval(FederationTiming.current.reply)
        let listener = Relay.Listener(isThere: { client.socket.connected && Date() < end })
        let relay = Relay(link: id, share: remote.share, path: remote.path, offset: 0, person: Self.person(client), controller: self)
        defer { relay.close() }
        let size = try relay.open(listener)
        guard size <= FilesController.maxPreviewSizeBytes else { throw RemoteFileError.denied }
        var data = Data()
        while data.count < Int(size) {
            let count = relay.wait(listener)
            guard count > 0 else { throw RemoteFileError.away }
            data += relay.read(count)
        }
        return data
    }

    // MARK: - What a linked server says

    /// All the folders that a linked server shares, at each connection and each change.
    /// - Returns: How many messages each client was sent.
    func received(_ folders: RemoteFolders, from id: String) -> Int {
        work.sync {
            guard let link = link(id), link.server.status == .active else { return 0 }
            let before = branch(id)
            let count = folders.entries.count
            if count != link.server.offeredFolders {
                perform("record what a linked server shares") { try store.setOfferedFolders(count, of: id) }
            }
            if before?.hasFolders != true, count > 0 { renameBranchIfTaken(id) }
            change { state in
                state.links[id]?.server.offeredFolders = count
                state.links[id]?.folders.offered = folders
                state.links[id]?.folders.cache = RemoteFileCache()
            }
            let told = announce(from: before, to: branch(id))
            guard folders != link.folders.offered || count != link.server.offeredFolders else { return told }
            broadcastLinksChanged()
            return told + 1
        }
    }

    // MARK: - Announcements to clients

    /// Tells the clients that look at the files what changed in a branch.
    /// - Returns: How many messages each was sent at most.
    func announceFiles(from before: Branch?, to after: Branch?) -> Int {
        guard let files = App?.filesController else { return 0 }
        let old = before?.hasFolders == true ? before : nil, new = after?.hasFolders == true ? after : nil
        guard old != nil || new != nil else { return 0 }
        if old?.root != new?.root || old?.isAvailable != new?.isAvailable || old?.board != new?.board || old?.folders != new?.folders {
            files.notifyDirectoryChanged(path: "/")
        }
        guard let old else { return 1 }
        let root = "/" + old.root
        guard let new, new.root == old.root else {
            files.notifyDeletedBranch(root)
            return 1 + old.folders.entries.count
        }
        let gone = old.folders.entries.filter { !new.folders.entries.contains($0) }
        gone.forEach { files.notifyDeletedBranch(root + "/" + $0.name) }
        guard old.folders != new.folders || old.isAvailable != new.isAvailable else { return 1 }
        files.notifyDirectoryChanged(path: root)
        return 2 + gone.count
    }
}

extension FilesController {
    /// What the subscriptions know a folder by, that is not on this disk.
    fileprivate func watchedPath(_ path: String) -> String { resolvedVirtualPath(for: path).resolvedRealPath }

    /// Tells those that watch a folder of another server, or one inside it, that it is gone.
    fileprivate func notifyDeletedBranch(_ path: String) {
        let watched = subscriptionsQueue.sync { Set(subscribedVirtualPathsByClient.values.flatMap { $0.values.flatMap { $0 } }) }
        for watched in watched.sorted() where DiskPath.names(watched).starts(with: DiskPath.names(path)) { notifyDirectoryDeleted(path: watched) }
    }
}
