import Foundation
import WiredSwift

/// Who wrote what a linked server shares. It is believed about its own users and those of a third server,
/// never about those of this one: for these, what they sent is remembered here.
extension FederationController {
    /// Says for good who wrote these, among those said to be from here.
    /// - Parameter peer: Fingerprint of the server that says so.
    func verify(_ boards: inout RemoteBoards, from peer: String) {
        let claimed = boards.threads.values.filter { $0.author.claimed != nil }.map(\.uuid)
        let written = known(claimed, on: peer)
        boards.changeThreads { self.verify(&$0, written[$0.uuid]) }
    }

    func verify(_ header: inout ThreadHeader, from peer: String) {
        verify(&header, header.author.claimed == nil ? nil : known([header.uuid], on: peer)[header.uuid])
    }

    private func verify(_ header: inout ThreadHeader, _ written: WrittenText?) {
        guard let written = verify(&header.author, written) else { return }
        header.nick = written.nick
        header.author.isChanged = !written.holds(.subject, header.subject)
    }

    func verify(_ posts: inout [RelayedPost], from peer: String) {
        let written = known(posts.filter { $0.author.claimed != nil }.map(\.uuid), on: peer)
        for index in posts.indices {
            guard let written = verify(&posts[index].author, written[posts[index].uuid]) else { continue }
            posts[index].nick = written.nick
            posts[index].author.isChanged = !written.holds(.text, posts[index].text)
            if !written.holds(.icon, posts[index].icon) { posts[index].icon = Data() }
        }
    }

    /// - Returns: What was written here, when the author is a user of this server.
    private func verify(_ author: inout RemoteAuthor, _ written: WrittenText?) -> WrittenText? {
        // Nobody of this server is named by another one: it would have to give their identifier.
        author.server = originName(author.server)
        author.user = author.claimed != nil && author.claimed == written?.user ? author.claimed : nil
        return author.user == nil ? nil : written
    }

    /// The text of a thread, whose author is in its header.
    func verify(_ thread: inout RelayedThread, of header: ThreadHeader, from peer: String) {
        verify(&thread.posts, from: peer)
        guard header.author.user != nil, let written = known([header.uuid], on: peer)[header.uuid] else { return }
        thread.isChanged = !written.holds(.text, thread.text)
        if !written.holds(.icon, thread.icon) { thread.icon = Data() }
    }

    private func known(_ uuids: [String], on peer: String) -> [String: WrittenText] {
        do {
            return try store.written(uuids, on: peer)
        } catch {
            // Without a proof, they are said to be from the other server.
            Logger.error("Cannot read what was written on a linked server: \(error)")
            return [:]
        }
    }

    /// The name of a third server as a linked one gives it, unless it is that of this one.
    func originName(_ name: String?) -> String? {
        guard let name = name.map({ LinkLimits.line($0) }), !name.isEmpty, name.lowercased() != ownName.lowercased() else { return nil }
        return name
    }
}
