import XCTest
import GRDB
@testable import wired3Lib

final class DatabaseSnapshotTests: XCTestCase {
    private func userCount(at url: URL) throws -> Int {
        let queue = try DatabaseQueue(path: url.path)
        defer { try? queue.close() }
        return try queue.read { try User.fetchCount($0) }
    }

    private func temporaryFileExists(for controller: DatabaseController) -> Bool {
        FileManager.default.fileExists(atPath: controller.snapshotURL.appendingPathExtension("tmp").path)
    }

    func testSnapshotReplacesThePreviousOne() throws {
        let tempDir = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: tempDir) }
        let controller = makeDatabaseController(tempDir: tempDir)
        let users = UsersController(databaseController: controller)

        try controller.createSnapshot()
        let before = try userCount(at: controller.snapshotURL)
        XCTAssertTrue(users.save(user: User(username: "alice", password: "x")))
        try controller.createSnapshot()

        XCTAssertEqual(try userCount(at: controller.snapshotURL), before + 1)
        XCTAssertFalse(temporaryFileExists(for: controller))
    }

    func testFailedSnapshotKeepsThePreviousOne() throws {
        let tempDir = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: tempDir) }
        let controller = makeDatabaseController(tempDir: tempDir)
        let users = UsersController(databaseController: controller)
        XCTAssertTrue(users.save(user: User(username: "alice", password: "x")))
        try controller.createSnapshot()
        let before = try userCount(at: controller.snapshotURL)

        try controller.dbQueue.close()
        XCTAssertThrowsError(try controller.createSnapshot())

        XCTAssertEqual(try userCount(at: controller.snapshotURL), before)
        XCTAssertFalse(temporaryFileExists(for: controller))
    }
}
