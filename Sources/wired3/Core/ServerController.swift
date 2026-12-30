//
//  ServerController.swift
//  wired3
//
//  Created by Rafael Warnault on 16/03/2021.
//
//  Orchestration and routing for the Wired 3 server.
//  Domain-specific handlers live in the ServerController+*.swift extensions.
//

// swiftlint:disable cyclomatic_complexity type_body_length
import Foundation
import WiredSwift
import SocketSwift
#if os(macOS) || os(iOS) || os(tvOS) || os(watchOS)
import Darwin
#else
import Glibc
#endif

public protocol ServerDelegate: class {
    func clientDisconnected(client: Client)
    func disconnectClient(client: Client)

    func receiveMessage(client: Client, message: P7Message)
}

public class ServerController: ServerDelegate {
    private static let idleTimeout: TimeInterval = 600
    private static let idleCheckInterval: TimeInterval = 60

    public var port: Int = DEFAULT_PORT
    public var spec: P7Spec!
    public var isRunning: Bool = false
    public var delegates: [ServerDelegate] = []

    public var serverName: String = "Wired Server 3.0"
    public var serverDescription: String = "Welcome to this new Wired server"
    public var downloads: UInt32 = 0
    public var uploads: UInt32 = 0
    public var downloadSpeed: UInt32 = 0
    public var uploadSpeed: UInt32 = 0
    public var registerWithTrackers: Bool = false
    public var trackers: [String] = []
    public var trackerEnabled: Bool = false
    public var trackerCategories: [String] = []
    public var serverCompression: P7Socket.Compression = .ALL
    public var serverCipher: P7Socket.CipherType = .ALL
    public var serverChecksum: P7Socket.Checksum = .ALL

    /// SECURITY (A_009): Persistent server identity for TOFU. Set by AppController at startup.
    public var serverIdentity: ServerIdentity?

    private var socket: Socket!
    private let ecdh = ECDH()
    private let group = DispatchGroup()

    // SECURITY (FUZZ_002): Limit concurrent connections (pending + authenticated) to prevent
    // GCD thread-pool exhaustion from a connection flood before any authentication occurs.
    var maxConcurrentConnections = 100
    private var pendingConnectionCount: Int = 0
    private let pendingConnectionLock = NSLock()

    // Session each offline message is being delivered to, so that another one does not receive it
    // too. An entry is only valid while its session is connected.
    var offlineDeliveries: [Int64: UInt32] = [:]
    let offlineDeliveriesLock = NSLock()
    private var idleUpdateTask: Task<Void, Never>?

    var startTime: Date?

    // FINDING_A_001: Rate limiting for login attempts per IP
    struct LoginAttemptRecord {
        var failureCount: Int
        var bannedUntil: Date?
        var lastFailure = Date()
    }
    /// Failures older than this no longer count, and their record is dropped.
    static let loginFailureMemory: TimeInterval = 600

    /// Drops the records of addresses that have not failed recently. Call with `loginAttemptsLock` held.
    func forgetOldLoginFailures(now: Date = Date()) {
        guard loginAttempts.count > 256 else { return }
        loginAttempts = loginAttempts.filter { _, record in
            if let bannedUntil = record.bannedUntil, bannedUntil > now { return true }
            return now.timeIntervalSince(record.lastFailure) < Self.loginFailureMemory
        }
    }
    var loginAttempts: [String: LoginAttemptRecord] = [:]
    let loginAttemptsLock = NSLock()
    let maxLoginAttempts = 5
    let loginBanDuration: TimeInterval = 60

    // SECURITY (FINDING_C_012): Rate limiting for broadcast messages per user
    static let broadcastRateLimitPerMinute: Int = 5

    /// Largest encrypted offline message kept for a recipient.
    static let maxOfflineMessageBytes = 64 * 1024
    var broadcastTimestamps: [UInt32: [Date]] = [:]
    let broadcastRateLock = NSLock()

    let reportLimiter = ReportLimiter()

    // MARK: - Config helpers (used by init and reloadConfig)

    private func resolvedConfigPath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if (expanded as NSString).isAbsolutePath {
            return expanded
        }

