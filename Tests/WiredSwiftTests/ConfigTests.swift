import Foundation
import XCTest
@testable import WiredSwift

final class ConfigTests: XCTestCase {
    func testSaveUpdatesExistingConfigFile() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("ini")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        try """
[server]
name = Original
"""
            .write(to: fileURL, atomically: false, encoding: .utf8)

        let config = Config(withPath: fileURL.path)
        XCTAssertTrue(config.load())

        config["server", "name"] = "Updated"

        let contents = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(contents.contains("name = Updated"))
    }

    func testCommentsAreNotSettingsAndAValueMayContainAnEqualsSign() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("ini")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        try """
[server]
; Set to 0 to disable. Default: 86400 = 24 hours.
# another = comment
name = Workshop
description = a = b
  port = 4871
"""
            .write(to: fileURL, atomically: false, encoding: .utf8)

        let config = Config(withPath: fileURL.path)
        XCTAssertTrue(config.load())

        XCTAssertEqual(config["server", "name"] as? String, "Workshop")
        XCTAssertEqual(config["server", "description"] as? String, "a = b")
        XCTAssertEqual(config["server", "port"] as? String, "4871")

        // Saving writes back the three settings and nothing made out of a comment.
        config["server", "name"] = "Workshop 2"
        let contents = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(contents.contains("Set to 0"))
        XCTAssertFalse(contents.contains("another"))
        XCTAssertEqual(contents.split(separator: "\n").filter { $0.contains("=") }.count, 3)
    }
}
