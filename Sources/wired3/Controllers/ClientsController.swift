//
//  ClientsController.swift
//  WiredSwift
//
//  Created by Rafael Warnault on 20/04/2021.
//

import Foundation
import WiredSwift

/// Tracks all currently connected `Client` sessions by their session user ID.
///
/// All mutations are protected by a read-write lock so that the registry can
/// be read concurrently from multiple threads.
public class ClientsController {
    var connectedClients: [UInt32: Client] = [:]
    var clientsLock: Lock = Lock()

    /// Returns the connected client with the given session user ID, or `nil` if not connected.
    ///
    /// - Parameter userID: The session user ID assigned at login.
    /// - Returns: The matching `Client`, or `nil`.
    public func user(withID userID: UInt32) -> Client? {
        self.clientsLock.concurrentlyRead {
            self.connectedClients[userID]
        }
    }

    /// Registers a newly connected client in the session registry.
    ///
    /// - Parameter client: The client to register.
    public func addClient(client: Client) {
        self.clientsLock.exclusivelyWrite {
            self.connectedClients[client.userID] = client
        }
        // Logger must NOT be called inside the write-lock: loggerDidLog →
        // broadcastEntry → connectedClientsSnapshot() would try to re-acquire
        // the same lock on the same thread, causing a deadlock.
        WiredSwift.Logger.debug("Client \(client.userID) added — connected: \(self.connectedClientsSnapshot().count)")
    }

    /// Disconnects `client` and removes it from the session registry.
    ///
    /// - Parameter client: The client to remove.
    public func removeClient(client: Client) {
        client.flush(timeout: 2)
        client.socket.disconnect()

        self.clientsLock.exclusivelyWrite {
            self.connectedClients[client.userID] = nil
        }
        // Same re-entrancy risk as addClient — keep Logger calls outside the lock.
        WiredSwift.Logger.debug("Client \(client.userID) removed — connected: \(self.connectedClientsSnapshot().count)")
    }

    /// Queues `message` for every currently connected client.
    ///
    /// - Parameter message: The P7 message to broadcast.
    public func broadcast(message: P7Message) {
        for client in self.broadcastRecipients() {
            App.serverController.send(message: message, client: client)
        }
    }

    /// Who a broadcast goes to: sessions that have logged in, and nobody else.
    ///
    /// A session is registered as soon as its encrypted channel is up, before it has given a
    /// login. Until then it must not learn who is online, and a message it did not ask for
    /// would land in the middle of its login exchange, where older clients take the next
    /// message for the answer to their login.
    func broadcastRecipients() -> [Client] {
        self.connectedClientsSnapshot().filter { $0.state == .LOGGED_IN }
    }

    /// Returns a point-in-time snapshot of all connected clients.
    ///
    /// Safe to iterate outside the lock because the returned array is a value copy.
    ///
    /// - Returns: An array of all currently connected `Client` instances.
    public func connectedClientsSnapshot() -> [Client] {
        self.clientsLock.concurrentlyRead {
            Array(self.connectedClients.values)
        }
    }

    /// Returns the logins of users who are really present, ignoring accounts that are only
    /// connected through a transfer or sync session.
    public func presentLogins() -> Set<String> {
        Set(connectedClientsSnapshot().filter(isPresent).compactMap { $0.user?.username })
    }

    /// Whether `client` is a session its user can see: it displays messages or joined a chat.
    func isPresent(_ client: Client) -> Bool {
        client.state == .LOGGED_IN
            && (client.offlinePublicKey != nil || !App.chatsController.chats(containingUserID: client.userID).isEmpty)
    }

    /// Returns the sessions of `login` able to display offline messages.
    func messagingClients(withLogin login: String) -> [Client] {
        connectedClientsSnapshot().filter {
            $0.state == .LOGGED_IN && $0.offlinePublicKey != nil && $0.user?.username == login
        }
    }
}
