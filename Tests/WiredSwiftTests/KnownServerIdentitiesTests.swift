import XCTest
@testable import WiredSwift

final class KnownServerIdentitiesTests: XCTestCase {
    private var folder: URL!
    private var file: URL { folder.appendingPathComponent("known.json") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("known-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    private func decide(_ store: KnownServerIdentities, _ classical: String, _ postQuantum: String? = nil,
                        host: String = "example.org", port: Int = 4871) -> KnownServerIdentities.Outcome {
        store.decide(fingerprint: classical, postQuantum: postQuantum, host: host, port: port)
    }

    private func content() throws -> [String: String] {
        try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
    }

    private let silent = KnownServerIdentities.Outcome(isAccepted: true, events: [])

    func testTheIdentityTheUserAcceptedReplacesTheRecordedOne() throws {
        let store = KnownServerIdentities(fileURL: file)
        _ = decide(store, "aa11", "bb22")
        func accepts(_ classical: String, _ postQuantum: String?, accepting: (String, String?)) -> Bool {
            store.decide(fingerprint: classical, postQuantum: postQuantum, host: "example.org", port: 4871,
                         accepted: .init(classical: accepting.0, postQuantum: accepting.1)).isAccepted
        }
        XCTAssertFalse(accepts("cc33", "dd44", accepting: ("cc33", "bb22")))
        XCTAssertFalse(accepts("ee55", "dd44", accepting: ("cc33", "dd44")))
        XCTAssertFalse(accepts("cc33", nil, accepting: ("cc33", nil)), "a server that stops proving its post-quantum identity")
        XCTAssertEqual(try content()["example.org:4871"], "aa11")
        XCTAssertTrue(accepts("cc33", "dd44", accepting: ("cc33", "dd44")))
        XCTAssertEqual(try content(), ["example.org:4871": "cc33", "example.org:4871#pq": "dd44"])
    }

    func testForgettingAServerRecordsTheNextIdentityAndLeavesTheOthers() throws {
        let store = KnownServerIdentities(fileURL: file)
        _ = decide(store, "aa11", "bb22")
        _ = decide(store, "cc33", host: "other.example.org")
        XCTAssertTrue(store.forget(host: "EXAMPLE.org", port: 4871))
        XCTAssertEqual(try content(), ["other.example.org:4871": "cc33"])
        XCTAssertTrue(decide(store, "dd44").isAccepted)

        try Data("not json".utf8).write(to: file)
        let unreadable = KnownServerIdentities(fileURL: file)
        XCTAssertFalse(unreadable.forget(host: "example.org", port: 4871))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "not json")
    }

    func testFirstIdentityIsRecordedAndAnyOtherRefused() throws {
        let store = KnownServerIdentities(fileURL: file)
        XCTAssertEqual(decide(store, "", host: "old.example.org"), .init(isAccepted: true, events: [.withoutIdentity]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(decide(store, "aa11"), .init(isAccepted: true, events: [.recorded(.classical, fingerprint: "aa11")]))
        XCTAssertEqual(decide(store, "aa11"), silent)

        // Kept across restarts, readable by its owner only.
        let restarted = KnownServerIdentities(fileURL: file)
        XCTAssertEqual(decide(restarted, "aa11"), silent)
        XCTAssertEqual(decide(restarted, "aa11", host: "EXAMPLE.org"), silent)
        XCTAssertEqual(decide(restarted, "bb22"),
                       .init(isAccepted: false, events: [.refused(.classical, shown: "bb22", recorded: "aa11")]))
        XCTAssertEqual(decide(restarted, ""),
                       .init(isAccepted: false, events: [.refused(.classical, shown: "", recorded: "aa11")]))
        XCTAssertTrue(decide(restarted, "bb22", port: 4872).isAccepted)
        try assertOnlyTheUserMayOpen(file.path)
    }

    /// The post-quantum identity of a server is expected once it has been seen: a server known by
    /// it cannot later come without it, or with another.
    func testPostQuantumIdentityIsExpectedOnceSeen() throws {
        let store = KnownServerIdentities(fileURL: file)
        XCTAssertTrue(decide(store, "aa").isAccepted)
        XCTAssertEqual(decide(store, "aa"), silent)
        XCTAssertEqual(decide(store, "aa", "pq"), .init(isAccepted: true, events: [.recorded(.postQuantum, fingerprint: "pq")]))

        let reloaded = KnownServerIdentities(fileURL: file)
        XCTAssertEqual(decide(reloaded, "aa", "pq"), silent)
        XCTAssertEqual(decide(reloaded, "aa"),
                       .init(isAccepted: false, events: [.refused(.postQuantum, shown: "", recorded: "pq")]))
        XCTAssertEqual(decide(reloaded, "aa", "other"),
                       .init(isAccepted: false, events: [.refused(.postQuantum, shown: "other", recorded: "pq")]))
        XCTAssertEqual(try content(), ["example.org:4871": "aa", "example.org:4871#pq": "pq"])
    }

    /// Whoever is refused for one identity must not leave the other behind: the real server would
    /// be refused in turn when it shows its own.
    func testARefusedConnectionRecordsNothing() throws {
        let store = KnownServerIdentities(fileURL: file)
        XCTAssertTrue(decide(store, "aa").isAccepted)
        let before = try Data(contentsOf: file)

        var events: [KnownServerIdentities.Event] = []
        let trust = store.handlers(host: "example.org", port: 4871) { events.append($0) }
        XCTAssertTrue(trust.postQuantum("impostor"))
        XCTAssertFalse(trust.identity("bb", false, true))
        XCTAssertEqual(events, [.refused(.classical, shown: "bb", recorded: "aa")])
        XCTAssertEqual(try Data(contentsOf: file), before)

        // A connection that stops between the two leaves nothing either.
        XCTAssertTrue(trust.postQuantum("impostor"))
        XCTAssertEqual(try Data(contentsOf: file), before)

        // The real server, updated since, is welcome with its new post-quantum identity.
        XCTAssertTrue(trust.postQuantum("pq"))
        XCTAssertTrue(trust.identity("aa", false, true))
        XCTAssertEqual(events.last, .recorded(.postQuantum, fingerprint: "pq"))

        // A wrong post-quantum identity is refused at once, and said.
        XCTAssertFalse(trust.postQuantum(nil))
        XCTAssertEqual(events.last, .refused(.postQuantum, shown: "", recorded: "pq"))
        XCTAssertEqual(try content(), ["example.org:4871": "aa", "example.org:4871#pq": "pq"])
    }

    /// A damaged file must not turn into "never met anyone": whoever answers would be accepted.
    func testAnUnreadableFileAcceptsNobodyAndIsLeftAsItIs() throws {
        for damaged in ["", "{\"example.org:4871\": \"aa1", "[]"] {
            try Data(damaged.utf8).write(to: file)

            let store = KnownServerIdentities(fileURL: file)
            XCTAssertTrue(store.isUnreadable)
            let refused = KnownServerIdentities.Outcome(isAccepted: false, events: [.unreadable])
            XCTAssertEqual(decide(store, "aa11"), refused)
            XCTAssertEqual(decide(store, "aa11", "pq11"), refused)
            XCTAssertEqual(decide(store, "", host: "other.example.org"), refused)
            // Said whichever handler refuses.
            var events: [KnownServerIdentities.Event] = []
            let trust = store.handlers(host: "example.org", port: 4871) { events.append($0) }
            XCTAssertFalse(trust.postQuantum("pq11"))
            XCTAssertEqual(events, [.unreadable])
            XCTAssertTrue(trust.postQuantum(nil))
            XCTAssertFalse(trust.identity("aa11", false, true))
            XCTAssertEqual(events, [.unreadable, .unreadable])
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), damaged)
        }
    }

