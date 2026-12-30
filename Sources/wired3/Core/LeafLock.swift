import Foundation

/// A lock under which nothing is done but reading and changing memory.
///
/// Two threads that each hold a lock and want that of the other wait for ever, and all the users with them.
/// This cannot happen with locks under which no other is taken. The rule, for the links with other servers,
/// the chats and those who are in them:
///
/// 1. `FederationController.work`, where the changes of the links happen one after the other;
/// 2. `FederationController.sharedWithLock`;
/// 3. the lock of the boards, held while they are written in the database;
/// 4. at the end, one alone: that of the state of the federation, of the list of the chats, of who is in a
///    chat, of who is invited, or those inside a connection (`OutgoingLink`, `IncomingLink`, `Client`...).
///
/// A thread that has one takes only those that come after. Under those of the last line, which are
/// `LeafLock` where many use them, nothing is written in the database, no message is sent, nothing is logged
/// (that sends to those who follow the log) and no closure from elsewhere is called: take what is needed,
/// leave, then act. What must be sent in the order of the changes is given to a queue under the lock, which
/// waits for nobody, and sent from there: see `FederationController.later`.
///
/// Debug builds stop where the rule is broken.
final class LeafLock {
    private let lock = NSLock()

    func callAsFunction<T>(_ body: () throws -> T) rethrows -> T {
        #if DEBUG
        Self.checkNoneIsHeld()
        lock.lock()
        Foundation.Thread.current.threadDictionary[Self.key] = true
        defer {
            Foundation.Thread.current.threadDictionary.removeObject(forKey: Self.key)
            lock.unlock()
        }
        #else
        lock.lock()
        defer { lock.unlock() }
        #endif
        return try body()
    }

    /// Call before taking another lock, writing in the database or sending.
    static func checkNoneIsHeld(_ place: StaticString = #function) {
        #if DEBUG
        precondition(Foundation.Thread.current.threadDictionary[key] == nil, "\(place) called under a lock that must be the last: see LeafLock")
        #endif
    }

    #if DEBUG
    private static let key = "fr.read-write.wired3.leaf-lock"
    #endif
}
