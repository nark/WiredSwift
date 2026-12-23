import CryptoKit
import Foundation

/// Puts a server program in place, and puts the previous one back when the new one does not run.
///
/// The server never runs from the application: it runs from the `bin` folder of its data folder,
/// so an update of the application leaves a running server alone. This type is what changes the
/// program itself, and it is only used while the server is stopped.
struct ServerProgramInstaller {
    let workingDirectory: URL
    private let fileManager = FileManager.default

    init(workingDirectory: URL) {
        self.workingDirectory = workingDirectory
    }

    var program: URL { workingDirectory.appendingPathComponent("bin/wired3") }
    var specification: URL { workingDirectory.appendingPathComponent("wired.xml") }
    var savedFolder: URL { workingDirectory.appendingPathComponent("before-update", isDirectory: true) }

    /// SQLite keeps recent changes beside the database: the three files go together.
    private static let databaseNames = ["wired3.db", "wired3.db-wal", "wired3.db-shm"]

    // MARK: Installing

    /// Replaces the program in one step: at any moment there is a complete program at its place,
    /// even if the application or the Mac stops in the middle.
    func install(from source: URL, expectedSHA256: String) throws {
        let updates = program.deletingLastPathComponent().appendingPathComponent(".updates", isDirectory: true)
        try fileManager.createDirectory(at: updates, withIntermediateDirectories: true)
        let staged = updates.appendingPathComponent("wired3.staged.\(UUID().uuidString.lowercased())")
        defer { try? fileManager.removeItem(at: staged) }

        try fileManager.copyItem(at: source, to: staged)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staged.path)
        guard try Self.sha256(of: staged) == expectedSHA256 else {
            throw WiredServerError.binaryIntegrityCheckFailed("staging hash mismatch")
        }
        try Self.replace(program, with: staged)
    }

    // MARK: Before an update, and back

    /// Copies what a new version may change: the program, the protocol specification and the
    /// database. Only the copy of the last update is kept. On APFS it takes no time and no space.
    func saveCurrentState() throws {
        let partial = workingDirectory.appendingPathComponent("before-update.partial", isDirectory: true)
        try? fileManager.removeItem(at: partial)
        try fileManager.createDirectory(at: partial, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        for file in [program, specification] + databaseFiles(in: workingDirectory)
        where fileManager.fileExists(atPath: file.path) {
            try fileManager.copyItem(at: file, to: partial.appendingPathComponent(file.lastPathComponent))
        }
        if fileManager.fileExists(atPath: savedFolder.path) {
            try fileManager.removeItem(at: savedFolder)
        }
        try fileManager.moveItem(at: partial, to: savedFolder)
    }

    /// Puts back what `saveCurrentState()` copied. Only right after an update whose program never
    /// served anyone: the database goes back too. The one the new program left is set aside.
    func restoreSavedState() throws {
        let savedProgram = savedFolder.appendingPathComponent(program.lastPathComponent)
        guard fileManager.fileExists(atPath: savedProgram.path) else {
            throw WiredServerError.binaryRollbackFailed("no copy of the previous program")
        }

        try copyIntoPlace(savedProgram, at: program)
        let savedSpecification = savedFolder.appendingPathComponent(specification.lastPathComponent)
        if fileManager.fileExists(atPath: savedSpecification.path) {
            try copyIntoPlace(savedSpecification, at: specification)
        }

        guard fileManager.fileExists(atPath: savedFolder.appendingPathComponent(Self.databaseNames[0]).path) else { return }
        let aside = savedFolder.appendingPathComponent("left-by-failed-update", isDirectory: true)
        try? fileManager.removeItem(at: aside)
        try fileManager.createDirectory(at: aside, withIntermediateDirectories: true)
        for file in databaseFiles(in: workingDirectory) where fileManager.fileExists(atPath: file.path) {
            try fileManager.moveItem(at: file, to: aside.appendingPathComponent(file.lastPathComponent))
        }
        for file in databaseFiles(in: savedFolder) where fileManager.fileExists(atPath: file.path) {
            try fileManager.copyItem(at: file, to: workingDirectory.appendingPathComponent(file.lastPathComponent))
        }
    }

    private func databaseFiles(in folder: URL) -> [URL] {
        Self.databaseNames.map { folder.appendingPathComponent($0) }
    }

    private func copyIntoPlace(_ source: URL, at destination: URL) throws {
        let staged = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString.lowercased())")
        defer { try? fileManager.removeItem(at: staged) }
        try fileManager.copyItem(at: source, to: staged)
        try Self.replace(destination, with: staged)
    }

    private static func replace(_ destination: URL, with staged: URL) throws {
        guard rename(staged.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// What the application does about the server program it contains.
enum ServerProgramState: Equatable {
    /// The installed program is the one of this application, or a newer one.
    case current
    /// No program is installed yet.
    case missing
    /// This application holds a newer program than the installed one.
    case updateReady

    /// - Parameters:
    ///   - installedBuild: build number the installed program gives, when it can be read.
    ///   - bundledBuild: build number of this application.
    static func compare(installedSHA256: String?, bundledSHA256: String,
                        installedBuild: Int?, bundledBuild: Int?) -> ServerProgramState {
        guard let installedSHA256 else { return .missing }
        guard installedSHA256 != bundledSHA256 else { return .current }
        // An older copy of the application must not take the server back: its database may
        // already be the one of a newer version.
        if let installedBuild, let bundledBuild, bundledBuild < installedBuild { return .current }
        return .updateReady
    }

    /// The build number in "wired3 3.0 (51+eb43b68)".
    static func build(fromVersionLine line: String) -> Int? {
        guard let open = line.lastIndex(of: "(") else { return nil }
        return Int(line[line.index(after: open)...].prefix { $0.isNumber })
    }
}

enum ServerConnections {
    /// Connections made to the server, in the output of `lsof -nP -iTCP`. A connection the
    /// server itself opened, to a tracker for example, is not one: it has the port on its far side.
    static func count(inLsofOutput output: String, port: Int) -> Int {
        output.split(separator: "\n").filter { line in
            guard let arrow = line.range(of: "->") else { return false }
            return line[..<arrow.lowerBound].hasSuffix(":\(port)")
        }.count
    }
}
