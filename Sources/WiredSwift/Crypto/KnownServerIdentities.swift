import Foundation

/// A file that remembers the identity of servers contacted without a user to ask (trust on
/// first use): the first identity seen is recorded, and any other is refused afterwards.
///
/// A server has two identities, the classical one and the post-quantum one. They are judged
/// together: a refused connection leaves everything recorded as it was.
///
/// The file is a JSON object: `"host:port"` gives the fingerprint of the classical identity,
/// `"host:port#pq"` that of the post-quantum one. After a legitimate change (server
/// reinstalled), remove the server's lines from the file.
public final class KnownServerIdentities {
    public enum Kind: Equatable {
        case classical, postQuantum
    }

    /// What there is to say about a connection. A server that shows what was recorded gives none.
    public enum Event: Equatable {
        /// First contact: the identity is now recorded.
        case recorded(Kind, fingerprint: String)
        /// The identity changed, and the user accepted the new one elsewhere (see `acceptedElsewhere`).
        case updated(Kind, fingerprint: String)
        /// The server proves no classical identity and none was recorded: nothing can be compared.
        case withoutIdentity
        /// Another identity than the one recorded, or none any more (`shown` is then empty).
        case refused(Kind, shown: String, recorded: String)
        /// The file of identities cannot be read: nothing can be compared, so the server is refused.
        case unreadable
        /// Instead of `recorded` or `updated`: the server is accepted, but what was learnt about it
        /// could not be written, and is only remembered until the program stops. Writing is tried again at the next connection.
        case notSaved(reason: String)
    }

    public struct Outcome: Equatable {
        public let isAccepted: Bool
        public let events: [Event]
    }

    /// The identities a user accepted for a server in another program.
    public struct AcceptedIdentities {
        public let classical: String?
        public let postQuantum: String?

        public init(classical: String?, postQuantum: String?) {
            self.classical = classical
            self.postQuantum = postQuantum
        }
    }

    public let fileURL: URL
    private let acceptedElsewhere: (String, Int) -> AcceptedIdentities?
    private let lock = NSLock()
    private var known: [String: String]
    /// Something in `known` is not in the file yet.
    private var needsSaving = false
    /// Set when the file exists but cannot be understood. Starting again from nothing would accept
    /// whoever answers, and write over what was recorded: no server is accepted until the file is
    /// repaired or removed, except those accepted elsewhere.
    public let isUnreadable: Bool

