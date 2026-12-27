import XCTest
import WiredSwift
@testable import wired3Lib

/// The limits an administrator sets, seen by clients on real connections. Nothing here depends on the speed
/// of the machine: the tests wait for what must happen, and only check that a limit is not exceeded.
final class TransferLimitsIntegrationTests: SerializedIntegrationTestCase {
    private var runtime: IntegrationServerRuntime!
    private var clients: [P7Socket] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        runtime = try IntegrationServerRuntime()
        try runtime.start()
        runtime.ensurePrivilegedUser(username: "root", password: "pw")
        for name in ["alice", "bruno"] {
            XCTAssertTrue(App.usersController.save(user: User(username: name, password: "pw".sha256())))
            let user = try XCTUnwrap(App.usersController.user(withUsername: name))
            for right in ["download_files", "upload_files", "upload_anywhere"] {
                XCTAssertTrue(App.usersController.setUserPrivilege("wired.account.transfer.\(right)", value: true, for: user))
            }
        }
    }

    override func tearDownWithError() throws {
        clients.forEach { $0.disconnect() }
        clients = []
        try runtime?.stop(cleanup: true)
        runtime = nil
        try super.tearDownWithError()
    }

    // MARK: Queue

    func testAWaitingDownloadIsToldItsPlaceThenStarts() throws {
        let content = try makeFile("a.bin", bytes: 300_000)
        try setSettings(["wired.info.downloads": UInt32(1)])

        let first = try connect("alice"), second = try connect("bruno"), third = try connect("alice")
        try ask(first, download: "/a.bin")
        _ = try readMessage(from: first, expectedName: "wired.transfer.download", maxReads: 5)
        try ask(second, download: "/a.bin")
        XCTAssertEqual(try place(second), 1)
        try ask(third, download: "/a.bin")
        XCTAssertEqual(try place(third), 2)

        // Asked while waiting, the server answers.
        XCTAssertTrue(third.write(P7Message(withName: "wired.send_ping", spec: third.spec)))
        _ = try readMessage(from: third, expectedName: "wired.ping", maxReads: 5)

        XCTAssertEqual(try receive(first, content.count), content)
        first.disconnect()
        let start = try readMessage(from: second, expectedName: "wired.transfer.download", maxReads: 5)
        XCTAssertEqual(start.uint64(forField: "wired.transfer.data"), UInt64(content.count))
        XCTAssertEqual(try place(third), 1)
        // Leaving in the middle gives the place back.
        second.disconnect()
        _ = try readMessage(from: third, expectedName: "wired.transfer.download", maxReads: 5)
        XCTAssertEqual(try receive(third, content.count), content)
        try waitUntil("everything ended") { App.transfersController.transfers.isEmpty }
    }

    func testAWaitingClientThatLeavesIsForgotten() throws {
        try makeFile("a.bin", bytes: 50_000_000)
        try setSettings(["wired.info.downloads": UInt32(1)])
        let first = try connect("alice"), second = try connect("bruno"), third = try connect("alice")
        // One after the other: asked together, any of them can come first.
        try ask(first, download: "/a.bin")
        _ = try readMessage(from: first, expectedName: "wired.transfer.download", maxReads: 5)
        for client in [second, third] { try ask(client, download: "/a.bin") }
        try waitUntil("three known") { App.transfersController.transfers.count == 3 }
        second.disconnect()
        try waitUntil("forgotten") { App.transfersController.transfers.count == 2 }
        XCTAssertEqual(App.transfersController.transfers.map(\.queuePosition), [0, 1])
    }

    func testRaisingAndLoweringTheLimitAppliesToThoseWhoWait() throws {
        try makeFile("a.bin", bytes: 50_000_000)
        try setSettings(["wired.info.downloads": UInt32(1)])
        for _ in 0..<5 { try ask(try connect("alice"), download: "/a.bin") }
        func running() -> Int { App.transfersController.transfers.filter { $0.queuePosition == 0 }.count }
        try waitUntil("one of five") { App.transfersController.transfers.count == 5 && running() == 1 }
        try setSettings(["wired.info.downloads": UInt32(3)])
        try waitUntil("three") { running() == 3 }
        try setSettings(["wired.info.downloads": UInt32(1)])
        XCTAssertEqual(running(), 3)
        try setSettings(["wired.info.downloads": UInt32(0)])
        try waitUntil("all") { running() == 5 }
    }

    func testAnUploadHoldsNothingWhileItWaits() throws {
        try setSettings(["wired.info.uploads": UInt32(1)])
        let first = try connect("alice"), second = try connect("bruno")
        let content = Data(repeating: 7, count: 1_000)
        try ask(first, upload: "/one.bin", content.count)
        _ = try readMessage(from: first, expectedName: "wired.transfer.upload_ready", maxReads: 5)
        try ask(second, upload: "/two.bin", content.count)
        XCTAssertEqual(try place(second), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path("two.bin.WiredTransfer")))

        // The name is taken before its turn comes: it is told so, and nothing is overwritten.
        try Data("already".utf8).write(to: URL(fileURLWithPath: path("two.bin")))
        try send(first, content)
        let refusal = try readMessage(from: second, expectedName: "wired.error", maxReads: 5)
        XCTAssertEqual(refusal.string(forField: "wired.error.string"), "wired.error.file_exists")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path("one.bin"))), content)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path("two.bin"))), Data("already".utf8))
        try waitUntil("place given back") { App.transfersController.transfers.isEmpty }
    }

    func testAnUploadResumesAfterWaiting() throws {
        let content = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 / 100) })
        let cut = try connect("alice")
        try ask(cut, upload: "/r.bin", content.count)
        _ = try readMessage(from: cut, expectedName: "wired.transfer.upload_ready", maxReads: 5)
        XCTAssertTrue(cut.write(announce(cut, content.count)))
        try cut.writeOOB(data: content.prefix(80_000), timeout: 5)
        cut.disconnect()
        try waitUntil("cut") { App.transfersController.transfers.isEmpty }

        try setSettings(["wired.info.uploads": UInt32(1)])
        let holder = try connect("bruno"), again = try connect("alice")
        try ask(holder, upload: "/h.bin", 10)
        _ = try readMessage(from: holder, expectedName: "wired.transfer.upload_ready", maxReads: 5)
        try ask(again, upload: "/r.bin", content.count)
        XCTAssertEqual(try place(again), 1)
        holder.disconnect()
        let ready = try readMessage(from: again, expectedName: "wired.transfer.upload_ready", maxReads: 5)
        XCTAssertEqual(ready.uint64(forField: "wired.transfer.data_offset"), 80_000)
        try send(again, content.suffix(from: 80_000))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path("r.bin"))), content)
    }

    func testStoppingTheServerReleasesThoseWhoWait() throws {
        try makeFile("a.bin", bytes: 50_000_000)
        try setSettings(["wired.info.downloads": UInt32(1), "wired.info.download_speed": UInt32(1_000)])
        for name in ["alice", "bruno", "alice"] { try ask(try connect(name), download: "/a.bin") }
        try waitUntil("three known") { App.transfersController.transfers.count == 3 }
        let transfers = try XCTUnwrap(App.transfersController)
        try runtime.stop(cleanup: true)
        runtime = nil
        try waitUntil("released") { transfers.transfers.isEmpty }
    }

    func testManyWaitWithoutHarm() throws {
        try makeFile("a.bin", bytes: 1_000)
        try setSettings(["wired.info.downloads": UInt32(1)])
        let holder = try connect("bruno")
        try makeFile("large.bin", bytes: 50_000_000)
        try ask(holder, download: "/large.bin")
        _ = try readMessage(from: holder, expectedName: "wired.transfer.download", maxReads: 5)
        let waiting = try (0..<30).map { _ in try connect("alice") }
        for client in waiting { try ask(client, download: "/a.bin") }
        try waitUntil("all known") { App.transfersController.transfers.count == 31 }
        XCTAssertEqual(App.transfersController.transfers.map(\.queuePosition).sorted(), Array(0...30))
        waiting.prefix(15).forEach { $0.disconnect() }
        holder.disconnect()
        for client in waiting.dropFirst(15) {
            _ = try readMessage(from: client, expectedName: "wired.transfer.download", maxReads: 5_000)
            XCTAssertEqual(try receive(client, 1_000).count, 1_000)
        }
        try waitUntil("all ended") { App.transfersController.transfers.isEmpty }
    }

    // MARK: Speed

    /// Only a lower bound: a loaded machine is slower, never faster.
    func testSpeedIsNeverExceeded() throws {
        let content = try makeFile("a.bin", bytes: 100_000)
        try setSettings(["wired.info.download_speed": UInt32(100_000), "wired.info.upload_speed": UInt32(100_000)])
        let down = try connect("alice"), up = try connect("bruno")
        var start = Date()
        try ask(down, download: "/a.bin")
        _ = try readMessage(from: down, expectedName: "wired.transfer.download", maxReads: 5)
        XCTAssertEqual(try receive(down, content.count), content)
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 0.75)

        // What the compression hides counts too.
        start = Date()
        let zeros = Data(count: 100_000)
        try ask(up, upload: "/z.bin", zeros.count)
        _ = try readMessage(from: up, expectedName: "wired.transfer.upload_ready", maxReads: 5)
        try send(up, zeros)
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 0.75)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path("z.bin"))), zeros)
    }

    /// Several hundred KB wait in the system on both sides, which would take minutes to go through.
    func testACancelledUploadGivesItsPlaceBackAtOnce() throws {
        try setSettings(["wired.info.upload_speed": UInt32(2_000)])
        let client = try connect("alice")
        try ask(client, upload: "/slow.bin", 5_000_000)
        _ = try readMessage(from: client, expectedName: "wired.transfer.upload_ready", maxReads: 5)
        XCTAssertTrue(client.write(announce(client, 5_000_000)))
        let block = Data((0..<65_536).map { _ in UInt8.random(in: 0...255) })
        let hasSent = DispatchSemaphore(value: 0)
        Foundation.Thread {
            // Ends when the connection does.
            while (try? client.writeOOB(data: block, timeout: 60)) != nil { hasSent.signal() }
            hasSent.signal()
        }.start()
        hasSent.wait()
        // Until the buffers are full: the next block is then stuck half way.
        while hasSent.wait(timeout: .now() + 2) == .success {}
        client.disconnect()
        try waitUntil("place given back", timeout: 20) { App.transfersController.transfers.isEmpty }
    }

    // MARK: Accounts

    func testLimitsOfAccountsAndGroupsAreKeptAndCombined() throws {
        let root = try connect("root")
        try request(root, "wired.account.create_group", ["wired.account.name": "readers", "wired.account.transfer.download_limit": UInt32(5),
                                                         "wired.account.transfer.download_speed_limit": UInt32(50_000)])
        try request(root, "wired.account.edit_user", ["wired.account.name": "alice", "wired.account.groups": ["readers"],
                                                      "wired.account.transfer.download_limit": UInt32(8),
                                                      "wired.account.transfer.upload_speed_limit": UInt32.max])
        // What an administrator reads is what was typed, not what comes from the groups.
        let account = try request(root, "wired.account.read_user", ["wired.account.name": "alice"], answer: "wired.account.user")
        XCTAssertEqual(account.uint32(forField: "wired.account.transfer.download_limit"), 8)
        XCTAssertEqual(account.uint32(forField: "wired.account.transfer.download_speed_limit"), 0)
        XCTAssertEqual(account.uint32(forField: "wired.account.transfer.upload_speed_limit"), .max)
        let group = try request(root, "wired.account.read_group", ["wired.account.name": "readers"], answer: "wired.account.group")
        XCTAssertEqual(group.uint32(forField: "wired.account.transfer.download_speed_limit"), 50_000)

        let alice = try XCTUnwrap(App.usersController.user(withUsername: "alice"))
        XCTAssertEqual(App.usersController.transferLimits(of: alice), TransferLimits(downloads: 5, uploads: 0, downloadSpeed: 50_000, uploadSpeed: .max))
        // The privileges, in the same table, are untouched.
        XCTAssertTrue(alice.hasPrivilege(name: "wired.account.transfer.download_files"))

        try request(root, "wired.account.edit_group", ["wired.account.name": "readers", "wired.account.transfer.download_limit": UInt32(0),
                                                       "wired.account.transfer.download_speed_limit": UInt32(0)])
        XCTAssertEqual(App.usersController.transferLimits(of: alice), TransferLimits(downloads: 8, uploadSpeed: .max))
    }

    func testTheLimitOfAnAccountFollowsItsTransfers() throws {
        try makeFile("a.bin", bytes: 50_000_000)
        let root = try connect("root")
        try request(root, "wired.account.edit_user", ["wired.account.name": "alice", "wired.account.transfer.download_limit": UInt32(1)])
        for name in ["alice", "alice", "bruno"] { try ask(try connect(name), download: "/a.bin") }
        try waitUntil("alice waits, bruno does not") {
            let places = App.transfersController.transfers.map { "\($0.client.user?.username ?? "")\($0.queuePosition)" }
            return places.sorted() == ["alice0", "alice1", "bruno0"]
        }
        try request(root, "wired.account.edit_user", ["wired.account.name": "alice", "wired.account.transfer.download_limit": UInt32(0)])
        try waitUntil("both of alice") { App.transfersController.transfers.allSatisfy { $0.queuePosition == 0 } }
        // An account that disappears gives everything back.
        try request(root, "wired.account.delete_user", ["wired.account.name": "alice", "wired.account.disconnect_users": true])
        try waitUntil("only bruno") { App.transfersController.transfers.count == 1 }
    }

    func testGuestsAreCountedByAddress() {
        let guest = User(username: "guest", password: ""), alice = User(username: "alice", password: "")
        XCTAssertNotEqual(TransfersController.person(for: guest, address: "10.0.0.1"), TransfersController.person(for: guest, address: "10.0.0.2"))
        XCTAssertEqual(TransfersController.person(for: alice, address: "10.0.0.1"), TransfersController.person(for: alice, address: "10.0.0.2"))
    }

    // MARK: Helpers

    private func path(_ name: String) -> String { runtime.filesURL.appendingPathComponent(name).path }

    @discardableResult
    private func makeFile(_ name: String, bytes: Int) throws -> Data {
        let data = Data((0..<4_096).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        var content = Data()
        while content.count < bytes { content.append(data) }
        content = content.prefix(bytes)
        try content.write(to: URL(fileURLWithPath: path(name)))
        return content
    }

    private func connect(_ name: String) throws -> P7Socket {
        let socket = try connectAndAuthenticate(runtime: runtime, username: name, password: "pw").socket
        clients.append(socket)
        return socket
    }

    @discardableResult
    private func request(_ client: P7Socket, _ name: String, _ fields: [String: Any], answer: String = "wired.okay") throws -> P7Message {
        let message = P7Message(withName: name, spec: client.spec)
        for (field, value) in fields { message.addParameter(field: field, value: value) }
        XCTAssertTrue(client.write(message))
        return try readMessage(from: client, expectedName: answer, maxReads: 40)
    }

    private func setSettings(_ fields: [String: Any]) throws {
        try request(try connect("root"), "wired.settings.set_settings", fields)
    }

    private func ask(_ client: P7Socket, download path: String) throws {
        let message = P7Message(withName: "wired.transfer.download_file", spec: client.spec)
        message.addParameter(field: "wired.file.path", value: path)
        message.addParameter(field: "wired.transfer.data_offset", value: UInt64(0))
        message.addParameter(field: "wired.transfer.rsrc_offset", value: UInt64(0))
        XCTAssertTrue(client.write(message))
    }

    private func ask(_ client: P7Socket, upload path: String, _ size: Int) throws {
        let message = P7Message(withName: "wired.transfer.upload_file", spec: client.spec)
        message.addParameter(field: "wired.file.path", value: path)
        message.addParameter(field: "wired.transfer.data_size", value: UInt64(size))
        message.addParameter(field: "wired.transfer.rsrc_size", value: UInt64(0))
        XCTAssertTrue(client.write(message))
    }

    private func announce(_ client: P7Socket, _ size: Int) -> P7Message {
        let message = P7Message(withName: "wired.transfer.upload", spec: client.spec)
        message.addParameter(field: "wired.transfer.data", value: UInt64(size))
        message.addParameter(field: "wired.transfer.rsrc", value: UInt64(0))
        return message
    }

    /// Sends the rest of a file, and waits until the server has it.
    private func send(_ client: P7Socket, _ content: Data) throws {
        XCTAssertTrue(client.write(announce(client, content.count)))
        var rest = Data(content)
        while !rest.isEmpty {
            try client.writeOOB(data: Data(rest.prefix(50_000)), timeout: 30)
            rest = Data(rest.dropFirst(50_000))
        }
        XCTAssertTrue(client.write(P7Message(withName: "wired.send_ping", spec: client.spec)))
        _ = try readMessage(from: client, expectedName: "wired.ping", maxReads: 5)
    }

    private func receive(_ client: P7Socket, _ count: Int) throws -> Data {
        var data = Data()
        while data.count < count { data.append(try client.readOOB(timeout: 30)) }
        return data
    }

    private func place(_ client: P7Socket) throws -> UInt32? {
        try readMessage(from: client, expectedName: "wired.transfer.queue", maxReads: 5).uint32(forField: "wired.transfer.queue_position")
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 30, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("not in time: \(what)") }
            usleep(20_000)
        }
    }
}
