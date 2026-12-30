//
//  ServerController+Users.swift
//  wired3
//
import Foundation
import GRDB
import WiredSwift

extension ServerController {
    private enum WiredUserState: UInt32 {
        case loggedIn = 2
        case transferring = 3
    }

    private func activeTransfer(for client: Client) -> Transfer? {
        client.transfer
    }

    func broadcastUserStatusForRelatedSessions(of client: Client) {
        guard let username = client.user?.username else {
            if client.state == .LOGGED_IN {
                sendUserStatus(forClient: client)
            }
            return
        }

        let relatedClients = App.clientsController.connectedClientsSnapshot().filter {
            $0.state == .LOGGED_IN && $0.user?.username == username
        }

        for relatedClient in relatedClients {
            sendUserStatus(forClient: relatedClient)
        }
    }

    /// Whether `user` may know which file somebody else is transferring: those who watch the users.
    /// A path names folders the account may not be allowed to read.
    private func maySeeTransferPaths(_ user: User?) -> Bool {
        user?.hasPrivilege(name: "wired.account.user.get_users") == true
    }

    /// Without the path, the field stays, empty: clients need it to show that a transfer is on.
    private func addTransferStatus(to message: P7Message, for client: Client, showsPath: Bool) {
        if let transfer = activeTransfer(for: client) {
            let snapshot = transfer.statusSnapshot()
            message.addParameter(field: "wired.user.state", value: WiredUserState.transferring.rawValue)
            message.addParameter(field: "wired.transfer.type", value: snapshot.type.rawValue)
            message.addParameter(field: "wired.file.path", value: showsPath ? snapshot.path : "")
            message.addParameter(field: "wired.transfer.data_size", value: snapshot.dataSize)
            message.addParameter(field: "wired.transfer.rsrc_size", value: snapshot.rsrcSize)
            message.addParameter(field: "wired.transfer.transferred", value: snapshot.transferred)
            message.addParameter(field: "wired.transfer.speed", value: snapshot.speed)
            message.addParameter(field: "wired.transfer.queue_position", value: UInt32(max(0, snapshot.queuePosition)))
        } else {
            message.addParameter(field: "wired.user.state", value: WiredUserState.loggedIn.rawValue)
        }
    }

    /// What a user says about itself is kept in memory and repeated to everyone: it is bounded.
    static let nickLengthLimit = 128
    static let statusLengthLimit = 256
    static let iconSizeLimit = 256 * 1024
    static let clientInfoLengthLimit = 128

    static func clipped(_ string: String, to limit: Int) -> String {
        string.count > limit ? String(string.prefix(limit)) : string
    }

    /// Everybody has a nick once logged in: that of the account when it may not choose, or the one asked for,
    /// or else one made here. Never the login, which is not for the others to see.
    /// - Returns: Whether the user has one of their own.
    func settleNick(of client: Client, _ user: User) -> Bool {
        let name = ServerController.clipped(user.fullName ?? "", to: ServerController.nickLengthLimit)
        if !LinkLimits.line(name).isEmpty, user.hasPrivilege(name: "wired.account.user.cannot_set_nick") { client.nick = name }
        guard client.nick == nil else { return true }
        client.nick = client.shownNick
        return false
    }

    func receiveUserSetNick(_ client: Client, _ message: P7Message) {
        let previousNick = client.nick ?? ""
        let asked = ServerController.clipped(message.string(forField: "wired.user.nick") ?? "", to: ServerController.nickLengthLimit)
        let isVisible = !LinkLimits.line(asked).isEmpty
        // Before the login, clients take an error for the answer to it: an empty nick is left out, and one is given then.
        if client.state == .LOGGED_IN, asked != previousNick {
            guard isVisible else {
                return replyError(client: client, error: "wired.error.invalid_message", message: message)
            }
            guard client.user?.hasPrivilege(name: "wired.account.user.cannot_set_nick") != true else {
                return replyError(client: client, error: "wired.error.permission_denied", message: message)
            }
        }
        if isVisible { client.nick = asked }

        let response = P7Message(withName: "wired.okay", spec: self.spec)

        App.serverController.reply(client: client, reply: response, message: message)

        // broadcast if already logged in
        if client.state == .LOGGED_IN, let username = client.user?.username {
            let newNick = client.nick ?? ""
            if previousNick != newNick {
                self.recordEvent(.userChangedNick, client: client, parameters: [previousNick, newNick])
                persistLastNick(newNick, forUsername: username)
            }
            self.sendUserStatus(forClient: client)
        }
    }

