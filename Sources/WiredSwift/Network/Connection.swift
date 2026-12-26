//
//  Connection.swift
//  Wired 3
//
//  Created by Rafael Warnault on 18/07/2019.
//  Copyright © 2019 Read-Write. All rights reserved.
//

import Foundation
#if canImport(Android)
import Android
#endif
import Dispatch
#if os(Windows)
import CWiredWindows
#endif

extension Notification.Name {
    /// Posted on the main queue just before a link connection begins disconnecting.
    public static let linkConnectionWillDisconnect     = Notification.Name("linkConnectionWillDisconnect")
    /// Posted on the main queue after the underlying socket has been closed.
    public static let linkConnectionDidClose           = Notification.Name("linkConnectionDidClose")
    /// Posted on the main queue after a successful reconnect.
    public static let linkConnectionDidReconnect       = Notification.Name("linkConnectionDidReconnect")
    /// Posted on the main queue when a reconnect attempt fails.
    public static let linkConnectionDidFailReconnect   = Notification.Name("linkConnectionDidFailReconnect")
}

public protocol ConnectionDelegate: class {
    func connectionDidConnect(connection: Connection)
    func connectionDidFailToConnect(connection: Connection, error: Error)
    func connectionDisconnected(connection: Connection, error: Error?)

    func connectionDidSendMessage(connection: Connection, message: P7Message)
    func connectionDidReceiveMessage(connection: Connection, message: P7Message)
    func connectionDidReceiveError(connection: Connection, message: P7Message)

    func connectionDidLogin(connection: Connection, message: P7Message)
    func connectionDidReceivePriviledges(connection: Connection, message: P7Message)
    /// Called when the server signals that the account was migrated from Wired 2.5 and the
    /// user must set a new password before continuing.  The client should present a password-
    /// change dialog and send `wired.account.change_password` before doing anything else.
    func connectionRequiresPasswordChange(connection: Connection)
}

public protocol ClientInfoDelegate: class {
    func clientInfoApplicationName(for connection: Connection) -> String?
    func clientInfoApplicationVersion(for connection: Connection) -> String?
    func clientInfoApplicationBuild(for connection: Connection) -> String?
}

public protocol ServerInfoDelegate: class {
    func serverInfoDidChange(for connection: Connection)
}

public extension ConnectionDelegate {
    // optional delegate methods
    func connectionDidConnect(connection: Connection) { }
    func connectionDidFailToConnect(connection: Connection, error: Error) { }
    func connectionDisconnected(connection: Connection, error: Error?) { }
    func connectionDidSendMessage(connection: Connection, message: P7Message) { }
    func connectionDidLogin(connection: Connection, message: P7Message) { }
    func connectionDidReceivePriviledges(connection: Connection, message: P7Message) { }
    func connectionRequiresPasswordChange(connection: Connection) { }
}

public extension ClientInfoDelegate {
    // optional delegate methods
    func clientInfoApplicationName(for connection: Connection) -> String? { return nil }
    func clientInfoApplicationVersion(for connection: Connection) -> String? { return nil }
    func clientInfoApplicationBuild(for connection: Connection) -> String? { return nil }
}

public extension ServerInfoDelegate {
    // optional delegate methods
    func serverInfoDidChange(for connection: Connection) {  }
}

/// High-level Wired protocol connection that manages the login handshake, ping keepalive,
/// and delegate fan-out for a single server session.
///
/// Create a `Connection` with a `P7Spec`, optionally supply a `ConnectionDelegate`, then
/// call `connect(withUrl:)` to perform the full handshake (client-info → set-user → login).
/// Set `interactive` to `false` before connecting if you want to drive the read loop yourself.
open class Connection: NSObject {
    enum ConnectionError: Error {
        case cannotReadMessage(_ message: String?)
        case cannotSetNick
        case cannotSetStatus
        case cannotSetIcon
    }

    public var spec: P7Spec
    public var url: Url!
    public var socket: P7Socket!
    public var delegates: [ConnectionDelegate] = []
    public var clientInfoDelegate: ClientInfoDelegate?
    public var serverInfoDelegate: ServerInfoDelegate?
    /// When `true` (the default) the connection starts a background read loop after connecting.
    /// Set to `false` before calling `connect(withUrl:)` if you intend to call `readMessage()` manually.
    public var interactive: Bool = true