    /// - Parameter acceptedElsewhere: the identities the user accepted for a server in another
    ///   program, whose decision is followed.
    public init(fileURL: URL, acceptedElsewhere: @escaping (_ host: String, _ port: Int) -> AcceptedIdentities? = { _, _ in nil }) {
        self.fileURL = fileURL
        self.acceptedElsewhere = acceptedElsewhere
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            self.known = [:]
            self.isUnreadable = false
            return
        }
        do {
            let stored = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: fileURL))
            // Host names have no case. An entry already in lower case wins over another spelling.
            self.known = Dictionary(stored.map { ($0.key.lowercased(), $0) },
                                    uniquingKeysWith: { $0.key == $0.key.lowercased() ? $0 : $1 }).mapValues(\.value)
            self.isUnreadable = false
        } catch {
            self.known = [:]
            self.isUnreadable = true
        }
    }

    /// The name of a server in the file.
    public static func key(host: String, port: Int, kind: Kind = .classical) -> String {
        "\(host.lowercased()):\(port)" + (kind == .postQuantum ? "#pq" : "")
    }

    /// Decides for a server from the two identities it proved while connecting.
    ///
    /// - Parameters:
    ///   - fingerprint: the classical identity, empty when the server showed none.
    ///   - postQuantum: the post-quantum identity, `nil` when the session had none. Once a server
    ///     has shown one it is expected every time: without this, whoever can forge the older kind
    ///     of signature could pass for the server by pretending to be an older version of it.
    ///   - accepted: the identities the user just accepted for this server in this program, instead
    ///     of those recorded. As with `acceptedElsewhere`, going without one is never taken from there.
    public func decide(fingerprint: String, postQuantum: String?, host: String, port: Int,
                       accepted: AcceptedIdentities? = nil) -> Outcome {
        lock.lock()
        defer { lock.unlock() }

        let shown: [(kind: Kind, fingerprint: String)] = [(.postQuantum, postQuantum ?? ""), (.classical, fingerprint)]
        let judgements = shown.map { judge($0.fingerprint, kind: $0.kind, host: host, port: port, accepted: accepted) }

        let refusals = judgements.compactMap(\.refusal)
        guard refusals.isEmpty else {
            return Outcome(isAccepted: false, events: refusals.contains(.unreadable) ? [.unreadable] : refusals)
        }

        var events = judgements.compactMap(\.news)
        if !isUnreadable {
            for case .change(let kind, let fingerprint, _) in judgements {
                known[Self.key(host: host, port: port, kind: kind)] = fingerprint
                needsSaving = true
            }
            if needsSaving, let failure = save() {
                // Nothing is announced as recorded when it is not.
                events.removeAll { $0 != .withoutIdentity }
                events.append(.notSaved(reason: failure))
            }
        }
        return Outcome(isAccepted: true, events: events)
    }

    /// Forgets both identities of a server, on the user's explicit request only: the next
    /// connection records whatever the server shows.
    ///
    /// - Returns: `false` when the file could not be written, or cannot be understood.
    @discardableResult
    public func forget(host: String, port: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isUnreadable else { return false }
        for kind in [Kind.classical, .postQuantum] {
            if known.removeValue(forKey: Self.key(host: host, port: port, kind: kind)) != nil { needsSaving = true }
        }
        return !needsSaving || save() == nil
    }

    /// The two handlers of a connection, `serverTrustHandler` and `postQuantumTrustHandler`.
    /// Both must be set.
    ///
    /// The connection calls the post-quantum one first. A wrong identity is refused there; a new
    /// one is only noted, and recorded once the classical identity is accepted too.
    ///
    /// - Parameter report: called with what there is to say, during the connection.
    public func handlers(host: String, port: Int, report: @escaping (Event) -> Void = { _ in })
    -> (identity: (String, Bool, Bool) -> Bool, postQuantum: (String?) -> Bool) {
        let noted = NotedIdentity()

        let postQuantum: (String?) -> Bool = { [self] fingerprint in
            noted.fingerprint = fingerprint
            lock.lock()
            let refusal = judge(fingerprint ?? "", kind: .postQuantum, host: host, port: port).refusal
            lock.unlock()
            guard let refusal else { return true }
            report(refusal)
            return false
        }
        let identity: (String, Bool, Bool) -> Bool = { [self] fingerprint, _, _ in
            let outcome = decide(fingerprint: fingerprint, postQuantum: noted.fingerprint, host: host, port: port)
            outcome.events.forEach(report)
            return outcome.isAccepted
        }
        return (identity, postQuantum)
    }

    // MARK: - Private

    /// The post-quantum identity of the connection under way, between its two handlers.
    private final class NotedIdentity: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?

        var fingerprint: String? {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); defer { lock.unlock() }; value = newValue }
        }
    }

    private enum Judgement {
        case asExpected
        case nothingToCompare(Kind)
        case change(Kind, fingerprint: String, first: Bool)
        case refusal(Event)

        var refusal: Event? {
            if case .refusal(let event) = self { return event }
            return nil
        }

        var news: Event? {
            switch self {
            case .asExpected, .refusal, .nothingToCompare(.postQuantum): return nil
            case .nothingToCompare(.classical): return .withoutIdentity
            case .change(let kind, let fingerprint, let first):
                return first ? .recorded(kind, fingerprint: fingerprint) : .updated(kind, fingerprint: fingerprint)
            }
        }
    }

    /// Compares, and changes nothing. Called with the lock held.
    private func judge(_ shown: String, kind: Kind, host: String, port: Int, accepted here: AcceptedIdentities? = nil) -> Judgement {
        var accepted: String? {
            let identities = here ?? acceptedElsewhere(host, port)
            return kind == .classical ? identities?.classical : identities?.postQuantum
        }

        guard !isUnreadable else {
            // Without a post-quantum identity on either side, the classical one decides alone.
            let isAccepted = shown.isEmpty ? kind == .postQuantum && accepted == nil : accepted == shown
            return isAccepted ? .asExpected : .refusal(.unreadable)
        }
        guard let stored = known[Self.key(host: host, port: port, kind: kind)] else {
            return shown.isEmpty ? .nothingToCompare(kind) : .change(kind, fingerprint: shown, first: true)
        }
        if stored == shown { return .asExpected }
        // Going without an identity is never taken from elsewhere: its absence there says nothing.
        if !shown.isEmpty, accepted == shown { return .change(kind, fingerprint: shown, first: false) }
        return .refusal(.refused(kind, shown: shown, recorded: stored))
    }

    /// Returns why the file could not be written, `nil` when it was. Called with the lock held.
    private func save() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let folder = fileURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: folder.path) {
                try PrivateFile.createDirectory(atPath: folder.path)
            }
            try PrivateFile.replace(encoder.encode(known), atPath: fileURL.path)
        } catch {
            return error.localizedDescription
        }
        needsSaving = false
        return nil
    }
}
