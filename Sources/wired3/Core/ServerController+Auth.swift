//
//  ServerController+Auth.swift
//  wired3
//
import Foundation
import GRDB
import WiredSwift

extension ServerController {

    func receiveClientInfo(_ client: Client, _ message: P7Message) {
        client.state = .GAVE_CLIENT_INFO

        if let applicationName = message.string(forField: "wired.info.application.name") {
            client.applicationName = ServerController.clipped(applicationName, to: ServerController.clientInfoLengthLimit)
        }

        if let applicationVersion = message.string(forField: "wired.info.application.version") {
            client.applicationVersion = ServerController.clipped(applicationVersion, to: ServerController.clientInfoLengthLimit)
        }

        if let applicationBuild = message.string(forField: "wired.info.application.build") {
            client.applicationBuild = ServerController.clipped(applicationBuild, to: ServerController.clientInfoLengthLimit)
        }

        if let osName = message.string(forField: "wired.info.os.name") {
            client.osName = ServerController.clipped(osName, to: ServerController.clientInfoLengthLimit)
        }

        if let osVersion = message.string(forField: "wired.info.os.version") {
            client.osVersion = ServerController.clipped(osVersion, to: ServerController.clientInfoLengthLimit)
        }

        if let arch = message.string(forField: "wired.info.arch") {
            client.arch = ServerController.clipped(arch, to: ServerController.clientInfoLengthLimit)
        }

        if let supportsRsrc = message.bool(forField: "wired.info.supports_rsrc") {
            client.supportsRsrc = supportsRsrc
        }

        App.serverController.reply(client: client,
                                   reply: self.serverInfoMessage(),
                                   message: message)
    }

    /// FINDING_A_001: counts a failed login from an address, bans it for a while after too many,
    /// and records the failure among the events. A wrong password is refused either by
    /// wired.send_login or, earlier, during the key exchange: both come here.
    func noteFailedLogin(ip clientIP: String, login: String, nick: String?) {
        loginAttemptsLock.lock()
        var record = loginAttempts[clientIP] ?? LoginAttemptRecord(failureCount: 0, bannedUntil: nil)
        record.failureCount += 1
        record.lastFailure = Date()
        if record.failureCount >= maxLoginAttempts {
            record.bannedUntil = Date().addingTimeInterval(loginBanDuration)
            Logger.warning("IP '\(clientIP)' banned for \(Int(loginBanDuration))s after \(record.failureCount) failed login attempts")
        }
        loginAttempts[clientIP] = record
        forgetOldLoginFailures()
        loginAttemptsLock.unlock()

        self.recordEvent(.userLoginFailed, nick: nick, login: login, ip: clientIP)
    }

    /// Whether an address is held back after too many failed logins.
    func isRateLimited(ip clientIP: String, now: Date = Date()) -> Bool {
        loginAttemptsLock.lock()
        defer { loginAttemptsLock.unlock() }
        guard let bannedUntil = loginAttempts[clientIP]?.bannedUntil else { return false }
        return now < bannedUntil
    }

    /// Whether an administrator banned an address. One that cannot be checked is let in no further.
    func isBanned(_ address: String?) -> Bool {
        guard let address else { return false }
        do {
            return try App.banListController.getBan(forIPAddress: address) != nil
        } catch {
            Logger.error("Failed to check banlist for IP '\(address)': \(error)")
            return true
        }
    }