    /// Monotonically-increasing counter used to tag each outgoing message with a unique transaction ID.
    public var transactionCounter: UInt32 = 1
    private let transactionLock = NSLock()

    public var userID: UInt32!
    public var userInfo: UserInfo?
    public var privileges: [String] = []

    public var nick: String     = "Swift Wired"
    public var status: String   = ""
    public var icon: String     = Wired.defaultUserIcon

    public var serverInfo: ServerInfo?

    /// SECURITY (A_009): TOFU trust handler forwarded to P7Socket during connect/reconnect.
    /// Set before calling connect(withUrl:). See P7Socket.serverTrustHandler for the signature.
    public var serverTrustHandler: ((String, Bool, Bool) -> Bool)?

    /// Forwarded to `P7Socket.postQuantumTrustHandler` during connect/reconnect.
    public var postQuantumTrustHandler: ((String?) -> Bool)?

    /// Forwarded to `P7Socket.requiresPostQuantumKeyExchange` during connect/reconnect.
    public var requiresPostQuantumKeyExchange = false

    /// `true` when the session keys of this connection also depend on a post-quantum secret.
    public var usesPostQuantumKeyExchange: Bool { self.socket?.usesPostQuantumKeyExchange ?? false }

    /// Fingerprint of the server's post-quantum identity key, if it proved one.
    public var serverPostQuantumFingerprint: String? { self.socket?.serverPostQuantumFingerprint }

    /// Where the delegates are called, and where the silence of the server is watched.
    ///
    /// The main queue by default. A program whose main thread runs neither `RunLoop.main` nor
    /// `dispatchMain()` (a library loaded by another program, a Windows application) must give a
    /// serial queue of its own before connecting: what waits on the main queue would never run,
    /// and would keep the connection and its messages in memory.
    public var deliveryQueue: DispatchQueue = .main

    /// Forwarded to `P7Socket.incomingMessageLimit` during connect/reconnect.
    public var incomingMessageLimit: UInt32?

    private var lastPingDate: Date!
    private let openingLock = NSLock()
    private var openingSocket: P7Socket?
    private var isAborted = false
    private var silenceWatch: DispatchSourceTimer?
    private let silenceWatchLock = NSLock()

    private var listener: DispatchWorkItem!
    private var earlyMessages: [P7Message] = []

    /// A compact human-readable identifier for this connection in the form `login@hostname:port`.
    public var URI: String {
        "\(self.url.login)@\(self.url.hostname):\(self.url.port)"
    }

    /// Creates a connection backed by the given protocol spec.
    ///
    /// - Parameters:
    ///   - spec: The `P7Spec` that describes message types and field definitions.
    ///   - delegate: An optional initial delegate; additional delegates can be added later via `addDelegate(_:)`.
    public init(withSpec spec: P7Spec, delegate: ConnectionDelegate? = nil) {
        self.spec = spec

        super.init()

        if let d = delegate {
            self.addDelegate(d)
        }
    }

    /// Registers a delegate if it is not already in the delegate list.
    ///
    /// - Parameter delegate: The object to add as a connection delegate.
    public func addDelegate(_ delegate: ConnectionDelegate) {
        if !delegates.contains(where: { $0 === delegate }) {
            self.delegates.append(delegate)
        }
        Logger.debug("Connection \(self) addDelegate : \(delegate) \(delegates.count)")
    }

