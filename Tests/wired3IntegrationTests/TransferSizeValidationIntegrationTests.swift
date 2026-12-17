import XCTest
import WiredSwift
#if canImport(CryptoSwift)
import CryptoSwift
#endif
@testable import wired3Lib

/// Sizes and offsets sent by clients must never stop the server.
final class TransferSizeValidationIntegrationTests: SerializedIntegrationTestCase {
    func testDownloadOffsetBeyondEndOfFileIsRejected() throws {
        try withServer { runtime, client in
            try Data("abc".utf8).write(to: runtime.filesURL.appendingPathComponent("file.txt"))

            for (dataOffset, rsrcOffset) in [(UInt64(10), UInt64(0)), (0, 1), (.max, .max)] {
                let download = P7Message(withName: "wired.transfer.download_file", spec: client.spec)
                download.addParameter(field: "wired.file.path", value: "/file.txt")
                download.addParameter(field: "wired.transfer.data_offset", value: dataOffset)
                download.addParameter(field: "wired.transfer.rsrc_offset", value: rsrcOffset)
                XCTAssertTrue(client.write(download))
                _ = try readMessage(from: client, expectedName: "wired.error", maxReads: 20)
            }
        }
    }

    func testUploadSmallerThanExistingPartialFileStartsOver() throws {
        try withServer { runtime, client in
            let target = runtime.filesURL.appendingPathComponent("Uploads/file.bin")
            try Data(repeating: 1, count: 100).write(to: target.appendingPathExtension(WiredTransferPartialExtension))

            let ready = try requestUpload(client, dataSize: 10)
            XCTAssertEqual(ready.uint64(forField: "wired.transfer.data_offset"), 0)
            try sendUpload(client, announced: 10, payload: Data(repeating: 2, count: 10))

            XCTAssertTrue(waitUntil(timeout: 5) { (try? Data(contentsOf: target)) == Data(repeating: 2, count: 10) })
        }
    }

    func testUploadCannotExceedAnnouncedSize() throws {
        let payload = Data(repeating: 2, count: 100)
        // Larger payload than announced, then a larger size in the second message.
        for announced in [UInt64(10), 100] {
            try withServer { runtime, client in
                _ = try requestUpload(client, dataSize: 10)
                try? sendUpload(client, announced: announced, payload: payload)
                Thread.sleep(forTimeInterval: 0.5)

                let uploads = runtime.filesURL.appendingPathComponent("Uploads")
                XCTAssertFalse(FileManager.default.fileExists(atPath: uploads.appendingPathComponent("file.bin").path))
                let partial = uploads.appendingPathComponent("file.bin.\(WiredTransferPartialExtension)")
                XCTAssertLessThanOrEqual((try? Data(contentsOf: partial))?.count ?? 0, 10)
            }
        }
    }

    func testUploadWithOutOfRangeSizeIsRejected() throws {
        try withServer { _, client in
            XCTAssertTrue(client.write(uploadRequest(client, dataSize: .max, rsrcSize: 1)))
            _ = try readMessage(from: client, expectedName: "wired.error", maxReads: 20)
        }
    }

    // MARK: - Helpers

    private func waitUntil(timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return condition()
    }

    private func withServer(_ body: (IntegrationServerRuntime, P7Socket) throws -> Void) throws {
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

        let client = try connectAndAuthenticate(runtime: runtime, username: "user", password: "pw").socket
        defer { client.disconnect() }
        try body(runtime, client)

        // The server must still accept new clients.
        try connectAndAuthenticate(runtime: runtime, username: "user", password: "pw").socket.disconnect()
    }

    private func uploadRequest(_ client: P7Socket, dataSize: UInt64, rsrcSize: UInt64 = 0) -> P7Message {
        let message = P7Message(withName: "wired.transfer.upload_file", spec: client.spec)
        message.addParameter(field: "wired.file.path", value: "/Uploads/file.bin")
        message.addParameter(field: "wired.transfer.data_size", value: dataSize)
        message.addParameter(field: "wired.transfer.rsrc_size", value: rsrcSize)
        return message
    }

    private func requestUpload(_ client: P7Socket, dataSize: UInt64) throws -> P7Message {
        XCTAssertTrue(client.write(uploadRequest(client, dataSize: dataSize)))
        return try readMessage(from: client, expectedName: "wired.transfer.upload_ready", maxReads: 20)
    }

    private func sendUpload(_ client: P7Socket, announced: UInt64, payload: Data) throws {
        let message = P7Message(withName: "wired.transfer.upload", spec: client.spec)
        message.addParameter(field: "wired.transfer.data", value: announced)
        message.addParameter(field: "wired.transfer.rsrc", value: UInt64(0))
        XCTAssertTrue(client.write(message))
        try client.writeOOB(data: payload, timeout: 5)
    }
}
