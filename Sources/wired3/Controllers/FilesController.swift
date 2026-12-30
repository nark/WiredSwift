//
//  FilesController.swift
//  wired3
//
//  Created by Rafael Warnault on 25/03/2021.
//
// swiftlint:disable type_body_length
// TODO: Split FilesController into smaller focused types
import Foundation
import WiredSwift

public class FilesController {
    static let maxPreviewSizeBytes: UInt64 = 10 * 1_024 * 1_024

    public var rootPath: String {
        didSet { canonicalRootPath = Self.canonicalPath(rootPath) }
    }

    /// Where the shared folder really is, once every symbolic link on the way is followed. The
    /// system names files this way (`/private/tmp/…` for `/tmp/…` on a Mac) when it lists or
    /// watches the folder.
    private(set) var canonicalRootPath: String

    private static func canonicalPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
    let metadataStore = FileMetadataStore()
    let subscriptionsQueue = DispatchQueue(label: "wired3.files.subscriptions")
    var subscribedRealPathsByClient: [UInt32: Set<String>] = [:]
    var subscribedVirtualPathsByClient: [UInt32: [String: Set<String>]] = [:]

    public init(rootPath: String) {
        self.rootPath = rootPath
        self.canonicalRootPath = Self.canonicalPath(rootPath)

        self.initFilesSystem()
        // Again, now that the folder exists for sure.
        self.canonicalRootPath = Self.canonicalPath(rootPath)
    }

    func isManagedDirectoryType(_ type: File.FileType?) -> Bool {
        guard let type else { return false }
        return type == .dropbox || type == .sync
    }

    func executableFlag(forRealPath path: String) -> Bool {
        File.isExecutable(path: path)
    }

    func defaultSyncPolicy() -> SyncPolicy {
        SyncPolicy()
    }

    func managedAccess(forVirtualPath path: String, user: User, privilege: FilePrivilege) -> (readable: Bool, writable: Bool) {
        let allowBypass = syncRealPath(inVirtualPath: path) == nil
        return (
            readable: user.hasPermission(toRead: privilege, allowBypass: allowBypass),
            writable: user.hasPermission(toWrite: privilege, allowBypass: allowBypass)
        )
    }

    func effectiveSyncMode(
        forVirtualPath path: String,
        user: User,
        privilege: FilePrivilege? = nil,
        policy: SyncPolicy? = nil
    ) -> SyncPolicy.Mode? {
        guard let resolvedPolicy = policy ?? syncPolicy(forVirtualPath: path) else {
            return nil
        }

        let resolvedPrivilege = privilege ?? dropBoxPrivileges(forVirtualPath: path)

        if let owner = resolvedPrivilege?.owner,
           !owner.isEmpty,
           user.username == owner {
            return resolvedPolicy.userMode
        }

        if let group = resolvedPrivilege?.group,
           !group.isEmpty,
           user.hasGroup(string: group) {
            return resolvedPolicy.groupMode
        }

        return resolvedPolicy.everyoneMode
    }

    /// Whether `user` may send files and folders to this place. Outside a sync folder, always: other rules
    /// apply there. Inside, only when the mode announced to this account lets its changes reach the server;
    /// a client that kept an older mode, or ignores it, is refused.
    func syncModeAllowsUpload(forVirtualPath path: String, user: User) -> Bool {
        guard isWithinSyncTree(virtualPath: path) else { return true }
        let mode = effectiveSyncMode(forVirtualPath: path, user: user)
        return mode == .clientToServer || mode == .bidirectional
    }

    func mayInspectSyncRemoteMetadata(
        forVirtualPath path: String,
        user: User,
        privilege: FilePrivilege? = nil,
        policy: SyncPolicy? = nil
    ) -> Bool {
        guard user.hasPrivilege(name: "wired.account.file.sync.delete_remote") else {
            return false
        }

        guard let mode = effectiveSyncMode(forVirtualPath: path, user: user, privilege: privilege, policy: policy) else {
            return false
        }

        return mode == .clientToServer || mode == .bidirectional
    }

    private func canBrowseManagedDirectory(
        atVirtualPath path: String,
        user: User,
        privilege: FilePrivilege,
        type: File.FileType?
    ) -> Bool {
        let access = managedAccess(forVirtualPath: path, user: user, privilege: privilege)
        if access.readable {
            return true
        }
        if type == .sync {
            return mayInspectSyncRemoteMetadata(forVirtualPath: path, user: user, privilege: privilege)
        }
        return false
    }

    func appendSyncPolicyInfo(
        to reply: P7Message,
        virtualPath: String,
        user: User,
        privilege: FilePrivilege
    ) {
        let policy = syncPolicy(forVirtualPath: virtualPath) ?? defaultSyncPolicy()
        reply.addParameter(field: "wired.file.sync.user_mode", value: policy.userMode.rawValue)
        reply.addParameter(field: "wired.file.sync.group_mode", value: policy.groupMode.rawValue)
        reply.addParameter(field: "wired.file.sync.everyone_mode", value: policy.everyoneMode.rawValue)
        reply.addParameter(
            field: "wired.file.sync.mode_effective",
            value: effectiveSyncMode(forVirtualPath: virtualPath, user: user, privilege: privilege, policy: policy)?.rawValue ?? SyncPolicy.Mode.disabled.rawValue
        )
        reply.addParameter(field: "wired.file.sync.max_file_size_bytes", value: policy.maxFileSizeBytes)
        reply.addParameter(field: "wired.file.sync.max_tree_size_bytes", value: policy.maxTreeSizeBytes)
        if !policy.excludePatterns.isEmpty {
            reply.addParameter(field: "wired.file.sync.exclude_patterns", value: policy.excludePatterns)
        }
    }

