#if os(Windows)
import XCTest
import SocketSwift
import CWiredWindows
@testable import WiredSwift

/// What `TCP_NOTSENT_LOWAT` and `TCP_INFO` give on the other systems is done otherwise on Windows.
final class WindowsUploadTests: XCTestCase {
    private let second: UInt64 = 1_000_000

    func testAFastLinkNeverWaits() {
        var data = P7Socket.UnsentData()
        for step in 0..<200 {
            // 100 MB per second, of which 8 MB always wait: a tenth of a second.
            data.given = UInt64(step) * second + 8 * second
            let pause = data.pause(sent: UInt64(step) * second, at: Double(step) / 100)
            // Only the time to measure it once.
            if step < 2 { XCTAssertLessThanOrEqual(pause ?? 0, 0.01) } else { XCTAssertNil(pause) }
        }
        XCTAssertEqual(data.largestWrite, 5_000_000, accuracy: 100_000)
    }

    func testASlowOneKeepsLittle() {
        var data = P7Socket.UnsentData()
        data.given = 200_000
        XCTAssertEqual(data.pause(sent: 10_000, at: 0), 0.01, "nothing is known yet")
        XCTAssertNotNil(data.pause(sent: 10_100, at: 0.1))
        XCTAssertNotNil(data.pause(sent: 10_300, at: 0.3))
        XCTAssertNotNil(data.pause(sent: 60_000, at: 0.6))
        XCTAssertNil(data.pause(sent: 72_000, at: 0.7), "less than the limit waits")
        XCTAssertEqual(data.largestWrite, 64 * 1024)
        // A server that stops reading altogether.
        XCTAssertNotNil(data.pause(sent: 60_000, at: 1.9))
        // The former measure is forgotten after a rest.
        XCTAssertEqual(data.pause(sent: 60_000, at: 60), 0.01)
        XCTAssertNil(data.pause(sent: 160_000, at: 60.02))
    }

    func testNumbersThatDoNotHoldAreNotTrusted() {
        var data = P7Socket.UnsentData()
        data.given = 1_000_000
        _ = data.pause(sent: 500_000, at: 0)
        XCTAssertNotNil(data.pause(sent: 100, at: 1), "fewer than before")
        XCTAssertNil(data.pause(sent: .max, at: 1.1))
    }

    private func pair() throws -> (client: P7Socket, server: Socket) {
        let listener = try Socket.tcpListening(port: 0, address: "127.0.0.1")
        defer { listener.close() }
        let spec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL))
        let client = P7Socket(hostname: "127.0.0.1", port: Int(try listener.port()), spec: spec)
        try client.connect(withHandshake: false)
        return (client, try listener.accept())
    }

    /// The server reads nothing: the upload waits, keeps little in the system, and ends at once when it is given up.
    func testAnUploadGivenUpEndsAtOnce() throws {
        try giveUp { $0.disconnect() }
        // From another thread, while the one that sends closes the connection itself.
        try giveUp { $0.abort() }
    }

    private func giveUp(_ how: (P7Socket) -> Void) throws {
        let (client, server) = try pair()
        defer { server.close() }
        let ended = expectation(description: "the write returns")
        DispatchQueue.global().async {
            do {
                try client.writeOOB(data: Data(count: 8_000_000), timeout: 1)
                XCTFail("nothing was read, and all was sent")
            } catch { /* It was given up. */ }
            ended.fulfill()
        }
        Thread.sleep(forTimeInterval: 1.5)
        let socket = try XCTUnwrap(client.getNativeSocket())
        var sent: UInt64 = 0
        XCTAssertEqual(wired_win_socket_sent(socket.fileDescriptor, &sent), 0)
        XCTAssertGreaterThan(sent, 0)
        how(client)
        wait(for: [ended], timeout: 3)
        client.disconnect()
        var buffer = [UInt8](repeating: 0, count: 1 << 20), arrived = 0
        let start = Date()
        do {
            while case let count = try server.read(&buffer, size: buffer.count), count > 0 { arrived += count }
        } catch { /* The connection was dropped, not closed. */ }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        // What had reached this end already, and nothing of what was still waiting at the other.
        XCTAssertLessThanOrEqual(arrived, Int(sent))
    }

    /// While the upload waits for what it wrote to leave, the end of the connection must be seen.
    func testAServerThatResetsTheConnectionIsNoticed() throws {
        let (client, server) = try pair()
        let ended = expectation(description: "the write returns")
        DispatchQueue.global().async {
            do {
                try client.writeOOB(data: Data(count: 8_000_000), timeout: 1)
                XCTFail("nothing was read, and all was sent")
            } catch { /* The connection is over. */ }
            ended.fulfill()
        }
        Thread.sleep(forTimeInterval: 1.5)
        _ = wired_win_socket_drop_unsent(server.fileDescriptor)
        server.close()
        wait(for: [ended], timeout: 3)
        client.disconnect()
    }

    func testAnUploadReadInPiecesArrivesWhole() throws {
        let (client, server) = try pair()
        defer { server.close(); client.disconnect() }
        let content = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) })
        DispatchQueue.global().async {
            do { try client.writeOOB(data: content, timeout: 1) } catch { XCTFail("\(error)") }
        }
        var received = Data(), buffer = [UInt8](repeating: 0, count: 100_000)
        while received.count < content.count + 4 {
            let count = try server.read(&buffer, size: buffer.count)
            guard count > 0 else { break }
            received.append(contentsOf: buffer.prefix(count))
            if received.count < 1_000_000 { Thread.sleep(forTimeInterval: 0.05) }
        }
        // Its size comes before.
        XCTAssertTrue(received.dropFirst(4).elementsEqual(content))
    }
}
#endif
