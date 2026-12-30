//
//  Client.swift
//  WiredSwift
//
//  Created by Rafael Warnault on 24/04/2021.
//

import Foundation
import WiredSwift

/// Represents an active client TCP session connected to the Wired server.
///
/// A `Client` is created when a new connection is accepted and is torn down
/// when the connection closes. It tracks authentication state, the associated
/// `User` account, the underlying `P7Socket`, and any ongoing file `Transfer`.
public class Client {
    /// Authentication and lifecycle state for a connected client session.
    public enum State: UInt32 {
        /// TCP connection accepted; no handshake messages exchanged yet.
        case CONNECTED          = 0
        /// Client has sent its `wired.client_info` message.
        case GAVE_CLIENT_INFO
        /// Login completed; client is fully authenticated.
        case LOGGED_IN
        /// Connection has been closed.
        case DISCONNECTED
    }

    public var ip: String?
    public var host: String?
    public var nick: String?
    /// What the others see, never the login.
    var shownNick: String { nick ?? "User \(userID)" }
    public var status: String?
    public var icon: Data?
    public var idle: Bool = false
    public var idleTime: Date?
    public var loginTime: Date?
    public var state: State = .DISCONNECTED

    public var userID: UInt32
    public var user: User?
    public var socket: P7Socket
    /// Read by every thread that tells what a user is doing.
    public private(set) var transfer: Transfer? {
        get { transferLock.withLock { currentTransfer } }
        set { transferLock.withLock { currentTransfer = newValue } }
    }
    private let transferLock = NSLock()
    private var currentTransfer: Transfer?
    /// Messages are sent from here, in order, so that a client that reads slowly or not at all
    /// only delays itself.
    private let outbox = DispatchQueue(label: "fr.read-write.wired3.client-outbox")
    private let pendingLock = NSCondition()
    private var pendingMessages = 0
    private static let maxPendingMessages = 5000
    private static let replyBacklog = 500
    /// Set when the connection cannot be used any more, for example after an interrupted transfer.
    var mustClose = false
    /// Thread serving this connection.
    var servingThread: Foundation.Thread?
    public var isSubscribedToAccounts: Bool = false
    public var isSubscribedToBoards: Bool = false
    public var isSubscribedToEvents: Bool = false
    public var isSubscribedToLog: Bool = false
    /// Key registered by this session for offline messages. Only sessions that display
    /// messages register one: transfer and sync connections of the same account do not.
    public var offlinePublicKey: Data?
    /// The numeric color value of the user's account, or `0` if not set.
    ///
    /// Derived from `user.color`; used to tint the user's name in the client UI.
    public var accountColor: UInt32 {
        UInt32(user?.color ?? "") ?? 0
    }

    public var applicationName = ""
    public var applicationVersion = ""
    public var applicationBuild = ""
    public var osName = ""
    public var osVersion = ""
    public var arch = ""
    public var supportsRsrc = false

    /// Creates a new `Client` for an incoming connection.
    ///
    /// - Parameters:
    ///   - userID: Server-assigned numeric identifier unique to this session.
    ///   - socket: The authenticated P7 socket wrapping the TCP connection.
    public init(userID: UInt32, socket: P7Socket) {
        self.userID = userID
        self.socket = socket
    }

    // MARK: - Sending

    /// Queues `message`. Returns `false` if the client is gone or busy with a transfer.
    func send(_ message: P7Message) -> Bool {
        LeafLock.checkNoneIsHeld()
        guard transfer == nil, !mustClose, socket.connected else { return false }

        pendingLock.lock()
        if Foundation.Thread.current === servingThread {
            // Long replies wait for the client instead of piling up in memory.
            while pendingMessages >= Self.replyBacklog { pendingLock.wait() }
        } else if pendingMessages >= Self.maxPendingMessages {
            pendingLock.unlock()
            Logger.warning("Client \(userID) does not read its messages, disconnecting")
            mustClose = true
            socket.abort()
            return false
        }
        pendingMessages += 1
        pendingLock.unlock()

        outbox.async { [self] in
            _ = write(message)
            pendingLock.lock()
            pendingMessages -= 1
            pendingLock.broadcast()
            pendingLock.unlock()
        }
        return true
    }

    /// Sends `message` after the queued ones and returns whether it was written.
    func sendAndWait(_ message: P7Message) -> Bool {
        outbox.sync { write(message) }
    }

    /// Waits for queued messages to leave, at most `timeout` seconds.
    func flush(timeout: TimeInterval) {
        let done = DispatchSemaphore(value: 0)
        outbox.async { done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    /// Starts or ends a transfer. Earlier messages are sent first; none is sent during a
    /// transfer, where it would end up in the middle of the file.
    func setTransfer(_ transfer: Transfer?) {
        outbox.sync { self.transfer = transfer }
    }

    private func write(_ message: P7Message) -> Bool {
        guard transfer == nil, socket.connected else { return false }
        // Sending a log entry must not itself produce entries to send.
        let isLogEntry = message.name == "wired.log.message"
        if isLogEntry { Foundation.Thread.current.threadDictionary[LogsController.sendingKey] = true }
        defer { if isLogEntry { Foundation.Thread.current.threadDictionary.removeObject(forKey: LogsController.sendingKey) } }
        return socket.write(message)
    }
}