    /// Removes a previously registered delegate.
    ///
    /// - Parameter delegate: The delegate to remove. No-op if the delegate is not registered.
    public func removeDelegate(_ delegate: ConnectionDelegate) {
        if let index = delegates.firstIndex(where: { $0 === delegate }) {
            delegates.remove(at: index)
        }
        Logger.debug("Connection \(self) removeDelegate : \(delegate) \(delegates.count)")
    }

//    public func connect(withUrl url: Url, cipher:P7Socket.CipherType = .ECDH_AES256_SHA256, compression:P7Socket.Compression = .DEFLATE, checksum:P7Socket.Checksum = .SHA2_256) -> Bool {
//        self.url    = url
//        self.socket = P7Socket(hostname: self.url.hostname, port: self.url.port, spec: self.spec)
//
//        self.socket.username    = url.login
//        self.socket.password    = url.password
//
//        self.socket.cipherType  = cipher
//        self.socket.compression = compression
//        self.socket.checksum    = checksum
//
//        if !self.socket.connect() {
//            for d in self.delegates {
//                DispatchQueue.main.async {
//                    if let error = self.socket.errors.first {
//                        d.connectionDidFailToConnect(connection: self, error: error)
//                    }
//                }
//            }
//            return false
//        }
//
//        for d in self.delegates {
//            DispatchQueue.main.async {
//                d.connectionDidConnect(connection: self)
//            }
//        }
//
//        if !self.clientInfo() {
//            return false
//        }
//
//        if !self.setUser() {
//            return false
//        }
//
//        if !self.login() {
//            return false
//        }
//
//        if self.interactive == true {
//            self.listen()
//        }
//
//        self.pingCheckTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true, block: { (timer) in
//            if let lpd = self.lastPingDate {
//                let interval = Date().timeIntervalSince(lpd)
//                if interval > 65 {
//                    Logger.error("Lost ping, server is probably down, disconnecting...")
//
//                    if self.isConnected() {
//                        self.disconnect()
//                    }
//                }
//            }
//        })
//
//        return true
//
//    }

    /// Opens the socket, performs the full Wired handshake, and (when `interactive` is `true`) starts the background read loop.
    ///
    /// The sequence is: TCP connect → `wired.client_info`, `wired.user.set_nick/status/icon` and `wired.send_login` sent together, then their answers read in order.
    /// Delegates receive `connectionDidConnect` before the handshake and `connectionDidLogin` after.
    ///
    /// - Parameters:
    ///   - url: The `Url` containing hostname, port, login, and password.
    ///   - cipher: Cipher suite to negotiate. Defaults to ECDH + ChaCha20-Poly1305.
    ///   - compression: Payload compression algorithm. Defaults to DEFLATE.
    ///   - checksum: Checksum algorithm for message integrity. Defaults to HMAC-SHA-256.
    /// - Throws: Any `Error` thrown by the socket or handshake steps. Delegates also receive
    ///   `connectionDidFailToConnect` when the initial TCP connect fails.
    public func connect(withUrl url: Url, cipher: P7Socket.CipherType = .ECDH_CHACHA20_POLY1305, compression: P7Socket.Compression = .DEFLATE, checksum: P7Socket.Checksum = .HMAC_256) throws {
        self.url    = url
        self.socket = P7Socket(hostname: self.url.hostname, port: self.url.port, spec: self.spec)

        self.socket.username    = url.login
        self.socket.password    = url.password

        self.socket.cipherType  = cipher
        self.socket.compression = compression
        self.socket.checksum    = checksum
        self.socket.serverTrustHandler = self.serverTrustHandler
        self.socket.postQuantumTrustHandler = self.postQuantumTrustHandler
        self.socket.requiresPostQuantumKeyExchange = self.requiresPostQuantumKeyExchange
        if let incomingMessageLimit { self.socket.incomingMessageLimit = incomingMessageLimit }
        try willOpen(self.socket)

        do {
            try self.socket.connect()
        } catch {
            for d in self.delegates {
                deliveryQueue.async {
                    d.connectionDidFailToConnect(connection: self, error: error)
                }
            }

            throw error
        }

        for d in self.delegates {
            deliveryQueue.async {
                d.connectionDidConnect(connection: self)
            }
        }

        try self.identifyAndLogin()

        if self.interactive == true {
            self.listen()
        }

        self.startSilenceWatch()
    }

    /// Tears down the current socket and re-runs the full connection and handshake sequence
    /// using the same URL and negotiated parameters.
    ///
    /// - Throws: Any `Error` thrown during socket reconnect or handshake.
    public func reconnect() throws {
        self.stopSilenceWatch()

        let cipher      = self.socket.cipherType
        let compression = self.socket.compression
        let checksum    = self.socket.checksum

        self.socket.disconnect()

        self.socket = P7Socket(hostname: self.url.hostname, port: self.url.port, spec: self.spec)

        self.socket.username    = self.url.login
        self.socket.password    = self.url.password

        self.socket.cipherType  = cipher
        self.socket.compression = compression
        self.socket.checksum    = checksum
        self.socket.serverTrustHandler = self.serverTrustHandler
        self.socket.postQuantumTrustHandler = self.postQuantumTrustHandler
        self.socket.requiresPostQuantumKeyExchange = self.requiresPostQuantumKeyExchange
        if let incomingMessageLimit { self.socket.incomingMessageLimit = incomingMessageLimit }
        try willOpen(self.socket)

        try self.socket.connect()
        try self.identifyAndLogin()

        if self.interactive == true {
            self.listen()
        }

        self.startSilenceWatch()
    }