    /// An identity that could not be written is not announced as saved, holds for as long as the
    /// program runs, and is written as soon as it can be.
    func testAnIdentityThatCannotBeSavedIsReportedAndSavedLater() throws {
        let blocked = folder.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        let store = KnownServerIdentities(fileURL: blocked.appendingPathComponent("known.json"))

        func failed(_ outcome: KnownServerIdentities.Outcome) -> Bool {
            guard outcome.isAccepted, outcome.events.count == 1, case .notSaved = outcome.events[0] else { return false }
            return true
        }
        XCTAssertTrue(failed(decide(store, "aa", "pq")))
        XCTAssertTrue(failed(decide(store, "aa", "pq")))
        XCTAssertFalse(decide(store, "bb", "pq").isAccepted)

        try FileManager.default.removeItem(at: blocked)
        XCTAssertEqual(decide(store, "aa", "pq"), silent)
        XCTAssertEqual(decide(KnownServerIdentities(fileURL: store.fileURL), "aa", "pq"), silent)
    }

    func testIdentitiesAcceptedElsewhereAreFollowed() throws {
        var accepted: KnownServerIdentities.AcceptedIdentities?
        let store = KnownServerIdentities(fileURL: file, acceptedElsewhere: { _, _ in accepted })
        XCTAssertTrue(decide(store, "aa", "pq").isAccepted)
        XCTAssertFalse(decide(store, "bb", "pr").isAccepted)

        // Only half of the change was accepted: refused, and nothing is updated.
        accepted = .init(classical: "bb", postQuantum: "pq")
        XCTAssertFalse(decide(store, "bb", "pr").isAccepted)
        XCTAssertEqual(decide(store, "aa", "pq"), silent)

        accepted = .init(classical: "bb", postQuantum: "pr")
        XCTAssertEqual(decide(store, "bb", "pr"), .init(isAccepted: true, events: [.updated(.postQuantum, fingerprint: "pr"),
                                                                                  .updated(.classical, fingerprint: "bb")]))
        XCTAssertFalse(decide(store, "aa", "pq").isAccepted)
        // Going without an identity is never taken from elsewhere.
        accepted = .init(classical: "", postQuantum: nil)
        XCTAssertFalse(decide(store, "bb").isAccepted)
        XCTAssertFalse(decide(store, "", "pr").isAccepted)
    }

    func testAnUnreadableFileLeavesTheServersAcceptedElsewhere() throws {
        try Data("{\"example.org".utf8).write(to: file)
        let store = KnownServerIdentities(fileURL: file, acceptedElsewhere: { host, _ in
            switch host {
            case "example.org": return .init(classical: "aa", postQuantum: "pq")
            case "older.example.org": return .init(classical: "aa", postQuantum: nil)
            default: return nil
            }
        })
        XCTAssertEqual(decide(store, "aa", "pq"), silent)
        XCTAssertEqual(decide(store, "aa", host: "older.example.org"), silent)
        XCTAssertFalse(decide(store, "aa").isAccepted)
        XCTAssertFalse(decide(store, "bb", "pq").isAccepted)
        XCTAssertFalse(decide(store, "aa", "pq", host: "other.example.org").isAccepted)
        XCTAssertFalse(decide(store, "", host: "other.example.org").isAccepted)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "{\"example.org")
    }
}
