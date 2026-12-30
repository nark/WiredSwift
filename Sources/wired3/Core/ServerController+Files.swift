//
//  ServerController+Files.swift
//  wired3
//
//  Handles wired.transfer.* messages: file downloads, file uploads
//  and directory uploads. File browsing (wired.file.*) is handled
//  by FilesController and routed via handleMessage.
//

import Foundation
import WiredSwift

extension ServerController {

    // MARK: - Downloads

    func receiveDownloadFile(_ client: Client, _ message: P7Message) {
        guard let user = client.user else {
            App.serverController.replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
            return
        }

        if !user.hasPrivilege(name: "wired.account.transfer.download_files") {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        guard let path = message.string(forField: "wired.file.path") else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        if !File.isValid(path: path) {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let normalizedPath = NSString(string: path).standardizingPath

        if let privilege = App.filesController.dropBoxPrivileges(forVirtualPath: normalizedPath) {
            if !App.filesController.managedAccess(forVirtualPath: normalizedPath, user: user, privilege: privilege).readable {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        }

        guard let dataOffset = message.uint64(forField: "wired.transfer.data_offset"),
              let rsrcOffset = message.uint64(forField: "wired.transfer.rsrc_offset") else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        if let transfer = App.transfersController.download(path: normalizedPath,
                                                           dataOffset: dataOffset,
                                                           rsrcOffset: rsrcOffset,
                                                           client: client, message: message) {
            client.setTransfer(transfer)

            let isComplete = App.transfersController.run(transfer: transfer, client: client, message: message) {
                self.broadcastUserStatusForRelatedSessions(of: client)
                if transfer.hasStarted {
                    self.recordEvent(.transferStartedFileDownload, client: client, parameters: [normalizedPath])
                }
            }
            self.noteTransfer(transfer, client: client, isDownload: true, completed: isComplete)
            if isComplete {
                self.recordEvent(
                    .transferCompletedFileDownload,
                    client: client,
                    parameters: [normalizedPath, String(transfer.actualTransferred ?? 0)]
                )
                client.state = .DISCONNECTED
            } else {
                if transfer.hasStarted {
                    self.recordEvent(
                        .transferStoppedFileDownload,
                        client: client,
                        parameters: [normalizedPath, String(transfer.actualTransferred ?? 0)]
                    )
                } else if let error = transfer.refusal {
                    client.setTransfer(nil)
                    App.serverController.replyError(client: client, error: error, message: message)
                    client.flush(timeout: 2)
                }
                // The client is still waiting for the rest of the file: only closing tells it.
                client.mustClose = true
            }

            client.setTransfer(nil)
            if client.state == .LOGGED_IN {
                self.broadcastUserStatusForRelatedSessions(of: client)
            }
        } else {
            App.serverController.replyError(client: client, error: "wired.error.internal_error", message: message)
        }
    }

    // MARK: - Uploads

    func receiveUploadFile(_ client: Client, _ message: P7Message) {
        guard let user = client.user else {
            App.serverController.replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
            return
        }

        guard let path = message.string(forField: "wired.file.path") else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        if !File.isValid(path: path) {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let normalizedPath = App.filesController.normalizeVirtualPath(path)
        let realPath = App.filesController.resolvedVirtualPathByResolvingParent(for: normalizedPath).resolvedRealPath
        let parentPath = realPath.stringByDeletingLastPathComponent

        if let privilege = App.filesController.dropBoxPrivileges(forVirtualPath: normalizedPath) {
            if !App.filesController.managedAccess(forVirtualPath: normalizedPath, user: user, privilege: privilege).writable {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        }

        guard App.filesController.syncModeAllowsUpload(forVirtualPath: normalizedPath, user: user) else {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        if let type = File.FileType.type(path: parentPath) {
            switch type {
            case .uploads, .dropbox, .sync:
                if !user.hasPrivilege(name: "wired.account.transfer.upload_files") {
                    App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                    return
                }
            default:
                if !user.hasPrivilege(name: "wired.account.transfer.upload_anywhere") {
                    App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                    return
                }
            }
        } else {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let dataSize = message.uint64(forField: "wired.transfer.data_size") ?? UInt64(0)
        let rsrcSize = message.uint64(forField: "wired.transfer.rsrc_size") ?? UInt64(0)
        let executable = message.bool(forField: "wired.file.executable") ?? false

        // Keeps every later sum and file offset within range.
        guard dataSize <= UInt64(Int64.max), rsrcSize <= UInt64(Int64.max) else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        if !App.filesController.validateSyncQuotaForUpload(path: normalizedPath, incomingDataSize: dataSize) {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        if let transfer = App.transfersController.upload(path: normalizedPath,
                                                         dataSize: dataSize,
                                                         rsrcSize: rsrcSize,
                                                         executable: executable,
                                                         client: client, message: message) {
            client.setTransfer(transfer)

            // Fails when the client already left: the transfer then ends by itself.
            try? client.socket.set(interactive: false)

            let isComplete = App.transfersController.run(transfer: transfer, client: client, message: message) {
                self.broadcastUserStatusForRelatedSessions(of: client)
                if transfer.hasStarted {
                    self.recordEvent(.transferStartedFileUpload, client: client, parameters: [normalizedPath])
                }
            }
            self.noteTransfer(transfer, client: client, isDownload: false, completed: isComplete)
            if !isComplete {
                if transfer.hasStarted {
                    self.recordEvent(
                        .transferStoppedFileUpload,
                        client: client,
                        parameters: [normalizedPath, String(transfer.actualTransferred ?? 0)]
                    )
                }
                client.setTransfer(nil)
                App.serverController.replyError(client: client, error: transfer.refusal ?? "wired.error.internal_error", message: message)
                client.flush(timeout: 2)
                // What the client is still sending is the file, not messages. Closing while it
                // sends would discard the error before it reads it.
                client.socket.discardIncoming(for: 5)
                client.mustClose = true
            } else {
                self.recordEvent(
                    .transferCompletedFileUpload,
                    client: client,
                    parameters: [normalizedPath, String(transfer.actualTransferred ?? 0)]
                )
            }

            client.setTransfer(nil)
            if client.state == .LOGGED_IN {
                self.broadcastUserStatusForRelatedSessions(of: client)
            }
        }
        // A refused upload has already been answered with its reason: a second error here
        // would be read by the client as the answer to its next request.
    }

    /// The totals of the account, as the list of accounts gives them.
    func noteTransfer(_ transfer: Transfer, client: Client, isDownload: Bool, completed: Bool) {
        guard let username = client.user?.username else { return }
        App.usersController.noteTransfer(username: username, isDownload: isDownload,
                                         bytes: transfer.actualTransferred ?? 0, completed: completed)
    }

    func receiveUploadDirectory(_ client: Client, _ message: P7Message) {
        guard let user = client.user else {
            App.serverController.replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
            return
        }

        if !user.hasPrivilege(name: "wired.account.transfer.upload_directories") {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        guard let path = message.string(forField: "wired.file.path") else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        if !File.isValid(path: path) {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        let normalizedPath = App.filesController.normalizeVirtualPath(path)
        let realPath = App.filesController.resolvedVirtualPathByResolvingParent(for: normalizedPath).resolvedRealPath

        if let privilege = App.filesController.dropBoxPrivileges(forVirtualPath: normalizedPath) {
            if !App.filesController.managedAccess(forVirtualPath: normalizedPath, user: user, privilege: privilege).writable {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                return
            }
        }

        guard App.filesController.syncModeAllowsUpload(forVirtualPath: normalizedPath, user: user) else {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        let parentPath = realPath.stringByDeletingLastPathComponent

        guard let parentType = File.FileType.type(path: parentPath) else {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        if parentType == .directory && !user.hasPrivilege(name: "wired.account.transfer.upload_anywhere") {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        do {
            try FileManager.default.createDirectory(atPath: realPath,
                                                    withIntermediateDirectories: true,
                                                    attributes: [FileAttributeKey.posixPermissions: 0o755])
        } catch {
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            return
        }

        if parentType == .sync {
            // Keep sync children as regular directories; nested sync/dropbox/uploads are disallowed.
        } else if parentType != .directory {
            _ = File.FileType.set(type: parentType, path: realPath)
        }

        App.indexController.addIndex(forPath: realPath)
        App.federationController?.folderCreated(normalizedPath)
        App.filesController.notifyDirectoryChanged(path: normalizedPath.stringByDeletingLastPathComponent)
        App.serverController.replyOK(client: client, message: message)
        self.recordEvent(.transferCompletedDirectoryUpload, client: client, parameters: [normalizedPath])
    }
}
