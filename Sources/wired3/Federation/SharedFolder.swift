import Foundation
import WiredSwift
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A folder that an administrator ticked for a linked server.
struct FolderShare: Equatable {
    let id: String
    /// Path here, as the clients give it. It never leaves the server.
    var path: String
    /// Whether some users could not read it when it was ticked, and still cannot. A folder that became
    /// so later is not shared any more: this is what tells one from the other at each request.
    var isRestricted: Bool

    var name: String { DiskPath.names(path).last ?? "" }
}

/// Who may read a folder.
enum FolderReaders: Int {
    /// Every connected user.
    case everyone = 0
    /// Some of them.
    case restricted
    /// People put files there without seeing them: never shared.
    case dropBox

    func and(_ other: FolderReaders) -> FolderReaders { rawValue >= other.rawValue ? self : other }

    /// What the folder at `path` says by itself, whatever those above it say.
    init(ofFolderAt path: String) {
        switch File.FileType.type(path: path) {
        case .directory, .uploads:
            self = .everyone
        case .dropbox, .sync:
            let mode = FilePrivilege(path: path)?.mode ?? .everyoneWrite
            if mode.contains(.everyoneRead) {
                self = .everyone
            } else if mode.contains(.everyoneWrite) || (mode.contains(.groupWrite) && !mode.contains(.groupRead)) {
                self = .dropBox
            } else {
                self = .restricted
            }
        // Gone, a file, or of a kind that this version does not know.
        case .file, nil:
            self = .dropBox
        }
    }
}

/// Where files really are on the disk.
enum DiskPath {
    static func canonical(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingUTF8: resolved)
    }

    /// Whether `path` is `folder` or inside it. Both are canonical.
    static func isInside(_ path: String, _ folder: String) -> Bool {
        // Byte by byte, as the system does: two names that look the same to Swift may be two folders.
        path.utf8.elementsEqual(folder.utf8) || path.utf8.starts(with: (folder == "/" ? "/" : folder + "/").utf8)
    }

    /// Names of the folders from `folder`, not included, down to `path`, included.
    static func components(of path: String, below folder: String) -> [String] {
        path.utf8.elementsEqual(folder.utf8) ? [] : Array(names(path).dropFirst(names(folder).count))
    }

    /// The names a path is made of. A name may begin with an accent, that `Character` joins to the "/" before it.
    static func names(_ path: String) -> [String] { path.utf8.split(separator: UInt8(ascii: "/")).map { String(Substring($0)) } }

    static func isHidden(_ name: String) -> Bool { name.utf8.first == UInt8(ascii: ".") || name == "Icon\r" }

    /// Where an open file is: what was opened, and not what its path has become since.
    static func path(of descriptor: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        #if canImport(Darwin)
        guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else { return nil }
        #else
        guard readlink("/proc/self/fd/\(descriptor)", &buffer, Int(PATH_MAX)) > 0 else { return nil }
        #endif
        return String(validatingUTF8: buffer)
    }
}

extension FilesController {
    /// The canonical path of `name` inside `directory`, links and aliases followed, or `nil`.
    func canonicalPath(of name: String, in directory: String) -> String? {
        let path = (directory == "/" ? "" : directory) + "/" + storedName(for: name, inDirectory: directory)
        #if canImport(Darwin)
        let url = URL(fileURLWithPath: path)
        if (try? url.resourceValues(forKeys: [.isAliasFileKey]))?.isAliasFile == true {
            // Nothing is mounted, and nobody is asked anything, for another server.
            guard let target = try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting]) else { return nil }
            return DiskPath.canonical(target.path)
        }
        #endif
        return DiskPath.canonical(path)
    }

    /// Where a folder of the files is and who may read it, those above it taken into account.
    /// - Returns: `nil` when there is no such folder.
    func readers(ofFolder path: String) -> (canonicalPath: String, readers: FolderReaders)? {
        guard File.isValid(path: path), let root = DiskPath.canonical(rootPath) else { return nil }
        var current = root
        var readers = FolderReaders(ofFolderAt: root)
        for name in DiskPath.names(normalizeVirtualPath(path)) {
            guard !DiskPath.isHidden(name), let next = canonicalPath(of: name, in: current) else { return nil }
            current = next
            readers = readers.and(FolderReaders(ofFolderAt: current))
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: current, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        // Reached through a link, it may be inside a folder that the path does not name.
        if DiskPath.isInside(current, root) {
            var above = root
            for name in DiskPath.components(of: current, below: root) {
                above += (above == "/" ? "" : "/") + name
                readers = readers.and(FolderReaders(ofFolderAt: above))
            }
        }
        return (current, readers)
    }
}

