import Foundation
import WiredSwift

/// Reports about what is written on the boards of other servers. They go to those who look after this
/// one, who may hide the branch or speak with the administrator of the other.
extension FederationController {
    /// Name of a chat of another server, with that of the server.
    func title(ofChat chat: UInt32) -> String? {
        read { state in
            guard let chat = state.chat.remote[chat],
                  let server = state.links.values.first(where: { $0.server.fingerprints.identity == chat.peer })?.server else { return nil }
            return Self.fullNick(chat.name, of: server.name)
        }
    }

    /// Completes a report about a thread of another server, or one of its posts.
    /// - Parameter completion: Called later, from another thread. Its argument is `nil` when there is no
    ///   such post.
    /// - Returns: `false` when the thread is not one that this user reads in a branch.
    func completes(_ report: Report, onThread thread: String, _ message: P7Message, _ user: User, from client: Client,
                   then completion: @escaping (Report?) -> Void) -> Bool {
        guard user.hasPrivilege(name: "wired.account.board.read_boards"), let thread = LinkLimits.uuid(thread),
              let branch = branches.first(where: { $0.boards.threads[thread] != nil && $0.canRead(user) }),
              let header = branch.boards.threads[thread] else { return false }
        let post = message.uuid(forField: "wired.board.post").map { LinkLimits.uuid($0) ?? "" }
        var report = report
        report.origin = branch.server(of: header.author)
        report.place = "boards, \(branch.path(of: header.board)), thread “\(header.subject)”"
        read(thread, in: branch, for: client) { content in
            // Without the other server, there is only the word of whoever reports.
            guard let content else { return completion(report) }
            report.isQuoteFromServer = true
            if let post {
                guard let post = content.posts.first(where: { $0.uuid == post }) else { return completion(nil) }
                (report.nick, report.quote, report.origin) = (post.nick, post.text, branch.server(of: post.author))
            } else {
                (report.nick, report.quote) = (header.nick, content.text)
            }
            completion(report)
        }
        return true
    }
}
