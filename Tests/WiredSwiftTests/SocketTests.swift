import XCTest
import SocketSwift

/// What the connections rely on, the same on every platform.
final class SocketTests: XCTestCase {
    private func pair() throws -> (client: Socket, server: Socket) {
        let listener = try Socket.tcpListening(port: 0, address: "127.0.0.1")
        defer { listener.close() }
        let client = try Socket(.inet)
        try client.connect(address: SocketAddress(port: listener.port(), address: "127.0.0.1"), timeout: 5)
        return (client, try listener.accept())
    }

    func testBytesArriveUnchanged() throws {
        let (client, server) = try pair()
        defer { client.close(); server.close() }
        // Line ends, an end-of-file character and a zero: a text channel would change them.
        let sent: [UInt8] = [0x0d, 0x0a, 0x1a, 0x00, 0x0a, 0xff]
        try client.write(sent)

        XCTAssertTrue(try server.wait(for: .read, timeout: 5))
        var received = [UInt8](repeating: 0, count: 64)
        let count = try server.read(&received, size: received.count)
        XCTAssertEqual(Array(received.prefix(count)), sent)
        XCTAssertEqual(server.peerIPAddress(), "127.0.0.1")
        XCTAssertEqual(client.localIPAddress(), "127.0.0.1")
    }

    func testWaitingTellsATimeoutFromTheEndOfTheConnection() throws {
        let (client, server) = try pair()
        defer { server.close() }
        XCTAssertFalse(try server.wait(for: .read, timeout: 0.05))

        client.close()
        XCTAssertTrue(try server.wait(for: .read, timeout: 5))
        var byte: UInt8 = 0
        XCTAssertEqual(try server.read(&byte, size: 1), 0)
    }

    /// `P7Socket.disconnect()` counts on it: a thread that waits must not stay there.
    func testShutdownWakesUpAThreadThatWaits() throws {
        let (client, server) = try pair()
        defer { client.close(); server.close() }
        let returned = expectation(description: "the wait ended")
        DispatchQueue.global().async {
            _ = try? server.wait(for: .read, timeout: 20)
            returned.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.1)
        server.shutdown()
        wait(for: [returned], timeout: 5)
    }

    func testErrorsHaveTheSameNamesEverywhere() throws {
        let listener = try Socket.tcpListening(port: 0, address: "127.0.0.1")
        let port = try listener.port()
        let second = try Socket(.inet)
        XCTAssertThrowsError(try second.bind(port: port, address: "127.0.0.1"))
        second.close()
        listener.close()

        let socket = try Socket(.inet)
        defer { socket.close() }
        XCTAssertThrowsError(try socket.connect(address: SocketAddress(port: port, address: "127.0.0.1"), timeout: 10)) {
            XCTAssertEqual(($0 as? Socket.Error)?.errno, ECONNREFUSED)
        }
    }
}
