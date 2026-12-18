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
        // The failure comes from a folder that refuses new files, which root ignores.
        try XCTSkipIf(getuid() == 0, "needs a user that file permissions apply to")
        let tempDir = try makeTemporaryDirectory()
        let snapshotDir = tempDir.appendingPathComponent("snapshots", isDirectory: true)
        let snapshotURL = snapshotDir.appendingPathComponent("wired3.bak")
        addTeardownBlock {
            chmod(snapshotDir.path, 0o755)
            try? FileManager.default.removeItem(at: tempDir)
        }
        let controller = makeDatabaseController(tempDir: tempDir)
        let users = UsersController(databaseController: controller)
        try controller.createSnapshot(at: snapshotURL)
        let before = try userCount(at: snapshotURL)
        XCTAssertTrue(users.save(user: User(username: "alice", password: "x")))

        XCTAssertEqual(chmod(snapshotDir.path, 0o555), 0)
        XCTAssertThrowsError(try controller.createSnapshot(at: snapshotURL))
        XCTAssertEqual(chmod(snapshotDir.path, 0o755), 0)

        XCTAssertEqual(try userCount(at: snapshotURL), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotURL.appendingPathExtension("tmp").path))
    }
}