    /// After this much silence the connection asks the server for a sign of life.
    static let silenceBeforePing: TimeInterval = 25
    /// After this much silence the server is taken for gone.
    static let silenceBeforeDisconnect: TimeInterval = 65

    /// What to do after `silence` seconds without a message from the server.
    enum SilenceAction: Equatable { case nothing, ping, disconnect }

    static func action(afterSilence silence: TimeInterval) -> SilenceAction {
        if silence > silenceBeforeDisconnect { return .disconnect }
        return silence > silenceBeforePing ? .ping : .nothing
    }

    /// Watches for a server that has gone silent.
    ///
    /// The server only speaks when something happens: on a quiet server a healthy connection
    /// hears nothing for minutes. So the connection asks for a sign of life itself before it
    /// concludes anything; it used to disconnect after 65 seconds of plain quiet.
    private func startSilenceWatch() {
        let timer = DispatchSource.makeTimerSource(queue: deliveryQueue)
        timer.schedule(deadline: .now() + 10, repeating: 10, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, let last = self.lastPingDate else { return }
            switch Self.action(afterSilence: Date().timeIntervalSince(last)) {
            case .nothing:
                break
            case .ping:
                if self.isConnected() {
                    _ = self.send(message: P7Message(withName: "wired.send_ping", spec: self.spec))
                }
            case .disconnect:
                Logger.error("Lost ping, server is probably down, disconnecting...")
                if self.isConnected() {
                    self.disconnect()
                }
            }
        }
        silenceWatchLock.lock()
        let previous = silenceWatch
        silenceWatch = timer
        silenceWatchLock.unlock()
        previous?.cancel()
        timer.resume()
    }

    private func stopSilenceWatch() {
        silenceWatchLock.lock()
        let watch = silenceWatch
        silenceWatch = nil
        silenceWatchLock.unlock()
        watch?.cancel()
    }

    /// Closes the connection, stops the background listener, and notifies all delegates on `deliveryQueue`.
    ///
    /// Idempotent — safe to call even if the socket is already `nil` or not connected.
    public func disconnect() {
        NotificationCenter.default.post(name: .linkConnectionWillDisconnect, object: self)

        self.stopSilenceWatch()
        self.lastPingDate = nil

        self.stopListening()

        // `socket` is an IUO and may legitimately be nil in some teardown / restore scenarios
        // (e.g. when transfers are resumed after app relaunch). Make disconnect idempotent.
        if self.socket != nil {
            self.socket.disconnect()
        }

        deliveryQueue.async {

            NotificationCenter.default.post(name: .linkConnectionDidClose, object: self)

            for d in self.delegates {
                d.connectionDisconnected(connection: self, error: nil)
            }
        }
    }

    /// Ends the connection from any thread, even while `connect(withUrl:)` is still at work on
    /// another: what waits for the server returns with an error, and nothing is taken from under
    /// it. The one who connected then calls `disconnect()`. A later `connect` fails at once.
    public func abort() {
        openingLock.lock()
        isAborted = true
        let opening = openingSocket
        openingLock.unlock()
        opening?.abort()
    }

    /// Makes `socket` the one `abort()` ends.
    private func willOpen(_ socket: P7Socket) throws {
        openingLock.lock()
        defer { openingLock.unlock() }
        guard !isAborted else { throw NetworkError.connectionAborted }
        openingSocket = socket
    }

    /// Returns `true` when the underlying socket reports it is connected.
    public func isConnected() -> Bool {
        return self.socket?.connected ?? false
    }

    /// The privileges a `wired.account.privileges` message grants: a yes/no privilege counts only when it says yes;
    /// the other fields (limits, colour) are kept as they are.
    static func grantedPrivileges(in message: P7Message) -> [String] {
        message.parameterKeys.filter { message.bool(forField: $0) != false }
    }

    /// Returns `true` if the given privilege key was granted in the server's account privileges message.
    ///
    /// - Parameter key: A Wired account privilege field name, e.g. `"wired.account.user.get_users"`.
    public func hasPrivilege(key: String) -> Bool {
        return self.privileges.contains(key)
    }

