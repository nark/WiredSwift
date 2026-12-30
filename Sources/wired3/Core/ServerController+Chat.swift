//
//  ServerController+Chat.swift
//  wired3
//
//  Handles direct messaging (wired.message.*) between users.
//  The wired.chat.* messages are fully delegated to ChatsController
//  and routed via handleMessage in ServerController.swift.
//

import Foundation
import GRDB
import WiredSwift

extension ServerController {

    // MARK: - Direct messages

    func receiveMessageSendMessage(client: Client, message: P7Message) {
        guard let user = client.user else {
            App.serverController.replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
            return
        }

        if !user.hasPrivilege(name: "wired.account.message.send_messages") {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        guard let recipientID = message.uint32(forField: "wired.user.id"),
              let recipient = App.clientsController.user(withID: recipientID) else {
            // Private messages do not go to other servers.
            let isRemote = message.uint32(forField: "wired.user.id").flatMap { App.federationController?.person($0) } != nil
            App.serverController.replyError(client: client, error: isRemote ? "wired.error.permission_denied" : "wired.error.user_not_found", message: message)
            return
        }

        guard let body = message.string(forField: "wired.message.message") else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        let attachmentIDs = App.attachmentsController.attachmentIDsFromMessage(message) ?? []
        let hasText = !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasText || !attachmentIDs.isEmpty else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        let descriptors = App.attachmentsController.descriptorsForMessageAttachmentIDs(
            attachmentIDs,
            client: client,
            context: AttachmentMessageContext(
                chatID: nil,
                recipientID: recipientID,
                boardPath: nil,
                threadUUID: nil,
                postUUID: nil
            )
        )
        guard attachmentIDs.isEmpty || descriptors != nil else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        let reply = P7Message(withName: "wired.message.message", spec: self.spec)
        reply.addParameter(field: "wired.user.id", value: client.userID)
        reply.addParameter(field: "wired.message.message", value: body)
        if let descriptors, !descriptors.isEmpty {
            reply.addParameter(field: "wired.attachment.descriptors", value: App.attachmentsController.descriptorStrings(descriptors))
            App.attachmentsController.refreshEphemeralAttachmentLifetime(ids: attachmentIDs)
        }

        _ = self.send(message: reply, client: recipient)
        App.serverController.replyOK(client: client, message: message)
        self.recordEvent(.messageSent, client: client, parameters: [recipient.nick ?? recipient.user?.username ?? ""])
    }

    // MARK: - Broadcasts

    func receiveMessageSendBroadcast(client: Client, message: P7Message) {
        guard let user = client.user else {
            App.serverController.replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
            return
        }

        if !user.hasPrivilege(name: "wired.account.message.broadcast") {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return
        }

        guard let body = message.string(forField: "wired.message.broadcast"),
              !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        // SECURITY (FINDING_C_012): Rate limit broadcasts (max 5/min per user)
        let now = Date()
        let broadcastExceeded: Bool = {
            self.broadcastRateLock.lock()
            defer { self.broadcastRateLock.unlock() }
            var timestamps = self.broadcastTimestamps[client.userID] ?? []
            let cutoff = now.addingTimeInterval(-60.0)
            timestamps = timestamps.filter { $0 > cutoff }
            if timestamps.count >= Self.broadcastRateLimitPerMinute {
                return true
            }
            timestamps.append(now)
            self.broadcastTimestamps[client.userID] = timestamps
            return false
        }()
        if broadcastExceeded {
            Logger.warning("Broadcast rate limit exceeded for user \(client.userID)")
            App.serverController.replyError(client: client, error: "wired.error.internal_error", message: message)
            return
        }

        let broadcast = P7Message(withName: "wired.message.broadcast", spec: self.spec)
        broadcast.addParameter(field: "wired.user.id", value: client.userID)
        broadcast.addParameter(field: "wired.message.broadcast", value: body)

        App.clientsController.broadcast(message: broadcast)
        App.serverController.replyOK(client: client, message: message)
        self.recordEvent(.messageBroadcasted, client: client)
    }

    // MARK: - Offline messages

    /// Clients older than protocol 3.3 send a single copy, for the last device the recipient used.
    func receiveMessageSendOfflineMessage(client: Client, message: P7Message) {
        guard let recipientLogin = offlineRecipient(client: client, message: message) else { return }

        // The server never stores a message that its administrator could read.
        guard message.bool(forField: "wired.message.offline.encrypted") == true else {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            Logger.warning("Rejected unencrypted offline message for '\(recipientLogin)'")
            return
        }
        guard let body = message.string(forField: "wired.message.message"), isValidOfflineBody(body) else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        storeOfflineMessage(for: recipientLogin, client: client, message: message) { keys in
            keys.first.map { [($0, body)] } ?? []
        }
    }

    func receiveMessageSendOfflineCopies(client: Client, message: P7Message) {
        guard let recipientLogin = offlineRecipient(client: client, message: message) else { return }

        let keys = (message.stringList(forField: "wired.message.offline.recipient_keys") ?? [])
            .compactMap { Data(base64Encoded: $0) }
        let bodies = message.stringList(forField: "wired.message.offline.bodies") ?? []
        guard !keys.isEmpty, keys.count == bodies.count, keys.count <= OfflineDevices.maxPerAccount,
              Set(keys).count == keys.count, bodies.allSatisfy(isValidOfflineBody) else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        storeOfflineMessage(for: recipientLogin, client: client, message: message) { knownKeys in
            // A device may have been forgotten since the sender asked for the keys.
            zip(keys, bodies).filter { knownKeys.contains($0.0) }
        }
    }

    /// Deletes the copy that `client` confirms it has saved.
    func receiveMessageOfflineReceived(client: Client, message: P7Message) {
        guard let login = client.user?.username, let key = client.offlinePublicKey else {
            App.serverController.replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
            return
        }
        guard let messageID = message.string(forField: "wired.message.offline.id") else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return
        }

        do {
            try App.databaseController.dbQueue.write { db in
                try db.execute(sql: """
                    DELETE FROM offline_messages
                    WHERE message_id = ? AND recipient_login = ? AND (recipient_key IS NULL OR recipient_key = ?)
                """, arguments: [messageID, login, key])
            }
            App.serverController.replyOK(client: client, message: message)
        } catch {
            Logger.error("Failed to delete received offline message for '\(login)': \(error)")
            App.serverController.replyError(client: client, error: "wired.error.internal_error", message: message)
        }
    }

