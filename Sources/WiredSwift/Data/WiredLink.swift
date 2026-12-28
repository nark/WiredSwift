//
//  WiredLink.swift
//  WiredSwift
//

import Foundation

/// A link to something on a Wired server, as people share it in a chat or a private message: a
/// thread of the boards, or a post in it, or a file or a folder. One rule for every client:
/// `Tests/WiredSwiftTests/Fixtures/links.json` tells it case by case, for those that are not
/// written in Swift too.
///
/// - A thread: `wired3:///?board=Restoration&thread=<UUID>&post=<UUID>` (`post` is optional). The
///   board is there because a thread asked by its identifier comes without its subject or author.
/// - A file or a folder: `wired3:///Archives/a.pdf`, as before.
/// - Without a server, as above, it is on the server where it was said. With one,
///   `wired3://wired.read-write.fr:4871/?…`, it can be shared outside Wired.
/// - A link that carries a login or a password is not a shared item.
///
/// Nothing of the thing itself travels with the link: each reader's client asks the server for it,
/// with the reader's own rights.
public struct WiredLink: Hashable, Sendable {
    public enum Target: Hashable, Sendable {
        case thread(board: String?, thread: String, post: String?)
        case file(path: String)
    }

    public let target: Target
    /// "host" or "host:port"; nil for the server the link was said on.
    public let server: String?

    public init(_ target: Target, server: String? = nil) {
        self.target = target
        let server = server?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.server = server?.isEmpty == false ? server : nil
    }

    public init?(_ string: String) {
        let string = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: string),
              let scheme = components.scheme?.lowercased(), scheme == "wired3" || scheme == "wired",
              components.user == nil, components.password == nil else { return nil }

        var server = components.host ?? ""
        if !server.isEmpty, let port = components.port { server += ":\(port)" }

        let items = components.queryItems ?? []
        func value(_ name: String) -> String? {
            let found = items.first { $0.name.lowercased() == name }?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
            return found?.isEmpty == false ? found : nil
        }

        if let thread = value("thread") {
            guard Self.isIdentifier(thread) else { return nil }
            let post = value("post")
            if let post, !Self.isIdentifier(post) { return nil }
            // Boards are named without a leading slash: "Old Macs/Classic".
            let board = value("board")
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
                .flatMap { $0.isEmpty ? nil : $0 }
            self.init(.thread(board: board, thread: thread.uppercased(), post: post?.uppercased()), server: server)
            return
        }

        let path = Self.normalizedPath(components.percentEncodedPath.removingPercentEncoding ?? components.path)
        guard path != "/", !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        self.init(.file(path: path), server: server)
    }

    /// The link, ready to be said.
    public var string: String {
        let start = "wired3://" + (server ?? "")
        switch target {
        case let .thread(board, thread, post):
            var query: [String] = []
            if let board { query.append("board=" + Self.encoded(board)) }
            query.append("thread=" + thread)
            if let post { query.append("post=" + post) }
            return start + "/?" + query.joined(separator: "&")
        case let .file(path):
            return start + Self.encoded(path)
        }
    }

    /// The same link without its server: as it is said on that server.
    public var onItsServer: WiredLink { WiredLink(target) }

    /// The line said in a chat to talk about something: its title, a dash and the link. Old clients
    /// show it as it is; new ones replace it with a card.
    public static func line(title: String?, link: WiredLink) -> String {
        let title = (title ?? "")
            .components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? link.string : "\(title) \(dash) \(link.string)"
    }

    /// A message cut into its text and the things it shares, in order. A shared thing is a line that
    /// is only a link, or a title, a dash and a link. A link inside a sentence stays text.
    public enum Piece: Equatable, Sendable {
        case text(String)
        case shared(title: String?, link: WiredLink)
    }

    public static func pieces(of message: String) -> [Piece] {
        guard message.contains("wired") else { return [.text(message)] }
        var pieces: [Piece] = []
        var text: [String] = []
        func flush() {
            let joined = text.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !joined.trimmingCharacters(in: .whitespaces).isEmpty { pieces.append(.text(joined)) }
            text.removeAll()
        }
        for line in message.components(separatedBy: "\n") {
            if let shared = sharedLine(line) {
                flush()
                pieces.append(.shared(title: shared.title, link: shared.link))
            } else {
                text.append(line)
            }
        }
        flush()
        return pieces.isEmpty ? [.text(message)] : pieces
    }

    // MARK: -

    private static let dash = "—"

    private static func sharedLine(_ line: String) -> (title: String?, link: WiredLink)? {
        let line = line.trimmingCharacters(in: .whitespaces)
        // The link is the whole line, or what follows the last dash: a link has no spaces, so no
        // dash, while a title or a file name may hold "wired" anywhere.
        let separator = " \(dash) "
        let split = line.range(of: separator, options: .backwards)
        let address = split.map { String(line[$0.upperBound...]) } ?? line
        guard !address.contains(where: { $0.isWhitespace }), let link = WiredLink(address) else { return nil }
        guard let split else { return (nil, link) }
        let title = line[..<split.lowerBound].trimmingCharacters(in: .whitespaces)
        return (title.isEmpty ? nil : title, link)
    }

    private static func isIdentifier(_ value: String) -> Bool {
        UUID(uuidString: value) != nil
    }

    private static func normalizedPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("/") ? trimmed : "/" + trimmed
    }

    private static let allowed: CharacterSet = {
        var set = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        set.insert(charactersIn: "-._~/")
        return set
    }()

    private static func encoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