    func isDirectoryType(_ type: File.FileType?) -> Bool {
        guard let type else { return false }
        return type == .directory || type == .uploads || type == .dropbox || type == .sync
    }

    // MARK: -
    public func real(path: String) -> String {
        // Keep path joins stable across platforms (Linux Foundation can keep
        // duplicate separators when appending absolute components).
        //
        // Names are matched whatever Unicode form the client used: a Mac sends
        // "é" as two code points where most others send one, and Linux keeps
        // both as different names. Without this the same folder could appear
        // twice. An existing entry is used as it is stored; a new name is
        // stored in composed form (NFC).
        let relativePath = path.deletingPrefix("/")
        // Joined as plain strings: on macOS a file URL would rewrite the name
        // in decomposed form.
        var real = URL(fileURLWithPath: self.rootPath).path
        while real.count > 1 && real.hasSuffix("/") { real.removeLast() }
        for component in relativePath.split(separator: "/", omittingEmptySubsequences: true) {
            let name = storedName(for: String(component), inDirectory: real)
            real += real.hasSuffix("/") ? name : "/" + name
        }
        return real
    }

    /// The name to use on disk for `name` inside `directory`: the entry that
    /// already exists under an equivalent Unicode form, else the composed form.
    /// Plain ASCII names, and names that exist as given, cost nothing more
    /// than one lookup; the directory is read only as a last resort.
    func storedName(for name: String, inDirectory directory: String) -> String {
        if name.utf8.allSatisfy({ $0 < 0x80 }) { return name }

        let fileManager = FileManager.default
        func exists(_ candidate: String) -> Bool {
            (try? fileManager.attributesOfItem(atPath: directory + "/" + candidate)) != nil
        }

        if exists(name) { return name }

        let composed = name.precomposedStringWithCanonicalMapping
        let sameBytes = composed.utf8.elementsEqual(name.utf8)
        if !sameBytes && exists(composed) { return composed }

        // Swift compares strings by canonical equivalence, so this finds an
        // entry stored in any other form (decomposed, or mixed).
        if let entries = try? fileManager.contentsOfDirectory(atPath: directory),
           let stored = entries.first(where: { $0 == name }) {
            return stored
        }

        return composed
    }

    /// The path clients see for a path of the disk. The shared folder is recognised by its own
    /// path and by its canonical one.
    public func virtual(path: String) -> String {
        relativePath(ofRealPath: path) ?? (path.hasPrefix("/") ? path : "/" + path)
    }

    /// The path inside the shared folder ("/" for the folder itself), or nil when `path` is
    /// somewhere else.
    func relativePath(ofRealPath path: String) -> String? {
        for var root in [rootPath, canonicalRootPath] {
            while root.count > 1 && root.hasSuffix("/") { root.removeLast() }
            if path == root || path == root + "/" { return "/" }
            if root == "/" { return path }
            if path.hasPrefix(root + "/") { return String(path.dropFirst(root.count)) }
        }
        return nil
    }

    /// Whether `user` may see what a folder holds: asked for by its path, or met in a recursive list.
    func canList(virtualPath path: String, user: User) -> Bool {
        // file privileges (dropbox inherited in path)
        guard let privilege = dropBoxPrivileges(forVirtualPath: path) else {
            return user.hasPrivilege(name: "wired.account.file.list_files")
        }
        let type = File.FileType.type(path: resolvedVirtualPath(for: path).resolvedRealPath)
        return canBrowseManagedDirectory(atVirtualPath: path, user: user, privilege: privilege, type: type)
    }