    /// Returns `true` if the account holds at least one administration-level privilege
    /// (settings, user management, log, banlist, or events).
    public func hasAdministrationPrivileges() -> Bool {
        return  self.hasPrivilege(key: "wired.account.settings.get_settings")   ||
                self.hasPrivilege(key: "wired.account.settings.set_settings")   ||
                self.hasPrivilege(key: "wired.account.user.get_users")          ||
                self.hasPrivilege(key: "wired.account.log.view_log")            ||
                self.hasPrivilege(key: "wired.account.banlist.get_bans")        ||
                self.hasPrivilege(key: "wired.account.events.view_events")
    }

    /// Stamps `message` with the next transaction ID, writes it to the socket, and notifies
    /// `connectionDidSendMessage` delegates on `deliveryQueue`.
    ///
    /// - Parameter message: The `P7Message` to send. The `wired.transaction` field is set automatically.
    /// - Returns: `true` on a successful socket write; `false` when not connected or the write fails.
    @discardableResult
    public func send(message: P7Message) -> Bool {
        if self.isConnected() {
            message.addParameter(field: "wired.transaction", value: nextTransaction())

            let r = self.socket.write(message)

            deliveryQueue.async {
                for d in self.delegates {
                    d.connectionDidSendMessage(connection: self, message: message)
                }
            }

            return r
        }
        return false
    }

    /// Reads and returns the next `P7Message` from the socket synchronously.
    ///
    /// Intended for use when `interactive` is `false` and the caller drives the read loop manually.
    ///
    /// - Returns: The next decoded `P7Message`.
    /// - Throws: Any socket or decoding error.
    public func readMessage() throws -> P7Message {
        return try self.socket.readMessage()
    }

    /// Sends a `wired.chat.join_chat` message for the specified chat room.
    ///
    /// - Parameter chatID: The numeric identifier of the chat room to join.
    /// - Returns: `true` if the message was sent successfully.
    public func joinChat(chatID: UInt32) -> Bool {
        let message = P7Message(withName: "wired.chat.join_chat", spec: self.spec)

        message.addParameter(field: "wired.chat.id", value: chatID)

        if !self.send(message: message) {
            return false
        }

        return true
    }

    private func listen() {
        self.stopListening()

        // we use a worker to ensure previous thread was terminated
        let earlyMessages = self.earlyMessages
        self.earlyMessages = []
        listener = DispatchWorkItem {
           earlyMessages.forEach(self.handleMessage)

           while self.interactive == true && self.socket.connected == true {
               do {
                   let message = try self.socket.readMessage()

                   if self.interactive == true {
                       self.handleMessage(message)
                   }
               } catch let error {
                   if self.isConnected() {
                       Logger.error("Connection lost while reading: \(error)")
                       self.disconnect()
                   }
               }
           }
        }

        DispatchQueue.global().async(execute: listener)
    }

    /// What the server said between the login and its reply, for a program that calls
    /// `readMessage()` itself (`interactive` is `false`): read these first. They are given once.
    public func takeEarlyMessages() -> [P7Message] {
        defer { earlyMessages = [] }
        return earlyMessages
    }

    /// Cancels the background read loop started by `connect(withUrl:)`.
    ///
    /// After calling this method no further delegate callbacks will be triggered by incoming messages.
    public func stopListening() {
        if let l = listener {
            l.cancel()
            listener = nil
        }
    }

    /// Returns a transaction identifier that no other message of this connection uses.
    internal func nextTransaction() -> UInt32 {
        transactionLock.lock()
        defer { transactionLock.unlock() }
        let transaction = transactionCounter
        transactionCounter += 1
        return transaction
    }

    internal func handleMessage(_ message: P7Message) {
        self.lastPingDate = Date()

        switch message.name {
        case "wired.send_ping":
            self.pingReply()

        case "wired.error":
            for d in self.delegates {
                deliveryQueue.async {
                    d.connectionDidReceiveError(connection: self, message: message)
                }
            }

        default:
            if message.name == "wired.server_info" {
                self.serverInfo = ServerInfo(message: message)

                deliveryQueue.async {
                    if let d = self.serverInfoDelegate {
                        d.serverInfoDidChange(for: self)
                    }
                }
            }

            for d in self.delegates {
                deliveryQueue.async {
                    d.connectionDidReceiveMessage(connection: self, message: message)
                }
            }
        }
    }