        return App.workingDirectoryPath.stringByAppendingPathComponent(path: expanded)
    }

    /// Where the banner is kept. A configuration without a `banner` line uses `banner.png`
    /// in the working directory, as at start-up: without a path the banner an administrator
    /// sends would be dropped while the server answers that all went well.
    var bannerFilePath: String? {
        let configured = (App.config["server", "banner"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return resolvedConfigPath(configured?.isEmpty == false ? configured! : "banner.png")
    }

    func readFileData(atPath path: String) -> Data? {
        let fd = path.withCString { open($0, O_RDONLY) }
        guard fd >= 0 else {
            return nil
        }
        defer { close(fd) }

        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        while true {
            let readCount: Int
            #if os(macOS) || os(iOS) || os(tvOS) || os(watchOS)
            readCount = buffer.withUnsafeMutableBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return -1 }
                return Darwin.read(fd, base, rawBuffer.count)
            }
            #else
            readCount = buffer.withUnsafeMutableBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return -1 }
                return Glibc.read(fd, base, rawBuffer.count)
            }
            #endif
            if readCount > 0 {
                result.append(contentsOf: buffer.prefix(readCount))
            } else if readCount == 0 {
                break
            } else {
                return nil
            }
        }

        return result
    }

    private static func normalizedAdvancedToken(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let mappedScalars = trimmed.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) {
                return Character(String(scalar).uppercased())
            }
            return "_"
        }

        let normalized = String(mappedScalars)
        return normalized
            .replacingOccurrences(of: "__+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }

    /// The three `[advanced]` values, read from their text. `nil` stands for an absent key and
    /// gives the default. Throws the error the log reports when a value cannot be used.
    static func resolveAdvancedSettings(
        compression: String?,
        cipher: String?,
        checksum: String?
    ) throws -> (compression: P7Socket.Compression, cipher: P7Socket.CipherType, checksum: P7Socket.Checksum) {
        let compressionString = compression ?? P7Socket.Compression.ALL.description
        guard let parsedCompression = parseCompressionSetting(compressionString) else {
            throw ServerStartError.invalidAdvancedSetting(
                key: "compression", value: compressionString, accepted: ServerStartError.acceptedCompressions)
        }

        let parsedCipher = try parseCipherSetting(cipher ?? P7Socket.CipherType.SECURE_ONLY.description)

        let checksumString = checksum ?? P7Socket.Checksum.SECURE_ONLY.description
        guard let parsedChecksum = parseChecksumSetting(checksumString) else {
            throw ServerStartError.invalidAdvancedSetting(
                key: "checksum", value: checksumString, accepted: ServerStartError.acceptedChecksums)
        }

        return (parsedCompression, parsedCipher, parsedChecksum)
    }

    static func parseCompressionSetting(_ raw: String) -> P7Socket.Compression? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let intValue = UInt32(value), intValue > 0 {
            let parsed = P7Socket.Compression(rawValue: intValue)
            let allowedMask = P7Socket.Compression.ALL.rawValue
            return (parsed.rawValue & ~allowedMask) == 0 ? parsed : nil
        }

        let normalized = normalizedAdvancedToken(value)
        switch normalized {
        case "NONE":
            return .NONE
        case "DEFLATE":
            return .DEFLATE
        case "LZFSE":
            return .LZFSE
        case "LZ4":
            return .LZ4
        case "COMPRESSION_ONLY":
            return .COMPRESSION_ONLY
        case "ALL":
            return .ALL
        default:
            return nil
        }
    }

    /// SECURITY (FINDING_A_015): a cipher of NONE is never accepted, credentials must be
    /// encrypted. It is reported as such rather than as an unknown value.
    static func parseCipherSetting(_ raw: String) throws -> P7Socket.CipherType {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let unknown = ServerStartError.invalidAdvancedSetting(
            key: "cipher", value: value, accepted: ServerStartError.acceptedCiphers)

        if let intValue = UInt32(value), intValue > 0 {
            let parsed = P7Socket.CipherType(rawValue: intValue)
            let allowedMask = P7Socket.CipherType.ALL.rawValue
            guard (parsed.rawValue & ~allowedMask) == 0 else { throw unknown }
            let withoutNone = P7Socket.CipherType(rawValue: parsed.rawValue & ~P7Socket.CipherType.NONE.rawValue)
            if withoutNone.rawValue == 0 {
                throw ServerStartError.unencryptedCipher(value: value)
            }
            return withoutNone
        }

        let normalized = normalizedAdvancedToken(value)
        switch normalized {
        case "NONE":
            throw ServerStartError.unencryptedCipher(value: value)
        case "ECDH_AES256_SHA256", "ECDHE_ECDSA_AES256_SHA256":
            return .ECDH_AES256_SHA256
        case "ECDH_AES128_GCM", "ECDHE_ECDSA_AES128_GCM":
            return .ECDH_AES128_GCM
        case "ECDH_AES256_GCM", "ECDHE_ECDSA_AES256_GCM":
            return .ECDH_AES256_GCM
        case "ECDH_CHACHA20_POLY1305", "ECDHE_ECDSA_CHACHA20_POLY1305":
            return .ECDH_CHACHA20_POLY1305
        case "ECDH_XCHACHA20_POLY1305", "ECDHE_ECDSA_XCHACHA20_POLY1305":
            return .ECDH_XCHACHA20_POLY1305
        case "SECURE_ONLY":
            return .SECURE_ONLY
        case "ALL":
            // Every cipher, never the absence of one: the word follows the same rule as the numeric form.
            return P7Socket.CipherType(rawValue: P7Socket.CipherType.ALL.rawValue & ~P7Socket.CipherType.NONE.rawValue)
        default:
            throw unknown
        }
    }

    static func parseChecksumSetting(_ raw: String) -> P7Socket.Checksum? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let intValue = UInt32(value), intValue > 0 {
            let parsed = P7Socket.Checksum(rawValue: intValue)
            let allowedMask = P7Socket.Checksum.ALL.rawValue
            return (parsed.rawValue & ~allowedMask) == 0 ? parsed : nil
        }

        let normalized = normalizedAdvancedToken(value)
        switch normalized {
        case "NONE":
            return .NONE
        case "SHA2_256":
            return .SHA2_256
        case "SHA2_384":
            return .SHA2_384
        case "SHA3_256":
            return .SHA3_256
        case "SHA3_384":
            return .SHA3_384
        case "HMAC_256":
            return .HMAC_256
        case "HMAC_384":
            return .HMAC_384
        case "SECURE_ONLY":
            return .SECURE_ONLY
        case "ALL":
            return .ALL
        default:
            return nil
        }
    }

    private func configRawString(_ section: String, _ key: String) -> String? {
        if let value = App.config[section, key] as? String { return value }
        if let value = App.config[section, key] as? Int { return String(value) }
        if let value = App.config[section, key] as? UInt32 { return String(value) }
        return nil
    }

    private func configUInt32(_ section: String, _ key: String) -> UInt32? {
        if let value = App.config[section, key] as? UInt32 { return value }
        if let value = App.config[section, key] as? Int, value >= 0 { return UInt32(value) }
        if let s = configRawString(section, key),
           let value = UInt32(s.trimmingCharacters(in: .whitespacesAndNewlines)) { return value }
        return nil
    }

    private func configBool(_ section: String, _ key: String) -> Bool? {
        if let value = App.config[section, key] as? Bool { return value }
        if let s = configRawString(section, key)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if ["1", "true", "yes", "on"].contains(s) { return true }
            if ["0", "false", "no", "off"].contains(s) { return false }
        }
        return nil
    }

    private func configStringList(_ section: String, _ key: String) -> [String]? {
        if let value = App.config[section, key] as? [String] {
            return value.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        if let value = configRawString(section, key)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !value.isEmpty {
            if value.hasPrefix("["),
               let data = value.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [Any] {
                let parsed = json
                    .compactMap { $0 as? String }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if !parsed.isEmpty { return parsed }
            }
            return value
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "[]\"")) }
                .filter { !$0.isEmpty }
        }
        return nil
    }

    // MARK: - Init

    /// - Throws: `ServerStartError` when a value of the `[advanced]` section cannot be used.
    public init(port: Int, spec: P7Spec) throws {
        self.port = port
        self.spec = spec

        if let string = configRawString("server", "name") {
            self.serverName = string
        }

        if let string = configRawString("server", "description") {
            self.serverDescription = string
        }

        if let number = configUInt32("transfers", "downloads") {
            self.downloads = number
        }

        if let number = configUInt32("transfers", "uploads") {
            self.uploads = number
        }

        if let number = configUInt32("transfers", "downloadSpeed") {
            self.downloadSpeed = number
        }

        if let number = configUInt32("transfers", "uploadSpeed") {
            self.uploadSpeed = number
        }

        if let value = configBool("settings", "register_with_trackers") {
            self.registerWithTrackers = value
        }
        if let value = configStringList("settings", "trackers") {
            self.trackers = value
        }
        if let value = configBool("tracker", "tracker") {
            self.trackerEnabled = value
        }
        if let value = configStringList("tracker", "categories") {
            self.trackerCategories = value
        }

        let advanced = try ServerController.resolveAdvancedSettings(
            compression: configRawString("advanced", "compression"),
            cipher: configRawString("advanced", "cipher"),
            checksum: configRawString("advanced", "checksum")
        )
        self.serverCompression = advanced.compression
        self.serverCipher = advanced.cipher
        self.serverChecksum = advanced.checksum

        self.addDelegate(self)
    }

    // MARK: - Lifecycle

    /// Opens the listening socket and serves connections until `stop()`.
    ///
    /// - Throws: `ServerStartError.cannotListen` when the port cannot be opened, for instance
    ///   because another process already uses it. Nothing is left running in that case.
    public func listen() throws {
        var opened: Socket?
        do {
            let socket = try Socket(.inet, type: .stream, protocol: .tcp)
            opened = socket
            try socket.set(option: .reuseAddress, true)
            // Every address by default. A server that must only be reached from its own machine
            // (a trial, a tunnel) names it: listen_address = 127.0.0.1
            let listenAddress = configRawString("server", "listen_address")?.trimmingCharacters(in: .whitespaces)
            var parsed = in_addr()
            // A mistake must not open the server to every address.
            if let listenAddress, !listenAddress.isEmpty, inet_pton(AF_INET, listenAddress, &parsed) != 1 {
                opened?.close()
                throw ServerStartError.cannotListen(port: self.port, reason: "listen_address is not an IPv4 address")
            }
            try socket.bind(port: Port(self.port), address: listenAddress?.isEmpty == false ? listenAddress : nil)
            try socket.listen()
            self.socket = socket
        } catch let error as ServerStartError {
            throw error
        } catch let error {
            opened?.close()
            let reason = (error as? Socket.Error)?.description ?? error.localizedDescription
            throw ServerStartError.cannotListen(port: self.port, reason: reason)
        }

        self.startTime = Date()
        self.applyTransferLimits()
        self.startIdleUpdates()
        self.isRunning = true
        Logger.info("Server listening on port \(self.port)...")

        group.enter()
        DispatchQueue.global(qos: .default).async {
            while self.isRunning {
                self.acceptThread()
            }

            self.group.leave()
        }

        group.wait()
    }

    public func stop() {
        guard self.isRunning else { return }

        self.isRunning = false
        self.stopIdleUpdates()

        for client in App.clientsController.connectedClientsSnapshot() {
            client.socket.disconnect()
        }
        App.transfersController.wakeAll()
        App.federationController?.stop()

        // On Linux, a blocking accept() may not always be interrupted quickly by
        // close() alone. Shutdown first to actively wake the listener thread.
        if let listeningSocket = self.socket {
            _ = shutdown(listeningSocket.fileDescriptor, Int32(SHUT_RDWR))
        }
        self.socket?.close()
    }

    /// Reloads all hot-reloadable parameters from `App.config`.
    /// The server listening port is intentionally excluded — it requires a full restart.
    public func reloadConfig() {
        var changes: [String] = []

        func apply<T: Equatable>(_ label: String, current: inout T, new: T?) {
            guard let new = new, new != current else { return }
            Logger.info("  \(label): \(current) → \(new)")
            changes.append(label)
            current = new
        }

        apply("server.name", current: &serverName, new: configRawString("server", "name"))
        apply("server.description", current: &serverDescription, new: configRawString("server", "description"))
        apply("transfers.downloads", current: &downloads, new: configUInt32("transfers", "downloads"))
        apply("transfers.uploads", current: &uploads, new: configUInt32("transfers", "uploads"))
        apply("transfers.downloadSpeed", current: &downloadSpeed, new: configUInt32("transfers", "downloadSpeed"))
        apply("transfers.uploadSpeed", current: &uploadSpeed, new: configUInt32("transfers", "uploadSpeed"))
        applyTransferLimits()
        apply("settings.register_with_trackers", current: &registerWithTrackers, new: configBool("settings", "register_with_trackers"))
        apply("settings.trackers", current: &trackers, new: configStringList("settings", "trackers"))
        apply("tracker.tracker", current: &trackerEnabled, new: configBool("tracker", "tracker"))
        apply("tracker.categories", current: &trackerCategories, new: configStringList("tracker", "categories"))

        let compressionString = configRawString("advanced", "compression") ?? P7Socket.Compression.ALL.description
        if let parsed = ServerController.parseCompressionSetting(compressionString) {
            apply("advanced.compression", current: &serverCompression, new: parsed)
        } else {
            Logger.warning("  advanced.compression: invalid value '\(compressionString)', keeping current.")
        }

        let cipherString = configRawString("advanced", "cipher") ?? P7Socket.CipherType.SECURE_ONLY.description
        do {
            apply("advanced.cipher", current: &serverCipher, new: try ServerController.parseCipherSetting(cipherString))
        } catch {
            Logger.warning("  advanced.cipher: \(error) — keeping current.")
        }

        let checksumString = configRawString("advanced", "checksum") ?? P7Socket.Checksum.SECURE_ONLY.description
        if let parsed = ServerController.parseChecksumSetting(checksumString) {
            apply("advanced.checksum", current: &serverChecksum, new: parsed)
        } else {
            Logger.warning("  advanced.checksum: invalid value '\(checksumString)', keeping current.")
        }

        // SECURITY (A_009): hot-reload strict_identity into the identity object
        if let identity = serverIdentity, let strict = configBool("security", "strict_identity") {
            if strict != identity.strictIdentity {
                Logger.info("  security.strict_identity: \(identity.strictIdentity) → \(strict)")
                identity.strictIdentity = strict
            }
        }

        // Warn if port was changed — it cannot be applied without restarting.
        if let newPort = configUInt32("server", "port"), Int(newPort) != self.port {
            Logger.warning("  server.port: \(self.port) → \(newPort) (requires restart to take effect)")
        }

        if changes.isEmpty {
            Logger.info("Configuration reloaded — no changes detected.")
        } else {
            Logger.info("Configuration reloaded — \(changes.count) value(s) updated.")
        }
    }

    /// Hands the limits of the `[transfers]` section to the transfers, running ones included.
    func applyTransferLimits() {
        App?.transfersController?.setServerLimits(TransferLimits(downloads: downloads, uploads: uploads,
                                                                 downloadSpeed: downloadSpeed, uploadSpeed: uploadSpeed))
    }

    public func addDelegate(_ delegate: ServerDelegate) {
        self.delegates.append(delegate)
    }

    public func removeDelegate(_ delegate: ServerDelegate) {
        if let index = self.delegates.firstIndex(where: { (d) -> Bool in
            d === delegate
        }) {
            self.delegates.remove(at: index)
        }
    }

    // MARK: - ServerDelegate

    public func clientDisconnected(client: Client) {
        self.disconnectClient(client: client)
    }

    public func disconnectClient(client: Client) {
        self.disconnectClient(client: client, broadcastLeaves: true)
    }

    func disconnectClient(client: Client, broadcastLeaves: Bool) {
        if client.state == .LOGGED_IN {
            let login = client.user?.username ?? "unknown"
            let ip = client.socket.getClientIP() ?? "unknown"
            Logger.info("Disconnect from '\(login)' (\(ip))")
            self.recordEvent(.userLoggedOut, client: client)
        }

        // Capture identity before we tear the user object down so we can notify
        // privileged peers that this account is now offline.
        let leftLogin = client.user?.username
        let leftNick = client.nick

        let app = App
        let wasPresent = app?.clientsController?.isPresent(client) ?? false
        app?.filesController?.unsubscribeAll(client: client)
        client.isSubscribedToAccounts = false
        client.isSubscribedToBoards = false
        client.isSubscribedToEvents = false
        client.isSubscribedToLog = false
        app?.chatsController?.removeUserFromAllChats(client: client, broadcastLeaves: broadcastLeaves)
        broadcastRateLock.lock()
        broadcastTimestamps[client.userID] = nil
        broadcastRateLock.unlock()
        client.state = .DISCONNECTED
        app?.clientsController?.removeClient(client: client)
        if let key = client.offlinePublicKey, let leftLogin {
            _ = try? app?.databaseController?.dbQueue?.write { try OfflineDevices.touch(key, of: leftLogin, $0) }
        }

        if wasPresent,
           let login = leftLogin, OfflineDevices.canReceive(login),
           let nick = leftNick, !nick.isEmpty,
           app?.clientsController?.presentLogins().contains(login) == false {
            self.broadcastOfflineUserEntry(login: login, nick: nick)
        }
    }

    /// Notifies every currently-connected client that has the
    /// `wired.account.user.list_offline_users` privilege that a user just went
    /// offline, so their offline-user list can stay current without re-login.
    /// Reuses the existing `wired.user.offline_list` message — clients already
    /// handle it. Skipped if login or nick is empty.
    private func broadcastOfflineUserEntry(login: String, nick: String) {
        guard let clients = App.clientsController?.connectedClientsSnapshot() else { return }
        for peer in clients
        where peer.state == .LOGGED_IN
            && peer.user?.hasPrivilege(name: "wired.account.user.list_offline_users") == true {
            let entry = P7Message(withName: "wired.user.offline_list", spec: self.spec)
            entry.addParameter(field: "wired.message.offline.recipient_login", value: login)
            entry.addParameter(field: "wired.user.nick", value: nick)
            _ = self.send(message: entry, client: peer)
        }
    }

    /// What a peer may make the server read and decompress per message before it has logged in.
    static let messageLimitBeforeLogin: UInt32 = 2 * 1024 * 1024
    static let messageLimitAfterLogin: UInt32 = 64 * 1024 * 1024

    public func receiveMessage(client: Client, message: P7Message) {
        if client.state == .CONNECTED {
            if message.name != "wired.client_info" {
                Logger.error("Could not process message \(message.name ?? "with an unknown identifier"): Out of sequence")
                App.serverController.replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
                return
            }
        } else if client.state == .GAVE_CLIENT_INFO {
            if  message.name != "wired.user.set_nick"   &&
                message.name != "wired.user.set_status" &&
                message.name != "wired.user.set_icon"   &&
                message.name != "wired.send_login" &&
                message.name != "wired.send_ping" {
                Logger.error("Could not process message \(message.name ?? "with an unknown identifier"): Out of sequence")
                App.serverController.replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
                return
            }
        }

        self.handleMessage(client: client, message: message)

        // TODO: manage user idle time here
    }

    // MARK: - Message I/O helpers

    public func read(message: P7Message, client: Client) throws -> P7Message {
        return try client.socket.readMessage()
    }

    @discardableResult
    public func send(message: P7Message, client: Client) -> Bool {
        client.send(message)
    }

    public func reply(client: Client, reply: P7Message, message: P7Message) {
        if let t = message.uint32(forField: "wired.transaction") {
            reply.addParameter(field: "wired.transaction", value: t)
        }

        _ = self.send(message: reply, client: client)
    }

    public func replyError(client: Client, error: String, message: P7Message?) {
        let reply = P7Message(withName: "wired.error", spec: client.socket.spec)

        if let message = message {
            if let errorEnumValue = message.spec.errorsByName[error] {
                reply.addParameter(field: "wired.error", value: UInt32(errorEnumValue.id))
                reply.addParameter(field: "wired.error.string", value: errorEnumValue.name)
            }

            self.reply(client: client, reply: reply, message: message)
        } else {
            _ = self.send(message: reply, client: client)
        }
    }

    public func replyOK(client: Client, message: P7Message) {
        let reply = P7Message(withName: "wired.okay", spec: client.socket.spec)

        self.reply(client: client, reply: reply, message: message)
    }

    public func replyPing(client: Client, message: P7Message) {
        let reply = P7Message(withName: "wired.ping", spec: client.socket.spec)

        self.reply(client: client, reply: reply, message: message)
    }

    public func receivePing(client: Client, message: P7Message) {
        // wired.ping is a keepalive acknowledgement with no server-side side effects.
    }

    private func startIdleUpdates() {
        stopIdleUpdates()

        idleUpdateTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.idleCheckInterval))
                guard !Task.isCancelled else { return }
                self.updateIdleClients()
            }
        }
    }

    private func stopIdleUpdates() {
        idleUpdateTask?.cancel()
        idleUpdateTask = nil
    }

    private func updateIdleClients() {
        let now = Date()

        for client in App.clientsController.connectedClientsSnapshot() {
            guard client.state == .LOGGED_IN else { continue }
            guard !client.idle else { continue }
            guard let idleTime = client.idleTime else { continue }
            guard now.timeIntervalSince(idleTime) >= Self.idleTimeout else { continue }

            client.idle = true
            self.sendUserStatus(forClient: client)
        }
    }

    private func shouldTreatMessageAsActivity(_ name: String?) -> Bool {
        switch name {
        case "wired.send_ping", "wired.ping", "wired.user.set_idle", "wired.user.get_users":
            return false
        default:
            return true
        }
    }

    // MARK: - Message routing

    // swiftlint:disable function_body_length
    private func handleMessage(client: Client, message: P7Message) {
        if shouldTreatMessageAsActivity(message.name) {
            client.idleTime = Date()

            if client.idle {
                client.idle = false
                self.sendUserStatus(forClient: client)
            }
        }

        // Boards of other servers are asked for with the same messages as those of this one.
        if message.name?.hasPrefix("wired.board.") == true, App.federationController?.answers(message, from: client) == true {
            return
        }
        // So are their files.
        if message.name?.hasPrefix("wired.file.") == true || message.name?.hasPrefix("wired.transfer.") == true,
           App.federationController?.answersFiles(message, from: client) == true {
            return
        }

        // So are their chats.
        if message.name?.hasPrefix("wired.chat.") == true, App.federationController?.answersChat(message, from: client) == true {
            return
        }

        if message.name == "wired.client_info" {
            self.receiveClientInfo(client, message)
        } else if message.name == "wired.send_ping" {
            self.replyPing(client: client, message: message)
        } else if message.name == "wired.ping" {
            self.receivePing(client: client, message: message)
        } else if message.name == "wired.user.set_nick" {
            self.receiveUserSetNick(client, message)
        } else if message.name == "wired.user.set_status" {
            self.receiveUserSetStatus(client, message)
        } else if message.name == "wired.user.set_icon" {
            self.receiveUserSetIcon(client, message)
        } else if message.name == "wired.user.set_idle" {
            self.receiveUserSetIdle(client, message)
        } else if message.name == "wired.send_login" {
            if client.state == .LOGGED_IN {
                Logger.error("Rejected wired.send_login: client \(client.userID) is already logged in")
                App.serverController.replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
                return
            }
            if !self.receiveSendLogin(client, message) {
                self.disconnectClient(client: client)
            }
        } else if message.name == "wired.user.get_users" {
            self.receiveUserGetUsers(client, message)
        } else if message.name == "wired.user.get_info" {
            self.receiveUserGetInfo(client, message)
        } else if message.name == "wired.user.disconnect_user" {
            self.receiveUserDisconnectUser(client: client, message: message)
        } else if message.name == "wired.user.ban_user" {
            self.receiveUserBanUser(client: client, message: message)
        } else if message.name == "wired.user.set_public_key" {
            self.receiveUserSetPublicKey(client, message)
        } else if message.name == "wired.user.get_public_key" {
            self.receiveUserGetPublicKey(client, message)
        } else if message.name == "wired.chat.get_chats" {
            App.chatsController.getChats(message: message, client: client)
        } else if message.name == "wired.chat.create_public_chat" {
            App.chatsController.createPublicChat(message: message, client: client)
        } else if message.name == "wired.chat.delete_public_chat" {
            App.chatsController.deletePublicChat(message: message, client: client)
        } else if message.name == "wired.chat.create_chat" {
            App.chatsController.createPrivateChat(message: message, client: client)
        } else if message.name == "wired.chat.invite_user" {
            App.chatsController.inviteUser(message: message, client: client)
        } else if message.name == "wired.chat.decline_invitation" {
            App.chatsController.declineInvitation(message: message, client: client)
        } else if message.name == "wired.chat.send_say" {
            App.chatsController.receiveChatSay(client, message)
        } else if message.name == "wired.chat.send_me" {
            App.chatsController.receiveChatMe(client, message)
        } else if message.name == "wired.chat.send_typing" {
            App.chatsController.receiveChatTyping(client: client, message: message)
        } else if message.name == "wired.chat.join_chat" {
            App.chatsController.userJoin(message: message, client: client)
        } else if message.name == "wired.chat.leave_chat" {
            App.chatsController.userLeave(message: message, client: client)
        } else if message.name == "wired.chat.set_topic" {
            App.chatsController.setTopic(message: message, client: client)
        } else if message.name == "wired.chat.kick_user" {
            App.chatsController.kickUser(message: message, client: client)
        } else if message.name == "wired.chat.add_reaction" {
            self.receiveChatAddReaction(client: client, message: message)
        } else if message.name == "wired.chat.remove_reaction" {
            self.receiveChatRemoveReaction(client: client, message: message)
        } else if message.name == "wired.chat.get_reactions" {
            self.receiveChatGetReactions(client: client, message: message)
        } else if message.name == "wired.message.send_message" {
            self.receiveMessageSendMessage(client: client, message: message)
        } else if message.name == "wired.message.send_offline_message" {
            self.receiveMessageSendOfflineMessage(client: client, message: message)
        } else if message.name == "wired.message.send_offline_copies" {
            self.receiveMessageSendOfflineCopies(client: client, message: message)
        } else if message.name == "wired.message.offline_received" {
            self.receiveMessageOfflineReceived(client: client, message: message)
        } else if message.name == "wired.report.send" {
            self.receiveReportSend(client: client, message: message)
        } else if message.name == "wired.message.send_broadcast" {
            self.receiveMessageSendBroadcast(client: client, message: message)
        } else if message.name == "wired.attachment.create" {
            App.attachmentsController.createAttachment(client: client, message: message)
        } else if message.name == "wired.attachment.upload" {
            App.attachmentsController.uploadAttachment(client: client, message: message)
        } else if message.name == "wired.attachment.complete" {
            App.attachmentsController.completeAttachment(client: client, message: message)
        } else if message.name == "wired.attachment.abort" {
            App.attachmentsController.abortAttachment(client: client, message: message)
        } else if message.name == "wired.attachment.get_preview" {
            App.attachmentsController.getPreview(client: client, message: message)
        } else if message.name == "wired.attachment.get_data" {
            App.attachmentsController.getData(client: client, message: message)
        } else if message.name == "wired.board.get_boards" {
            self.receiveBoardGetBoards(client: client, message: message)
        } else if message.name == "wired.board.get_threads" {
            self.receiveBoardGetThreads(client: client, message: message)
        } else if message.name == "wired.board.get_thread" {
            self.receiveBoardGetThread(client: client, message: message)
        } else if message.name == "wired.board.search" {
            self.receiveBoardSearch(client: client, message: message)
        } else if message.name == "wired.board.add_board" {
            self.receiveBoardAddBoard(client: client, message: message)
        } else if message.name == "wired.board.delete_board" {
            self.receiveBoardDeleteBoard(client: client, message: message)
        } else if message.name == "wired.board.rename_board" {
            self.receiveBoardRenameBoard(client: client, message: message)
        } else if message.name == "wired.board.move_board" {
            self.receiveBoardMoveBoard(client: client, message: message)
        } else if message.name == "wired.board.get_board_info" {
            self.receiveBoardGetBoardInfo(client: client, message: message)
        } else if message.name == "wired.board.set_board_info" {
            self.receiveBoardSetBoardInfo(client: client, message: message)
        } else if message.name == "wired.board.add_thread" {
            self.receiveBoardAddThread(client: client, message: message)
        } else if message.name == "wired.board.edit_thread" {
            self.receiveBoardEditThread(client: client, message: message)
        } else if message.name == "wired.board.move_thread" {
            self.receiveBoardMoveThread(client: client, message: message)
        } else if message.name == "wired.board.delete_thread" {
            self.receiveBoardDeleteThread(client: client, message: message)
        } else if message.name == "wired.board.add_post" {
            self.receiveBoardAddPost(client: client, message: message)
        } else if message.name == "wired.board.edit_post" {
            self.receiveBoardEditPost(client: client, message: message)
        } else if message.name == "wired.board.delete_post" {
            self.receiveBoardDeletePost(client: client, message: message)
        } else if message.name == "wired.board.get_reactions" {
            self.receiveBoardGetReactions(client: client, message: message)
        } else if message.name == "wired.board.add_reaction" {
            self.receiveBoardAddReaction(client: client, message: message)
        } else if message.name == "wired.board.subscribe_boards" {
            self.receiveBoardSubscribeBoards(client: client, message: message)
        } else if message.name == "wired.board.unsubscribe_boards" {
            self.receiveBoardUnsubscribeBoards(client: client, message: message)
        } else if message.name == "wired.file.list_directory" {
            App.filesController.listDirectory(client: client, message: message)
        } else if message.name == "wired.file.get_info" {
            App.filesController.getInfo(client: client, message: message)
        } else if message.name == "wired.file.preview_file" {
            App.filesController.previewFile(client: client, message: message)
        } else if message.name == "wired.file.create_directory" {
            App.filesController.createDirectory(client: client, message: message)
        } else if message.name == "wired.file.delete" {
            App.filesController.delete(client: client, message: message)
        } else if message.name == "wired.file.move" {
            App.filesController.move(client: client, message: message)
        } else if message.name == "wired.file.link" {
            App.filesController.link(client: client, message: message)
        } else if message.name == "wired.file.set_type" {
            App.filesController.setType(client: client, message: message)
        } else if message.name == "wired.file.set_comment" {
            App.filesController.setComment(client: client, message: message)
        } else if message.name == "wired.file.set_label" {
            App.filesController.setLabel(client: client, message: message)
        } else if message.name == "wired.file.set_executable" {
            App.filesController.setExecutable(client: client, message: message)
        } else if message.name == "wired.file.set_permissions" {
            App.filesController.setPermissions(client: client, message: message)
        } else if message.name == "wired.file.set_sync_policy" {
            App.filesController.setSyncPolicy(client: client, message: message)
        } else if message.name == "wired.file.subscribe_directory" {
            App.filesController.subscribeDirectory(client: client, message: message)
        } else if message.name == "wired.file.unsubscribe_directory" {
            App.filesController.unsubscribeDirectory(client: client, message: message)
        } else if message.name == "wired.file.search" {
            guard let query = message.string(forField: "wired.file.query") else {
                self.replyError(client: client, error: "wired.error.invalid_message", message: message)
                return
            }
            App.indexController.search(query: query, folder: message.string(forField: "wired.file.path"), client: client, message: message)
        } else if message.name == "wired.transfer.download_file" {
            self.receiveDownloadFile(client, message)
        } else if message.name == "wired.transfer.upload_file" {
            self.receiveUploadFile(client, message)
        } else if message.name == "wired.transfer.upload_directory" {
            self.receiveUploadDirectory(client, message)
        } else if message.name == "wired.settings.get_settings" {
            self.receiveGetSettings(client: client, message: message)
        } else if message.name == "wired.settings.set_settings" {
            self.receiveSetSettings(client: client, message: message)
        } else if message.name == "wired.tracker.get_categories" {
            self.receiveTrackerGetCategories(client: client, message: message)
        } else if message.name == "wired.tracker.get_servers" {
            self.receiveTrackerGetServers(client: client, message: message)
        } else if message.name == "wired.tracker.send_register" {
            self.receiveTrackerSendRegister(client: client, message: message)
        } else if message.name == "wired.tracker.send_update" {
            self.receiveTrackerSendUpdate(client: client, message: message)
        } else if message.name == "wired.banlist.get_bans" {
            self.receiveBanListGetBans(client: client, message: message)
        } else if message.name == "wired.banlist.add_ban" {
            self.receiveBanListAddBan(client: client, message: message)
        } else if message.name == "wired.banlist.delete_ban" {
            self.receiveBanListDeleteBan(client: client, message: message)
        } else if message.name == "wired.event.get_first_time" {
            self.receiveEventGetFirstTime(client: client, message: message)
        } else if message.name == "wired.event.get_events" {
            self.receiveEventGetEvents(client: client, message: message)
        } else if message.name == "wired.event.subscribe" {
            self.receiveEventSubscribe(client: client, message: message)
        } else if message.name == "wired.event.unsubscribe" {
            self.receiveEventUnsubscribe(client: client, message: message)
        } else if message.name == "wired.event.delete_events" {
            self.receiveEventDeleteEvents(client: client, message: message)
        } else if message.name == "wired.log.get_log" {
            App.logsController.getLog(client: client, message: message)
        } else if message.name == "wired.log.subscribe" {
            App.logsController.subscribe(client: client, message: message)
        } else if message.name == "wired.log.unsubscribe" {
            App.logsController.unsubscribe(client: client, message: message)
        } else if message.name == "wired.account.list_users" {
            self.receiveAccountListUsers(client: client, message: message)
        } else if message.name == "wired.account.list_groups" {
            self.receiveAccountListGroups(client: client, message: message)
        } else if message.name == "wired.account.read_user" {
            self.receiveAccountReadUser(client: client, message: message)
        } else if message.name == "wired.account.read_group" {
            self.receiveAccountReadGroup(client: client, message: message)
        } else if message.name == "wired.account.create_user" {
            self.receiveAccountCreateUser(client: client, message: message)
        } else if message.name == "wired.account.create_group" {
            self.receiveAccountCreateGroup(client: client, message: message)
        } else if message.name == "wired.account.change_password" {
            self.receiveAccountChangePassword(client: client, message: message)
        } else if message.name == "wired.account.edit_user" {
            self.receiveAccountEditUser(client: client, message: message)
        } else if message.name == "wired.account.edit_group" {
            self.receiveAccountEditGroup(client: client, message: message)
        } else if message.name == "wired.account.delete_user" {
            self.receiveAccountDeleteUser(client: client, message: message)
        } else if message.name == "wired.account.delete_group" {
            self.receiveAccountDeleteGroup(client: client, message: message)
        } else if message.name == "wired.account.subscribe_accounts" {
            self.receiveAccountSubscribeAccounts(client: client, message: message)
        } else if message.name == "wired.account.unsubscribe_accounts" {
            self.receiveAccountUnsubscribeAccounts(client: client, message: message)
        } else if message.name?.hasPrefix("wired.federation.") == true {
            self.receiveFederationMessage(client: client, message: message)
        } else {
            WiredSwift.Logger.warning("Message \(message.name ?? "unknow message") not implemented")
        }
    }
    // swiftlint:enable function_body_length

    // MARK: - Server info message

    func serverInfoMessage() -> P7Message {
        let message = P7Message(withName: "wired.server_info", spec: self.spec)

        message.addParameter(field: "wired.info.application.name", value: "Wired Server 3")
        message.addParameter(field: "wired.info.application.version", value: WiredServerVersion.marketingVersion)
        message.addParameter(field: "wired.info.application.build", value: WiredServerVersion.buildNumber)

        #if os(iOS)
        message.addParameter(field: "wired.info.os.name", value: "iOS")
        #elseif os(macOS)
        message.addParameter(field: "wired.info.os.name", value: "macOS")
        #else
        message.addParameter(field: "wired.info.os.name", value: "Linux")
        #endif

        message.addParameter(field: "wired.info.os.version", value: ProcessInfo.processInfo.operatingSystemVersionString)

        #if arch(arm64)
        message.addParameter(field: "wired.info.arch", value: "arm64")
        #elseif arch(x86_64)
        message.addParameter(field: "wired.info.arch", value: "x86_64")
        #else
        message.addParameter(field: "wired.info.arch", value: "unknown")
        #endif

        message.addParameter(field: "wired.info.supports_rsrc", value: false)
        message.addParameter(field: "wired.info.name", value: self.serverName)
        message.addParameter(field: "wired.info.description", value: self.serverDescription)

        if let bannerPath = bannerFilePath {
            if let data = readFileData(atPath: bannerPath) {
                message.addParameter(field: "wired.info.banner", value: data)
            }
        }

        message.addParameter(field: "wired.info.downloads", value: self.downloads)
        message.addParameter(field: "wired.info.uploads", value: self.uploads)
        message.addParameter(field: "wired.info.download_speed", value: self.downloadSpeed)
        message.addParameter(field: "wired.info.upload_speed", value: self.uploadSpeed)
        message.addParameter(field: "wired.info.start_time", value: self.startTime)
        message.addParameter(field: "wired.info.files.count", value: App.indexController.totalFilesCount)
        message.addParameter(field: "wired.info.files.size", value: App.indexController.totalFilesSize)

        return message
    }

    // MARK: - Network threads

    private func acceptThread() {
        do {
            let socket = try self.socket.accept()
            if !self.isRunning {
                try? socket.close()
                return
            }

            // SECURITY (FUZZ_002): Reject connections that would exceed the concurrent limit
            let currentPending: Int = pendingConnectionLock.withLock {
                pendingConnectionCount
            }
            let currentConnected = App.clientsController.connectedClientsSnapshot().count
            if currentPending + currentConnected >= maxConcurrentConnections {
                Logger.warning("Connection limit reached (\(maxConcurrentConnections)), dropping new connection")
                try? socket.close()
                return
            }

            pendingConnectionLock.withLock { pendingConnectionCount += 1 }

            // One thread per connection: shared queues only run 64 blocking tasks at a time, after
            // which neither new connections nor anything else in the server would be served.
            let thread = Foundation.Thread {
                // Counted as pending until it is registered or refused, never in both totals.
                var isPending = true
                func endPending() {
                    guard isPending else { return }
                    isPending = false
                    self.pendingConnectionLock.withLock { self.pendingConnectionCount -= 1 }
                }
                defer { endPending() }

                let p7Socket = P7Socket(socket: socket, spec: self.spec)
                if let bytes = TransfersController.firstBuffer { p7Socket.setReceiveBuffer(bytes: bytes) }
                // Nothing sent before login is large; the protocol specification is the biggest.
                p7Socket.incomingMessageLimit = Self.messageLimitBeforeLogin
                // Clients older than P7 1.4 share one key between both directions.
                p7Socket.requiresDirectionalKeys = self.configBool("security", "allow_older_clients") == false
                // Clients older than P7 1.5 have no post-quantum key exchange.
                p7Socket.requiresPostQuantumKeyExchange = self.configBool("security", "require_post_quantum") == true

                p7Socket.ecdh = self.ecdh
                let address = p7Socket.getClientIP()
                p7Socket.passwordProvider = SessionCredentials(users: App.usersController, federation: App.federationController, address: address ?? "")
                // SECURITY (A_009): Attach identity provider for TOFU
                p7Socket.identityProvider = self.serverIdentity

                let userID = App.usersController.nextUserID()
                let client = Client(userID: userID, socket: p7Socket)
                client.servingThread = Foundation.Thread.current

                // An address held back after too many failed logins may not try passwords in the
                // key exchange either: a successful exchange would tell it the password was right.
                if let address, self.isRateLimited(ip: address) {
                    Logger.warning("Connection refused for IP '\(address)': too many failed logins")
                    p7Socket.disconnect()
                    return
                }

                do {
                    try p7Socket.accept(
                        compression: self.serverCompression,
                        cipher: self.serverCipher,
                        checksum: self.serverChecksum
                    )

                    Logger.info("Connect from \(p7Socket.remoteAddress ?? "unknown")")

                    if self.serveLinkedServer(p7Socket, address) { return }

                    App.clientsController.addClient(client: client)
                    endPending()

                    client.state = .CONNECTED

                    if let limit = OlderClientNotice.Limit(directionalKeys: p7Socket.usesDirectionalKeys,
                                                           postQuantum: p7Socket.usesPostQuantumKeyExchange),
                       p7Socket.encryptionEnabled,
                       OlderClientNotice.shared.isDue(for: client.socket.remoteAddress ?? "?", limit: limit) {
                        Logger.warning("Client at \(client.socket.remoteAddress ?? "?") \(limit.explanation)")
                    }

                    self.clientLoop(client)

                } catch {
                    if p7Socket.rejectedPassword { self.noteRejectedPassword(p7Socket, address) }
                    p7Socket.disconnect()
                }
            }
            thread.name = "wired3.client"
            thread.stackSize = 1 << 20
            thread.start()

        } catch let error {
            if !self.isRunning {
                return
            }
            if let socketError = error as? Socket.Error {
                Logger.error(socketError.description)
            } else {
                Logger.error("Socket accept error: \(error.localizedDescription)")
            }
        }
    }

    /// Serves another server until it leaves: it is no user, and is never listed among them.
    /// - Returns: `false` when a user is there.
    private func serveLinkedServer(_ socket: P7Socket, _ address: String?) -> Bool {
        guard ReservedIdentifier.isReserved(socket.username) else { return false }
        if !isBanned(address) { App.federationController?.serve(socket) }
        socket.disconnect()
        return true
    }

    private func noteRejectedPassword(_ socket: P7Socket, _ address: String?) {
        if ReservedIdentifier.isReserved(socket.username) {
            App.federationController?.attempts.noteFailure(from: address ?? "")
        } else {
            noteFailedLogin(ip: address ?? "unknown", login: Self.clipped(socket.username, to: Self.clientInfoLengthLimit), nick: nil)
        }
    }

    private func clientLoop(_ client: Client) {
        while self.isRunning && client.socket.connected {
            Logger.debug("ClientLoop \(client.userID) before readMessage() interactive: \(client.socket.isInteractive())")

            guard let message = try? client.socket.readMessage() else { break }

            for delegate in delegates {
                delegate.receiveMessage(client: client, message: message)
            }

            if client.mustClose { break }
        }

        guard self.isRunning else { return }

        // Whatever ended the loop, the connection must be released and no longer counted.
        for delegate in delegates {
            delegate.clientDisconnected(client: client)
        }
    }
}

