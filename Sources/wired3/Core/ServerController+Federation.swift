import Foundation
import WiredSwift

/// The messages an administrator manages the linked servers with.
extension ServerController {
    func receiveFederationMessage(client: Client, message: P7Message) {
        guard let user = client.user, let federation = App.federationController else {
            self.replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
            return
        }
        guard user.hasPrivilege(name: "wired.account.settings.set_settings") else {
            self.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        switch message.name {
        case "wired.federation.create_invitation": receiveCreateInvitation(client, message, federation)
        case "wired.federation.list_invitations": receiveListInvitations(client, message, federation)
        case "wired.federation.cancel_invitation": receiveCancelInvitation(client, message, federation)
        case "wired.federation.accept_invitation": receiveAcceptInvitation(client, message, federation)
        case "wired.federation.list_links": receiveListLinks(client, message, federation)
        case "wired.federation.unlink": receiveUnlink(client, message, federation)
        case "wired.federation.show_link": receiveShowLink(client, message, federation)
        case "wired.federation.get_shares": receiveGetShares(client, message, federation)
        case "wired.federation.set_shares": receiveSetShares(client, message, federation)
        // The others are for servers, on sessions of their own.
        default: self.replyError(client: client, error: "wired.error.unrecognized_message", message: message)
        }
    }

    // MARK: - Invitations

    private func receiveCreateInvitation(_ client: Client, _ message: P7Message, _ federation: FederationController) {
        guard let address = message.string(forField: "wired.federation.address").flatMap({ ServerAddress($0) }) else {
            self.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }
        do {
            guard let (invitation, expires) = try federation.createInvitation(address: address, name: self.serverName) else {
                Logger.error("Cannot invite a server without a post-quantum identity key")
                self.replyError(client: client, error: "wired.error.internal_error", message: message)
                return
            }
            let reply = P7Message(withName: "wired.federation.invitation", spec: self.spec)
            reply.addParameter(field: "wired.federation.invitation", value: invitation.number.uuidString.lowercased())
            reply.addParameter(field: "wired.federation.code", value: invitation.code)
            reply.addParameter(field: "wired.federation.url", value: invitation.url)
            reply.addParameter(field: "wired.federation.address", value: address.description)
            reply.addParameter(field: "wired.federation.expires", value: expires)
            self.reply(client: client, reply: reply, message: message)
            self.recordEvent(.federationCreatedInvitation, client: client)
        } catch {
            replyFailure(client, message, error)
        }
    }

    private func receiveListInvitations(_ client: Client, _ message: P7Message, _ federation: FederationController) {
        do {
            for invitation in try federation.store.pendingInvitations() {
                let reply = P7Message(withName: "wired.federation.invitation_list", spec: self.spec)
                reply.addParameter(field: "wired.federation.invitation", value: invitation.id)
                reply.addParameter(field: "wired.federation.address", value: invitation.address.description)
                reply.addParameter(field: "wired.federation.created", value: invitation.createdAt)
                reply.addParameter(field: "wired.federation.expires", value: invitation.expiresAt)
                self.reply(client: client, reply: reply, message: message)
            }
            self.reply(client: client, reply: P7Message(withName: "wired.federation.invitation_list.done", spec: self.spec), message: message)
        } catch {
            replyFailure(client, message, error)
        }
    }

    private func receiveCancelInvitation(_ client: Client, _ message: P7Message, _ federation: FederationController) {
        guard let number = LinkLimits.uuid(message.uuid(forField: "wired.federation.invitation")) else {
            self.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }
        do {
            guard try federation.store.cancelInvitation(number) else {
                let reason = try federation.store.invitation(number).flatMap(FederationController.reasonToRefuse) ?? "invitation_invalid"
                self.replyError(client: client, error: "wired.error." + reason, message: message)
                return
            }
            self.replyOK(client: client, message: message)
            self.recordEvent(.federationCancelledInvitation, client: client)
        } catch {
            replyFailure(client, message, error)
        }
    }

    private func receiveAcceptInvitation(_ client: Client, _ message: P7Message, _ federation: FederationController) {
        guard let address = message.string(forField: "wired.federation.address").flatMap({ ServerAddress($0) }) else {
            self.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }
        guard let invitation = message.string(forField: "wired.federation.code").flatMap({ ServerInvitation($0) }) else {
            self.replyError(client: client, error: "wired.error.invitation_invalid", message: message)
            return
        }
        // The client goes on using the server while the other one is called.
        federation.acceptance.async {
            if let error = federation.accept(invitation, address: address) {
                self.replyError(client: client, error: error, message: message)
            } else {
                self.replyOK(client: client, message: message)
            }
        }
    }

    // MARK: - Links

    private func receiveListLinks(_ client: Client, _ message: P7Message, _ federation: FederationController) {
        for link in federation.currentLinks {
            let server = link.server
            let reply = P7Message(withName: "wired.federation.link_list", spec: self.spec)
            reply.addParameter(field: "wired.federation.link", value: server.id)
            reply.addParameter(field: "wired.federation.name", value: server.name)
            reply.addParameter(field: "wired.federation.address", value: server.address.description)
            reply.addParameter(field: "wired.federation.fingerprint", value: server.fingerprints.identity)
            reply.addParameter(field: "wired.federation.fingerprint_pq", value: server.fingerprints.postQuantum)
            reply.addParameter(field: "wired.federation.state", value: link.state.rawValue)
            reply.addParameter(field: "wired.federation.shown", value: server.shown)
            reply.addParameter(field: "wired.federation.offered", value: UInt32(clamping: server.offered))
            reply.addParameter(field: "wired.federation.created", value: server.createdAt)
            reply.addParameter(field: "wired.federation.shared_boards", value: link.shares.keys.sorted())
            reply.addParameter(field: "wired.federation.offered_boards", value: link.boards.topLevel)
            addFolders(of: link, to: reply, federation)
            addChats(of: link, to: reply, federation)
            self.reply(client: client, reply: reply, message: message)
        }
        self.reply(client: client, reply: P7Message(withName: "wired.federation.link_list.done", spec: self.spec), message: message)
    }

    private func receiveUnlink(_ client: Client, _ message: P7Message, _ federation: FederationController) {
        guard let id = LinkLimits.uuid(message.uuid(forField: "wired.federation.link")) else {
            self.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }
        federation.work.async {
            guard let server = federation.unlink(id) else {
                self.replyError(client: client, error: "wired.error.link_not_found", message: message)
                return
            }
            self.replyOK(client: client, message: message)
            self.recordEvent(.federationUnlinkedServer, client: client, parameters: [server.name, server.address.description])
        }
    }

    private func receiveShowLink(_ client: Client, _ message: P7Message, _ federation: FederationController) {
        guard let id = LinkLimits.uuid(message.uuid(forField: "wired.federation.link")) else {
            self.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }
        federation.work.async {
            do {
                if try federation.show(id, message.bool(forField: "wired.federation.shown") ?? true) {
                    self.replyOK(client: client, message: message)
                } else {
                    self.replyError(client: client, error: "wired.error.link_not_found", message: message)
                }
            } catch {
                self.replyFailure(client, message, error)
            }
        }
    }

    // MARK: - Shares

    /// The board of a message, when it is one of this server: those of another one are not shared again.
    private func boardToShare(_ client: Client, _ message: P7Message, _ federation: FederationController) -> String? {
        guard let path = message.string(forField: "wired.board.board"), !path.isEmpty else {
            self.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return nil
        }
        guard App.boardsController.getBoardInfo(path: path) != nil else {
            let isRemote = federation.branches.contains { $0.relativePath(of: path) != nil }
            self.replyError(client: client, error: isRemote ? "wired.error.permission_denied" : "wired.error.board_not_found", message: message)
            return nil
        }
        return path
    }

    private func receiveGetShares(_ client: Client, _ message: P7Message, _ federation: FederationController) {
        guard message.string(forField: "wired.file.path") == nil else { return receiveGetFolderShares(client, message, federation) }
        guard message.uint32(forField: "wired.chat.id") == nil else { return receiveGetChatShares(client, message, federation) }
        guard let path = boardToShare(client, message, federation) else { return }
        let reply = P7Message(withName: "wired.federation.board_shares", spec: self.spec)
        reply.addParameter(field: "wired.board.board", value: path)
        // Written as clients read the other identifiers.
        reply.addParameter(field: "wired.federation.links", value: federation.shares(of: path).map { $0.uppercased() })
        reply.addParameter(field: "wired.federation.writable", value: federation.isShareWritable(path))
        self.reply(client: client, reply: reply, message: message)
    }

    private func receiveSetShares(_ client: Client, _ message: P7Message, _ federation: FederationController) {
        guard message.string(forField: "wired.file.path") == nil else { return receiveSetFolderShares(client, message, federation) }
        guard message.uint32(forField: "wired.chat.id") == nil else { return receiveSetChatShares(client, message, federation) }
        guard let path = boardToShare(client, message, federation) else { return }
        // Absent and empty are the same thing on the wire: shared with nobody.
        let links = (message.stringList(forField: "wired.federation.links") ?? []).filter { !$0.isEmpty }.map { LinkLimits.uuid($0) }
        let writable = message.bool(forField: "wired.federation.writable")
        federation.work.async {
            guard links.allSatisfy({ $0.flatMap(federation.link) != nil }) else {
                self.replyError(client: client, error: "wired.error.link_not_found", message: message)
                return
            }
            // Deleted meanwhile: another one could take its path, and its shares.
            guard App.boardsController.getBoardInfo(path: path) != nil else {
                self.replyError(client: client, error: "wired.error.board_not_found", message: message)
                return
            }
            do {
                let (opened, closed) = try federation.setShares(of: path, with: Set(links.compactMap { $0 }), writable: writable)
                self.replyOK(client: client, message: message)
                for (servers, event) in [(opened, WiredServerEvent.federationOpenedShare), (closed, .federationClosedShare)] {
                    for server in servers {
                        self.recordEvent(event, client: client, parameters: [path, server.name, server.address.description])
                    }
                }
            } catch {
                self.replyFailure(client, message, error)
            }
        }
    }

    /// A board that stops being readable by all stops being shared: `change` comes once it has. Any other
    /// change of permissions touches no share.
    func closeSharesIfNeeded(of path: String, everyoneRead: Bool, client: Client, message: P7Message, then change: @escaping () -> Void) {
        guard let federation = App.federationController, !federation.currentLinks.isEmpty else { return change() }
        // In turn with the changes of the shares.
        federation.work.async {
            do {
                let isClosing = !everyoneRead && App.boardsController.getBoardInfo(path: path)?.everyoneRead == true
                for server in isClosing ? try federation.closeShares(of: path) : [] {
                    self.recordEvent(.federationClosedShare, client: client, parameters: [path, server.name, server.address.description])
                }
                change()
            } catch {
                self.replyFailure(client, message, error)
                federation.announceSharedWith()
            }
        }
    }

    /// Deletes a board, or gives it another path, once nothing is shared under the one it has.
    func changePath(of path: String, to newPath: String?, client: Client, message: P7Message, _ change: @escaping () -> Bool) {
        guard let federation = App.federationController, !federation.currentLinks.isEmpty else {
            _ = change()
            return
        }
        federation.work.async {
            do {
                try federation.moveShares(of: path, to: newPath, around: change)
            } catch {
                self.replyFailure(client, message, error)
            }
        }
    }

    private func replyFailure(_ client: Client, _ message: P7Message, _ error: Error) {
        Logger.error("Cannot answer \(message.name ?? ""): \(error)")
        self.replyError(client: client, error: "wired.error.internal_error", message: message)
    }
}
