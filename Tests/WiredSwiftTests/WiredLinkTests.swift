import XCTest
@testable import WiredSwift

/// The cases are in Fixtures/links.json, which the clients in other languages read too.
final class WiredLinkTests: XCTestCase {
    private struct Table: Decodable {
        struct Target: Decodable { let board, thread, post, path: String? }
        struct Link: Decodable { let text: String; let server: String?; let target: Target?; let string: String? }
        struct Line: Decodable { let title, link, line: String }
        struct Piece: Decodable { let text, title, link: String? }
        struct Message: Decodable { let message: String; let pieces: [Piece] }
        let links: [Link]
        let lines: [Line]
        let pieces: [Message]
    }

    private func table() throws -> Table {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/links.json")
        return try JSONDecoder().decode(Table.self, from: Data(contentsOf: url))
    }

    func testWhatIsASharedLink() throws {
        for line in try table().links {
            let link = WiredLink(line.text)
            guard let target = line.target else {
                XCTAssertNil(link, line.text)
                continue
            }
            let found = try XCTUnwrap(link, line.text)
            if let path = target.path {
                XCTAssertEqual(found.target, .file(path: path), line.text)
            } else {
                XCTAssertEqual(found.target, .thread(board: target.board, thread: try XCTUnwrap(target.thread), post: target.post), line.text)
            }
            XCTAssertEqual(found.server, line.server, line.text)
            XCTAssertEqual(found.string, line.string, line.text)
            // Written again, it reads the same.
            XCTAssertEqual(WiredLink(found.string), found, line.text)
        }
    }

    func testTheLineSaidInAChat() throws {
        for line in try table().lines {
            XCTAssertEqual(WiredLink.line(title: line.title, link: try XCTUnwrap(WiredLink(line.link))), line.line)
        }
    }

    func testAMessageCutIntoItsPieces() throws {
        for message in try table().pieces {
            let expected: [WiredLink.Piece] = try message.pieces.map {
                if let text = $0.text { return .text(text) }
                return .shared(title: $0.title, link: try XCTUnwrap(WiredLink(try XCTUnwrap($0.link))))
            }
            XCTAssertEqual(WiredLink.pieces(of: message.message), expected, message.message)
        }
    }

    func testTheLinkWithoutItsServer() throws {
        let link = try XCTUnwrap(WiredLink("wired3://example.org:4871/Files/a.zip"))
        XCTAssertEqual(link.onItsServer.string, "wired3:///Files/a.zip")
    }

    func testAFileNameWithAPlusIsSharedWholeAndComesBackTheSame() throws {
        let link = WiredLink(.file(path: "/Upload/wired3-3.0.beta18+33-1.x86_64.rpm"))
        let line = WiredLink.line(title: "wired3-3.0.beta18+33-1.x86_64.rpm", link: link)
        let message = "Test inaccessible\n" + line
        let pieces = WiredLink.pieces(of: message)
        XCTAssertEqual(WiredLink(link.string), link)
        guard case let .shared(title, parsed)? = pieces.last else { return XCTFail("no card: \(pieces)") }
        XCTAssertEqual(title, "wired3-3.0.beta18+33-1.x86_64.rpm")
        XCTAssertEqual(parsed, link)
    }
}
