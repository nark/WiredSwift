import XCTest
import Foundation
import GRDB
@testable import wired3Lib

final class IndexControllerTests: XCTestCase {
    func testIndexFilesBuildsStatsAndPersistsEntries() throws {
        let workspace = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dbRoot = workspace.appendingPathComponent("db", isDirectory: true)
        try FileManager.default.createDirectory(at: dbRoot, withIntermediateDirectories: true)

        let topFile = root.appendingPathComponent("a.txt")
        try Data([0x41, 0x42, 0x43]).write(to: topFile)

        let subdir = root.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
        let nestedFile = subdir.appendingPathComponent("b.bin")
        try Data(repeating: 0x99, count: 5).write(to: nestedFile)

        let hiddenWiredDir = root.appendingPathComponent(".wired", isDirectory: true)
        try FileManager.default.createDirectory(at: hiddenWiredDir, withIntermediateDirectories: true)
        try Data(repeating: 0xAA, count: 50).write(to: hiddenWiredDir.appendingPathComponent("ignored.dat"))

        let db = makeDatabaseController(tempDir: dbRoot)
        let files = FilesController(rootPath: root.path)
        let index = IndexController(databaseController: db, filesController: files)

        index.indexFiles()

        XCTAssertTrue(waitUntil(timeout: 2) {
            index.totalFilesCount == 2 && index.totalDirectoriesCount == 1
        })
        XCTAssertEqual(index.totalFilesSize, 8)

        let rowCount = try db.dbQueue.read { db in
            try Int.fetchOne(db, sql: #"SELECT COUNT(*) FROM "index""#) ?? 0
        }
        XCTAssertEqual(rowCount, 3, "Expected 2 files + 1 directory indexed")
    }

    func testFailedRebuildIsRetriedWithDelayUntilItSucceeds() throws {
        let workspace = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("a.txt"))
        let dbRoot = workspace.appendingPathComponent("db", isDirectory: true)
        try FileManager.default.createDirectory(at: dbRoot, withIntermediateDirectories: true)

        // Every rebuild inserts one row, then fails to delete the previous generation.
        let db = makeDatabaseController(tempDir: dbRoot)
        try db.dbQueue.write { db in
            try db.execute(sql: #"INSERT INTO "index"(name, virtual_path, real_path, alias, generation_id) VALUES ('old', '/old', '/old', 0, -1)"#)
            try db.execute(sql: "CREATE TABLE rebuild_log(id INTEGER PRIMARY KEY)")
            try db.execute(sql: #"CREATE TRIGGER log_rebuild AFTER INSERT ON "index" BEGIN INSERT INTO rebuild_log(id) VALUES (NULL); END"#)
            try db.execute(sql: #"CREATE TRIGGER block_delete BEFORE DELETE ON "index" BEGIN SELECT RAISE(ABORT, 'simulated failure'); END"#)
        }
        func rebuildCount() throws -> Int {
            try db.dbQueue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM rebuild_log") ?? 0 }
        }

        let index = IndexController(databaseController: db, filesController: FilesController(rootPath: root.path))
        index.rebuildRetryDelays = [0.1, 1]
        index.indexFiles()

        XCTAssertTrue(waitUntil(timeout: 5) { (try? rebuildCount()) == 2 }, "First retry should run")
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertEqual(try rebuildCount(), 2, "Second retry should wait for the longer delay")
        XCTAssertEqual(index.totalFilesCount, 0)

        try db.dbQueue.write { try $0.execute(sql: "DROP TRIGGER block_delete") }
        XCTAssertTrue(waitUntil(timeout: 5) { index.totalFilesCount == 1 }, "Rebuild should recover")
        Thread.sleep(forTimeInterval: 1.3)
        XCTAssertEqual(try rebuildCount(), 3, "No retry should remain after a success")
    }

    /// A server that restarts must not keep what the previous run indexed: every file came up
    /// twice in a search, and deleted ones were kept, until the next periodic rebuild.
    func testRestartReplacesTheEntriesOfThePreviousRun() throws {
        let workspace = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dbRoot = workspace.appendingPathComponent("db", isDirectory: true)
        try FileManager.default.createDirectory(at: dbRoot, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: root.appendingPathComponent("kept.txt"))
        try Data("b".utf8).write(to: root.appendingPathComponent("gone.txt"))
        let db = makeDatabaseController(tempDir: dbRoot)

        let first = IndexController(databaseController: db, filesController: FilesController(rootPath: root.path))
        first.indexFiles()
        XCTAssertTrue(waitUntil(timeout: 5) { first.totalFilesCount == 2 })

        try FileManager.default.removeItem(at: root.appendingPathComponent("gone.txt"))
        let second = IndexController(databaseController: db, filesController: FilesController(rootPath: root.path))
        second.indexFiles()
        XCTAssertTrue(waitUntil(timeout: 5) { second.totalFilesCount == 1 })

        let paths = try db.dbQueue.read { try String.fetchAll($0, sql: #"SELECT virtual_path FROM "index""#) }
        XCTAssertEqual(paths, ["/kept.txt"])
    }

    /// The shared folder may be reached through a symbolic link (`/tmp` on a Mac, or a link the
    /// operator made): clients must still see paths of the server, never those of its disk.
    func testPathsOfASharedFolderReachedThroughALinkAreVirtual() throws {
        let workspace = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: workspace) }
        let dbRoot = workspace.appendingPathComponent("db", isDirectory: true)
        try FileManager.default.createDirectory(at: dbRoot, withIntermediateDirectories: true)
        let disk = workspace.appendingPathComponent("disk", isDirectory: true)
        try FileManager.default.createDirectory(at: disk.appendingPathComponent("files/sub"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: disk.appendingPathComponent("files/sub/a.txt"))
        let parentLink = workspace.appendingPathComponent("parent").path
        let folderLink = workspace.appendingPathComponent("folder").path
        try FileManager.default.createSymbolicLink(atPath: parentLink, withDestinationPath: disk.path)
        try FileManager.default.createSymbolicLink(atPath: folderLink, withDestinationPath: disk.appendingPathComponent("files").path)

        for (number, rootPath) in [parentLink + "/files", folderLink, folderLink + "/"].enumerated() {
            let databaseFolder = dbRoot.appendingPathComponent("\(number)", isDirectory: true)
            try FileManager.default.createDirectory(at: databaseFolder, withIntermediateDirectories: true)
            let db = makeDatabaseController(tempDir: databaseFolder)
            let files = FilesController(rootPath: rootPath)
            let index = IndexController(databaseController: db, filesController: files)
            index.indexFiles()
            XCTAssertTrue(waitUntil(timeout: 5) { index.totalFilesCount == 1 }, rootPath)

            let rows = try db.dbQueue.read { try Row.fetchAll($0, sql: #"SELECT virtual_path, real_path FROM "index" ORDER BY virtual_path"#) }
            XCTAssertEqual(rows.map { $0["virtual_path"] as String }, ["/sub", "/sub/a.txt"], rootPath)
            XCTAssertEqual(rows.map { $0["real_path"] as String }, ["/sub", "/sub/a.txt"].map { files.real(path: $0) }, rootPath)
        }
    }

    /// An index holding these paths, and nothing on the disk.
    private func makeIndex(_ paths: [String]) throws -> IndexController {
        let workspace = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: workspace) }
        let db = makeDatabaseController(tempDir: workspace)
        let index = IndexController(databaseController: db, filesController: FilesController(rootPath: workspace.path))
        try db.dbQueue.write { db in
            for path in paths {
                try db.execute(sql: #"INSERT INTO "index"(name, virtual_path, real_path, alias, generation_id) VALUES (?, ?, ?, 0, 1)"#,
                               arguments: [path.split(separator: "/").last.map(String.init) ?? "/", path, path])
            }
        }
        return index
    }

    func testASearchIsLimitedToAFolder() throws {
        let paths = ["/a", "/a/b", "/a/b/song.txt", "/a/b/c", "/a/b/c/Song two.txt", "/a/bc/song.txt", "/A/b/song.txt", "/song.txt", "/x/a/b/song.txt",
                     "/50%_off/song.txt", "/50xyoff/song.txt", "/Été/song.txt", "/a/b/c/other.txt"]
        let index = try makeIndex(paths)
        for fts in Set([index.hasFTS5, false]) {
            index.hasFTS5 = fts
            func found(_ query: String, _ folder: String?) throws -> Set<String> { Set(try index.fetchResults(for: query, in: folder).map(\.virtual_path)) }
            let everywhere = try found("song", nil)
            XCTAssertEqual(everywhere.count, 9)
            // The whole server, however it is said.
            for root in ["", "/", "//"] { XCTAssertEqual(try found("song", root), everywhere) }
            // Neither a neighbour with a longer name, nor the same path deeper or in another case.
            for folder in ["/a/b", "/a/b/", "a/b", "/a//b"] { XCTAssertEqual(try found("song", folder), ["/a/b/song.txt", "/a/b/c/Song two.txt"], folder) }
            XCTAssertEqual(try found("song", "/A/b"), ["/A/b/song.txt"])
            // Nothing in it is a wildcard.
            XCTAssertEqual(try found("song", "/50%_off"), ["/50%_off/song.txt"])
            XCTAssertEqual(try found("song", "/Été"), ["/Été/song.txt"])
            for nowhere in ["/missing", "/a/b/song.txt", "/%", "/a/../a/b", "' OR 1=1 --", "/a\0/b"] { XCTAssertEqual(try found("song", nowhere), [], nowhere) }
        }
    }

    /// The index holds whole paths: looking for "jazz" in /Music/Jazz would give everything there.
    func testTheNameOfTheFolderDoesNotCountAsAMatch() throws {
        let index = try makeIndex(["/Music/Jazz", "/Music/Jazz/1959.mp3", "/Music/Jazz/Jazzy.mp3", "/Music/Jazz/Live", "/Music/Jazz/Live/Paris.mp3"])
        for fts in Set([index.hasFTS5, false]) {
            index.hasFTS5 = fts
            func found(_ query: String) throws -> Set<String> { Set(try index.fetchResults(for: query, in: "/Music/Jazz").map(\.virtual_path)) }
            XCTAssertEqual(try found("jazz"), ["/Music/Jazz/Jazzy.mp3"])
            XCTAssertEqual(try found("live"), ["/Music/Jazz/Live", "/Music/Jazz/Live/Paris.mp3"])
            XCTAssertEqual(try found("music"), [])
        }
        if index.hasFTS5 { XCTAssertEqual(try index.fetchResults(for: "live paris", in: "/Music/Jazz").map(\.virtual_path), ["/Music/Jazz/Live/Paris.mp3"]) }
    }

    /// The limit comes after the folder, or a large server would answer with nothing.
    func testTheLimitCountsWhatIsInTheFolder() throws {
        var paths = (0..<1_500).map { "/big/report \($0).txt" }
        paths += (0..<5).map { "/small/yearly report \($0) of the association for the whole year.txt" }
        let index = try makeIndex(paths)
        for fts in Set([index.hasFTS5, false]) {
            index.hasFTS5 = fts
            XCTAssertEqual(try index.fetchResults(for: "report").count, 1_000)
            XCTAssertEqual(try index.fetchResults(for: "report", in: "/small").count, 5)
            XCTAssertEqual(try index.fetchResults(for: "report", in: "/big").count, 1_000)
        }
    }

    func testVirtualPathOnlyStripsTheSharedFolder() {
        let files = FilesController(rootPath: "/srv/files")
        XCTAssertEqual(files.virtual(path: "/srv/files"), "/")
        XCTAssertEqual(files.virtual(path: "/srv/files/a"), "/a")
        XCTAssertEqual(files.virtual(path: "/srv/files2/a"), "/srv/files2/a")
    }

    func testAddAndRemoveIndexForSinglePath() throws {
        let workspace = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dbRoot = workspace.appendingPathComponent("db", isDirectory: true)
        try FileManager.default.createDirectory(at: dbRoot, withIntermediateDirectories: true)

        let fileURL = root.appendingPathComponent("single.txt")
        try Data("hello".utf8).write(to: fileURL)

        let db = makeDatabaseController(tempDir: dbRoot)
        let files = FilesController(rootPath: root.path)
        let index = IndexController(databaseController: db, filesController: files)

        index.addIndex(forPath: fileURL.path)
        XCTAssertTrue(waitUntil(timeout: 2) {
            (try? db.dbQueue.read { db in
                try Int.fetchOne(db, sql: #"SELECT COUNT(*) FROM "index" WHERE real_path = ?"#, arguments: [fileURL.path]) ?? 0
            }) == 1
        })

        index.removeIndex(forPath: fileURL.path)
        XCTAssertTrue(waitUntil(timeout: 2) {
            (try? db.dbQueue.read { db in
                try Int.fetchOne(db, sql: #"SELECT COUNT(*) FROM "index" WHERE real_path = ?"#, arguments: [fileURL.path]) ?? 0
            }) == 0
        })
    }

    func testIndexFilesRebuildRemovesStaleRowsAndRefreshesStats() throws {
        let workspace = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dbRoot = workspace.appendingPathComponent("db", isDirectory: true)
        try FileManager.default.createDirectory(at: dbRoot, withIntermediateDirectories: true)

        let original = root.appendingPathComponent("old.txt")
        try Data([0x01, 0x02]).write(to: original)

        let db = makeDatabaseController(tempDir: dbRoot)
        let files = FilesController(rootPath: root.path)
        let index = IndexController(databaseController: db, filesController: files)

        index.indexFiles()
        XCTAssertTrue(waitUntil(timeout: 2) { index.totalFilesCount == 1 && index.totalFilesSize == 2 })

        try FileManager.default.removeItem(at: original)
        let replacement = root.appendingPathComponent("new.txt")
        try Data([0x10, 0x20, 0x30, 0x40]).write(to: replacement)

        index.indexFiles()
        XCTAssertTrue(waitUntil(timeout: 2) { index.totalFilesCount == 1 && index.totalFilesSize == 4 })

        let staleCount = try db.dbQueue.read { db in
            try Int.fetchOne(db, sql: #"SELECT COUNT(*) FROM "index" WHERE name = ?"#, arguments: ["old.txt"]) ?? 0
        }
        let newCount = try db.dbQueue.read { db in
            try Int.fetchOne(db, sql: #"SELECT COUNT(*) FROM "index" WHERE name = ?"#, arguments: ["new.txt"]) ?? 0
        }
        XCTAssertEqual(staleCount, 0)
        XCTAssertEqual(newCount, 1)
    }

    private func waitUntil(timeout: TimeInterval, condition: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(20_000)
        }
        return condition()
    }
}
