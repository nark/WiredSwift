//
//  Mentions.swift
//  WiredSwift
//

import Foundation

/// Whether a text names someone, and the nicknames that complete what is being typed. One rule for
/// every client: `Tests/WiredSwiftTests/Fixtures/mentions.json` tells it case by case, for those that
/// are not written in Swift too. A mention is ordinary text: nothing of it travels apart.
///
/// - A nickname counts as a whole word, with or without `@`, whatever the case, the accents or the width
///   of the letters: "Al" is not in "général".
/// - Without spaces between words, as in Chinese, Japanese, Korean or Thai, it counts wherever it is.
/// - One of a single character, or without any letter or digit, only counts after `@`.
/// - Web and mail addresses do not count.
/// - Said of a longer nickname given in `others`, "Jean Paul", a part of it does not count.
public enum Mentions {
    private static let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
    private static let longestNick = 64

    /// True when `text` names `nick`.
    public static func contains(_ nick: String, in text: String, others: [String] = []) -> Bool {
        !find(nick, in: text, others: others, onlyFirst: true).isEmpty
    }

    /// Where `text` names `nick`, its `@` included.
    public static func ranges(of nick: String, in text: String, others: [String] = []) -> [Range<String.Index>] {
        find(nick, in: text, others: others, onlyFirst: false)
    }

    private static func find(_ nick: String, in text: String, others: [String], onlyFirst: Bool) -> [Range<String.Index>] {
        let nick = nick.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !nick.isEmpty, let first = text.range(of: nick, options: options) else { return [] }
        let needsAt = nick.count == 1 || !nick.unicodeScalars.contains { isPartOfWord($0) || isWithoutSpaces($0) }

        var addresses = AddressReader(text)
        // Asked for once the nickname is there, which it seldom is.
        var longer: [Range<String.Index>]?
        var found: [Range<String.Index>] = []
        var next: Range<String.Index>? = first
        while let match = next {
            if let whole = mention(at: match, in: text, needsAt: needsAt), !addresses.isInAddress(at: whole.lowerBound) {
                if longer == nil {
                    longer = Set(others).filter { $0.count > nick.count && $0.range(of: nick, options: options) != nil }
                        .flatMap { find($0, in: text, others: [], onlyFirst: false) }
                }
                if longer?.contains(where: { $0.lowerBound <= match.lowerBound && $0.upperBound >= match.upperBound }) != true {
                    found.append(whole)
                    if onlyFirst { break }
                }
            }
            guard match.upperBound < text.endIndex else { break }
            next = text.range(of: nick, options: options, range: match.upperBound..<text.endIndex)
        }
        return found
    }

    /// The match with its `@`, or nil when it is only a part of something else.
    private static func mention(at match: Range<String.Index>, in text: String, needsAt: Bool) -> Range<String.Index>? {
        let scalars = text.unicodeScalars
        let before = match.lowerBound > text.startIndex ? scalars[scalars.index(before: match.lowerBound)] : nil
        let after = match.upperBound < text.endIndex ? scalars[match.upperBound] : nil

        if let after {
            let last = scalars[scalars.index(before: match.upperBound)]
            if isPartOfWord(last), isPartOfWord(after) { return nil }
            if after == "@" {
                // The first part of a mail address.
                let domain = scalars.index(after: match.upperBound)
                if domain < scalars.endIndex, isPartOfWord(scalars[domain]) { return nil }
            }
        }
        var start = match.lowerBound
        if before == "@" {
            start = scalars.index(before: start)
            if start > scalars.startIndex, isPartOfWord(scalars[scalars.index(before: start)]) { return nil }
        } else {
            if needsAt { return nil }
            if let before, isPartOfWord(before), isPartOfWord(scalars[match.lowerBound]) { return nil }
        }
        return start..<match.upperBound
    }

    /// Goes along a text once, from one match to the next, and knows whether it stands in a web address.
    private struct AddressReader {
        private let scalars: String.UnicodeScalarView
        private var position: String.Index
        private var isIn = false
        private var sign = 0  // of "://"

        init(_ text: String) {
            scalars = text.unicodeScalars
            position = scalars.startIndex
        }

        mutating func isInAddress(at index: String.Index) -> Bool {
            while position < index {
                let scalar = scalars[position]
                if scalar.properties.isWhitespace {
                    isIn = false
                    sign = 0
                } else if !isIn {
                    sign = scalar == ":" ? 1 : (scalar == "/" && sign > 0 ? sign + 1 : 0)
                    isIn = sign == 3
                }
                position = scalars.index(after: position)
            }
            return isIn
        }
    }

