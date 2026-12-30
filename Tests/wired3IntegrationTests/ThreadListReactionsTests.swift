import WiredSwift
import XCTest
@testable import wired3Lib

/// The list of threads tells which emojis were put on each.
final class ThreadListReactionsTests: SerializedIntegrationTestCase {
    func testEachThreadHasItsOwn() throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop(cleanup: true) }
        runtime.ensurePrivilegedUser(username: "member", password: "secret")
        let client = try TestClient(port: runtime.port, username: "member", password: "secret")
        defer { client.close() }
        try client.addBoard("Board")
        var expected: [String: String] = [:]
        for (subject, emojis) in [("None", []), ("One", ["👍"]), ("Two", ["🔥", "👍"])] {
            let thread = try XCTUnwrap(App.boardsController.addThread(board: "Board", subject: subject, text: "x", nick: "n", login: "member", icon: nil))
            for (index, emoji) in emojis.enumerated() {
                XCTAssertNotNil(App.boardsController.toggleReaction(threadUUID: thread.uuid, postUUID: nil, emoji: emoji, login: "\(index)", nick: "n"))
            }
            expected[subject] = emojis.isEmpty ? "-" : emojis.joined(separator: "|")
        }
        let listed = try client.threads(in: "Board").map { ($0.string(forField: "wired.board.subject") ?? "", $0.string(forField: "wired.board.reaction.emojis") ?? "-") }
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: listed), expected)
    }
}
