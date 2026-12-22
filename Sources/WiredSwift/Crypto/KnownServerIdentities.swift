import Foundation

/// A file that remembers the identity of servers contacted without a user to ask (trust on
/// first use): the first identity seen is recorded, and any other is refused afterwards.
///
/// After a legitimate change (server reinstalled), remove the server's line from the file.
public final class KnownServerIdentities {
    public enum Decision: Equatable {
        /// The identity is the one recorded.
        case known
        /// First contact: the identity has just been recorded.
        case recorded
        /// The server proves no identity and none was recorded: nothing can be compared.
        case withoutIdentity
        /// The server shows another identity than the one recorded, or none any more.
        case refused
        /// The file of identities cannot be read: nothing can be compared, so nothing is accepted.
        case unreadable
    }

    public let fileURL: URL
    private let lock = NSLock()
    private var known: [String: String]
    /// Set when the file exists but cannot be understood. Starting again from nothing would accept
    /// whoever answers, and write over what was recorded: no server is accepted until the file is
    /// repaired or removed.
    public private(set) var isUnreadable = false

    public init(fileURL: URL) {
        self.fileURL = fileURL
        self.known = [:]
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            self.known = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: fileURL))
        } catch {
            self.isUnreadable = true
        }
    }

    public func decide(fingerprint: String, host: String, port: Int) -> Decision {
        let key = "\(host):\(port)"
        lock.lock()
        defer { lock.unlock() }
        guard !isUnreadable else { return .unreadable }

        guard let stored = known[key] else {
            guard !fingerprint.isEmpty else { return .withoutIdentity }
            known[key] = fingerprint
            save()
            return .recorded
        }
        return stored == fingerprint ? .known : .refused
    }

    /// Decides for the post-quantum identity a server proved while connecting, `nil` when the
    /// session had none. Once a server has shown one it is expected every time: without this,
    /// whoever can forge the older kind of signature could pass for the server by pretending
    /// to be an older version of it.
    public func decidePostQuantum(fingerprint: String?, host: String, port: Int) -> Decision {
        let key = "\(host):\(port)#pq"
        lock.lock()
        defer { lock.unlock() }
        guard !isUnreadable else { return .unreadable }

        guard let stored = known[key] else {
            guard let fingerprint, !fingerprint.isEmpty else { return .withoutIdentity }
            known[key] = fingerprint
            save()
            return .recorded
        }
        return stored == fingerprint ? .known : .refused
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(known).write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            Logger.error("Cannot save the identities of servers in \(fileURL.path): \(error.localizedDescription). "
                + "They will not be recognised after a restart.")
        }
    }
}
