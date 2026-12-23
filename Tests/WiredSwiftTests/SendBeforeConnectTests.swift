import XCTest
@testable import WiredSwift

/// A connection has no socket until it connects. Using it too early must fail, not stop the program.
final class SendBeforeConnectTests: XCTestCase {
    private func message() throws -> P7Message {
        P7Message(withName: "wired.send_ping", spec: try XCTUnwrap(P7Spec(withUrl: TestResources.specURL)))
    }

    func testAsyncConnectionThrows() async throws {
        let message = try message()
        let connection = AsyncConnection(withSpec: message.spec)
        do {
            _ = try await connection.sendAsync(message)
            XCTFail("nothing can have been sent")
        } catch AsyncConnectionError.notConnected {}
        XCTAssertFalse(connection.send(message: message))
    }

    func testBlockConnectionAnswersNil() throws {
        let message = try message()
        let answered = expectation(description: "answered")
        answered.expectedFulfillmentCount = 2
        let connection = BlockConnection(withSpec: message.spec)
        connection.send(message: message) { XCTAssertNil($0); answered.fulfill() }
        connection.send(message: message, progressBlock: { _ in }, completionBlock: { XCTAssertNil($0); answered.fulfill() })
        wait(for: [answered], timeout: 1)
    }
}