    internal func pingReply() {
        _ = self.send(message: P7Message(withName: "wired.ping", spec: self.spec))

        self.lastPingDate = Date()
    }

    private func sendNick() {
        let message = P7Message(withName: "wired.user.set_nick", spec: self.spec)

        message.addParameter(field: "wired.user.nick", value: self.nick)

        _ = self.send(message: message)
    }

    private func sendStatus() {
        let message = P7Message(withName: "wired.user.set_status", spec: self.spec)

        message.addParameter(field: "wired.user.status", value: self.status)

        _ = self.send(message: message)
    }

    private func sendIcon() {
        let message = P7Message(withName: "wired.user.set_icon", spec: self.spec)

        message.addParameter(field: "wired.user.icon", value: Data(base64Encoded: self.icon, options: .ignoreUnknownCharacters))

        _ = self.send(message: message)
    }

    /// Sends everything the server needs to open the session, then reads its answers.
    ///
    /// The server handles the requests in the order received and answers each one, so nothing
    /// is gained by waiting for an answer before sending the next request: on a distant server
    /// each wait costs a full round trip.
    private func identifyAndLogin() throws {
        self.sendClientInfo()
        self.sendNick()
        self.sendStatus()
        self.sendIcon()
        self.sendLogin()

        self.serverInfo = ServerInfo(message: try self.socket.readMessage())

        // Answers to the nick, the status and the icon.
        for _ in 0..<3 {
            try self.socket.readMessage()
        }

        try self.readLogin()
    }

    private func sendLogin() {
        let message = P7Message(withName: "wired.send_login", spec: self.spec)

        message.addParameter(field: "wired.user.login", value: self.url!.login)

        var password = "".sha256()

        if let pass = self.url?.password, !pass.isEmpty {
            password = self.url!.password.sha256()
        }

        message.addParameter(field: "wired.user.password", value: password)

        _ = self.send(message: message)
    }

    private func readLogin() throws {
        let response = try self.readLoginReply(named: "wired.login")

        if let uid = response.uint32(forField: "wired.user.id") {
            self.userID = uid
        }

        let needsPasswordChange = response.bool(forField: "wired.user.password_must_change") ?? false

        deliveryQueue.async {
            for d in self.delegates {
                d.connectionDidLogin(connection: self, message: response)
                if needsPasswordChange {
                    d.connectionRequiresPasswordChange(connection: self)
                }
            }
        }

        // read account priviledges
        let privilegesMessage = try self.readLoginReply(named: "wired.account.privileges")

        self.privileges = Connection.grantedPrivileges(in: privilegesMessage)

        deliveryQueue.async {
            for d in self.delegates {
                d.connectionDidReceivePriviledges(connection: self, message: privilegesMessage)
            }
        }
    }

    /// Reads the expected reply, or the refusal sent instead.
    ///
    /// Some servers may already notify the client of other users' activity at this point: these
    /// messages are handled once the login is complete.
    private func readLoginReply(named name: String) throws -> P7Message {
        while true {
            let message = try self.socket.readMessage()
            if [name, "wired.error", "wired.banned"].contains(message.name) { return message }
            self.earlyMessages.append(message)
        }
    }

    private func sendClientInfo() {
        let message = P7Message(withName: "wired.client_info", spec: self.spec)
        let applicationInfo = WiredApplicationInfo.current().overriding(
            name: self.clientInfoDelegate?.clientInfoApplicationName(for: self),
            version: self.clientInfoDelegate?.clientInfoApplicationVersion(for: self),
            build: self.clientInfoDelegate?.clientInfoApplicationBuild(for: self)
        )

        if let value = applicationInfo.name {
            message.addParameter(field: "wired.info.application.name", value: value)
        }

        if let value = applicationInfo.version {
            message.addParameter(field: "wired.info.application.version", value: value)
        }

        if let value = applicationInfo.build {
            message.addParameter(field: "wired.info.application.build", value: value)
        }

        #if os(iOS)
        message.addParameter(field: "wired.info.os.name", value: "iOS")
        #elseif os(macOS)
        message.addParameter(field: "wired.info.os.name", value: "macOS")
        #elseif os(visionOS)
        message.addParameter(field: "wired.info.os.name", value: "visionOS")
        #elseif os(Windows)
        message.addParameter(field: "wired.info.os.name", value: "Windows")
        #elseif os(Android)
        message.addParameter(field: "wired.info.os.name", value: "Android")
        #else
        message.addParameter(field: "wired.info.os.name", value: "Linux")
        #endif

        message.addParameter(field: "wired.info.os.version", value: ProcessInfo.processInfo.operatingSystemVersionString)
        message.addParameter(field: "wired.info.arch", value: machineArchitecture())
        message.addParameter(field: "wired.info.supports_rsrc", value: false)

        _ = self.send(message: message)
    }

