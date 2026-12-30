import Foundation
import WiredSwift

/// What the users of this server are told of the folders that linked servers can read: `wired.federation.shared_with`,
/// as on the boards.
extension FederationController {
    /// The folders read elsewhere, to complete one list or one information. `nil` when there are none, or for a
    /// client that does not know of them.
    func foldersReadElsewhere(for client: Client) -> FoldersReadElsewhere? {
        guard Self.isTold(client) else { return nil }
        // Those that are away count: they will read when they are back.
        let folders = currentLinks.filter { !$0.folders.shares.isEmpty }.flatMap { link in
            readableFolders(of: link).map { (folder: $0, server: link.server.name) }
        }
        return folders.isEmpty ? nil : FoldersReadElsewhere(folders)
    }

    private static func isTold(_ client: Client) -> Bool {
        isRecent(client) && client.socket.peerKnows(fieldNamed: "wired.federation.shared_with")
    }

    private func readableFolders(of link: Link) -> [SharedFolder] {
        guard link.server.status == .active, let files = App?.filesController else { return [] }
        return link.folders.shares.compactMap { SharedFolder($0, files: files) }
    }

    /// Works out again which servers read each shared folder. Call in `work`, but when the server starts.
    /// - Returns: The paths of the folders for which it is not the same any more.
    @discardableResult
    func updateFolderReaders() -> [String] {
        var names: [String: Set<String>] = [:]
        for link in currentLinks where !link.folders.shares.isEmpty {
            for folder in readableFolders(of: link) { names[folder.share.path, default: []].insert(link.server.name) }
        }
        return change { state in
            let before = state.folderReaders
            state.folderReaders = names
            return Set(before.keys).union(names.keys).filter { before[$0] != names[$0] }.sorted()
        }
    }

    /// Tells the clients that show a folder, or the one that holds it, when other servers read it than before.
    /// Call in `work`.
    /// - Parameter path: A folder whose permissions changed: inside a shared one, it stays out or comes back.
    func announceFolderReaders(changedAt path: String? = nil) {
        var changed = updateFolderReaders()
        if let path, !changed.contains(path), currentLinks.contains(where: { $0.folders.shares.contains { FolderShare.isPath(path, in: $0.path) } }) {
            changed.append(path)
        }
        guard !changed.isEmpty, let files = App?.filesController else { return }
        var concerned: [String: [String]] = [:]
        for folder in changed {
            let parent = "/" + DiskPath.names(folder).dropLast().joined(separator: "/")
            for directory in files.watchedDirectories(in: folder).union([parent]) { concerned[directory, default: []].append(folder) }
        }
        for (directory, folders) in concerned.sorted(by: { $0.key < $1.key }) {
            files.notify(path: directory, messageName: "wired.file.directory_changed", removeSubscriptionAfterNotify: false) { client in
                // To an older client nothing has changed. Whoever cannot read a folder is not told about it.
                guard Self.isTold(client), let user = client.user else { return false }
                return folders.contains { files.canList(virtualPath: $0, user: user) }
            }
        }
    }
}

extension FolderShare {
    static func isPath(_ path: String, in folder: String) -> Bool { DiskPath.names(path).starts(with: DiskPath.names(folder)) }
}

/// Tells which linked servers can read a file, by the rules that decide what is sent to them. For one answer:
/// it remembers the folders it has seen. Not for several threads.
final class FoldersReadElsewhere {
    private let folders: [(folder: SharedFolder, server: String)]
    private var known: [String: [String]] = [:]

    fileprivate init(_ folders: [(folder: SharedFolder, server: String)]) { self.folders = folders }

    /// Adds the names of the servers to what is said of a file or a folder that the user may read.
    func complete(_ message: P7Message, for realPath: String) {
        let servers = self.servers(reading: realPath)
        if !servers.isEmpty { message.addParameter(field: "wired.federation.shared_with", value: servers) }
    }

    /// Sorted names.
    func servers(reading realPath: String) -> [String] {
        guard let path = DiskPath.canonical(realPath), folders.contains(where: { DiskPath.isInside(path, $0.folder.root) }) else { return [] }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return [] }
        if isDirectory.boolValue { return servers(readingFolder: path) }
        let names = DiskPath.names(path)
        guard let name = names.last, !DiskPath.isHidden(name) else { return [] }
        return servers(readingFolder: "/" + names.dropLast().joined(separator: "/"))
    }

    private func servers(readingFolder path: String) -> [String] {
        if let servers = known[path] { return servers }
        let servers = Set(folders.filter { $0.folder.isServed(path) }.map(\.server)).sorted()
        known[path] = servers
        return servers
    }
}

extension FilesController {
    /// The folders that clients watch in one of this server, itself included.
    fileprivate func watchedDirectories(in folder: String) -> Set<String> {
        let root = resolvedVirtualPath(for: folder).resolvedRealPath
        return subscriptionsQueue.sync {
            Set(subscribedVirtualPathsByClient.values.flatMap { paths in
                // One of its names is enough: whoever watches it by another is told too.
                paths.filter { DiskPath.isInside($0.key, root) }.compactMap { $0.value.min() }
            })
        }
    }
}