/// Says when an older client deserves a line in the log: once an hour per address and per
/// protection it lacks, so that a client that reconnects often does not fill the log.
final class OlderClientNotice {
    /// What a client lacks, and so which setting would refuse it.
    enum Limit: String {
        /// Before P7 1.4: both settings refuse it.
        case directionalKeys
        /// P7 1.4: only `require_post_quantum` refuses it.
        case postQuantum

        init?(directionalKeys: Bool, postQuantum: Bool) {
            if !directionalKeys { self = .directionalKeys } else if !postQuantum { self = .postQuantum } else { return nil }
        }

        var explanation: String {
            switch self {
            case .directionalKeys:
                return "speaks an older protocol: its connection is less well protected. "
                    + "Setting security.allow_older_clients = no, or security.require_post_quantum = yes, would refuse it."
            case .postQuantum:
                return "has no post-quantum key exchange. "
                    + "Setting security.require_post_quantum = yes would refuse it."
            }
        }
    }

    static let shared = OlderClientNotice()

    private var lastNotice: [String: Date] = [:]
    private let lock = NSLock()
    private let interval: TimeInterval
    private let capacity: Int

    init(interval: TimeInterval = 3600, capacity: Int = 1024) {
        self.interval = interval
        self.capacity = capacity
    }

    func isDue(for address: String, limit: Limit = .directionalKeys, now: Date = Date()) -> Bool {
        let address = "\(address) \(limit.rawValue)"
        lock.lock()
        defer { lock.unlock() }
        if let last = lastNotice[address], now.timeIntervalSince(last) < interval { return false }
        if lastNotice.count >= capacity {
            lastNotice = lastNotice.filter { now.timeIntervalSince($0.value) < interval }
            // Too many distinct addresses within the hour: stay quiet instead of growing.
            if lastNotice.count >= capacity { return false }
        }
        lastNotice[address] = now
        return true
    }
}
