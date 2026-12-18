import XCTest
import WiredSwift
#if canImport(CryptoSwift)
import CryptoSwift
#endif
@testable import wired3Lib

/// A client that is slow, silent or gone must not affect the others nor the files.
final class ServerRobustnessIntegrationTests: SerializedIntegrationTestCase {
    func testClientThatStopsReadingDoesNotBlockTheOthers() throws {
        try withServer { runtime in
            let mute = try connect(runtime)
            let text = String(repeating: "x", count: 50_000)
            for _ in 0..<400 {
                let message = P7Message(withName: "wired.chat.say", spec: mute.spec)
                message.addParameter(field: "wired.chat.id", value: UInt32(1))
                message.addParameter(field: "wired.user.id", value: UInt32(1))
                message.addParameter(field: "wired.chat.say", value: text)
                App.clientsController.broadcast(message: message)
            }

            let start = Date()
            for _ in 0..<3 {
                let other = try connect(runtime)
                XCTAssertTrue(other.write(P7Message(withName: "wired.send_ping", spec: other.spec)))
                _ = try readMessage(from: other, expectedName: "wired.ping", maxReads: 20)
                other.disconnect()
            }
            XCTAssertLessThan(Date().timeIntervalSince(start), 10)
            XCTAssertTrue(mute.connected)
        }
    }

    /// A second error used to follow, and was read as the answer to the next request.
    func testRefusedUploadIsAnsweredOnce() throws {
        try withServer { runtime in
            let client = try connect(runtime)
            _ = try uploadFile(socket: client, path: "/Uploads/present.txt", data: Data("first".utf8))
            XCTAssertNotNil(waitForExistingPath([runtime.filesURL.appendingPathComponent("Uploads/present.txt").path], timeout: 5))

            XCTAssertThrowsError(try uploadFile(socket: client, path: "/Uploads/present.txt", data: Data("second".utf8))) { error in
                XCTAssertTrue(error.localizedDescription.contains("wired.error.file_exists"), error.localizedDescription)
            }

            // Whatever comes next is the answer to the ping, and nothing else.
            XCTAssertTrue(client.write(P7Message(withName: "wired.send_ping", spec: client.spec)))
            let next = try client.readMessage(timeout: 5, enforceDeadline: true)
            XCTAssertEqual(next.name, "wired.ping")
        }
    }

    func testInterruptedTransfersReleaseTheirConnection() throws {
        try withServer { runtime in
            try Data(count: 8_000_000).write(to: runtime.filesURL.appendingPathComponent("big.bin"))
            for _ in 0..<5 {
                let client = try connect(runtime)
                let download = P7Message(withName: "wired.transfer.download_file", spec: client.spec)
                download.addParameter(field: "wired.file.path", value: "/big.bin")
                download.addParameter(field: "wired.transfer.data_offset", value: UInt64(0))
                download.addParameter(field: "wired.transfer.rsrc_offset", value: UInt64(0))
                XCTAssertTrue(client.write(download))
                _ = try readMessage(from: client, expectedName: "wired.transfer.download", maxReads: 20)
                _ = try client.readOOB(timeout: 5)
                client.disconnect()
            }
            XCTAssertTrue(waitUntil { App.clientsController.connectedClientsSnapshot().isEmpty })
        }
    }

    func testPartialUploadOfAnotherVersionIsNotResumed() throws {
        try withServer { runtime in
            let old = Data(repeating: 1, count: 100_000), new = Data(repeating: 2, count: 150_000)
            try interruptUpload(of: old, after: 40_000, runtime)

            let client = try connect(runtime)
            XCTAssertEqual(try startUpload(of: new, client), 0)
            try client.writeOOB(data: new, timeout: 5)
            let file = runtime.filesURL.appendingPathComponent("Uploads/file.bin")
            XCTAssertTrue(waitUntil { (try? Data(contentsOf: file)) == new })
        }
    }

    func testUploadIsResumedWhileItsDeadConnectionIsStillOpen() throws {
        try withServer { runtime in
            let data = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            let lost = try connect(runtime)
            XCTAssertEqual(try startUpload(of: data, lost), 0)
            try lost.writeOOB(data: data.prefix(40_000), timeout: 5)
            usleep(200_000)

            let client = try connect(runtime)
            XCTAssertEqual(try startUpload(of: data, client), 40_000)
            try client.writeOOB(data: data.dropFirst(40_000), timeout: 5)
            let file = runtime.filesURL.appendingPathComponent("Uploads/file.bin")
            XCTAssertTrue(waitUntil { (try? Data(contentsOf: file)) == data })
            withExtendedLifetime(lost) {}
        }
    }

    // MARK: - Helpers

    private func interruptUpload(of data: Data, after count: Int, _ runtime: IntegrationServerRuntime) throws {
        let client = try connect(runtime)
        XCTAssertEqual(try startUpload(of: data, client), 0)
        try client.writeOOB(data: data.prefix(count), timeout: 5)
        client.disconnect()
        let partial = runtime.filesURL.appendingPathComponent("Uploads/file.bin.\(WiredTransferPartialExtension)")
        XCTAssertTrue(waitUntil { (try? Data(contentsOf: partial))?.count == count })
    }

    /// Requests the upload and returns the offset to resume from.
    private func startUpload(of data: Data, _ client: P7Socket) throws -> UInt64 {
        let request = P7Message(withName: "wired.transfer.upload_file", spec: client.spec)
        request.addParameter(field: "wired.file.path", value: "/Uploads/file.bin")
        request.addParameter(field: "wired.transfer.data_size", value: UInt64(data.count))
        request.addParameter(field: "wired.transfer.rsrc_size", value: UInt64(0))
        XCTAssertTrue(client.write(request))
        let ready = try readMessage(from: client, expectedName: "wired.transfer.upload_ready", maxReads: 40)
        let offset = try XCTUnwrap(ready.uint64(forField: "wired.transfer.data_offset"))

        let upload = P7Message(withName: "wired.transfer.upload", spec: client.spec)
        upload.addParameter(field: "wired.file.path", value: "/Uploads/file.bin")
        upload.addParameter(field: "wired.transfer.data", value: UInt64(data.count) - offset)
        upload.addParameter(field: "wired.transfer.rsrc", value: UInt64(0))
        upload.addParameter(field: "wired.transfer.finderinfo", value: Data())
        XCTAssertTrue(client.write(upload))
        return offset
    }

    private func waitUntil(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if condition() { return true }
            usleep(50_000)
        }
        return condition()
    }

    private func connect(_ runtime: IntegrationServerRuntime) throws -> P7Socket {
        try connectAndAuthenticate(runtime: runtime, username: "user", password: "pw").socket
    }

    private func withServer(_ body: (IntegrationServerRuntime) throws -> Void) throws {
        let runtime = try IntegrationServerRuntime()
        try runtime.start()
        defer { try? runtime.stop(cleanup: true) }

        XCTAssertTrue(App.usersController.save(user: User(username: "user", password: "pw".sha256())))
        let user = try XCTUnwrap(App.usersController.userWithPrivileges(withUsername: "user"))
        for privilege in ["wired.account.transfer.download_files", "wired.account.transfer.upload_files"] {
            XCTAssertTrue(App.usersController.setUserPrivilege(privilege, value: true, for: user))
        }
        App.filesController.createDefaultDirectoryIfMissing(
            path: runtime.filesURL.appendingPathComponent("Uploads").path,
            type: .uploads,
            privileges: nil
        )
        try body(runtime)
    }
}