    public func listDirectory(client: Client, message: P7Message) {
        var recursive = false

        guard let user = client.user else { return }

        guard let path = message.string(forField: "wired.file.path") else {
            return
        }

        // sanitize checks
        if !File.isValid(path: path) {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let normalizedPath = normalizeVirtualPath(path)

        guard canList(virtualPath: normalizedPath, user: user) else {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        if let r = message.bool(forField: "wired.file.recursive") {
            recursive = r
        }

        self.replyList(normalizedPath, recursive, client, message)
    }

    public func getInfo(client: Client, message: P7Message) {
        guard let user = client.user else { return }

        guard let path = message.string(forField: "wired.file.path") else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        if !File.isValid(path: path) {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let resolvedPath = resolvedVirtualPath(for: path)
        let normalizedPath = resolvedPath.normalizedVirtualPath
        let realPath = resolvedPath.resolvedRealPath

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: realPath, isDirectory: &isDirectory) else {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        guard let type = File.FileType.type(path: realPath) else {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        guard user.hasPrivilege(name: "wired.account.file.get_info") else {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        if let privilege = dropBoxPrivileges(forVirtualPath: normalizedPath) {
            let access = managedAccess(forVirtualPath: normalizedPath, user: user, privilege: privilege)
            let mayInspectManagedMetadata = type == .sync && user.hasPrivilege(name: "wired.account.file.set_permissions")
            let mayInspectSyncMetadata = type == .sync && mayInspectSyncRemoteMetadata(forVirtualPath: normalizedPath, user: user, privilege: privilege)
            if !access.readable && !mayInspectManagedMetadata && !mayInspectSyncMetadata {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        }

        let reply = P7Message(withName: "wired.file.info", spec: message.spec)
        reply.addParameter(field: "wired.file.path", value: normalizedPath)
        reply.addParameter(field: "wired.file.type", value: type.rawValue)

        let attributes = try? FileManager.default.attributesOfItem(atPath: realPath)
        if let creationDate = attributes?[.creationDate] as? Date {
            reply.addParameter(field: "wired.file.creation_time", value: creationDate)
        } else {
            reply.addParameter(field: "wired.file.creation_time", value: Date(timeIntervalSince1970: 0))
        }
        if let modificationDate = attributes?[.modificationDate] as? Date {
            reply.addParameter(field: "wired.file.modification_time", value: modificationDate)
        } else {
            reply.addParameter(field: "wired.file.modification_time", value: Date(timeIntervalSince1970: 0))
        }

        reply.addParameter(field: "wired.file.link", value: resolvedPath.linkKind != .none)
        reply.addParameter(field: "wired.file.executable", value: executableFlag(forRealPath: realPath))
        reply.addParameter(field: "wired.file.label", value: metadataStore.label(forPath: realPath).rawValue)
        reply.addParameter(field: "wired.file.volume", value: UInt32(0))
        reply.addParameter(field: "wired.file.comment", value: wiredFileComment(forRealPath: realPath))

        if type == .file {
            reply.addParameter(field: "wired.file.data_size", value: File.size(path: realPath))
            reply.addParameter(field: "wired.file.rsrc_size", value: UInt64(0))
        } else if isManagedDirectoryType(type),
                  let privilege = dropBoxPrivileges(forVirtualPath: normalizedPath) {
            let access = managedAccess(forVirtualPath: normalizedPath, user: user, privilege: privilege)
            reply.addParameter(
                field: "wired.file.directory_count",
                value: access.readable ? File.count(path: realPath) : 0
            )
        } else {
            reply.addParameter(field: "wired.file.directory_count", value: File.count(path: realPath))
        }

        if isManagedDirectoryType(type), let privilege = dropBoxPrivileges(forVirtualPath: normalizedPath) {
            let access = managedAccess(forVirtualPath: normalizedPath, user: user, privilege: privilege)
            let mode = privilege.mode ?? []
            reply.addParameter(field: "wired.file.owner", value: privilege.owner ?? "")
            reply.addParameter(field: "wired.file.group", value: privilege.group ?? "")
            reply.addParameter(field: "wired.file.owner.read", value: mode.contains(File.FilePermissions.ownerRead))
            reply.addParameter(field: "wired.file.owner.write", value: mode.contains(File.FilePermissions.ownerWrite))
            reply.addParameter(field: "wired.file.group.read", value: mode.contains(File.FilePermissions.groupRead))
            reply.addParameter(field: "wired.file.group.write", value: mode.contains(File.FilePermissions.groupWrite))
            reply.addParameter(field: "wired.file.everyone.read", value: mode.contains(File.FilePermissions.everyoneRead))
            reply.addParameter(field: "wired.file.everyone.write", value: mode.contains(File.FilePermissions.everyoneWrite))
            reply.addParameter(field: "wired.file.readable", value: access.readable)
            reply.addParameter(field: "wired.file.writable", value: access.writable)
            if type == .sync {
                appendSyncPolicyInfo(to: reply, virtualPath: normalizedPath, user: user, privilege: privilege)
            }
        }

        if dropBoxPrivileges(forVirtualPath: normalizedPath).map({ managedAccess(forVirtualPath: normalizedPath, user: user, privilege: $0).readable }) != false {
            App.federationController?.foldersReadElsewhere(for: client)?.complete(reply, for: realPath)
        }

        App.serverController.reply(client: client, reply: reply, message: message)
        App.serverController.recordEvent(.fileGotInfo, client: client, parameters: [normalizedPath])
    }

    public func previewFile(client: Client, message: P7Message) {
        guard let user = client.user else {
            App.serverController.replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
            return
        }

        guard let path = message.string(forField: "wired.file.path") else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        guard user.hasPrivilege(name: "wired.account.transfer.download_files") else {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        if !File.isValid(path: path) {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let resolvedPath = resolvedVirtualPath(for: path)
        let normalizedPath = resolvedPath.normalizedVirtualPath
        let realPath = resolvedPath.resolvedRealPath

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: realPath, isDirectory: &isDirectory) else {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        guard !isDirectory.boolValue else {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        if let privilege = dropBoxPrivileges(forVirtualPath: normalizedPath),
           !managedAccess(forVirtualPath: normalizedPath, user: user, privilege: privilege).readable {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        let previewData: Data
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: realPath)
            let fileSize = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            guard fileSize <= Self.maxPreviewSizeBytes else {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }

            previewData = try Data(contentsOf: URL(fileURLWithPath: realPath), options: .mappedIfSafe)
        } catch {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let reply = P7Message(withName: "wired.file.preview", spec: message.spec)
        reply.addParameter(field: "wired.file.path", value: normalizedPath)
        reply.addParameter(field: "wired.file.preview", value: previewData)
        App.serverController.reply(client: client, reply: reply, message: message)
        App.serverController.recordEvent(.filePreviewedFile, client: client, parameters: [normalizedPath])
    }

    public func createDirectory(client: Client, message: P7Message) {
        guard let user = client.user else { return }

        guard let path = message.string(forField: "wired.file.path") else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        // sanitize checks
        if !File.isValid(path: path) {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let resolvedPath = resolvedVirtualPathByResolvingParent(for: path)
        let normalizedPath = resolvedPath.normalizedVirtualPath
        let realPath = resolvedPath.resolvedRealPath

        if let privilege = dropBoxPrivileges(forVirtualPath: normalizedPath) {
            if !managedAccess(forVirtualPath: normalizedPath, user: user, privilege: privilege).writable {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        } else {
            if !user.hasPrivilege(name: "wired.account.file.create_directories") {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        }

        let fileType: File.FileType = {
            guard let type = message.enumeration(forField: "wired.file.type"),
                  let fileType = File.FileType(rawValue: type),
                  fileType != .file else {
                return .directory
            }
            return fileType
        }()

        if !isValidTypePlacementForCreate(targetPath: normalizedPath, targetType: fileType) {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        if FileManager.default.fileExists(atPath: realPath) {
            App.serverController.replyError(client: client, error: "wired.error.file_exists", message: message)
            return
        }

        if createPath(normalizedPath, type: fileType, user: user, message: message) {
            if fileType == .dropbox, user.hasPrivilege(name: "wired.account.file.set_permissions") {
                let privileges = privilegesFromMessage(message)

                if !FilePrivilege.set(privileges: privileges, path: realPath) {
                    try? FileManager.default.removeItem(atPath: realPath)
                    App.serverController.replyError(client: client, error: "wired.error.internal_error", message: message)
                    return
                }
            }

            if fileType == .sync {
                let policy = syncPolicyFromMessage(message) ?? defaultSyncPolicy()
                _ = SyncPolicy.save(policy, path: realPath)
            }

            App.indexController.addIndex(forPath: realPath)
            App.federationController?.folderCreated(normalizedPath)
            self.notifyDirectoryChanged(path: normalizedPath.stringByDeletingLastPathComponent)
            App.serverController.replyOK(client: client, message: message)
            App.serverController.recordEvent(.fileCreatedDirectory, client: client, parameters: [normalizedPath])
        } else if (path as NSString).lastPathComponent.isEmpty {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
        } else if FileManager.default.fileExists(atPath: realPath) {
            App.serverController.replyError(client: client, error: "wired.error.file_exists", message: message)
        } else {
            App.serverController.replyError(client: client, error: "wired.error.internal_error", message: message)
        }
    }

    public func setType(client: Client, message: P7Message) {
        guard let user = client.user else { return }

        guard let path = message.string(forField: "wired.file.path") else {
            return
        }

        if !File.isValid(path: path) {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let normalizedPath = NSString(string: path).standardizingPath

        // Write access to a managed folder does not imply the right to administer it.
        guard user.hasPrivilege(name: "wired.account.file.set_type") else {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        let privileges = dropBoxPrivileges(forVirtualPath: normalizedPath)

        if let privileges {
            if !managedAccess(forVirtualPath: normalizedPath, user: user, privilege: privileges).writable {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        }

        guard let typeValue = message.enumeration(forField: "wired.file.type"),
              let fileType = File.FileType(rawValue: typeValue),
              fileType != .file else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        if !isValidTypePlacementForSetType(path: normalizedPath, targetType: fileType) {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        if setType(path: normalizedPath, type: fileType, client: client, message: message) {
            App.federationController?.folderAccessChanged(by: client)
            // Keep parent listing and directory subscriptions in sync with type updates.
            self.notifyDirectoryChanged(path: normalizedPath.stringByDeletingLastPathComponent)
            self.notifyDirectoryChanged(path: normalizedPath)
            App.serverController.replyOK(client: client, message: message)
            App.serverController.recordEvent(.fileSetType, client: client, parameters: [normalizedPath])
        }
    }

    public func setComment(client: Client, message: P7Message) {
        guard let user = client.user else { return }

        guard let rawPath = message.string(forField: "wired.file.path"),
              let comment = message.string(forField: "wired.file.comment") else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        if !File.isValid(path: rawPath) {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let resolved = resolvedVirtualPath(for: rawPath)
        let normalizedPath = resolved.normalizedVirtualPath
        let realPath = resolved.resolvedRealPath

        guard FileManager.default.fileExists(atPath: realPath) else {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        if let privilege = dropBoxPrivileges(forVirtualPath: normalizedPath) {
            if !managedAccess(forVirtualPath: normalizedPath, user: user, privilege: privilege).writable {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        } else if !user.hasPrivilege(name: "wired.account.file.set_comment") {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        do {
            if comment.isEmpty {
                try metadataStore.removeComment(forPath: realPath)
            } else {
                try metadataStore.setComment(comment, forPath: realPath)
            }
        } catch {
            Logger.error("Cannot set file comment for \(realPath): \(error)")
            App.serverController.replyError(client: client, error: "wired.error.internal_error", message: message)
            return
        }

        notifyDirectoryChanged(path: normalizedPath.stringByDeletingLastPathComponent)
        App.serverController.replyOK(client: client, message: message)
        App.serverController.recordEvent(.fileSetComment, client: client, parameters: [normalizedPath])
    }

    public func setLabel(client: Client, message: P7Message) {
        guard let user = client.user else { return }

        guard let rawPath = message.string(forField: "wired.file.path"),
              let rawLabel = message.enumeration(forField: "wired.file.label"),
              let label = File.FileLabel(rawValue: rawLabel) else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        if !File.isValid(path: rawPath) {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let resolved = resolvedVirtualPath(for: rawPath)
        let normalizedPath = resolved.normalizedVirtualPath
        let realPath = resolved.resolvedRealPath

        guard FileManager.default.fileExists(atPath: realPath) else {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        if let privilege = dropBoxPrivileges(forVirtualPath: normalizedPath) {
            if !managedAccess(forVirtualPath: normalizedPath, user: user, privilege: privilege).writable {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        } else if !user.hasPrivilege(name: "wired.account.file.set_label") {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        do {
            if label == .LABEL_NONE {
                try metadataStore.removeLabel(forPath: realPath)
            } else {
                try metadataStore.setLabel(label, forPath: realPath)
            }
        } catch {
            Logger.error("Cannot set file label for \(realPath): \(error)")
            App.serverController.replyError(client: client, error: "wired.error.internal_error", message: message)
            return
        }

        notifyDirectoryChanged(path: normalizedPath.stringByDeletingLastPathComponent)
        App.serverController.replyOK(client: client, message: message)
        App.serverController.recordEvent(.fileSetLabel, client: client, parameters: [normalizedPath])
    }

    public func setPermissions(client: Client, message: P7Message) {
        guard let user = client.user else { return }

        guard let path = message.string(forField: "wired.file.path") else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        if !File.isValid(path: path) {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let resolvedPath = resolvedVirtualPath(for: path)
        let normalizedPath = resolvedPath.normalizedVirtualPath
        let realPath = resolvedPath.resolvedRealPath

        var isDirectory: ObjCBool = false

        if !FileManager.default.fileExists(atPath: realPath, isDirectory: &isDirectory) || !isDirectory.boolValue {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        // Write access to a managed folder does not imply the right to administer it.
        guard user.hasPrivilege(name: "wired.account.file.set_permissions") else {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        if let privileges = dropBoxPrivileges(forVirtualPath: normalizedPath) {
            let access = managedAccess(forVirtualPath: normalizedPath, user: user, privilege: privileges)
            let type = File.FileType.type(path: realPath)
            if !access.writable && type != .sync {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        }

        guard let owner = message.string(forField: "wired.file.owner"),
              let group = message.string(forField: "wired.file.group"),
              let ownerRead = message.bool(forField: "wired.file.owner.read"),
              let ownerWrite = message.bool(forField: "wired.file.owner.write"),
              let groupRead = message.bool(forField: "wired.file.group.read"),
              let groupWrite = message.bool(forField: "wired.file.group.write"),
              let everyoneRead = message.bool(forField: "wired.file.everyone.read"),
              let everyoneWrite = message.bool(forField: "wired.file.everyone.write") else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        var mode: File.FilePermissions = []
        if ownerRead { mode.insert(.ownerRead) }
        if ownerWrite { mode.insert(.ownerWrite) }
        if groupRead { mode.insert(.groupRead) }
        if groupWrite { mode.insert(.groupWrite) }
        if everyoneRead { mode.insert(.everyoneRead) }
        if everyoneWrite { mode.insert(.everyoneWrite) }

        let finalPath = resolveAliasesAndSymlinks(in: realPath)

        let wiredMetaPath = finalPath.stringByAppendingPathComponent(path: ".wired")
        do {
            try FileManager.default.createDirectory(atPath: wiredMetaPath, withIntermediateDirectories: true, attributes: nil)
        } catch {
            App.serverController.replyError(client: client, error: "wired.error.internal_error", message: message)
            return
        }

        let newPrivileges = FilePrivilege(owner: owner, group: group, mode: mode)
        if !FilePrivilege.set(privileges: newPrivileges, path: finalPath) {
            App.serverController.replyError(client: client, error: "wired.error.internal_error", message: message)
            return
        }
        App.federationController?.folderAccessChanged(at: normalizedPath, by: client)

        App.serverController.replyOK(client: client, message: message)
        App.serverController.recordEvent(.fileSetPermissions, client: client, parameters: [normalizedPath])
    }

    public func setExecutable(client: Client, message: P7Message) {
        guard let user = client.user else { return }

        guard let path = message.string(forField: "wired.file.path"),
              let executable = message.bool(forField: "wired.file.executable") else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        if !File.isValid(path: path) {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let resolvedPath = resolvedVirtualPath(for: path)
        let normalizedPath = resolvedPath.normalizedVirtualPath
        let realPath = resolvedPath.resolvedRealPath

        guard FileManager.default.fileExists(atPath: realPath) else {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        if let privileges = dropBoxPrivileges(forVirtualPath: normalizedPath) {
            if !managedAccess(forVirtualPath: normalizedPath, user: user, privilege: privileges).writable {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        } else if !user.hasPrivilege(name: "wired.account.file.set_executable") {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        let finalPath = resolveAliasesAndSymlinks(in: realPath)
        guard File.set(executable: executable, path: finalPath) else {
            App.serverController.replyError(client: client, error: "wired.error.internal_error", message: message)
            return
        }

        notifyDirectoryChanged(path: normalizedPath.stringByDeletingLastPathComponent)
        App.serverController.replyOK(client: client, message: message)
        App.serverController.recordEvent(.fileSetExecutable, client: client, parameters: [normalizedPath])
    }

    public func setSyncPolicy(client: Client, message: P7Message) {
        guard let user = client.user else { return }

        guard let path = message.string(forField: "wired.file.path") else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        if !File.isValid(path: path) {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let resolvedPath = resolvedVirtualPath(for: path)
        let normalizedPath = resolvedPath.normalizedVirtualPath
        let realPath = resolvedPath.resolvedRealPath

        guard File.FileType.type(path: realPath) == .sync else {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        // Write access to a managed folder does not imply the right to administer it.
        guard user.hasPrivilege(name: "wired.account.file.set_permissions") else {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        guard let userModeRaw = message.string(forField: "wired.file.sync.user_mode"),
              let groupModeRaw = message.string(forField: "wired.file.sync.group_mode"),
              let everyoneModeRaw = message.string(forField: "wired.file.sync.everyone_mode"),
              let userMode = SyncPolicy.Mode(rawValue: userModeRaw),
              let groupMode = SyncPolicy.Mode(rawValue: groupModeRaw),
              let everyoneMode = SyncPolicy.Mode(rawValue: everyoneModeRaw) else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        var policy = SyncPolicy.load(path: realPath) ?? defaultSyncPolicy()
        policy.userMode = userMode
        policy.groupMode = groupMode
        policy.everyoneMode = everyoneMode
        if let v = message.uint64(forField: "wired.file.sync.max_file_size_bytes") { policy.maxFileSizeBytes = v }
        if let v = message.uint64(forField: "wired.file.sync.max_tree_size_bytes") { policy.maxTreeSizeBytes = v }
        if let v = message.string(forField: "wired.file.sync.exclude_patterns") { policy.excludePatterns = v }

        guard SyncPolicy.save(policy, path: realPath) else {
            App.serverController.replyError(client: client, error: "wired.error.internal_error", message: message)
            return
        }

        App.serverController.replyOK(client: client, message: message)
        App.serverController.recordEvent(.fileSetPermissions, client: client, parameters: [normalizedPath, "sync_policy"])
    }

    public func delete(client: Client, message: P7Message) {
        guard let user = client.user else { return }

        guard let path = message.string(forField: "wired.file.path") else {
            return
        }

        // F_013: prevent deletion of root directory
        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPath.isEmpty || trimmedPath == "/" {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        // sanitize checks
        if !File.isValid(path: path) {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let normalizedPath = NSString(string: path).standardizingPath

        // file privileges
        if let privilege = dropBoxPrivileges(forVirtualPath: normalizedPath) {
            let access = managedAccess(forVirtualPath: normalizedPath, user: user, privilege: privilege)
            let canWrite = access.writable
            let canRead = access.readable
            let writeOnlyAllowed = syncRealPath(inVirtualPath: normalizedPath) != nil
            let allowed = writeOnlyAllowed ? canWrite : (canRead && canWrite)

            if !allowed {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        } else {
            // user privileges
            if !user.hasPrivilege(name: "wired.account.file.delete_files") {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        }

        if self.delete(path: normalizedPath, client: client, message: message) {
            App.serverController.replyOK(client: client, message: message)
            App.serverController.recordEvent(.fileDeleted, client: client, parameters: [normalizedPath])
        }
    }

    public func move(client: Client, message: P7Message) {
        guard let user = client.user else { return }

        guard let fromPath = message.string(forField: "wired.file.path"),
              let toPath = message.string(forField: "wired.file.new_path") else {
            return
        }

        if !File.isValid(path: fromPath) || !File.isValid(path: toPath) {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let normalizedFromPath = NSString(string: fromPath).standardizingPath
        let normalizedToPath = NSString(string: toPath).standardizingPath
        let fromDirectory = normalizedFromPath.stringByDeletingLastPathComponent
        let toDirectory = normalizedToPath.stringByDeletingLastPathComponent
        let isRenameOnly = fromDirectory == toDirectory

        if let privilege = dropBoxPrivileges(forVirtualPath: normalizedFromPath) {
            let access = managedAccess(forVirtualPath: normalizedFromPath, user: user, privilege: privilege)
            // As for deletion, leaving a drop box requires read access. Sync folders only need write access.
            let leavesDropBox = !isRenameOnly
                && syncRealPath(inVirtualPath: normalizedFromPath) == nil
                && managedRealPath(inVirtualPath: normalizedFromPath) != managedRealPath(inVirtualPath: normalizedToPath)
            if !access.writable || (leavesDropBox && !access.readable) {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        } else if !user.hasPrivilege(name: "wired.account.file.move_files") &&
                    (!user.hasPrivilege(name: "wired.account.file.rename_files") || !isRenameOnly) {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        if let privilege = dropBoxPrivileges(forVirtualPath: normalizedToPath) {
            if !managedAccess(forVirtualPath: normalizedToPath, user: user, privilege: privilege).writable {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        } else if !user.hasPrivilege(name: "wired.account.file.move_files") &&
                    (!user.hasPrivilege(name: "wired.account.file.rename_files") || !isRenameOnly) {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        if !isValidMovePlacement(from: normalizedFromPath, to: normalizedToPath) {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        if move(from: normalizedFromPath, to: normalizedToPath, client: client, message: message) {
            App.serverController.replyOK(client: client, message: message)
            App.serverController.recordEvent(.fileMoved, client: client, parameters: [normalizedFromPath, normalizedToPath])
        }
    }

    public func link(client: Client, message: P7Message) {
        guard let user = client.user else { return }

        guard let fromPath = message.string(forField: "wired.file.path"),
              let toPath = message.string(forField: "wired.file.new_path") else {
            return
        }

        if !File.isValid(path: fromPath) || !File.isValid(path: toPath) {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let normalizedFromPath = NSString(string: fromPath).standardizingPath
        let normalizedToPath = NSString(string: toPath).standardizingPath

        if let privilege = dropBoxPrivileges(forVirtualPath: normalizedFromPath) {
            if !managedAccess(forVirtualPath: normalizedFromPath, user: user, privilege: privilege).readable {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        } else if !user.hasPrivilege(name: "wired.account.file.create_links") {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        if let privilege = dropBoxPrivileges(forVirtualPath: normalizedToPath) {
            if !managedAccess(forVirtualPath: normalizedToPath, user: user, privilege: privilege).writable {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        } else if !user.hasPrivilege(name: "wired.account.file.create_links") {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        if !isValidMovePlacement(from: normalizedFromPath, to: normalizedToPath) {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        if link(from: normalizedFromPath, to: normalizedToPath, client: client, message: message) {
            App.serverController.replyOK(client: client, message: message)
            App.serverController.recordEvent(.fileLinked, client: client, parameters: [normalizedFromPath, normalizedToPath])
        }
    }

    private func delete(path: String, client: Client, message: P7Message) -> Bool {
        let realPath = resolvedVirtualPathByResolvingParent(for: path).resolvedRealPath
        let parentPath = path.stringByDeletingLastPathComponent
        let isDirectory = File.FileType.type(path: realPath) != .file
        let finalPath = resolvedVirtualPathByResolvingParent(for: path).resolvedRealPath
        let storedPath = App.federationController?.storedPath(of: path) ?? path

        do {
            try FileManager.default.removeItem(atPath: finalPath)

            App.indexController.removeIndex(forPath: finalPath)
        } catch let error {
            Logger.error("Cannot delete file \(finalPath) \(error)")

            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)

            return false
        }

        removeMetadata(forPath: finalPath)
        App.federationController?.fileDeleted(storedPath, by: client)

        self.notifyDirectoryChanged(path: parentPath)

        if isDirectory {
            self.notifyDirectoryDeleted(path: path)
        }

        return true
    }

    private func move(from sourcePath: String, to destinationPath: String, client: Client, message: P7Message) -> Bool {
        let sourceParentPath = sourcePath.stringByDeletingLastPathComponent
        let destinationParentPath = destinationPath.stringByDeletingLastPathComponent
        let finalSource = resolvedVirtualPathByResolvingParent(for: sourcePath).resolvedRealPath
        let finalDestination = resolvedVirtualPathByResolvingParent(for: destinationPath).resolvedRealPath
        let storedPath = App.federationController?.storedPath(of: sourcePath) ?? sourcePath

        do {
            try FileManager.default.moveItem(atPath: finalSource, toPath: finalDestination)
        } catch {
            App.serverController.replyError(client: client, error: "wired.error.internal_error", message: message)
            return false
        }

        moveMetadata(from: finalSource, to: finalDestination)
        App.federationController?.fileMoved(from: storedPath, to: destinationPath, by: client)

        App.indexController.removeIndex(forPath: finalSource)
        App.indexController.addIndex(forPath: finalDestination)
        self.notifyDirectoryChanged(path: sourceParentPath)
        if sourceParentPath != destinationParentPath {
            self.notifyDirectoryChanged(path: destinationParentPath)
        }

        return true
    }

    private func link(from sourcePath: String, to destinationPath: String, client: Client, message: P7Message) -> Bool {
        let destinationParentPath = destinationPath.stringByDeletingLastPathComponent
        let finalSource = resolvedVirtualPathByResolvingParent(for: sourcePath).resolvedRealPath
        let resolvedSource = URL(fileURLWithPath: finalSource).resolvingSymlinksInPath().path
        let finalDestination = resolvedVirtualPathByResolvingParent(for: destinationPath).resolvedRealPath

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: finalSource, isDirectory: &isDirectory) else {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return false
        }

        if FileManager.default.fileExists(atPath: finalDestination) {
            App.serverController.replyError(client: client, error: "wired.error.file_exists", message: message)
            return false
        }

        do {
            try FileManager.default.createSymbolicLink(atPath: finalDestination, withDestinationPath: resolvedSource)
        } catch {
            App.serverController.replyError(client: client, error: "wired.error.internal_error", message: message)
            return false
        }

        App.indexController.addIndex(forPath: finalDestination)
        self.notifyDirectoryChanged(path: destinationParentPath)

        return true
    }

    private func replyList(_ path: String, _ recursive: Bool, _ client: Client, _ message: P7Message) {
        DispatchQueue.global(qos: .default).async {
            let realPath = self.resolvedVirtualPath(for: path).resolvedRealPath

            var isDir: ObjCBool = false

            if !FileManager.default.fileExists(atPath: realPath, isDirectory: &isDir) || !isDir.boolValue {
                App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
                return
            }

            var visited: Set<String> = []
            var entryCount: Int = 0
            let readElsewhere = App.federationController?.foldersReadElsewhere(for: client)
            if !self.replyListRecursive(realPath: realPath, virtualPath: path, recursive: recursive, depth: 0, visited: &visited, entryCount: &entryCount,
                                        readElsewhere: readElsewhere, client: client, message: message) {
                App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
                return
            }

            if path == "/" { App.federationController?.sendFolders(to: client, answering: message) }

            let reply = P7Message(withName: "wired.file.file_list.done", spec: message.spec)
            reply.addParameter(field: "wired.file.path", value: path)
            reply.addParameter(field: "wired.file.available", value: UInt64(1))
            App.serverController.reply(client: client, reply: reply, message: message)
            App.serverController.recordEvent(.fileListedDirectory, client: client, parameters: [path])
        }
    }

    // SECURITY (FINDING_F_012): Limits to prevent DoS via deeply nested or huge directories
    private static let maxRecursiveDepth: Int = 16
    private static let maxRecursiveEntries: Int = 10_000

    private func replyListRecursive(
        realPath: String,
        virtualPath: String,
        recursive: Bool,
        depth: Int,
        visited: inout Set<String>,
        entryCount: inout Int,
        readElsewhere: FoldersReadElsewhere?,
        client: Client,
        message: P7Message
    ) -> Bool {
        guard let user = client.user else { return false }

        // SECURITY (FINDING_F_012): enforce depth limit
        guard depth <= Self.maxRecursiveDepth else {
            Logger.warning("Recursive listing exceeded max depth \(Self.maxRecursiveDepth)")
            return true
        }

        // SECURITY (FINDING_F_012): enforce entry count limit
        guard entryCount < Self.maxRecursiveEntries else {
            Logger.warning("Recursive listing exceeded max entries \(Self.maxRecursiveEntries)")
            return true
        }

        let fm = FileManager.default
        let canonicalPath = URL(fileURLWithPath: realPath).resolvingSymlinksInPath().standardized.path

        if visited.contains(canonicalPath) {
            return true
        }
        visited.insert(canonicalPath)

        let files: [String]
        do {
            files = try fm.contentsOfDirectory(atPath: realPath).sorted()
        } catch {
            return false
        }

        for file in files {
            // skip dotfiles and the macOS custom-icon sidecar ("Icon\r")
            if file.hasPrefix(".") || file == "Icon\r" {
                continue
            }

            let childVirtualPath = virtualPath.stringByAppendingPathComponent(path: file)
            let childJoinedPath = realPath.stringByAppendingPathComponent(path: file)
            let childRealPath = self.resolveAliasesAndSymlinks(in: childJoinedPath)
            let linkKind = self.exactLinkKind(atPath: childJoinedPath)
            let type = WiredSwift.File.FileType.type(path: childRealPath)

            var datasize: UInt64 = 0
            var rsrcsize: UInt64 = 0
            var directorycount: UInt32 = 0

            var readable = false
            var writable = false
            var managedPrivileges: FilePrivilege?

            if isManagedDirectoryType(type), let privileges = dropBoxPrivileges(forVirtualPath: childVirtualPath) {
                let access = managedAccess(forVirtualPath: childVirtualPath, user: user, privilege: privileges)
                readable = access.readable
                writable = access.writable
                managedPrivileges = privileges
            }

            switch type {
            case .file:
                datasize = File.size(path: childRealPath)
                rsrcsize = 0
                directorycount = 0
            case .dropbox:
                datasize = 0
                rsrcsize = 0
                directorycount = readable ? File.count(path: childRealPath) : 0
            case .directory:
                datasize = 0
                rsrcsize = 0
                directorycount = File.count(path: childRealPath)
            case .uploads:
                datasize = 0
                rsrcsize = 0
                directorycount = File.count(path: childRealPath)
            case .sync:
                datasize = 0
                rsrcsize = 0
                directorycount = readable ? File.count(path: childRealPath) : 0
            case .none:
                datasize = 0
                rsrcsize = 0
                directorycount = 0
            }

            let reply = P7Message(withName: "wired.file.file_list", spec: message.spec)
            reply.addParameter(field: "wired.file.path", value: childVirtualPath)
            let attributes = try? FileManager.default.attributesOfItem(atPath: childRealPath)

            if let creationDate = attributes?[.creationDate] as? Date {
                reply.addParameter(field: "wired.file.creation_time", value: creationDate)
            } else {
                reply.addParameter(field: "wired.file.creation_time", value: Date(timeIntervalSince1970: 0))
            }

            if let modificationDate = attributes?[.modificationDate] as? Date {
                reply.addParameter(field: "wired.file.modification_time", value: modificationDate)
            } else {
                reply.addParameter(field: "wired.file.modification_time", value: Date(timeIntervalSince1970: 0))
            }

            if let type = File.FileType.type(path: childRealPath) {
                if type == .file {
                    reply.addParameter(field: "wired.file.data_size", value: datasize)
                    reply.addParameter(field: "wired.file.rsrc_size", value: rsrcsize)
                } else if isDirectoryType(type) {
                    reply.addParameter(field: "wired.file.directory_count", value: directorycount)
                }

                reply.addParameter(field: "wired.file.type", value: type.rawValue)
            }

            reply.addParameter(field: "wired.file.link", value: linkKind != .none)
            reply.addParameter(field: "wired.file.executable", value: executableFlag(forRealPath: childRealPath))
            reply.addParameter(field: "wired.file.label", value: metadataStore.label(forPath: childRealPath).rawValue)
            reply.addParameter(field: "wired.file.volume", value: UInt32(0))

            if isManagedDirectoryType(type) {
                reply.addParameter(field: "wired.file.readable", value: readable)
                reply.addParameter(field: "wired.file.writable", value: writable)
                if type == .sync, let managedPrivileges {
                    appendSyncPolicyInfo(to: reply, virtualPath: childVirtualPath, user: user, privilege: managedPrivileges)
                }
            }
            if readable || !isManagedDirectoryType(type) { readElsewhere?.complete(reply, for: childRealPath) }

            App.serverController.reply(client: client, reply: reply, message: message)

            entryCount += 1
            // SECURITY (FINDING_F_012): stop if entry limit reached
            guard entryCount < Self.maxRecursiveEntries else {
                Logger.warning("Recursive listing exceeded max entries \(Self.maxRecursiveEntries)")
                return true
            }

            if recursive && isDirectoryType(type) && canList(virtualPath: childVirtualPath, user: user) {
                if !self.replyListRecursive(
                    realPath: childRealPath,
                    virtualPath: childVirtualPath,
                    recursive: true,
                    depth: depth + 1,
                    visited: &visited,
                    entryCount: &entryCount,
                    readElsewhere: readElsewhere,
                    client: client,
                    message: message
                ) {
                    return false
                }
            }
        }

        return true
    }

    // MARK: -
    private func initFilesSystem() {
        try? FileManager.default.createDirectory(atPath: rootPath, withIntermediateDirectories: true, attributes: nil)
    }

}
