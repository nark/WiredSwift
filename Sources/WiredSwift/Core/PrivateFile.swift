import Foundation
#if os(Windows)
import CWiredWindows
#elseif canImport(Android)
import Android
#endif

/// Files that only the current user may open: private keys, identities of known servers.
///
/// - POSIX: mode `0600`.
/// - Windows: an access list that names the current user alone and inherits nothing from the
///   folder. Setting `posixPermissions` there succeeds without protecting anything, so it must not
///   be used. On a volume that keeps no access lists (FAT, exFAT), writing fails.
public enum PrivateFile {
    public struct Failure: LocalizedError, Equatable {
        public let code: Int32
        public let reason: String
        public var errorDescription: String? { "\(reason) (\(code))" }
    }

    /// Writes a new file, whole or not at all. An existing file is never touched: the call fails.
    public static func create(_ data: Data, atPath path: String) throws {
        #if os(Windows)
        try write(data, atPath: path, replacing: false)
        #else
        // Written beside its final place, with its final permissions from the first instant.
        let temporary = path + ".\(UUID().uuidString).tmp"
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw Failure(code: errno, reason: String(cString: strerror(errno))) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            try FileManager.default.moveItem(atPath: temporary, toPath: path)
        } catch {
            try? FileManager.default.removeItem(atPath: temporary)
            throw error
        }
        #endif
    }

    /// Writes a file that holds no secret but that others should not change, over the previous one.
    ///
    /// On POSIX, a volume without permissions is accepted.
    public static func replace(_ data: Data, atPath path: String) throws {
        #if os(Windows)
        try write(data, atPath: path, replacing: true)
        #else
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        #endif
    }

    /// Creates a folder that only the current user may open, and those above it that are missing.
    public static func createDirectory(atPath path: String) throws {
        #if os(Windows)
        let parent = (path as NSString).deletingLastPathComponent
        if !parent.isEmpty, !FileManager.default.fileExists(atPath: parent) {
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }
        try check(systemPath(path).withCString(encodedAs: UTF16.self) { wired_win_create_private_directory($0) })
        #else
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        #endif
    }

    #if os(Windows)
    /// Whether nobody else may open a file or a folder.
    public static func isPrivate(atPath path: String) throws -> Bool {
        var isPrivate: Int32 = 0
        try check(systemPath(path).withCString(encodedAs: UTF16.self) { wired_win_is_private($0, &isPrivate) })
        return isPrivate != 0
    }

    /// Adds bytes at the end of an ordinary file, created if missing.
    static func append(_ bytes: [UInt8], atPath path: String) throws {
        try check(systemPath(path).withCString(encodedAs: UTF16.self) { wired_win_append_file($0, bytes, bytes.count) })
    }

    private static func write(_ data: Data, atPath path: String, replacing: Bool) throws {
        let bytes = [UInt8](data)
        try check(systemPath(path).withCString(encodedAs: UTF16.self) {
            wired_win_write_private_file($0, bytes, bytes.count, replacing ? 1 : 0)
        })
    }

    private static func systemPath(_ path: String) throws -> String {
        // The system would stop at a zero and open another file.
        guard !path.isEmpty, !path.utf16.contains(0) else { throw Failure(code: EINVAL, reason: "Invalid path") }
        return LocalFileName.withoutSlashBeforeDrive(path)
    }

    private static func check(_ code: UInt32) throws {
        guard code != 0 else { return }
        var text = [UInt16](repeating: 0, count: 512)
        let length = wired_win_error_text(code, &text, UInt32(text.count))
        throw Failure(code: Int32(truncatingIfNeeded: code), reason: String(decoding: text.prefix(Int(length)), as: UTF16.self))
    }
    #endif
}