    func receiveSendLogin(_ client: Client, _ message: P7Message) -> Bool {
        let clientIP = client.socket.getClientIP() ?? "unknown"

        do {
            if let ban = try App.banListController.getBan(forIPAddress: clientIP) {
                let reply = P7Message(withName: "wired.banned", spec: message.spec)
                if let expirationDate = ban.expirationDate {
                    reply.addParameter(field: "wired.banlist.expiration_date", value: expirationDate)
                }
                App.serverController.reply(client: client, reply: reply, message: message)
                Logger.warning("Rejected login for banned IP '\(clientIP)'")
                return false
            }
        } catch {
            Logger.error("Failed to check banlist for IP '\(clientIP)': \(error)")
            App.serverController.replyError(client: client, error: "wired.error.internal_error", message: message)
            return false
        }

        // FINDING_A_001: Check if IP is temporarily banned due to repeated failures
        loginAttemptsLock.lock()
        if let record = loginAttempts[clientIP], let bannedUntil = record.bannedUntil {
            if Date() < bannedUntil {
                loginAttemptsLock.unlock()
                let reply = P7Message(withName: "wired.error", spec: message.spec)
                reply.addParameter(field: "wired.error.string", value: "Too many login attempts")
                reply.addParameter(field: "wired.error", value: UInt32(4))
                App.serverController.reply(client: client, reply: reply, message: message)
                Logger.warning("Login rate-limited for IP '\(clientIP)'")
                return false
            }
        }
        loginAttemptsLock.unlock()

        guard let login = message.string(forField: "wired.user.login") else {
            return false
        }

        guard let password = message.string(forField: "wired.user.password") else {
            return false
        }

        // Legacy SHA1 accounts (migrated from Wired 2.5) are authenticated by the P7 ECDSA key
        // exchange which already used their stored SHA1 hash.  Bypass the redundant application-
        // level hash comparison so that the SHA256 value sent in wired.send_login doesn't fail.
        let isLegacy = client.socket.isLegacyAuth
        let user: User?
        if ReservedIdentifier.isReserved(login) {
            // These names are for servers, even if an account from before has one.
            user = nil
        } else if isLegacy {
            // Do NOT assign a salt here. The salt is only written when the user actually
            // completes the password-change flow (receiveAccountChangePassword). Writing it
            // now would cause the next login attempt to take the SHA-256 path against a
            // still-SHA1 stored hash, permanently locking the account out.
            user = App.usersController.userWithPrivileges(withUsername: login)
        } else {
            user = App.usersController.user(withUsername: login, password: password)
        }

        guard let user else {
            // SECURITY (FINDING_A_014): Perform dummy SHA-256 to prevent username enumeration via timing
            _ = (UUID().uuidString + password).sha256()

            let reply = P7Message(withName: "wired.error", spec: message.spec)
            reply.addParameter(field: "wired.error.string", value: "Login failed")
            reply.addParameter(field: "wired.error", value: UInt32(4))
            App.serverController.reply(client: client, reply: reply, message: message)

            Logger.warning("Login from \(clientIP) failed for '\(login)': Wrong password")

            self.noteFailedLogin(ip: clientIP, login: login, nick: client.nick)

            return false
        }

        // FINDING_A_001: Reset failure counter on successful login
        loginAttemptsLock.lock()
        loginAttempts.removeValue(forKey: clientIP)
        loginAttemptsLock.unlock()

        client.user     = user
        let hasOwnNick = settleNick(of: client, user)
        client.socket.incomingMessageLimit = ServerController.messageLimitAfterLogin
        if let username = user.username {
            App.usersController.noteLogin(username: username)
        }

        let response = P7Message(withName: "wired.login", spec: self.spec)
        response.addParameter(field: "wired.user.id", value: client.userID)
        // Inform the client that this is a legacy account and a password change is required.
        if isLegacy {
            response.addParameter(field: "wired.user.password_must_change", value: true)
            Logger.info("Legacy SHA1 user '\(login)' logged in — client must prompt for password change")
        }
        App.serverController.reply(client: client, reply: response, message: message)

        client.loginTime = Date()
        client.idleTime = client.loginTime

        try? App.databaseController.dbQueue.write { db in
            if hasOwnNick, let nick = client.nick {
                try db.execute(
                    sql: "UPDATE users SET last_login_at = ?, last_nick = ? WHERE username = ?",
                    arguments: [Date().timeIntervalSince1970, nick, login]
                )
            } else {
                try db.execute(
                    sql: "UPDATE users SET last_login_at = ? WHERE username = ?",
                    arguments: [Date().timeIntervalSince1970, login]
                )
            }
        }

        let clientInfo = [client.applicationName, client.applicationVersion]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        Logger.info("Login from \(clientIP) as '\(login)' succeeded using \(clientInfo.isEmpty ? "unknown client" : clientInfo)")

        App.serverController.reply(client: client, reply: accountPrivilegesMessage(for: user), message: message)

        // Only now may the client receive what other users do: it expects these two replies first.
        client.state = .LOGGED_IN
        self.recordEvent(
            .userLoggedIn,
            client: client,
            parameters: [client.applicationName, client.osName],
            loginOverride: login
        )

        // Queued offline messages are delivered once the session registers its public key.
        self.sendOfflineUserList(to: client)

        return true
    }
}