/// A shared folder, as it is at this moment. Nothing outside it, nor what some users of this server may
/// not read, can be reached through it. It is made again for each request.
struct SharedFolder {
    let share: FolderShare
    /// Canonical.
    let root: String
    private let files: FilesController

    /// `nil` when the folder is gone, or must not be sent.
    init?(_ share: FolderShare, files: FilesController) {
        guard let (root, readers) = files.readers(ofFolder: share.path) else { return nil }
        switch readers {
        case .everyone: break
        case .restricted where share.isRestricted: break
        default: return nil
        }
        self.share = share
        self.root = root
        self.files = files
    }

    /// Something in the folder.
    struct Item {
        /// Canonical.
        let diskPath: String
        /// Relative to the folder, as it was asked for.
        let path: String
        let isDirectory: Bool
        let isLink: Bool
    }

    /// Whether what is at a canonical path may be sent: inside the folder, by a way that every user may take.
    func isServed(_ diskPath: String) -> Bool {
        guard DiskPath.isInside(diskPath, root) else { return false }
        var current = root
        let names = DiskPath.components(of: diskPath, below: root)
        for (index, name) in names.enumerated() {
            guard !DiskPath.isHidden(name) else { return false }
            current += (current == "/" ? "" : "/") + name
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: current, isDirectory: &isDirectory) else { return false }
            if isDirectory.boolValue {
                guard FolderReaders(ofFolderAt: current) == .everyone else { return false }
            } else if index < names.count - 1 {
                return false
            }
        }
        return true
    }

    /// - Parameter path: Relative to the folder, "" for the folder itself.
    func item(at path: String) -> Item? {
        guard !path.isEmpty else { return Item(diskPath: root, path: "", isDirectory: true, isLink: false) }
        guard let names = LinkLimits.fileNames(path) else { return nil }
        var parent = root
        for name in names.dropLast() {
            // At each step, not only at the end: a way that leaves the folder and comes back is refused.
            guard let next = files.canonicalPath(of: name, in: parent), DiskPath.isInside(next, root) else { return nil }
            parent = next
        }
        guard let last = names.last else { return nil }
        return item(named: last, in: parent, path: path)
    }

    private func item(named name: String, in parent: String, path: String) -> Item? {
        guard !DiskPath.isHidden(name), let diskPath = files.canonicalPath(of: name, in: parent), isServed(diskPath) else { return nil }
        var info = stat()
        guard stat(diskPath, &info) == 0 else { return nil }
        let kind = info.st_mode & S_IFMT
        // Neither pipes nor devices.
        guard kind == S_IFDIR || kind == S_IFREG else { return nil }
        let own = parent + "/" + files.storedName(for: name, inDirectory: parent)
        return Item(diskPath: diskPath, path: path, isDirectory: kind == S_IFDIR, isLink: files.exactLinkKind(atPath: own) != .none)
    }

    // MARK: - Reading

    struct OpenFile {
        let handle: FileHandle
        let size: UInt64
        let diskPath: String
    }

    /// Opens a file. What was opened is checked, and not only its path: a link may have been put in its
    /// place in between.
    func open(_ path: String) -> OpenFile? {
        guard let item = item(at: path), !item.isDirectory else { return nil }
        // Without waiting: what is there now might be a pipe.
        let descriptor = item.diskPath.withCString { systemOpen($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0,
              let opened = DiskPath.path(of: descriptor), isServed(opened) else {
            try? file.close()
            return nil
        }
        return OpenFile(handle: file, size: UInt64(info.st_size), diskPath: opened)
    }

    // MARK: - Listing

    /// Gives to `body` what a folder holds, folders before what they hold, until it answers `false`.
    /// - Returns: `false` when there is no such folder.
    func list(_ path: String, recursive: Bool, _ body: (SharedFile) -> Bool) -> Bool {
        guard let folder = item(at: path), folder.isDirectory else { return false }
        var left = LinkLimits.listedFiles
        _ = list(folder, recursive: recursive, in: [], &left, body)
        return true
    }

    /// - Parameter parents: The folders that lead to this one: a link may go back to one of them.
    /// - Returns: `false` to stop there.
    private func list(_ folder: Item, recursive: Bool, in parents: [String], _ left: inout Int, _ body: (SharedFile) -> Bool) -> Bool {
        guard parents.count <= LinkLimits.listedDepth, !parents.contains(folder.diskPath) else { return true }
        for name in Self.names(in: folder.diskPath) {
            let path = folder.path.isEmpty ? name : folder.path + "/" + name
            guard LinkLimits.fileNames(path) != nil, let item = item(named: name, in: folder.diskPath, path: path) else { continue }
            guard left > 0 else {
                Logger.warning("A linked server asked for a list of more than \(LinkLimits.listedFiles) files: the end was left out")
                return false
            }
            left -= 1
            guard body(describe(item)) else { return false }
            if recursive, item.isDirectory, !list(item, recursive: true, in: parents + [folder.diskPath], &left, body) { return false }
        }
        return true
    }

    private static func names(in directory: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).filter { !DiskPath.isHidden($0) }.sorted()
    }

    /// What the other server is told of something.
    /// - Parameter comment: Whether its comment is wanted.
    func describe(_ item: Item, withComment comment: Bool = false) -> SharedFile {
        let attributes = (try? FileManager.default.attributesOfItem(atPath: item.diskPath)) ?? [:]
        var file = SharedFile(path: item.path, isDirectory: item.isDirectory)
        file.created = attributes[.creationDate] as? Date
        file.modified = attributes[.modificationDate] as? Date
        file.isLink = item.isLink
        file.label = files.metadataStore.label(forPath: item.diskPath).rawValue
        if item.isDirectory {
            file.count = count(in: item.diskPath)
        } else {
            file.size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            file.isExecutable = ((attributes[.posixPermissions] as? NSNumber)?.uint16Value ?? 0) & 0o111 != 0
        }
        if comment { file.comment = files.wiredFileComment(forRealPath: item.diskPath) }
        return file
    }

    /// How many things the other server would see there. What stays here is not counted: the number would tell of it.
    private func count(in directory: String) -> UInt32 {
        guard let stream = opendir(directory) else { return 0 }
        defer { closedir(stream) }
        var count: UInt32 = 0
        while count < UInt32(LinkLimits.listedFiles), let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            guard !DiskPath.isHidden(name) else { continue }
            // An ordinary file needs no other look.
            if entry.pointee.d_type == UInt8(DT_REG) || item(named: name, in: directory, path: name) != nil { count += 1 }
        }
        return count
    }
}

/// `open`, that `SharedFolder.open` hides.
private func systemOpen(_ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32 { open(path, flags) }

/// The folders shared with one linked server.
struct SharedFolders {
    struct Entry {
        let folder: SharedFolder
        /// How the other server calls it.
        let name: String
    }

    private(set) var entries: [Entry] = []

    init() {}

    init(_ shares: [FolderShare], files: FilesController) {
        let folders = shares.sorted { $0.path < $1.path }.prefix(LinkLimits.folders).compactMap { SharedFolder($0, files: files) }
        var used: Set<String> = []
        for folder in folders {
            // It is seen in the one that holds it.
            guard !folders.contains(where: { $0.root != folder.root && $0.isServed(folder.root) }) else { continue }
            // Two folders may have the same name in different places.
            var name = folder.share.name, number = 2
            while !used.insert(name.lowercased()).inserted {
                name = "\(folder.share.name) (\(number))"
                number += 1
            }
            entries.append(Entry(folder: folder, name: name))
        }
    }

    func entry(_ share: String) -> Entry? { entries.first { $0.folder.share.id == share } }
}
