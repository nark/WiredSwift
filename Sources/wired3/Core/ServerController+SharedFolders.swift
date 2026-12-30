import Foundation
import WiredSwift

/// Folders shared between linked servers: choosing them, and downloading from the others.
extension ServerController {
    // MARK: - Shares

    /// The folder of a message, when it can be shared: one of this server, and not all of its files.
    private func folderToShare(_ client: Client, _ message: P7Message, _ federation: FederationController) -> (path: String, readers: FolderReaders?)? {
        guard let path = message.string(forField: "wired.file.path"), !path.isEmpty else {
            self.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return nil
        }
        guard File.isValid(path: path) else {
            self.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return nil
        }
        let normalizedPath = App.filesController.normalizeVirtualPath(path)
        guard normalizedPath != "/", !federation.isRemote(normalizedPath) else {
            self.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return nil
        }
        guard let stored = App.filesController.storedVirtualPath(of: normalizedPath) else {
            // Its disk may be away: the shares can still be seen, and closed.
            guard !federation.folderShares(of: normalizedPath).isEmpty else {
                self.replyError(client: client, error: "wired.error.file_not_found", message: message)
                return nil
            }
            return (normalizedPath, nil)
        }
        guard let readers = App.filesController.readers(ofFolder: stored)?.readers else {
            self.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return nil
        }
        return (stored, readers)
    }

    func receiveGetFolderShares(_ client: Client, _ message: P7Message, _ federation: FederationController) {
        guard let (path, _) = folderToShare(client, message, federation) else { return }
        let reply = P7Message(withName: "wired.federation.folder_shares", spec: self.spec)
        reply.addParameter(field: "wired.file.path", value: path)
        // Written as clients read the other identifiers.
        reply.addParameter(field: "wired.federation.links", value: federation.folderShares(of: path).map { $0.uppercased() })
        self.reply(client: client, reply: reply, message: message)
    }

    func receiveSetFolderShares(_ client: Client, _ message: P7Message, _ federation: FederationController) {
        guard let (path, readers) = folderToShare(client, message, federation) else { return }
        let links = (message.stringList(forField: "wired.federation.links") ?? []).filter { !$0.isEmpty }.map { LinkLimits.uuid($0) }
        federation.work.async {
            guard links.allSatisfy({ $0.flatMap(federation.link) != nil }) else {
                self.replyError(client: client, error: "wired.error.link_not_found", message: message)
                return
            }
            // People put files in a drop box without seeing them: another server must not show them.
            guard links.isEmpty || (readers != nil && readers != .dropBox) else {
                self.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
            do {
                let (opened, closed) = try federation.setFolderShares(of: path, isRestricted: readers == .restricted, with: Set(links.compactMap { $0 }))
                self.replyOK(client: client, message: message)
                federation.announceFolderReaders()
                for (servers, event) in [(opened, WiredServerEvent.federationOpenedShare), (closed, .federationClosedShare)] {
                    for server in servers {
                        self.recordEvent(event, client: client, parameters: [path, server.name, server.address.description])
                    }
                }
            } catch {
                Logger.error("Cannot change the shares of a folder: \(error)")
                self.replyError(client: client, error: "wired.error.internal_error", message: message)
            }
        }
    }

    /// Completes `wired.federation.link_list`.
    func addFolders(of link: FederationController.Link, to reply: P7Message, _ federation: FederationController) {
        reply.addParameter(field: "wired.federation.shared_folders", value: link.folders.shares.map(\.path).sorted())
        reply.addParameter(field: "wired.federation.offered_folders", value: link.folders.offered.entries.map(\.name))
        reply.addParameter(field: "wired.federation.offered_folder_count", value: UInt32(clamping: link.server.offeredFolders))
        reply.addParameter(field: "wired.federation.branch", value: link.server.branch.name)
        let downloads = try? federation.store.downloads(by: link.server.id)
        reply.addParameter(field: "wired.federation.downloads", value: downloads?.files ?? 0)
        reply.addParameter(field: "wired.federation.downloaded", value: downloads?.bytes ?? 0)
    }

    // MARK: - Downloads from a linked server

    /// Sends a file of another server to a client, as `receiveDownloadFile` does for one of this server. It is
    /// counted for the account, and writes no event.
    func relayDownload(_ path: String, _ client: Client, _ message: P7Message, _ relay: (UInt64) -> Relay) {
        guard let dataOffset = message.uint64(forField: "wired.transfer.data_offset"),
              let rsrcOffset = message.uint64(forField: "wired.transfer.rsrc_offset") else {
            self.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }
        guard rsrcOffset == 0, dataOffset <= UInt64(Int64.max) else {
            self.replyError(client: client, error: "wired.error.internal_error", message: message)
            return
        }
        let transfers: TransfersController = App.transfersController
        let transfer = Transfer(path: path, client: client, message: message, type: .download)
        transfer.dataOffset = dataOffset
        transfer.rsrcOffset = 0
        transfer.describe(dataSize: 0, rsrcSize: 0, from: dataOffset)
        var told = (position: 0, date: Date.distantPast)
        // A message to the client in the middle of the file would be taken for a part of it.
        func isThere() -> Bool { transfer.hasStarted ? client.socket.peerActivity() != .hasLeft : transfers.isWaiting(client, message) }
        transfer.source = RelayedFileSource(relay(dataOffset), Relay.Listener(isThere: isThere, isWaiting: { position in
            guard position != told.position || Date().timeIntervalSince(told.date) >= TransfersController.positionInterval else { return }
            told = (position, Date())
            transfer.queuePosition = position
            _ = TransfersController.tell(position, of: transfer, to: client, message)
        }))
        client.setTransfer(transfer)

        let isComplete = transfers.run(transfer: transfer, client: client, message: message) {
            self.broadcastUserStatusForRelatedSessions(of: client)
        }
        noteTransfer(transfer, client: client, isDownload: true, completed: isComplete)
        client.setTransfer(nil)
        if isComplete {
            client.state = .DISCONNECTED
        } else if !transfer.hasStarted, let error = transfer.refusal {
            App.federationController?.refuse(error, to: client, message)
        } else {
            // The client is still waiting for the rest of the file: only closing tells it.
            client.mustClose = true
        }
        if client.state == .LOGGED_IN { self.broadcastUserStatusForRelatedSessions(of: client) }
    }
}

extension FederationController {
    /// Whether a path is that of something of another server.
    func isRemote(_ path: String) -> Bool {
        guard let first = DiskPath.names(path).first?.lowercased() else { return false }
        return App?.filesController?.hasTopLevelItem(named: first) != true && branches.contains { $0.hasFolders && $0.root.lowercased() == first }
    }

    fileprivate func refuse(_ error: String, to client: Client, _ request: P7Message) {
        if error == RemoteFileError.away.name { replyAway(to: client, request) } else { replyError(error, to: client, request) }
    }
}
