import Foundation
import Crypto
import WiredSwift

/// Gives P7 the password of whoever opens a session. The names kept for servers are looked for among
/// the links and the invitations, and never among the accounts.
final class SessionCredentials: SocketPasswordDelegate {
    private let users: SocketPasswordDelegate
    private let federation: FederationController?
    private let address: String

    init(users: SocketPasswordDelegate, federation: FederationController?, address: String) {
        self.users = users
        self.federation = federation
        self.address = address
    }

    func passwordForUsername(username: String) -> String? {
        guard ReservedIdentifier.isReserved(username) else { return users.passwordForUsername(username: username) }
        return federation?.passwordVerifier(for: username, from: address)
    }

    func passwordSaltForUsername(username: String) -> String? {
        ReservedIdentifier.isReserved(username) ? nil : users.passwordSaltForUsername(username: username)
    }

    func isLegacyUser(username: String) -> Bool {
        ReservedIdentifier.isReserved(username) ? false : users.isLegacyUser(username: username)
    }
}

/// Making links, and the sessions that other servers open.
extension FederationController {
    static let invitationLifetime: TimeInterval = 86400

    /// What P7 compares with what the other server presents: the SHA-256 of the password.
    func passwordVerifier(for name: String, from address: String) -> String? {
        guard !attempts.isHeldBack(address), read({ $0.isRunning }), let identifier = ReservedIdentifier(name) else { return nil }
        switch identifier {
        case .peer(let id):
            return read { $0.links[id]?.server.password.sha256() }
        case .link(let id):
            // One that is over is let in too: whoever holds its token deserves to be told why.
            return read { $0.expectedCallbacks[id] } ?? (try? store.invitation(id))?.verifier
        }
    }

    // MARK: - Sessions opened by other servers

    /// Serves a session opened with a name kept for servers, until it ends.
    func serve(_ socket: P7Socket) {
        guard let identifier = ReservedIdentifier(socket.username), socket.encryptionEnabled, socket.usesPostQuantumKeyExchange,
              LinkConnection.isRecent(socket) else { return }
        socket.incomingMessageLimit = LinkLimits.message
        let key = ObjectIdentifier(socket)
        guard change({ state -> Bool in
            guard state.isRunning else { return false }
            state.visitors[key] = socket
            return true
        }) else { return }
        defer { change { $0.visitors[key] = nil } }

        guard let message = try? socket.readMessage(timeout: FederationTiming.current.reply, enforceDeadline: true) else { return }
        switch (identifier, message.name) {
        case (.link(let number), "wired.federation.link"):
            let reply = makeLink(message, invitation: number, socket: socket)
            if let transaction = message.uint32(forField: "wired.transaction") { reply.addParameter(field: "wired.transaction", value: transaction) }
            _ = socket.write(reply)
            // It closes once it has read the answer.
            _ = try? socket.readMessage(timeout: FederationTiming.current.reply, enforceDeadline: true)
        case (.peer(let id), "wired.federation.hello"):
            welcome(message, link: id, socket: socket)
        case (.peer(let id), "wired.federation.download_file"):
            serveDownload(message, link: id, socket: socket)
        default:
            _ = socket.write(Self.error("wired.error.message_out_of_sequence", spec: socket.spec))
        }
    }

    /// Checks that whoever opened a session with the number of a link is the server that was linked, and tells it
    /// why when it is not let in.
    /// - Returns: `nil` when the session is over.
    func recognized(_ message: P7Message, _ purpose: LinkStatement.Purpose, link id: String, details: [String], socket: P7Socket) -> LinkedServer? {
        guard let server = read({ $0.links[id]?.server }) else { return nil }
        guard server.status != .unlinked else {
            _ = socket.write(P7Message(withName: "wired.federation.unlink", spec: socket.spec))
            _ = try? socket.readMessage(timeout: FederationTiming.current.reply, enforceDeadline: true)
            return nil
        }
        guard let own = identity?.fingerprints, let proof = message.linkProof, let shown = proof.fingerprints,
              let statement = LinkStatement(purpose, from: shown, to: own, session: socket, details: details), proof.proves(statement) else {
            _ = socket.write(Self.error("wired.error.permission_denied", spec: socket.spec))
            return nil
        }
        // It has the secret of the link and an identity of its own, but not the one we know. The link is
        // left as it is: whoever stole the secret must not be able to cut it.
        guard shown == server.fingerprints else {
            Logger.warning("A server that has the secret of the link with \(server.name), but another identity, was not let in")
            _ = socket.write(Self.error("wired.error.link_identity_mismatch", spec: socket.spec))
            return nil
        }
        return server
    }

