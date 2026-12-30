import Foundation
import GRDB
import XCTest
import WiredSwift
@testable import wired3Lib

/// The parts of the shared folders that need no server.
final class FederationFoldersUnitTests: XCTestCase {
    private let spec = P7Spec(withPath: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Sources/WiredSwift/Resources/wired.xml").standardized.path)
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("wired3-folders-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func answer(_ path: String, to question: P7Message, directory: Bool = false) -> P7Message {
        let message = P7Message(withName: "wired.federation.file_list", spec: spec)
        SharedFile(path: path, isDirectory: directory).write(to: message, path: path)
        message.addParameter(field: "wired.transaction", value: question.uint32(forField: "wired.transaction") ?? 0)
        return message
    }

    private func done(_ question: P7Message) -> P7Message {
        let message = P7Message(withName: "wired.federation.file_list.done", spec: spec)
        message.addParameter(field: "wired.transaction", value: question.uint32(forField: "wired.transaction") ?? 0)
        return message
    }

    // MARK: - Questions

    func testQuestionsWaitForTheirTurn() {
        let requests = RemoteFileRequests()
        var asked: [P7Message] = [], answers: [String] = []
        requests.open(spec: spec) { asked.append($0) }
        func ask(_ path: String) {
            requests.ask(.list(share: "s", path: path, recursive: false), for: "one") { answers.append("\(path): \((try? $0.get())?.map(\.path) ?? ["away"])") }
        }
        for path in ["a", "b", "c", "d", "e", "a"] { ask(path) }
        // So many at once, and the same one only once.
        XCTAssertEqual(asked.compactMap { $0.string(forField: "wired.file.path") }, ["a", "b", "c", "d"])
        XCTAssertTrue(requests.receive(answer("b/1", to: asked[1])))
        XCTAssertTrue(requests.receive(answer("a/1", to: asked[0])))
        XCTAssertTrue(requests.receive(done(asked[0])))
        XCTAssertFalse(requests.receive(done(asked[0])))
        XCTAssertEqual(answers, ["a: [\"a/1\"]", "a: [\"a/1\"]"])
        XCTAssertEqual(asked.last?.string(forField: "wired.file.path"), "e")
        // The connection is lost: nobody waits for ever.
        requests.close()
        XCTAssertEqual(answers.dropFirst(2).sorted(), ["b", "c", "d", "e"].map { $0 + ": [\"away\"]" })
        XCTAssertFalse(requests.receive(done(asked[1])))
    }

    func testQuestionsAreBounded() {
        let requests = RemoteFileRequests()
        requests.open(spec: spec) { _ in }
        let refused = expectation(description: "refused")
        refused.expectedFulfillmentCount = 2
        func ask(_ path: String, _ person: String, then completion: @escaping (Bool) -> Void) {
            requests.ask(.info(share: "s", path: path), for: person) { result in
                if case .failure(.away) = result { completion(true) }
            }
        }
        // One user does not take them all.
        for index in 0..<LinkLimits.questionsPerPerson { ask("\(index)", "one") { _ in } }
        ask("one more", "one") { _ in refused.fulfill() }
        for index in LinkLimits.questionsPerPerson..<LinkLimits.questions { ask("\(index)", "person \(index)") { _ in } }
        ask("one more", "somebody else") { _ in refused.fulfill() }
        wait(for: [refused], timeout: 5)
        requests.close()
    }

    func testCacheIsShortAndBounded() {
        var cache = RemoteFileCache()
        let now = Date()
        func query(_ index: Int) -> RemoteFileQuery { .preview(share: "s", path: "\(index)") }
        cache.put(.data(Data(count: 1)), to: query(0), now: now)
        XCTAssertNotNil(cache.answer(to: query(0), now: now.addingTimeInterval(RemoteFileCache.duration - 1)))
        XCTAssertNil(cache.answer(to: query(0), now: now.addingTimeInterval(RemoteFileCache.duration)))
        // The clock went back.
        XCTAssertNil(cache.answer(to: query(0), now: now.addingTimeInterval(-3600)))
        for index in 0..<100 { cache.put(.data(Data(count: 1_000_000)), to: query(index), now: now) }
        XCTAssertLessThanOrEqual(cache.count, LinkLimits.cacheSize / 1_000_000)
        cache.put(.data(Data(count: LinkLimits.cacheSize)), to: query(200), now: now)
        XCTAssertNil(cache.answer(to: query(200), now: now))
        XCTAssertNotNil(cache.answer(to: query(99), now: now))
    }

    func testFileGoesThroughUnchanged() throws {
        var file = SharedFile(path: "Été/a.txt", isDirectory: false)
        (file.size, file.isLink, file.isExecutable, file.label) = (42, true, true, File.FileLabel.LABEL_RED.rawValue)
        (file.created, file.modified) = (Date(timeIntervalSince1970: 1000), Date(timeIntervalSince1970: 2000))
        let message = P7Message(withName: "wired.federation.file_list", spec: spec)
        file.write(to: message, path: file.path)
        XCTAssertEqual(SharedFile(from: message), file)
    }

    // MARK: - Database

    /// Links made before folders could be shared, by versions that knew what came after or not.
    func testDatabaseOfBefore() throws {
        for later in [[], ["v24_federation_writing"], ["v24_federation_writing", "v25_federation_chats"]] {
            let queue = try DatabaseQueue()
            var migrator = DatabaseMigrator()
            WiredMigrations.register(into: &migrator)
            try migrator.migrate(queue, upTo: "v22_federation")
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO federation_peers (id, secret, name, address, fingerprint, fingerprint_pq, status, created_at, shown, offered, branch_name)
                    VALUES ('one', x'00', 'A', 'a.example', 'f', 'g', 'linked', 1, 1, 3, 'Shared by A')
                    """)
                try db.execute(sql: "INSERT INTO federation_shares (id, peer_id, board_path) VALUES ('s', 'one', 'Board')")
                for name in later {
                    if name.hasPrefix("v24") { try WiredMigrations.v24(db) } else { try WiredMigrations.v25(db) }
                    try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES (?)", arguments: [name])
                }
            }
            try migrator.migrate(queue)
            try queue.read { db in
                let row = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT * FROM federation_peers"))
                XCTAssertEqual(row["offered"], 3)
                XCTAssertEqual([row["offered_folders"], row["downloads"], row["downloaded"]], [0, 0, 0])
                XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT writable FROM federation_shares"), false)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM federation_folders"), 0)
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM federation_chats"), 0)
            }
        }
    }

    func testStoreKeepsFolders() throws {
        let store = FederationStore(database: makeDatabaseController(tempDir: folder))
        func server(_ id: String, _ digit: String) throws -> LinkedServer {
            LinkedServer(id: id, secret: Data(count: 32), name: "A", address: try XCTUnwrap(ServerAddress("a.example")),
                         fingerprints: try XCTUnwrap(ServerFingerprints(identity: String(repeating: digit, count: 64), postQuantum: String(repeating: "b", count: 64))),
                         shown: true, offeredFolders: 3, branch: LinkedServer.Branch(name: "A"))
        }
        XCTAssertTrue(try store.add(server("one", "1")))
        XCTAssertEqual(try store.servers().first?.offeredFolders, 3)
        let tools = FolderShare(id: "t", path: "/Tools", isRestricted: true), plans = FolderShare(id: "p", path: "/Plans", isRestricted: false)
        try store.changeFolderShares(writing: [("one", tools), ("one", plans)])
        XCTAssertEqual(try store.folderShares(), ["one": [plans, tools]])
        // Each takes the place of the other.
        try store.changeFolderShares(writing: [("one", FolderShare(id: "t", path: "/Plans", isRestricted: false)),
                                               ("one", FolderShare(id: "p", path: "/Tools", isRestricted: false))])
        XCTAssertEqual(try store.folderShares()["one"]?.map(\.id), ["t", "p"])
        try store.noteDownload(by: "one", bytes: 100, isComplete: true)
        try store.noteDownload(by: "one", bytes: 11, isComplete: false)
        // The same server, linked again.
        XCTAssertTrue(try store.add(server("two", "1")))
        XCTAssertEqual(try store.folderShares()["two"]?.count, 2)
        XCTAssertEqual(try store.downloads(by: "two").files, 1)
        XCTAssertEqual(try store.downloads(by: "two").bytes, 111)
        try store.changeFolderShares(removing: ["p"])
        XCTAssertEqual(try store.folderShares()["two"]?.map(\.id), ["t"])
        try store.setStatus(.unlinked, of: "two")
        XCTAssertEqual(try store.folderShares(), [:])
    }
}
