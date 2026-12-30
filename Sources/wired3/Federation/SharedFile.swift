import Foundation
import WiredSwift

extension LinkLimits {
    static let folders = 500
    /// As many as a client gets of the files of this server.
    static let listedFiles = 10_000
    static let listedDepth = 16
    /// Of all the paths of one list.
    static let listSize = 8 * 1024 * 1024
    static let filePath = 4096
    static let fileDepth = 64
    static let fileComment = 16 * 1024
    static let finderInfo = 64
    /// Files that a linked server sends at once. Others wait for their turn.
    static let downloads = 10

    /// The names a path relative to a shared folder is made of, or `nil` when it is no such path: it cannot
    /// lead above the folder, nor to what is hidden.
    static func fileNames(_ path: String) -> [String]? {
        guard path.utf8.count <= filePath else { return nil }
        // Bytes, for a character to never hide a "/" that the system would see.
        let names = path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).map { String(Substring($0)) }
        guard names.count <= fileDepth, names.allSatisfy(isFileName) else { return nil }
        return names
    }

    private static func isFileName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.first != UInt8(ascii: ".") && name.utf8.count <= 1024 && name.unicodeScalars.allSatisfy {
            switch $0.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return false
            default: return true
            }
        }
    }
}

/// A file or a folder, as it goes from one server to another.
struct SharedFile: Equatable {
    /// Relative to the shared folder.
    var path: String
    var isDirectory: Bool
    var size: UInt64 = 0
    /// How many things a folder holds.
    var count: UInt32 = 0
    var created: Date?
    var modified: Date?
    var isLink = false
    var isExecutable = false
    var label = File.FileLabel.LABEL_NONE.rawValue
    var comment = ""
    /// Set for a shared folder itself.
    var share: String?

    /// - Parameter path: What `wired.file.path` says to whom it is sent.
    func write(to message: P7Message, path: String) {
        message.addParameter(field: "wired.file.path", value: path)
        // Upload folders, drop boxes and synchronised ones are of no use from elsewhere: a folder is a folder.
        message.addParameter(field: "wired.file.type", value: (isDirectory ? File.FileType.directory : .file).rawValue)
        message.addParameter(field: "wired.file.creation_time", value: created ?? Date(timeIntervalSince1970: 0))
        message.addParameter(field: "wired.file.modification_time", value: modified ?? Date(timeIntervalSince1970: 0))
        message.addParameter(field: "wired.file.link", value: isLink)
        message.addParameter(field: "wired.file.executable", value: isExecutable)
        message.addParameter(field: "wired.file.label", value: label)
        message.addParameter(field: "wired.file.volume", value: UInt32(0))
        if isDirectory {
            message.addParameter(field: "wired.file.directory_count", value: count)
        } else {
            message.addParameter(field: "wired.file.data_size", value: size)
            message.addParameter(field: "wired.file.rsrc_size", value: UInt64(0))
        }
    }
}

extension SharedFile {
    /// Reads `wired.federation.file_list`.
    init?(from message: P7Message) {
        guard let path = message.string(forField: "wired.file.path"),
              let type = message.enumeration(forField: "wired.file.type").flatMap(File.FileType.init(rawValue:)) else { return nil }
        // "" is the shared folder itself.
        guard path.isEmpty || LinkLimits.fileNames(path) != nil else { return nil }
        self.init(path: path, isDirectory: type != .file)
        size = min(message.uint64(forField: "wired.file.data_size") ?? 0, UInt64(Int64.max))
        count = message.uint32(forField: "wired.file.directory_count") ?? 0
        created = LinkLimits.date(message.date(forField: "wired.file.creation_time"))
        modified = LinkLimits.date(message.date(forField: "wired.file.modification_time"))
        isLink = message.bool(forField: "wired.file.link") ?? false
        isExecutable = message.bool(forField: "wired.file.executable") ?? false
        label = message.enumeration(forField: "wired.file.label").flatMap(File.FileLabel.init(rawValue:))?.rawValue ?? label
        comment = LinkLimits.clip(message.string(forField: "wired.file.comment") ?? "", LinkLimits.fileComment)
        share = LinkLimits.uuid(message.uuid(forField: "wired.federation.share"))
    }
}