    /// Checks that `client` may send an offline message and returns its recipient. Replies on failure.
    private func offlineRecipient(client: Client, message: P7Message) -> String? {
        guard let sender = client.user else {
            App.serverController.replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
            return nil
        }
        guard let recipient = message.string(forField: "wired.message.offline.recipient_login"), !recipient.isEmpty else {
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return nil
        }
        // An unknown recipient gets the same error, to avoid leaking which logins exist.
        guard sender.hasPrivilege(name: "wired.account.message.send_offline_messages"),
              OfflineDevices.canReceive(recipient),
              App.usersController.userExists(withUsername: recipient) else {
            App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
            return nil
        }
        return recipient
    }

    private func isValidOfflineBody(_ body: String) -> Bool {
        !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && body.utf8.count <= Self.maxOfflineMessageBytes
    }

    /// Stores the copies returned by `copies`, which receives the keys of the recipient, then
    /// delivers them to the devices already connected.
    private func storeOfflineMessage(for recipientLogin: String,
                                     client: Client,
                                     message: P7Message,
                                     copies: ([Data]) -> [(key: Data, body: String)]) {
        let senderLogin = client.user?.username ?? ""
        do {
            let hasDevice: Bool = try App.databaseController.dbQueue.write { db in
                let copies = copies(try OfflineDevices.keys(of: recipientLogin, db))
                let messageID = UUID().uuidString
                let date = Date()
                var stored = 0
                var lastError: Error?
                for copy in copies {
                    var offlineMessage = OfflineMessage(senderLogin: senderLogin, recipientLogin: recipientLogin,
                                                        body: copy.body, sentAt: date, isEncrypted: true,
                                                        recipientKey: copy.key, messageID: messageID)
                    do {
                        try offlineMessage.insert(db)
                        stored += 1
                    } catch {
                        // The queue of an unused device may be full: the others must still receive it.
                        lastError = error
                    }
                }
                if stored == 0, let lastError { throw lastError }
                return stored > 0
            }
            guard hasDevice else {
                App.serverController.replyError(client: client, error: "wired.error.permission_denied", message: message)
                Logger.warning("Rejected offline message for '\(recipientLogin)' — no matching public key")
                return
            }
        } catch {
            Logger.error("Failed to store offline message for '\(recipientLogin)': \(error)")
            App.serverController.replyError(client: client, error: "wired.error.internal_error", message: message)
            return
        }

        App.serverController.replyOK(client: client, message: message)
        Logger.info("Offline message from '\(senderLogin)' stored for '\(recipientLogin)'")

        // The recipient may have connected since the sender saw them offline.
        for recipient in App.clientsController.messagingClients(withLogin: recipientLogin) {
            self.deliverOfflineMessages(to: recipient)
        }
    }

