import XCTest
@testable import WiredServerAppLib

final class ServerProgramInstallerTests: XCTestCase {
    private var folder: URL!
    private var installer: ServerProgramInstaller!
    private var newProgram: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("server-update-\(UUID().uuidString)")
        installer = ServerProgramInstaller(workingDirectory: folder)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try write("old program", to: installer.program)
        try write("old specification", to: installer.specification)
        try write("old database", to: folder.appendingPathComponent("wired3.db"))
        try write("old changes", to: folder.appendingPathComponent("wired3.db-wal"))
        newProgram = folder.appendingPathComponent("new-program")
        try write("new program", to: newProgram)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func write(_ text: String, to url: URL) throws { try Data(text.utf8).write(to: url) }
    private func read(_ name: String) -> String? { try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }

    func testInstallReplacesTheProgramAndMakesItExecutable() throws {
        try installer.install(from: newProgram, expectedSHA256: ServerProgramInstaller.sha256(of: newProgram))
        XCTAssertEqual(read("bin/wired3"), "new program")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: installer.program.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("bin/.updates").path), [])
    }

    func testAProgramWithAnotherHashIsRefusedAndNothingChanges() {
        XCTAssertThrowsError(try installer.install(from: newProgram, expectedSHA256: String(repeating: "0", count: 64)))
        XCTAssertEqual(read("bin/wired3"), "old program")
    }

    func testAFailedUpdateGivesBackProgramSpecificationAndDatabase() throws {
        try installer.saveCurrentState()
        try installer.install(from: newProgram, expectedSHA256: ServerProgramInstaller.sha256(of: newProgram))
        try write("new specification", to: installer.specification)
        try write("changed database", to: folder.appendingPathComponent("wired3.db"))
        try write("new shared memory", to: folder.appendingPathComponent("wired3.db-shm"))

        try installer.restoreSavedState()

        XCTAssertEqual(read("bin/wired3"), "old program")
        XCTAssertEqual(read("wired.xml"), "old specification")
        XCTAssertEqual(read("wired3.db"), "old database")
        XCTAssertEqual(read("wired3.db-wal"), "old changes")
        XCTAssertNil(read("wired3.db-shm"), "a file the copy did not have must not stay beside the old database")
        XCTAssertEqual(read("before-update/left-by-failed-update/wired3.db"), "changed database")
    }

    func testOnlyTheLastCopyIsKept() throws {
        try installer.saveCurrentState()
        try write("later database", to: folder.appendingPathComponent("wired3.db"))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("wired3.db-wal"))
        try installer.saveCurrentState()
        XCTAssertEqual(read("before-update/wired3.db"), "later database")
        XCTAssertNil(read("before-update/wired3.db-wal"))
    }

    func testRestoringWithoutACopyChangesNothing() {
        XCTAssertThrowsError(try installer.restoreSavedState())
        XCTAssertEqual(read("bin/wired3"), "old program")
        XCTAssertEqual(read("wired3.db"), "old database")
    }
}

final class ServerProgramStateTests: XCTestCase {
    private func state(_ installed: String?, _ bundled: String, _ installedBuild: Int?, _ bundledBuild: Int?) -> ServerProgramState {
        .compare(installedSHA256: installed, bundledSHA256: bundled, installedBuild: installedBuild, bundledBuild: bundledBuild)
    }

    func testStates() {
        XCTAssertEqual(state(nil, "b", nil, 52), .missing)
        XCTAssertEqual(state("b", "b", 52, 52), .current)
        XCTAssertEqual(state("a", "b", 51, 52), .updateReady)
        XCTAssertEqual(state("a", "b", nil, 52), .updateReady, "a program that says nothing is replaced, as before")
        XCTAssertEqual(state("a", "b", 53, 52), .current, "an older application never takes the server back")
    }

    func testBuildNumberOfTheVersionLine() {
        XCTAssertEqual(ServerProgramState.build(fromVersionLine: "wired3 3.0 (51+eb43b68)\n"), 51)
        XCTAssertNil(ServerProgramState.build(fromVersionLine: "wired3"))
    }

