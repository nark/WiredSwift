import Foundation
import XCTest
@testable import WiredSwift

final class ConfigFileDefaultsTests: XCTestCase {
    func testAddsSecuritySectionWhenMissing() throws {
        let fileURL = try makeTempConfigFile(contents: """
[server]
port = 4871
""")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        XCTAssertTrue(ConfigFileDefaults.ensureStrictIdentitySetting(at: fileURL.path))

        let contents = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(contents.contains("[security]\nstrict_identity = yes"))
    }

    func testInsertsMissingKeyInsideExistingSecuritySection() throws {
        let fileURL = try makeTempConfigFile(contents: """
[server]
port = 4871

[security]
; keep this comment

[advanced]
cipher = SECURE_ONLY
""")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        XCTAssertTrue(ConfigFileDefaults.ensureStrictIdentitySetting(at: fileURL.path))

        let contents = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(contents.contains("[security]\n; keep this comment\n\nstrict_identity = yes\n[advanced]"))
    }

    func testDoesNothingWhenStrictIdentityAlreadyExists() throws {
        let original = """
[security]
strict_identity = no
"""
        let fileURL = try makeTempConfigFile(contents: original)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        XCTAssertFalse(ConfigFileDefaults.ensureStrictIdentitySetting(at: fileURL.path))

        let contents = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertEqual(contents, original)
    }

    /// What a Windows editor writes. The whole file used to be taken for one line.
    func testWindowsLineEnds() throws {
        let fileURL = try makeTempConfigFile(contents: "[server]\r\nport = 4871\r\n\r\n[security]\r\n; note\r\n\r\n[advanced]\r\na = b\r\n")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        XCTAssertTrue(ConfigFileDefaults.ensureStrictIdentitySetting(at: fileURL.path))
        XCTAssertFalse(ConfigFileDefaults.ensureStrictIdentitySetting(at: fileURL.path))
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8),
                       "[server]\r\nport = 4871\r\n\r\n[security]\r\n; note\r\n\r\nstrict_identity = yes\r\n[advanced]\r\na = b\r\n")

        let config = Config(withPath: fileURL.path)
        XCTAssertTrue(config.load())
        XCTAssertEqual(config["server", "port"] as? String, "4871")
        XCTAssertEqual(config["security", "strict_identity"] as? String, "yes")
        XCTAssertEqual(config["advanced", "a"] as? String, "b")
    }

    private func makeTempConfigFile(contents: String) throws -> URL {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("ini")
        try contents.write(to: fileURL, atomically: true, encoding: .utf8)
        return fileURL
    }

    static var allTests = [
        ("testAddsSecuritySectionWhenMissing", testAddsSecuritySectionWhenMissing),
        ("testInsertsMissingKeyInsideExistingSecuritySection", testInsertsMissingKeyInsideExistingSecuritySection),
        ("testDoesNothingWhenStrictIdentityAlreadyExists", testDoesNothingWhenStrictIdentityAlreadyExists),
    ]
}