    func receiveUserSetPublicKey(_ client: Client, _ message: P7Message) {
        guard client.user != nil else {
            replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
            return
        }
        guard let keyData = message.data(forField: "wired.user.public_key"),
              keyData.count == 32 else {
            replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }
        // Optional: the device's post-quantum key. A malformed one is refused rather than
        // ignored, or its owner would believe it is in use.
        let kemKey = message.data(forField: "wired.user.kem_public_key")
        if let kemKey, !WiredMLKEM768.isValidPublicKey(kemKey) {
            replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }
        let username = client.user?.username ?? ""
        guard OfflineDevices.canReceive(username) else {
            replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }
        let connectedKeys = App.clientsController.messagingClients(withLogin: username).compactMap(\.offlinePublicKey)
        do {
            try App.databaseController.dbQueue.write { db in
                // Devices still connected are in use, whenever they logged in.
                for key in connectedKeys { try OfflineDevices.touch(key, of: username, db) }
                try OfflineDevices.register(keyData, kemKey: kemKey, of: username, db)
                try db.execute(
                    sql: "UPDATE users SET offline_public_key = ?, offline_key_id = 'x25519' WHERE username = ?",
                    arguments: [keyData, username]
                )
            }
        } catch {
            Logger.error("Failed to store public key of '\(username)': \(error)")
            replyError(client: client, error: "wired.error.internal_error", message: message)
            return
        }
        client.offlinePublicKey = keyData
        replyOK(client: client, message: message)
        deliverOfflineMessages(to: client)
    }

    func receiveUserGetPublicKey(_ client: Client, _ message: P7Message) {
        guard client.user != nil else {
            replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
            return
        }
        guard let login = message.string(forField: "wired.message.offline.recipient_login"), !login.isEmpty else {
            replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }
        guard client.user?.hasPrivilege(name: "wired.account.message.send_offline_messages") == true else {
            replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }
        let (keys, kemKeys) = (try? App.databaseController.dbQueue.read {
            (try OfflineDevices.keys(of: login, $0), try OfflineDevices.kemKeys(of: login, $0))
        }) ?? ([], [])
        let reply = P7Message(withName: "wired.user.public_key", spec: self.spec)
        reply.addParameter(field: "wired.message.offline.recipient_login", value: login)
        if let latestKey = keys.first {
            reply.addParameter(field: "wired.user.public_key", value: latestKey)
            reply.addParameter(field: "wired.user.public_keys", value: keys.map { $0.base64EncodedString() })
            // Last, and only for a client that knows the field: an older one stops reading a
            // message at the first field it does not know.
            if kemKeys.count == keys.count, kemKeys.contains(where: { $0 != nil }),
               client.socket.peerKnows(fieldNamed: "wired.user.kem_public_keys") {
                reply.addParameter(field: "wired.user.kem_public_keys", value: kemKeys.map { $0?.base64EncodedString() ?? "" })
            }
        }
        self.reply(client: client, reply: reply, message: message)
    }

    func persistLastNick(_ nick: String, forUsername username: String) {
        guard !nick.isEmpty else { return }
        try? App.databaseController.dbQueue.write { db in
            try db.execute(
                sql: "UPDATE users SET last_nick = ? WHERE username = ?",
                arguments: [nick, username]
            )
        }
    }

