import Foundation
import GRDB
import XCTest
@testable import wired3Lib

/// The boards use their own connection to the database: each side has to wait for the other.
final class DatabaseContentionTests: XCTestCase {
    func testWritesOfBoardsAndEventsWaitForEachOther() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let database = makeDatabaseController(tempDir: directory)
        let boards = BoardsController(databasePath: database.baseURL.path)
        try database.dbQueue.write { try $0.execute(sql: "CREATE TABLE contention (value INTEGER)") }

        let count = 40
        let lock = NSLock()
        var failures: [String] = []
        DispatchQueue.concurrentPerform(iterations: 2) { worker in
            for index in 0..<count {
                if worker == 0 {
                    let added = boards.addBoard(path: "board \(index)", owner: "admin", group: "",
                                                ownerRead: true, ownerWrite: true, groupRead: false, groupWrite: false,
                                                everyoneRead: true, everyoneWrite: true)
                    if added == nil { lock.withLock { failures.append("board \(index) refused") } }
                } else {
                    do {
                        // Reads first, as most operations do, then keeps the database busy while writing.
                        try database.dbQueue.write { db in
                            _ = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM contention")
                            usleep(2_000)
                            try db.execute(sql: "INSERT INTO contention VALUES (?)", arguments: [index])
                            usleep(5_000)
                        }
                    } catch {
                        lock.withLock { failures.append("\(error)") }
                    }
                }
            }
        }

        XCTAssertEqual(failures, [])
        XCTAssertEqual(try database.dbQueue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM contention") }, count)
    }
}