    func testConnectionsTheServerOpenedItselfAreNotCounted() {
        let output = """
        COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME
        wired3  10 u 12u IPv4 0x1 0t0 TCP 127.0.0.1:4899->127.0.0.1:52011 (ESTABLISHED)
        wired3  10 u 13u IPv6 0x2 0t0 TCP [::1]:4899->[::1]:52012 (ESTABLISHED)
        wired3  10 u 14u IPv4 0x3 0t0 TCP 10.0.0.2:61000->203.0.113.5:4899 (ESTABLISHED)
        wired3  10 u 15u IPv4 0x4 0t0 TCP *:4899 (LISTEN)
        """
        XCTAssertEqual(ServerConnections.count(inLsofOutput: output, port: 4899), 2)
    }

    func testProcessOfALaunchdJob() {
        XCTAssertEqual(LaunchAgentStatus.pid(inPrintOutput: "gui/501/x = {\n\tstate = running\n\n\tpid = 412\n}"), 412)
        XCTAssertNil(LaunchAgentStatus.pid(inPrintOutput: "gui/501/x = {\n\tstate = not running\n\t\tpid = 9\n}"))
    }
}

final class UpdateConfigurationTests: XCTestCase {
    private let key = Data(repeating: 7, count: 32).base64EncodedString()

    private func configuration(feed: String = "https://example.org/a.xml", key: String? = nil, channel: String = "stable") -> UpdateConfiguration {
        UpdateConfiguration(info: ["SUFeedURL": feed, "SUPublicEDKey": key ?? self.key, "WiredReleaseChannel": channel, "WiredReleaseName": ""])
    }

    func testABuildWithoutKeyOrWithAnUnprotectedFeedDoesNotLookForUpdates() {
        XCTAssertTrue(configuration().isUsable)
        XCTAssertFalse(configuration(key: "").isUsable)
        XCTAssertFalse(configuration(key: "c2hvcnQ=").isUsable)
        XCTAssertFalse(configuration(feed: "http://example.org/a.xml").isUsable)
        XCTAssertFalse(configuration(feed: "").isUsable)
        XCTAssertTrue(configuration(feed: "http://127.0.0.1:8000/a.xml").isUsable)
    }

    func testAFinalVersionNeverReceivesBetasUnlessAsked() {
        XCTAssertEqual(configuration().allowedChannels(chosen: nil), [])
        XCTAssertEqual(configuration(channel: "").allowedChannels(chosen: nil), [], "an unknown build is treated as a final version")
        XCTAssertEqual(configuration().allowedChannels(chosen: true), ["beta"])
    }

    func testABetaReceivesTheNextOnesUnlessRefused() {
        XCTAssertEqual(configuration(channel: "beta").allowedChannels(chosen: nil), ["beta"])
        XCTAssertEqual(configuration(channel: "beta").allowedChannels(chosen: false), [])
    }

    func testVersionsWithTheSameNameShowTheirBuild() {
        XCTAssertTrue(UpdateConfiguration.names(update: "3.0 beta 27", updateBuild: "53", current: "3.0 beta 26", currentBuild: "52")
            == ("3.0 beta 27", "3.0 beta 26"))
        XCTAssertTrue(UpdateConfiguration.names(update: "3.0", updateBuild: "53", current: "3.0", currentBuild: "52")
            == ("3.0 (53)", "3.0 (52)"))
    }

    func testSparkleFindsTheVersionNames() {
        let names = VersionNames(releaseName: "3.0 beta 26")
        XCTAssertTrue(names.responds(to: NSSelectorFromString("formatUpdateDisplayVersionFromUpdate:andBundleDisplayVersion:withBundleVersion:")))
        XCTAssertTrue(names.responds(to: NSSelectorFromString("formatBundleDisplayVersion:withBundleVersion:matchingUpdate:")))
    }
}

final class TranslationTests: XCTestCase {
    /// The three languages have the same keys, and the same values to fill in.
    func testTheThreeLanguagesAreComplete() throws {
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/WiredServerApp/Resources")
        func table(_ language: String) throws -> [String: String] {
            let url = resources.appendingPathComponent("\(language).lproj/Localizable.strings")
            let data = try Data(contentsOf: url)
            return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
        }
        let english = try table("en")
        for language in ["fr", "de"] {
            let other = try table(language)
            for (key, value) in english where key.hasPrefix("updates.") || key.contains("server_update") {
                let translated = try XCTUnwrap(other[key], "\(key) is missing in \(language)")
                for mark in ["%@", "%d"] {
                    XCTAssertEqual(translated.components(separatedBy: mark).count, value.components(separatedBy: mark).count, "\(language) \(key)")
                }
            }
        }
    }
}
