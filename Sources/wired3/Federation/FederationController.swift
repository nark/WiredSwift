import Foundation
import WiredSwift

/// The links of this server with others: who they are, what is shared with them, what they share.
///
/// Changes happen one after the other in `work`, never on the thread that serves a client: sending to
/// a client from its own thread may wait for it. What they leave behind is read under `lock`.
final class FederationController {
    enum LinkState: UInt32 {
        case connected = 0, unreachable, refused, identityChanged
    }

    /// A linked server and what is known of it for now.
    struct Link {
        var server: LinkedServer
        var state = LinkState.unreachable
        /// What it shares. Stays when it is away.
        var boards = RemoteBoards()
        var cache = ThreadCache()
        /// Whether threads it shares were left out, since another link had them.
        var lacksThreads = false
        /// Whether the users are told that it can be reached.
        var isAvailable = false
        /// Identifiers of the shares, by path of board.
        var shares: [String: String] = [:]
        var folders = LinkFolders()
        /// Those where its users may write.
        var writable: Set<String> = []
        /// The public chats it can join, by number.
        var chats: [UInt32: ChatShare] = [:]
        /// What was sent to it and not answered: the identifier it was sent with, by what it says.
        var unanswered: [String: String] = [:]
        var outgoing: OutgoingLink?
        var incoming: IncomingLink?
    }

    struct State {
        var links: [String: Link] = [:]
        /// Sessions being opened by servers that are not known yet.
        var visitors: [ObjectIdentifier: P7Socket] = [:]
        /// What the servers whose invitation is being accepted will present when they call back:
        /// a password verifier by number of invitation.
        var expectedCallbacks: [String: String] = [:]
        var invitationsInUse: Set<String> = []
        /// How many times each invitation made this server call an address.
        var callbacks: [String: Int] = [:]
        /// Names of the servers that can read each board of this one, by path.
        var sharedWith: [String: [String]] = [:]
        /// The same for the shared folders.
        var folderReaders: [String: Set<String>] = [:]
        /// Previews of files of other servers being made, by who asked.
        var previews: [String: Int] = [:]
        /// How fast each user writes to other servers, by number of account.
        var writers: [Int64: LinkPace] = [:]
        var chat = ChatState()
        var isRunning = false
    }

    let store: FederationStore
    let boards: BoardsController
    let spec: P7Spec
    let attempts = LinkAttempts()
    private(set) var identity: ServerIdentity?
    let work = DispatchQueue(label: "fr.read-write.wired3.federation")
    /// Accepting an invitation takes time, and one at a time is enough.
    let acceptance = DispatchQueue(label: "fr.read-write.wired3.federation-acceptance")

    /// Protects `state`. See `LeafLock` for what may be done with it.
    private let lock = LeafLock()
    private var state = State()
    private let courier = DispatchQueue(label: "fr.read-write.wired3.federation-courier")
    /// Held from the reading of the boards to the writing of `State.sharedWith`.
    let sharedWithLock = NSLock()

    init(database: DatabaseController, boards: BoardsController, spec: P7Spec) {
        store = FederationStore(database: database)
        self.boards = boards
        self.spec = spec
    }

    func read<T>(_ body: (State) -> T) -> T {
        lock { body(state) }
    }

    @discardableResult
    func change<T>(_ body: (inout State) -> T) -> T {
        lock { body(&state) }
    }

    /// Does something after the change in which this is called, in the order of the changes: a linked server
    /// that is told that somebody comes, then leaves, must not hear it the other way round.
    func later(_ action: @escaping () -> Void) { courier.async(execute: action) }

    // MARK: - Life

    func start(identity: ServerIdentity?) {
        self.identity = identity
        do {
            for name in try store.reservedAccounts() {
                Logger.warning("Nobody can log in as '\(name)': names that begin with 'link:' or 'peer:' are now kept for linked servers. "
                    + "Rename this account.")
            }
            try store.purge()
            let shares = try store.shares()
            let folders = try store.folderShares()
            let writable = try store.writableShares()
            let chats = try store.chatShares()
            let servers = try store.servers()
            let invitations = try store.pendingInvitations()
            guard !servers.isEmpty || !invitations.isEmpty else {
                change { $0.isRunning = true }
                return
            }
            try store.protect()
            change { state in
                state.isRunning = true
                for server in servers {
                    var link = Link(server: server)
                    link.shares = shares[server.id] ?? [:]
                    link.folders.shares = folders[server.id] ?? []
                    link.writable = writable[server.id] ?? []
                    link.chats = chats[server.id] ?? [:]
                    state.links[server.id] = link
                }
            }
            updateSharedWith()
            updateFolderReaders()
            servers.filter { $0.status == .active }.forEach { connect($0.id) }
        } catch {
            Logger.error("Cannot read the links with other servers: \(error)")
            change { $0.isRunning = true }
        }
    }

    func stop() {
        let (links, visitors) = change { state -> ([Link], [P7Socket]) in
            state.isRunning = false
            state.chat.people = RemotePeople()
            return (Array(state.links.values), Array(state.visitors.values))
        }
        links.forEach { link in
            link.outgoing?.stop()
            link.incoming?.close()
            link.folders.stopDownloads()
        }
        visitors.forEach { $0.abort() }
    }

    /// Opens the connection to a linked server, in place of the one there was.
    func connect(_ id: String) {
        let (former, new) = change { state -> (OutgoingLink?, OutgoingLink?) in
            guard state.isRunning, let link = state.links[id], link.server.status == .active else { return (nil, nil) }
            let new = OutgoingLink(server: link.server, controller: self)
            state.links[id]?.outgoing = new
            return (link.outgoing, new)
        }
        former?.stop()
        new?.start()
    }

