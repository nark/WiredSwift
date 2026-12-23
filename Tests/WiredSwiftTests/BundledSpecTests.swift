import XCTest
@testable import WiredSwift

/// An application finds the specification beside its program, where SwiftPM puts it.
final class BundledSpecTests: XCTestCase {
    func testTheSpecificationIsFoundUnchanged() throws {
        #if canImport(Darwin)
        // The search starts from the running program, which is here the xctest of Xcode.
        guard WiredProtocolSpec.bundledSpecURL() != nil else { throw XCTSkip("The test runner is not beside the resources.") }
        #endif
        let url = try XCTUnwrap(WiredProtocolSpec.bundledSpecURL())
        // It is sent to the peer: not a byte may differ, line ends included.
        let content = try Data(contentsOf: url)
        XCTAssertEqual(content, try Data(contentsOf: TestResources.specURL))
        XCTAssertFalse(content.contains(0x0d))
        XCTAssertNotNil(WiredProtocolSpec.bundledSpec())
    }
}
