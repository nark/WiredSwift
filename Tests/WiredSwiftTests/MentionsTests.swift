import XCTest
@testable import WiredSwift

/// The cases are in Fixtures/mentions.json, which the clients in other languages read too.
final class MentionsTests: XCTestCase {
    private struct Table: Decodable {
        struct Mention: Decodable { let nick, text: String; let others: [String]?; let found: [String] }
        struct Completion: Decodable { let typed: String; let nicks: [String]; let asked: Bool?; let found: [String]?; let result: String? }
        let mentions: [Mention]
        let completions: [Completion]
    }

    private func table() throws -> Table {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/mentions.json")
        return try JSONDecoder().decode(Table.self, from: Data(contentsOf: url))
    }

    func testWhatCountsAsAMention() throws {
        for line in try table().mentions {
            let found = Mentions.ranges(of: line.nick, in: line.text, others: line.others ?? []).map { String(line.text[$0]) }
            XCTAssertEqual(found, line.found, "\(line.nick) in \(line.text)")
            XCTAssertEqual(Mentions.contains(line.nick, in: line.text, others: line.others ?? []), !line.found.isEmpty, line.text)
        }
    }

    func testCompletions() throws {
        for line in try table().completions {
            let bar = try XCTUnwrap(line.typed.firstIndex(of: "|"))
            let text = line.typed.replacingOccurrences(of: "|", with: "")
            let cursor = text.utf16.index(text.startIndex, offsetBy: line.typed[..<bar].utf16.count)
            let completion = Mentions.completion(in: text, at: cursor, nicks: line.nicks, isAsked: line.asked ?? false)
            XCTAssertEqual(completion?.nicks, line.found, line.typed)
            guard let completion, let result = line.result else { continue }
            var (after, place) = completion.applying(completion.nicks[0], to: text)
            after.insert("|", at: place)
            XCTAssertEqual(after, result, line.typed)
        }
    }

    /// It runs on every message that comes.
    func testItStaysFast() {
        let others = (0..<500).map { "person number \($0)" } + ["Al the first", "Big Al"]
        let long = String(repeating: "a general journal of all the animals, ", count: 3_000)  // 114,000 signs
        let withoutSpaces = String(repeating: "al/", count: 40_000)
        let start = Date()
        XCTAssertFalse(Mentions.contains("Al", in: long, others: others))
        let first = Date().timeIntervalSince(start)
        XCTAssertEqual(Mentions.ranges(of: "Al", in: withoutSpaces, others: others).count, 40_000)
        let second = Date().timeIntervalSince(start) - first
        let short = Date()
        for number in 0..<1_000 { _ = Mentions.contains("Al", in: "Message \(number): see you tomorrow at the usual place", others: others) }
        let messages = Date().timeIntervalSince(short)
        print("mentions: long \(first) s, worst \(second) s, 1,000 messages \(messages) s")
        XCTAssertLessThan(first, 2)
        XCTAssertLessThan(second, 5)
        XCTAssertLessThan(messages, 1)
    }
}