    /// Letters, digits, marks and the underscore, where words are parted by spaces.
    private static func isPartOfWord(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "_" { return true }
        // Those that only change how the sign before them is drawn.
        if scalar.value == 0xFE0E || scalar.value == 0xFE0F || scalar.value == 0x20E3 { return false }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber, .nonspacingMark, .spacingMark, .enclosingMark:
            return !isWithoutSpaces(scalar)
        default:
            return false
        }
    }

    /// Thai to Burmese, Khmer, then Chinese, Japanese and Korean.
    private static func isWithoutSpaces(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0E00...0x0EFF, 0x1000...0x109F, 0x1100...0x11FF, 0x1780...0x17FF, 0x2E80...0xA4CF, 0xAC00...0xD7FF, 0xF900...0xFAFF, 0xFF66...0xFFDC,
             0x20000...0x3FFFF: return true
        default: return false
        }
    }

    // MARK: - Completion

    /// Nicknames that complete what is being typed.
    public struct Completion: Equatable, Sendable {
        /// What a nickname replaces, its `@` included.
        public let range: Range<String.Index>
        /// Typed after a `@`, which the nickname then keeps.
        public let hasAt: Bool
        /// Those that begin with what was typed, then those of which another word does; in each, in the order given.
        public let nicks: [String]

        /// The text once `nick` is chosen, and where the insertion point goes.
        public func applying(_ nick: String, to text: String) -> (text: String, cursor: String.Index) {
            var inserted = (hasAt ? "@" : "") + nick
            let rest = text[range.upperBound...]
            if rest.first?.isWhitespace != true { inserted += " " }
            let result = text[..<range.lowerBound] + inserted + rest
            var cursor = result.utf16.index(result.startIndex, offsetBy: text.utf16.distance(from: text.startIndex, to: range.lowerBound) + inserted.utf16.count)
            // After the space, whether it was there or not.
            if rest.first?.isWhitespace == true { cursor = result.index(after: cursor) }
            let whole = String(result)
            return (whole, whole.utf16.index(whole.startIndex, offsetBy: result.utf16.distance(from: result.startIndex, to: cursor)))
        }
    }

    /// What may complete the word that ends at `cursor`. After a `@` always; without it only when `isAsked`,
    /// by a press of Tab. `nicks` in the order they should be proposed, without that of the user.
    public static func completion(in text: String, at cursor: String.Index, nicks: [String], isAsked: Bool = false) -> Completion? {
        let scalars = text.unicodeScalars
        // In the middle of a word nothing is being completed.
        if cursor < scalars.endIndex, isPartOfWord(scalars[cursor]) { return nil }

        var at = cursor
        var wordStart: String.Index?
        for _ in 0..<longestNick where at > scalars.startIndex {
            let previous = scalars.index(before: at)
            let scalar = scalars[previous]
            if scalar.properties.generalCategory == .control || scalar == "\n" || scalar.value == 0x2028 { break }
            if scalar == "@" {
                if previous > scalars.startIndex, isPartOfWord(scalars[scalars.index(before: previous)]) { return nil }
                guard let found = matches(String(text[at..<cursor]), among: nicks) else { break }
                return Completion(range: previous..<cursor, hasAt: true, nicks: found)
            }
            if wordStart == nil, scalar.properties.isWhitespace { wordStart = at }
            at = previous
        }
        guard isAsked else { return nil }
        let start = wordStart ?? at
        guard start < cursor, let found = matches(String(text[start..<cursor]), among: nicks) else { return nil }
        return Completion(range: start..<cursor, hasAt: false, nicks: found)
    }

    private static func matches(_ typed: String, among nicks: [String]) -> [String]? {
        var seen = Set<String>()
        let nicks = nicks.filter { !$0.isEmpty && seen.insert($0).inserted }
        if typed.isEmpty { return nicks.isEmpty ? nil : nicks }
        // Said in full and followed by a space: this one is done, even when a longer one goes on.
        if typed.last?.isWhitespace == true {
            let done = typed.trimmingCharacters(in: .whitespaces)
            if done.isEmpty || nicks.contains(where: { $0.compare(done, options: options) == .orderedSame }) { return nil }
        }
        let beginning = nicks.filter { $0.range(of: typed, options: options.union(.anchored)) != nil }
        let within = nicks.filter { nick in
            !beginning.contains(nick) && nick.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).dropFirst()
                .contains { nick[$0.startIndex...].range(of: typed, options: options.union(.anchored)) != nil }
        }
        let found = beginning + within
        // Nothing left to complete.
        if found.isEmpty || (found.count == 1 && found[0] == typed) { return nil }
        return found
    }
}