    /// The links that were not undone, the oldest first.
    var currentLinks: [Link] {
        read { state in
            state.links.values.filter { $0.server.status != .unlinked }.sorted { ($0.server.createdAt, $0.server.id) < ($1.server.createdAt, $1.server.id) }
        }
    }

    func link(_ id: String) -> Link? {
        read { $0.links[id] }.flatMap { $0.server.status == .unlinked ? nil : $0 }
    }

    // MARK: - State of a link

    func linkChanged(_ id: String, to newState: LinkState) {
        work.async {
            let changed = self.change { state -> Bool in
                guard let link = state.links[id], link.server.status == .active, link.state != newState else { return false }
                // Nobody answers any more where another server did: that says nothing new.
                guard link.state != .identityChanged || newState != .unreachable else { return false }
                state.links[id]?.state = newState
                return true
            }
            guard changed else { return }
            if newState == .identityChanged, let server = self.link(id)?.server {
                Logger.warning("Another server answers at the address of \(server.name) (\(server.address)): nothing is sent to it. "
                    + "The link comes back with the server that was linked; if its identity did change, make a new link and undo this one")
                self.record(.federationSuspendedLink, server)
            }
            self.broadcastLinksChanged()
            guard newState != .connected else { return }
            // A cut of a few seconds is nobody's business.
            self.work.asyncAfter(deadline: .now() + FederationTiming.current.grace) {
                guard self.read({ $0.links[id]?.state }) != .connected else { return }
                self.setAvailable(false, id)
            }
        }
    }

    /// The other server says that it undid the link: nothing remains of it here.
    func peerUnlinked(_ id: String) {
        work.async {
            guard let link = self.link(id) else { return }
            self.perform("remove a link") { try self.store.remove(id) }
            self.forget(link.server) { $0.links[id] = nil }
            Logger.info("Linked server \(link.server.name) (\(link.server.address)) undid the link")
            self.record(.federationUnlinkedServer, link.server)
        }
    }

    /// Undoes a link from here. Its number and its secret stay a while, to tell the other server why
    /// it is not let in any more.
    /// - Returns: `nil` when there is no such link. Call in `work`.
    func unlink(_ id: String) -> LinkedServer? {
        guard let link = link(id) else { return nil }
        perform("undo a link") { try store.setStatus(.unlinked, of: id) }
        forget(link.server) { state in
            var former = Link(server: link.server)
            former.server.status = .unlinked
            state.links[id] = former
        }
        return link.server
    }

    private func forget(_ server: LinkedServer, _ body: (inout State) -> Void) {
        let before = branch(server.id)
        // Its sessions and its downloads as they are at the moment it goes: one may have opened meanwhile,
        // and none can from then on.
        guard let link = change({ state -> Link? in
            defer { body(&state) }
            return state.links[server.id]
        }) else { return }
        link.outgoing?.stop(saying: true)
        link.incoming?.sayGoodbye()
        link.folders.stopDownloads()
        announce(from: before, to: nil)
        chatsClosed(of: link)
        announceSharedWith()
        announceFolderReaders()
        broadcastLinksChanged()
        // What it held back can come, now that it is gone.
        read { state in state.links.filter { $0.value.lacksThreads }.map(\.key) }.forEach(connect)
    }

    // MARK: - Helpers

    func perform(_ action: String, _ body: () throws -> Void) {
        do { try body() } catch { Logger.error("Cannot \(action): \(error)") }
    }

    func record(_ event: WiredServerEvent, _ server: LinkedServer) {
        App?.serverController?.recordEvent(event, nick: nil, login: nil, ip: "", parameters: [server.name, server.address.description])
    }

    func broadcastLinksChanged() {
        for client in App?.clientsController?.connectedClientsSnapshot() ?? []
        where client.state == .LOGGED_IN && client.user?.hasPrivilege(name: "wired.account.settings.set_settings") == true
            && Self.isRecent(client) {
            _ = client.send(P7Message(withName: "wired.federation.links_changed", spec: spec))
        }
    }

    /// Whether a client knows what this version of the protocol says of other servers.
    static func isRecent(_ client: Client) -> Bool {
        LinkConnection.isRecent(client.socket) && client.socket.peerKnows(fieldNamed: "wired.federation.author")
    }

    static func error(_ name: String, spec: P7Spec) -> P7Message {
        let message = P7Message(withName: "wired.error", spec: spec)
        if let error = spec.errorsByName[name] {
            message.addParameter(field: "wired.error", value: UInt32(error.id))
            message.addParameter(field: "wired.error.string", value: name)
        }
        return message
    }
}

/// Counts the wrong passwords given with the names kept for servers, by address. It is apart from the
/// count of the users: a server that insists must not keep the users of the same address away.
final class LinkAttempts {
    static let limit = 10
    static let duration: TimeInterval = 60
    private static let capacity = 1024

    private let lock = NSLock()
    private var failures: [String: (count: Int, since: Date)] = [:]

    func noteFailure(from address: String, now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        if failures.count >= Self.capacity { failures = failures.filter { now.timeIntervalSince($0.value.since) < Self.duration } }
        if let known = failures[address], now.timeIntervalSince(known.since) < Self.duration {
            failures[address] = (known.count + 1, known.since)
        } else if failures.count < Self.capacity {
            failures[address] = (1, now)
        }
    }

    func isHeldBack(_ address: String, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let known = failures[address], now.timeIntervalSince(known.since) < Self.duration else { return false }
        return known.count >= Self.limit
    }
}
