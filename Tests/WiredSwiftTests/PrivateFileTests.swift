import XCTest
@testable import WiredSwift

/// Mode 0600, or its equivalent on Windows.
func assertOnlyTheUserMayOpen(_ path: String, file: StaticString = #filePath, line: UInt = #line) throws {
    #if os(Windows)
    XCTAssertTrue(try PrivateFile.isPrivate(atPath: path), file: file, line: line)
    #else
    let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
    XCTAssertEqual(mode?.intValue, 0o600, file: file, line: line)
    #endif
}

final class PrivateFileTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("wired-private-\(UUID().uuidString)")
        try PrivateFile.createDirectory(atPath: folder.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testCreatesAFileForTheUserAlone() throws {
        let path = folder.appendingPathComponent("cl\u{e9}.key").path
        // Bytes that a text-mode file would change.
        let content = Data([0x0a, 0x1a, 0x00, 0x0d, 0x0a, 0xff])
        try PrivateFile.create(content, atPath: path)

        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), content)
        try assertOnlyTheUserMayOpen(path)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
    }

    /// Replacing a key would change the identity of the server.
    func testNeverReplacesAnExistingFile() throws {
        let path = folder.appendingPathComponent("a.key").path
        try PrivateFile.create(Data("first".utf8), atPath: path)
        XCTAssertThrowsError(try PrivateFile.create(Data("second".utf8), atPath: path))

        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("first".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
    }

    func testReplaceKeepsTheFilePrivate() throws {
        let path = folder.appendingPathComponent("known.json").path
        try PrivateFile.replace(Data("first".utf8), atPath: path)
        try PrivateFile.replace(Data("second".utf8), atPath: path)

        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("second".utf8))
        try assertOnlyTheUserMayOpen(path)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
    }

    func testAMissingFolderIsAnError() {
        XCTAssertThrowsError(try PrivateFile.create(Data([1]), atPath: folder.appendingPathComponent("missing/a.key").path))
        XCTAssertThrowsError(try PrivateFile.replace(Data([1]), atPath: folder.appendingPathComponent("missing/a.key").path))
    }

    #if os(Windows)
    /// The check used by the other tests must be able to fail: an ordinary file is not private.
    func testAnOrdinaryFileIsNotTakenForAPrivateOne() throws {
        let shared = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PUBLIC"] ?? "C:\\Users\\Public")
            .appendingPathComponent("wired-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: shared)
        defer { try? FileManager.default.removeItem(at: shared) }
        XCTAssertFalse(try PrivateFile.isPrivate(atPath: shared.path))
    }

    func testAppendAddsAtTheEnd() throws {
        let path = folder.appendingPathComponent("a.log").path
        try PrivateFile.append(Array("one\n".utf8), atPath: path)
        try PrivateFile.append(Array("two\n".utf8), atPath: path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("one\ntwo\n".utf8))
    }
    #endif
}