    /// A linked server comes back.
    private func welcome(_ message: P7Message, link id: String, socket: P7Socket) {
        guard let server = recognized(message, .hello, link: id, details: [id], socket: socket) else { return }
        let session = IncomingLink(server: server, socket: socket, controller: self)
        let okay = P7Message(withName: "wired.okay", spec: socket.spec)
        if let transaction = message.uint32(forField: "wired.transaction") { okay.addParameter(field: "wired.transaction", value: transaction) }
        guard socket.write(okay) else { return }
        // One session per link: the other server has forgotten the former.
        guard let former = change({ state -> Link? in
            guard state.isRunning, let link = state.links[id], link.server.status == .active else { return nil }
            state.links[id]?.incoming = session
            return link
        }) else { return }
        former.incoming?.close()
        // It is there: this server need not wait to go and see it.
        if former.state != .connected { former.outgoing?.retryNow() }
        session.announce(.all)
        session.serve()
        change { state in
            if state.links[id]?.incoming === session { state.links[id]?.incoming = nil }
        }
        visitorsAreAway(of: session)
    }

    // MARK: - The server that invites

    /// - Returns: The invitation, whose code is not kept.
    func createInvitation(address: ServerAddress, name: String) throws -> (invitation: ServerInvitation, expires: Date)? {
        guard let fingerprints = identity?.fingerprints else { return nil }
        let token = Data(SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) })
        guard let invitation = ServerInvitation(number: UUID(), token: token, address: address, fingerprints: fingerprints, name: LinkLimits.line(name)) else {
            return nil
        }
        let now = Date()
        let stored = StoredInvitation(id: invitation.number.uuidString.lowercased(), verifier: token.linkPassword.sha256(),
                                      tokenDigest: StoredInvitation.digest(of: token), address: address,
                                      createdAt: now, expiresAt: now.addingTimeInterval(Self.invitationLifetime))
        try store.purge()
        try store.add(stored)
        return (invitation, stored.expiresAt)
    }

    /// Answers a server that accepts an invitation of this one.
    private func makeLink(_ message: P7Message, invitation number: String, socket: P7Socket) -> P7Message {
        func refuse(_ name: String) -> P7Message { Self.error("wired.error." + name, spec: socket.spec) }

        guard let invitation = try? store.invitation(number) else { return refuse("invitation_invalid") }
        if let reason = Self.reasonToRefuse(invitation) { return refuse(reason) }
        // Who reads the database can open the session: the token is not in it.
        guard message.data(forField: "wired.federation.token").map(StoredInvitation.digest) == invitation.tokenDigest else {
            return refuse("invitation_invalid")
        }
        guard let own = identity?.fingerprints, LinkLimits.uuid(message.uuid(forField: "wired.federation.invitation")) == number,
              let name = message.string(forField: "wired.federation.name"), let declared = message.string(forField: "wired.federation.address"),
              let address = ServerAddress(declared), let proof = message.linkProof, let shown = proof.fingerprints,
              let statement = LinkStatement(.link, from: shown, to: own, session: socket, details: [number, name, declared]),
              proof.proves(statement), shown != own, let callback = socket.callbackPassword else { return refuse("invitation_invalid") }

        // Whoever has the code could otherwise have this server knock at every door of its network.
        guard change({ state -> Bool in
            state.callbacks[number, default: 0] += 1
            return state.callbacks[number, default: 0] <= LinkLimits.callbacks
        }) else { return refuse("link_callback_failed") }
        // Kept aside while the other server is called: two at once would both find it unused.
        guard change({ $0.invitationsInUse.insert(number).inserted }) else { return refuse("invitation_used") }
        defer { change { $0.invitationsInUse.remove(number) } }

        // The address is what the administrator will see and what this server will connect to from
        // now on: the one that accepts must be the one that answers there, in this very session.
        do {
            try LinkConnection.open(address, as: .link(number), password: callback, expecting: shown, spec: spec).disconnect()
        } catch {
            Logger.warning("Invitation not accepted: \(address) could not be called back (\(error))")
            return refuse("link_callback_failed")
        }
        // It may have been cancelled, or have expired, meanwhile.
        if let reason = (try? store.invitation(number)).flatMap(Self.reasonToRefuse) { return refuse(reason) }

        let secret = Data(SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) })
        let id = UUID().uuidString.lowercased()
        guard record(id: id, secret: secret, name: name, address: address, fingerprints: shown, invitation: number) else { return refuse("internal_error") }

        let done = P7Message(withName: "wired.federation.link_done", spec: socket.spec)
        done.addParameter(field: "wired.federation.link", value: id)
        done.addParameter(field: "wired.federation.secret", value: secret)
        done.addParameter(field: "wired.federation.name", value: ownName)
        return done
    }

    static func reasonToRefuse(_ invitation: StoredInvitation) -> String? {
        switch invitation.status {
        case .used: return "invitation_used"
        case .cancelled: return "invitation_cancelled"
        case .pending: return invitation.expiresAt <= Date() ? "invitation_expired" : nil
        }
    }

    // MARK: - The server that accepts

    /// Accepts an invitation. Takes as long as the other server takes to answer: call in `acceptance`.
    /// - Returns: The name of what went wrong, or `nil` once the link is made.
    func accept(_ invitation: ServerInvitation, address: ServerAddress) -> String? {
        guard let identity, let own = identity.fingerprints else { return "wired.error.internal_error" }
        guard invitation.fingerprints != own else { return "wired.error.invitation_invalid" }
        let number = invitation.number.uuidString.lowercased()

        let socket: P7Socket
        do {
            socket = try LinkConnection.open(invitation.address, as: .link(number), password: invitation.token.linkPassword,
                                             expecting: invitation.fingerprints, spec: spec)
        } catch LinkFailure.identityMismatch {
            return "wired.error.link_identity_mismatch"
        } catch LinkFailure.refused {
            return "wired.error.invitation_invalid"
        } catch LinkFailure.tooOld {
            return "wired.error.link_server_too_old"
        } catch {
            return "wired.error.link_unreachable"
        }
        defer { socket.disconnect() }

        let details = [number, ownName, address.description]
        guard let statement = LinkStatement(.link, from: own, to: invitation.fingerprints, session: socket, details: details),
              let proof = identity.linkProof(for: statement), let callback = socket.callbackPassword else { return "wired.error.internal_error" }
        change { $0.expectedCallbacks[number] = callback.sha256() }
        defer { change { $0.expectedCallbacks[number] = nil } }

        let message = P7Message(withName: "wired.federation.link", spec: socket.spec)
        message.addParameter(field: "wired.federation.invitation", value: number)
        // To the server that was named, and no other: its identity was checked when the session opened.
        message.addParameter(field: "wired.federation.token", value: invitation.token)
        message.addParameter(field: "wired.federation.name", value: details[1])
        message.addParameter(field: "wired.federation.address", value: details[2])
        message.add(proof)
        guard socket.write(message), let reply = try? socket.readMessage(timeout: FederationTiming.current.linking, enforceDeadline: true) else {
            return "wired.error.link_unreachable"
        }
        guard reply.name == "wired.federation.link_done" else { return Self.acceptanceError(reply.errorName) }
        guard let id = LinkLimits.uuid(reply.uuid(forField: "wired.federation.link")),
              let secret = reply.data(forField: "wired.federation.secret"), secret.count == LinkedServer.secretLength else {
            return "wired.error.link_unreachable"
        }
        let name = reply.string(forField: "wired.federation.name") ?? invitation.name
        guard record(id: id, secret: secret, name: name, address: invitation.address, fingerprints: invitation.fingerprints, invitation: nil) else {
            return "wired.error.internal_error"
        }
        return nil
    }

    /// The other server's word is taken for these errors only.
    private static func acceptanceError(_ name: String?) -> String {
        let known = ["invitation_invalid", "invitation_used", "invitation_expired", "invitation_cancelled", "link_callback_failed"].map { "wired.error." + $0 }
        return name.flatMap { known.contains($0) ? $0 : nil } ?? "wired.error.link_unreachable"
    }

    // MARK: - Both

    /// The name this server gives itself.
    var ownName: String {
        let name = LinkLimits.line(App?.serverController?.serverName ?? "")
        return name.isEmpty ? "Wired Server" : name
    }

    /// The name a linked server gives itself, unless it is that of this one or of another: it says whose users write what.
    /// - Parameter fingerprint: That of its identity. Linked again, it is not in its own way.
    func freeServerName(_ name: String, at address: ServerAddress, except fingerprint: String) -> String {
        let taken = Set(([ownName] + currentLinks.filter { $0.server.fingerprints.identity != fingerprint }.map(\.server.name)).map { $0.lowercased() })
        let cleaned = LinkLimits.line(name)
        let name = cleaned.isEmpty ? LinkLimits.line(address.host) : cleaned
        // Whole, for the end to never be cut elsewhere.
        func ended(_ end: String) -> String { LinkLimits.clip(name, LinkLimits.name - end.utf8.count) + end }
        let withAddress = " (" + LinkLimits.clip(address.description, LinkLimits.name / 2) + ")"
        func isFree(_ name: String) -> Bool { !taken.contains(name.lowercased()) }
        if isFree(name) { return name }
        if isFree(ended(withAddress)) { return ended(withAddress) }
        return (2...).lazy.map { ended("\(withAddress) \($0)") }.first(where: isFree) ?? name
    }

    /// Records a link that both servers agreed on, and connects to the other one.
    ///
    /// A server that is linked already, known by its identity, keeps its place: what is shared with it,
    /// and what the administrator did with its branch.
    /// - Parameter invitation: The one it accepted. `nil` on the side that accepts.
    private func record(id: String, secret: Data, name: String, address: ServerAddress, fingerprints: ServerFingerprints, invitation: String?) -> Bool {
        work.sync {
            guard read({ $0.isRunning && $0.links[id] == nil }) else { return false }
            let former = currentLinks.first { $0.server.fingerprints.identity == fingerprints.identity }
            let name = freeServerName(name, at: address, except: fingerprints.identity)
            var server = LinkedServer(id: id, secret: secret, name: name, address: address, fingerprints: fingerprints,
                                      shown: former?.server.isHidden != true, isHidden: former?.server.isHidden ?? false,
                                      offered: former?.server.offered ?? 0, offeredFolders: former?.server.offeredFolders ?? 0,
                                      branch: former?.server.branch ?? LinkedServer.Branch(name: ""))
            if former == nil { server.branch.name = freeBranchName(for: server) }
            // Its place among the links too.
            if let former { server.createdAt = former.server.createdAt }
            do {
                guard try store.add(server, using: invitation) else { return false }
            } catch {
                Logger.error("Cannot record a link: \(error)")
                return false
            }
            let before = former.flatMap { branch($0.server.id) }
            // Its sessions and its downloads as they are at the moment it is replaced.
            let replaced = change { state -> [Link] in
                let replaced = state.links.values.filter { $0.server.fingerprints.identity == fingerprints.identity }
                state.links = state.links.filter { $0.value.server.fingerprints.identity != fingerprints.identity }
                var link = Link(server: server)
                link.shares = former?.shares ?? [:]
                link.writable = former?.writable ?? []
                link.chats = former?.chats ?? [:]
                link.boards = former?.boards ?? RemoteBoards()
                link.folders = former?.folders.kept ?? LinkFolders()
                link.isAvailable = former?.isAvailable ?? false
                state.links[id] = link
                return replaced
            }
            for link in replaced {
                link.outgoing?.stop()
                link.incoming?.close()
                link.folders.stopDownloads()
            }
            announce(from: before, to: branch(id))
            announceSharedWith()
            announceFolderReaders()
            announceChats(of: server.fingerprints.identity)
            Logger.info("Linked with \(server.name) (\(server.address))")
            record(.federationLinkedServer, server)
            broadcastLinksChanged()
            connect(id)
            return true
        }
    }
}

extension Data {
    /// A secret as the password of a session: 64 hexadecimal digits.
    var linkPassword: String { hexadecimal }
}

extension P7Socket {
    /// Password of the session that the server that invites opens back: only it and the one that
    /// accepts can know it, for the time of this session.
    var callbackPassword: String? { exportedKey(label: "wired-federation-callback")?.linkPassword }
}
