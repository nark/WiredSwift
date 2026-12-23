import XCTest
import SocketSwift
@testable import WiredSwift

/// A host that does not answer must not hold the caller for the minute or more the system waits.
final class ConnectTimeoutTests: XCTestCase {
    func testConnectGivesUpAfterTheTimeout() throws {
        // 203.0.113.0/24 is reserved for documentation: nothing answers there.
        let spec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL))
        let socket = P7Socket(hostname: "203.0.113.1", port: 4871, spec: spec)
        socket.connectTimeout = 1

        let start = Date()
        XCTAssertThrowsError(try socket.connect())
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testConnectToAClosedPortFailsAtOnce() throws {
        let listener = try Socket.tcpListening(port: 0, address: "127.0.0.1")
        let port = Int(try listener.port())
        listener.close()
        let spec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL))
        let socket = P7Socket(hostname: "127.0.0.1", port: port, spec: spec)

        let start = Date()
        XCTAssertThrowsError(try socket.connect())
        #if os(Windows)
        // Windows asks three times, half a second apart or more, before it believes a refusal.
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        #else
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        #endif
    }

    /// Each refused connection used to leave its descriptor open: a bot retrying through server
    /// restarts lost four of them at every restart.
    func testAFailedConnectionReleasesItsDescriptor() throws {
        let listener = try Socket.tcpListening(port: 0, address: "127.0.0.1")
        let port = Int(try listener.port())
        listener.close()
        let spec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL))

        #if os(Windows)
        // The C library does not count sockets there: asks the system about every handle, numbered by
        // fours. Fewer attempts, since each refusal takes two seconds.
        func openDescriptors() -> Int { stride(from: 4, to: 65536, by: 4).filter { (try? Socket(with: $0).port()) != nil }.count }
        let attempts = 10
        #else
        func openDescriptors() -> Int { (0..<1024).filter { fcntl(Int32($0), F_GETFD) != -1 }.count }
        let attempts = 40
        #endif
        let before = openDescriptors()
        let open = try Socket.tcpListening(port: 0, address: "127.0.0.1")
        XCTAssertGreaterThan(openDescriptors(), before, "the count must see an open socket")
        open.close()
        for _ in 0..<attempts {
            let socket = P7Socket(hostname: "127.0.0.1", port: port, spec: spec)
            XCTAssertThrowsError(try socket.connect())
        }
        XCTAssertLessThan(openDescriptors() - before, 5)
    }

    /// The client waited for ever for a server that accepts the connection and then says nothing.
    func testConnectGivesUpOnAServerThatStopsAnswering() throws {
        let listener = try Socket.tcpListening(port: 0, address: "127.0.0.1")
        defer { listener.close() }
        let port = Int(try listener.port())
        var silent: Socket?
        DispatchQueue.global().async { silent = try? listener.accept() }
        defer { silent?.close() }

        let spec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL))
        let socket = P7Socket(hostname: "127.0.0.1", port: port, spec: spec)
        socket.handshakeReplyTimeout = 1

        let start = Date()
        XCTAssertThrowsError(try socket.connect())
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    /// A quiet server is asked for a sign of life well before it is taken for gone.
    func testAQuietServerIsPingedBeforeItIsGivenUp() {
        XCTAssertEqual(Connection.action(afterSilence: 10), .nothing)
        XCTAssertEqual(Connection.action(afterSilence: 30), .ping)
        XCTAssertEqual(Connection.action(afterSilence: 60), .ping)
        XCTAssertEqual(Connection.action(afterSilence: 70), .disconnect)
        XCTAssertLessThan(Connection.silenceBeforePing * 2, Connection.silenceBeforeDisconnect)
    }
}