    func receiveUserSetStatus(_ client: Client, _ message: P7Message) {
        if let status = message.string(forField: "wired.user.status") {
            client.status = ServerController.clipped(status, to: ServerController.statusLengthLimit)
        }

        let response = P7Message(withName: "wired.okay", spec: self.spec)
        _ = self.send(message: response, client: client)

        // broadcast if already logged in
        if client.state == .LOGGED_IN && client.user != nil {
            self.sendUserStatus(forClient: client)
        }
    }

    func receiveUserSetIcon(_ client: Client, _ message: P7Message) {
        if let icon = message.data(forField: "wired.user.icon") {
            // Every icon is kept in memory and sent again to each user of the server.
            guard icon.count <= ServerController.iconSizeLimit else {
                replyError(client: client, error: "wired.error.invalid_message", message: message)
                return
            }
            client.icon = icon
        }

        let response = P7Message(withName: "wired.okay", spec: self.spec)
        _ = self.send(message: response, client: client)

        // broadcast if already logged in
        if client.state == .LOGGED_IN {
            self.sendUserStatus(forClient: client, includingIcon: true)
        }
    }

    func receiveUserSetIdle(_ client: Client, _ message: P7Message) {
        if let idle = message.bool(forField: "wired.user.idle") {
            client.idle = idle
        } else {
            client.idle = true
        }

        let response = P7Message(withName: "wired.okay", spec: self.spec)
        _ = self.send(message: response, client: client)

        // broadcast if already logged in
        if client.state == .LOGGED_IN {
            self.sendUserStatus(forClient: client)
        }
    }

    func receiveUserGetInfo(_ fromClient: Client, _ message: P7Message) {
        guard let user = fromClient.user else { return }
        if !user.hasPrivilege(name: "wired.account.user.get_info") {
            App.serverController.replyError(client: fromClient, error: "wired.error.permission_denied", message: message)

            return
        }

        guard let userID = message.uint32(forField: "wired.user.id") else { return }
        guard let client = App.clientsController.user(withID: userID) else {
            // Someone of another server, or that server itself for its downloads: it has nothing more to say.
            guard let federation = App.federationController, !federation.answersInfo(message, from: fromClient) else { return }
            if federation.downloadingClients.contains(where: { $0.userID == userID }) {
                self.replyError(client: fromClient, error: "wired.error.user_not_found", message: message)
            }
            return
        }

        let response = P7Message(withName: "wired.user.info", spec: self.spec)

        response.addParameter(field: "wired.user.id", value: client.userID ?? "")
        response.addParameter(field: "wired.user.nick", value: client.nick ?? "")
        response.addParameter(field: "wired.user.status", value: client.status ?? "")
        response.addParameter(field: "wired.user.idle", value: client.idle)
        response.addParameter(field: "wired.user.icon", value: client.icon ?? Data())
        addTransferStatus(to: response, for: client, showsPath: maySeeTransferPaths(user))

        response.addParameter(field: "wired.user.login", value: client.user?.username ?? "")
        response.addParameter(field: "wired.user.ip", value: client.socket.getClientIP() ?? "")
        response.addParameter(field: "wired.user.host", value: client.socket.getClientHostname() ?? "")
        response.addParameter(field: "wired.user.cipher.name", value: client.socket.cipherType.description)
        response.addParameter(field: "wired.user.cipher.bits", value: UInt32(client.socket.checksumLength(client.socket.digest.type)))

        if let loginTime = client.loginTime {
            response.addParameter(field: "wired.user.login_time", value: loginTime)
        }

        if let idleTime = client.idleTime {
            response.addParameter(field: "wired.user.idle_time", value: idleTime)
        }

        response.addParameter(field: "wired.info.application.name", value: client.applicationName)
        response.addParameter(field: "wired.info.application.version", value: client.applicationVersion)
        response.addParameter(field: "wired.info.application.build", value: client.applicationBuild)
        response.addParameter(field: "wired.info.os.name", value: client.osName)
        response.addParameter(field: "wired.info.os.version", value: client.osVersion)
        response.addParameter(field: "wired.info.arch", value: client.arch)
        response.addParameter(field: "wired.info.supports_rsrc", value: client.supportsRsrc)

        App.serverController.reply(client: fromClient,
                                   reply: response,
                                   message: message)
        self.recordEvent(.userGotInfo, client: fromClient, parameters: [client.nick ?? client.user?.username ?? ""])
    }

