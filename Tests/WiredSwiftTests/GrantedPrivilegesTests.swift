import XCTest
@testable import WiredSwift

final class GrantedPrivilegesTests: XCTestCase {
    func testADeniedPrivilegeIsNotCountedAsGranted() throws {
        let spec = try XCTUnwrap(P7Spec(withUrl: TestResources.specURL))
        let message = P7Message(withName: "wired.account.privileges", spec: spec)
        message.addParameter(field: "wired.account.chat.set_topic", value: true)
        message.addParameter(field: "wired.account.message.broadcast", value: false)
        message.addParameter(field: "wired.account.transfer.download_limit", value: UInt32(4))

        let granted = Connection.grantedPrivileges(in: message)

        XCTAssertTrue(granted.contains("wired.account.chat.set_topic"))
        XCTAssertFalse(granted.contains("wired.account.message.broadcast"))
        XCTAssertTrue(granted.contains("wired.account.transfer.download_limit"))
    }
}
