import XCTest
@testable import WiredSwift

final class KnownServerIdentitiesTests: XCTestCase {
    func testFirstIdentityIsRecordedAndAnyOtherRefused() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("known-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("known.json")

        let store = KnownServerIdentities(fileURL: file)
        XCTAssertEqual(store.decide(fingerprint: "", host: "old.example.org", port: 4871), .withoutIdentity)
        XCTAssertEqual(store.decide(fingerprint: "aa11", host: "example.org", port: 4871), .recorded)
        XCTAssertEqual(store.decide(fingerprint: "aa11", host: "example.org", port: 4871), .known)

        // Kept across restarts, readable by its owner only.
        let restarted = KnownServerIdentities(fileURL: file)
        XCTAssertEqual(restarted.decide(fingerprint: "aa11", host: "example.org", port: 4871), .known)
        XCTAssertEqual(restarted.decide(fingerprint: "bb22", host: "example.org", port: 4871), .refused)
        XCTAssertEqual(restarted.decide(fingerprint: "", host: "example.org", port: 4871), .refused)
        XCTAssertEqual(restarted.decide(fingerprint: "bb22", host: "example.org", port: 4872), .recorded)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    /// A damaged file must not turn into "never met anyone": whoever answers would be accepted.
    func testAnUnreadableFileAcceptsNobodyAndIsLeftAsItIs() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("known-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        for damaged in ["", "{\"example.org:4871\": \"aa1", "[]"] {
            try Data(damaged.utf8).write(to: file)

            let store = KnownServerIdentities(fileURL: file)
            XCTAssertTrue(store.isUnreadable)
            XCTAssertEqual(store.decide(fingerprint: "aa11", host: "example.org", port: 4871), .unreadable)
            XCTAssertEqual(store.decide(fingerprint: "", host: "other.example.org", port: 4871), .unreadable)
            XCTAssertEqual(store.decidePostQuantum(fingerprint: "pq11", host: "example.org", port: 4871), .unreadable)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), damaged)
        }
    }
}
