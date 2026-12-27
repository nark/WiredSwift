//
//  BoardOwnership.swift
//  wired3
//

import Foundation

/// Whose a thread or a reply of the boards is.
///
/// An account is one person, but for `guest`: anyone without an account uses it. A nickname tells
/// guests apart on the screen, but anyone can take it: it gives no right.
enum BoardOwnership {
    static let sharedAccount = "guest"
    /// The rights over one's own threads and replies.
    static let privileges: Set<String> = ["wired.account.board.edit_own_threads_and_posts", "wired.account.board.delete_own_threads_and_posts"]

    /// Whether to show it to `username`, called `nick` now, as their own: an own message is read and names nobody.
    static func isShownAsOwn(login: String, nick: String, to username: String, called currentNick: String?) -> Bool {
        login == username && (username != sharedAccount || nick == currentNick)
    }

    /// Whether `username` may use, on what `login` wrote, their rights over their own threads and replies.
    static func givesRights(login: String, to username: String) -> Bool {
        login == username && hasRights(username)
    }

    static func hasRights(_ username: String) -> Bool { username != sharedAccount }
}