    func receiveUserGetUsers(_ client: Client, _ message: P7Message) {
        guard let user = client.user else {
            self.replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
            return
        }

        guard user.hasPrivilege(name: "wired.account.user.get_users") else {
            self.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        // Numbers are given in the order people arrive.
        // Linked servers that download are there for their transfers only.
        let listed = App.clientsController.connectedClientsSnapshot().filter { $0.state == .LOGGED_IN }.sorted { $0.userID < $1.userID }
            + (App.federationController?.downloadingClients ?? [])
        for listedClient in listed {
            let response = P7Message(withName: "wired.user.user_list", spec: self.spec)

            response.addParameter(field: "wired.user.id", value: listedClient.userID ?? 0)
            response.addParameter(field: "wired.user.nick", value: listedClient.nick ?? "")
            response.addParameter(field: "wired.user.status", value: listedClient.status ?? "")
            response.addParameter(field: "wired.user.idle", value: listedClient.idle)
            response.addParameter(field: "wired.user.icon", value: listedClient.icon ?? Data())
            response.addParameter(field: "wired.user.idle_time", value: listedClient.idleTime ?? listedClient.loginTime ?? Date())
            response.addParameter(field: "wired.account.color", value: listedClient.accountColor)
            addTransferStatus(to: response, for: listedClient, showsPath: true)

            self.reply(client: client, reply: response, message: message)
        }

        let done = P7Message(withName: "wired.user.user_list.done", spec: self.spec)
        self.reply(client: client, reply: done, message: message)
    }

    func receiveUserDisconnectUser(client: Client, message: P7Message) {
        guard let (_, target, disconnectMessage) = self.validateModerationTarget(
            client: client,
            message: message,
            requiredPrivilege: "wired.account.user.disconnect_users"
        ) else {
            return
        }

        let chats = App.chatsController.chats(containingUserID: target.userID)

        for chat in chats {
            let broadcast = P7Message(withName: "wired.chat.user_disconnect", spec: client.socket.spec)
            broadcast.addParameter(field: "wired.chat.id", value: chat.chatID)
            broadcast.addParameter(field: "wired.user.disconnected_id", value: target.userID)
            broadcast.addParameter(field: "wired.user.disconnect_message", value: disconnectMessage)

            chat.withClients { chatClient in
                App.serverController.send(message: broadcast, client: chatClient)
            }
        }

        self.disconnectClient(client: target, broadcastLeaves: false)
        self.replyOK(client: client, message: message)
        self.recordEvent(.userDisconnectedUser, client: client, parameters: [target.nick ?? target.user?.username ?? ""])
    }

    func receiveUserBanUser(client: Client, message: P7Message) {
        guard App.federationController?.bans(message, from: client) != true else { return }
        guard let (_, target, disconnectMessage) = self.validateModerationTarget(
            client: client,
            message: message,
            requiredPrivilege: "wired.account.user.ban_users"
        ) else {
            return
        }

        let expirationDate = message.date(forField: "wired.banlist.expiration_date")
        let targetIP = target.socket.getClientIP()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !targetIP.isEmpty else {
            self.replyError(client: client, error: "wired.error.internal_error", message: message)
            return
        }

        do {
            _ = try App.banListController.addBan(ipPattern: targetIP, expirationDate: expirationDate)
        } catch let error as BanListError {
            self.replyBanListError(client: client, message: message, error: error)
            return
        } catch {
            Logger.error("Failed to ban user \(target.userID) at IP \(targetIP): \(error)")
            self.replyError(client: client, error: "wired.error.internal_error", message: message)
            return
        }

        let chats = App.chatsController.chats(containingUserID: target.userID)

        for chat in chats {
            let broadcast = P7Message(withName: "wired.chat.user_ban", spec: client.socket.spec)
            broadcast.addParameter(field: "wired.chat.id", value: chat.chatID)
            broadcast.addParameter(field: "wired.user.disconnected_id", value: target.userID)
            broadcast.addParameter(field: "wired.user.disconnect_message", value: disconnectMessage)

            chat.withClients { chatClient in
                App.serverController.send(message: broadcast, client: chatClient)
            }
        }

        self.disconnectClient(client: target, broadcastLeaves: false)
        self.replyOK(client: client, message: message)
        self.recordEvent(.userBannedUser, client: client, parameters: [target.nick ?? target.user?.username ?? ""])
    }

    func validateModerationTarget(
        client: Client,
        message: P7Message,
        requiredPrivilege: String
    ) -> (User, Client, String)? {
        guard let actor = client.user else {
            self.replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
            return nil
        }

        guard actor.hasPrivilege(name: requiredPrivilege) else {
            self.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return nil
        }

        guard let targetUserID = message.uint32(forField: "wired.user.id"),
              let disconnectMessage = message.string(forField: "wired.user.disconnect_message") else {
            self.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return nil
        }

        guard let target = App.clientsController.user(withID: targetUserID) else {
            // Somebody of another server is not connected to this one.
            let isRemote = App.federationController?.person(targetUserID) != nil
            self.replyError(client: client, error: isRemote ? "wired.error.permission_denied" : "wired.error.user_not_found", message: message)
            return nil
        }

        guard target.user?.hasPrivilege(name: "wired.account.user.cannot_be_disconnected") != true else {
            self.replyError(client: client, error: "wired.error.user_cannot_be_disconnected", message: message)
            return nil
        }

        return (actor, target, disconnectMessage)
    }

    /// Tells everyone what changed about `client`.
    ///
    /// The icon is by far the largest part and rarely changes: it is sent only when it did.
    /// Clients keep the icon they already have, received when the user or they joined.
    func sendUserStatus(forClient client: Client, includingIcon: Bool = false) {
        App.federationController?.userChanged(client, withIcon: includingIcon)
        let recipients = App.clientsController.broadcastRecipients()
        for chat in App.chatsController.publicChats {
            let full = userStatus(of: client, in: chat, includingIcon: includingIcon, showsPath: true)
            let reduced = userStatus(of: client, in: chat, includingIcon: includingIcon, showsPath: false)
            for recipient in recipients {
                send(message: maySeeTransferPaths(recipient.user) ? full : reduced, client: recipient)
            }
        }
    }

    private func userStatus(of client: Client, in chat: Chat, includingIcon: Bool, showsPath: Bool) -> P7Message {
        let status = P7Message(withName: "wired.chat.user_status", spec: self.spec)
        status.addParameter(field: "wired.chat.id", value: chat.chatID)
        status.addParameter(field: "wired.user.id", value: client.userID)
        status.addParameter(field: "wired.user.idle", value: client.idle)
        status.addParameter(field: "wired.user.nick", value: client.nick)
        status.addParameter(field: "wired.user.status", value: client.status)
        if includingIcon {
            status.addParameter(field: "wired.user.icon", value: client.icon)
        }
        status.addParameter(field: "wired.account.color", value: client.accountColor)
        addTransferStatus(to: status, for: client, showsPath: showsPath)
        if let idleTime = client.idleTime {
            status.addParameter(field: "wired.user.idle_time", value: idleTime)
        }
        return status
    }
}