    func deliverOfflineMessages(to client: Client) {
        guard let recipientLogin = client.user?.username,
              let recipientKey = client.offlinePublicKey else { return }

        struct PendingMessage {
            let id: Int64
            let senderLogin: String
            let senderNick: String?
            let body: String
            let sentAt: Date
            let isEncrypted: Bool
            let messageID: String?
        }

        // Two sessions may be served at the same time. Reading and claiming under one lock
        // ensures that each message goes to only one of them.
        offlineDeliveriesLock.lock()
        let messages: [PendingMessage]
        do {
            let pending: [PendingMessage] = try App.databaseController.dbQueue.read { db in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT om.id, om.sender_login, om.body, om.sent_at, om.is_encrypted, om.message_id,
                           CASE WHEN om.sender_login = 'guest' THEN NULL ELSE u.last_nick END AS sender_nick
                    FROM offline_messages om
                    LEFT JOIN users u ON u.username = om.sender_login
                    WHERE om.recipient_login = ?
                      AND (om.recipient_key IS NULL OR om.recipient_key = ?)
                      AND NOT (om.recipient_key IS NULL AND EXISTS (
                          SELECT 1 FROM offline_messages same
                          WHERE same.message_id = om.message_id AND same.recipient_login = om.recipient_login
                            AND same.recipient_key = ?))
                    ORDER BY om.sent_at ASC, om.id ASC
                """, arguments: [recipientLogin, recipientKey, recipientKey])
                return rows.map {
                    let encryptedInt: Int = $0["is_encrypted"] ?? 0
                    return PendingMessage(
                        id: $0["id"],
                        senderLogin: $0["sender_login"],
                        senderNick: $0["sender_nick"],
                        body: $0["body"],
                        sentAt: $0["sent_at"],
                        isEncrypted: encryptedInt != 0,
                        messageID: $0["message_id"]
                    )
                }
            }
            messages = pending.filter { message in
                guard let session = offlineDeliveries[message.id] else { return true }
                return App.clientsController.user(withID: session)?.state != .LOGGED_IN
            }
            for message in messages { offlineDeliveries[message.id] = client.userID }
            offlineDeliveriesLock.unlock()
        } catch {
            offlineDeliveriesLock.unlock()
            Logger.error("Failed to load offline messages for '\(recipientLogin)': \(error)")
            return
        }

        guard !messages.isEmpty else { return }

        var deliveredIDs: [Int64] = []

        for msg in messages {
            let delivery = P7Message(withName: "wired.message.offline_message", spec: self.spec)
            delivery.addParameter(field: "wired.message.offline.sender_login", value: msg.senderLogin)
            delivery.addParameter(field: "wired.message.message", value: msg.body)
            delivery.addParameter(field: "wired.message.offline.date", value: msg.sentAt)
            if let nick = msg.senderNick, !nick.isEmpty {
                delivery.addParameter(field: "wired.message.offline.sender_nick", value: nick)
            }
            if msg.isEncrypted {
                delivery.addParameter(field: "wired.message.offline.encrypted", value: true)
            }
            if let messageID = msg.messageID {
                delivery.addParameter(field: "wired.message.offline.id", value: messageID)
            }
            if client.sendAndWait(delivery) {
                deliveredIDs.append(msg.id)
            }
        }

        let undeliveredIDs = messages.map(\.id).filter { !deliveredIDs.contains($0) }
        offlineDeliveriesLock.withLock { undeliveredIDs.forEach { offlineDeliveries[$0] = nil } }

        // Recent clients confirm each message once saved. For the others, sending it has to be enough.
        guard !client.socket.peerKnows(messageNamed: "wired.message.offline_received"), !deliveredIDs.isEmpty else { return }
        defer { offlineDeliveriesLock.withLock { deliveredIDs.forEach { offlineDeliveries[$0] = nil } } }

        do {
            _ = try App.databaseController.dbQueue.write { db in
                try OfflineMessage
                    .filter(deliveredIDs.contains(Column("id")))
                    .deleteAll(db)
            }
        } catch {
            Logger.error("Failed to delete delivered offline messages for '\(recipientLogin)': \(error)")
        }

        Logger.info("Delivered \(deliveredIDs.count)/\(messages.count) offline message(s) to '\(recipientLogin)'")
    }

    func sendOfflineUserList(to client: Client) {
        guard let user = client.user,
              user.hasPrivilege(name: "wired.account.user.list_offline_users") else {
            return
        }

        var onlineLogins = App.clientsController.presentLogins()
        if let ownLogin = user.username { onlineLogins.insert(ownLogin) }

        let entries: [(login: String, nick: String)]
        do {
            entries = try App.databaseController.dbQueue.read { db in
                // Only include users who have a last_nick set (i.e. connected at least once
                // since v15). This avoids exposing login names or account full names.
                // The limit is computed here: SQLite's unixepoch() only exists since 3.38, which
                // many Linux systems do not have, and the whole list failed there.
                let thirtyDaysAgo = Date().timeIntervalSince1970 - 30 * 86400
                let rows = try Row.fetchAll(db, sql: """
                    SELECT username, last_nick FROM users
                    WHERE username IS NOT NULL AND username != ''
                      AND last_login_at IS NOT NULL
                      AND last_login_at > ?
                      AND last_nick IS NOT NULL AND last_nick != ''
                    ORDER BY last_nick ASC
                """, arguments: [thirtyDaysAgo])
                return rows.map { row in
                    (login: row["username"] as String, nick: row["last_nick"] as String)
                }
            }
        } catch {
            Logger.error("Failed to load offline user list: \(error)")
            return
        }

        for entry in entries where OfflineDevices.canReceive(entry.login) && !onlineLogins.contains(entry.login) {
            let msg = P7Message(withName: "wired.user.offline_list", spec: self.spec)
            msg.addParameter(field: "wired.message.offline.recipient_login", value: entry.login)
            msg.addParameter(field: "wired.user.nick", value: entry.nick)
            _ = self.send(message: msg, client: client)
        }

        let done = P7Message(withName: "wired.user.offline_list.done", spec: self.spec)
        _ = self.send(message: done, client: client)
    }
}
