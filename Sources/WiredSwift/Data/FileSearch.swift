//
//  FileSearch.swift
//  WiredSwift
//

import Foundation

/// A file search limited to a folder: what the server and its clients agree on.
public enum FileSearch {
    /// The most items a server answers a search with.
    public static let maximumResults = 1_000

    /// What the paths under a folder begin with, "/a/b/" for "/a/b"; nil for the whole server.
    public static func prefix(ofFolder folder: String?) -> String? {
        let parts = (folder ?? "").split(separator: "/")
        return parts.isEmpty ? nil : "/" + parts.joined(separator: "/") + "/"
    }

    /// The words of a text as the index sees them, near enough: without case nor accents.
    public static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// True when every word of `query` begins a word of what comes after the folder in `path`: the name of the
    /// folder itself does not count. Without words to compare, whatever is under the folder is accepted.
    public static func matches(_ path: String, query: String, under prefix: String) -> Bool {
        guard path.hasPrefix(prefix) else { return false }
        let wanted = words(query)
        guard !wanted.isEmpty else { return true }
        let own = words(String(path.dropFirst(prefix.count)))
        return wanted.allSatisfy { word in own.contains { $0.hasPrefix(word) } }
    }

    /// What a client keeps of the answer of a server that may not know about folders.
    public static func keeps(_ path: String, query: String, in folder: String?) -> Bool {
        guard let prefix = prefix(ofFolder: folder) else { return true }
        guard path.hasPrefix(prefix) else { return false }
        // A word that is not in the path of the folder can only have been found after it, or the server has its
        // own way of finding: it is right.
        let ownWords = words(prefix)
        guard words(query).contains(where: { word in ownWords.contains { $0.hasPrefix(word) } }) else { return true }
        return matches(path, query: query, under: prefix)
    }
}