    // MARK: -

    private func machineArchitecture() -> String {
        #if os(Windows)
        switch wired_win_native_arm64() {
        case 1: return "arm64"
        case 0: return "x86_64"
        default: return "unknown"
        }
        #else
        var systemInfo = utsname()
        uname(&systemInfo)

        let machine = withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }

        return machine
        #endif
    }
}

/// Strongly-typed network errors that the P7 socket layer can surface instead of raw `errno` values.
public enum NetworkError: Error, Equatable {

    // MARK: - DNS / Address resolution

    case dnsFailure(host: String, code: Int32)
    case invalidAddress(host: String)
    case unsupportedAddressFamily

    // MARK: - Connection lifecycle

    case connectionRefused(host: String, port: Int)
    case connectionTimedOut(host: String, port: Int)
    case hostUnreachable(host: String)
    case networkUnreachable
    case connectionReset
    case connectionAborted
    case alreadyConnected
    case notConnected

    // MARK: - Socket state

    case socketClosed
    case socketNotOpen
    case brokenPipe
    case shutdown

    // MARK: - IO

    case readFailed(errno: Int32)
    case writeFailed(errno: Int32)
    case interrupted

    // MARK: - TLS / Security (si tu ajoutes TLS plus tard)

    case tlsHandshakeFailed
    case tlsInvalidCertificate
    case tlsCertificateExpired

    // MARK: - Timeout / Flow

    case readTimedOut
    case writeTimedOut

    // MARK: - Resource / System

    case noFileDescriptors
    case noMemory
    case permissionDenied

    // MARK: - Application / Protocol

    case invalidResponse
    case protocolViolation(reason: String)
    case payloadTooLarge

    // MARK: - Fallback

    case unknown(errno: Int32)
}

extension NetworkError {

    static func fromErrno(
        _ errno: Int32,
        host: String,
        port: Int
    ) -> NetworkError {

        switch errno {

        // Connection
        case ECONNREFUSED:
            return .connectionRefused(host: host, port: port)

        case ETIMEDOUT:
            return .connectionTimedOut(host: host, port: port)

        case ENETUNREACH:
            return .networkUnreachable

        case EHOSTUNREACH:
            return .hostUnreachable(host: host)

        case ECONNRESET:
            return .connectionReset

        case ECONNABORTED:
            return .connectionAborted

        case EISCONN:
            return .alreadyConnected

        case ENOTCONN:
            return .notConnected

        // IO
        case EPIPE:
            return .brokenPipe

        case EINTR:
            return .interrupted

        // Permissions / resources
        case EACCES:
            return .permissionDenied

        case EMFILE, ENFILE:
            return .noFileDescriptors

        case ENOMEM:
            return .noMemory

        // Fallback
        default:
            return .unknown(errno: errno)
        }
    }
}

extension NetworkError: LocalizedError {

    public var errorDescription: String? {
        switch self {

        case .dnsFailure(let host, _):
            return "DNS resolution failed for \(host)"

        case .connectionRefused(let host, let port):
            return "Connection refused by \(host):\(port)"

        case .connectionTimedOut(let host, let port):
            return "Connection to \(host):\(port) timed out"

        case .hostUnreachable(let host):
            return "Host \(host) is unreachable"

        case .networkUnreachable:
            return "Network is unreachable"

        case .brokenPipe:
            return "Connection closed by peer"

        case .permissionDenied:
            return "Permission denied"

        case .notConnected:
            return "Socket is not connected"

        case .unknown(let errno):
            return "Unknown network error (errno \(errno))"

        default:
            return "Network error"
        }
    }
}
