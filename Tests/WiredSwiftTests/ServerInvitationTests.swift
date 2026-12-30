import XCTest
@testable import WiredSwift

final class ServerInvitationTests: XCTestCase {
    private func invitation(address: String = "workshop.example:4900", name: String = "The Workshop ⚒ été") throws -> ServerInvitation {
        try XCTUnwrap(ServerInvitation(
            number: UUID(), token: Data((0..<32).map { _ in UInt8.random(in: 0...255) }), address: XCTUnwrap(ServerAddress(address)),
            fingerprints: XCTUnwrap(ServerFingerprints(identity: String(repeating: "0a", count: 32), postQuantum: String(repeating: "f3", count: 32))),
            name: name))
    }

    func testCodeAndLinkSayTheSame() throws {
        for address in ["workshop.example:4900", "127.0.0.1", "a-b.example"] {
            let invitation = try invitation(address: address)
            XCTAssertEqual(ServerInvitation(invitation.code), invitation)
            XCTAssertEqual(ServerInvitation(invitation.url), invitation)
        }
    }

    func testCodeIsLettersAndDigitsOnOneLine() throws {
        let code = try invitation().code
        XCTAssertTrue(code.hasPrefix("WIRED1"))
        XCTAssertTrue(code.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) }, code)
    }

    /// What mail and chat programs do to a text.
    func testCodeSurvivesBeingSent() throws {
        let invitation = try invitation(), code = invitation.code
        let wrapped = stride(from: 0, to: code.count, by: 60).map { String(code.dropFirst($0).prefix(60)) }
        for text in [code.lowercased(), "  \(code)\n", "« \(code) »", "\"\(code)\".", wrapped.joined(separator: "\r\n"),
                     wrapped.map { "> " + $0 }.joined(separator: "\n"), wrapped.joined(separator: "\u{200B}"), "`\(code)`"] {
            XCTAssertEqual(ServerInvitation(text), invitation, text)
        }
    }

    func testDamagedCodeIsRefused() throws {
        let code = try invitation().code
        XCTAssertNil(ServerInvitation(String(code.dropLast(3))))
        XCTAssertNil(ServerInvitation(String(code.dropFirst())))
        XCTAssertNil(ServerInvitation(""))
        XCTAssertNil(ServerInvitation("WIRED1"))
        XCTAssertNil(ServerInvitation(code + String(repeating: "A", count: 9000)))
        for index in stride(from: 6, to: code.count, by: 7) {
            var characters = Array(code)
            characters[index] = characters[index] == "A" ? "B" : "A"
            XCTAssertNil(ServerInvitation(String(characters)), "changed at \(index)")
        }
    }

    func testOtherLinksAreNotInvitations() throws {
        for url in ["wired3://workshop.example/", "wired3://workshop.example/?invite=1.2", "https://workshop.example/?invite=x", "wired3:///?invite=x"] {
            XCTAssertNil(ServerInvitation(url), url)
        }
        // Nor is an invitation one of the links that clients open.
        XCTAssertNil(WiredLink(try invitation().url))
    }

    func testAddresses() {
        XCTAssertEqual(ServerAddress("Workshop.Example")?.description, "workshop.example")
        XCTAssertEqual(ServerAddress("workshop.example:4871")?.description, "workshop.example")
        XCTAssertEqual(ServerAddress(" 10.0.0.1:4900 ")?.description, "10.0.0.1:4900")
        for wrong in ["", ":4871", "a:0", "a:65536", "a:+80", "a b", "a/b", "user@a", "::1", "[::1]:4871", "a..b", "-a", "é.example", "a:1:2", String(repeating: "a", count: 254)] {
            XCTAssertNil(ServerAddress(wrong), wrong)
        }
    }

    func testLongNameIsCutOnACharacter() throws {
        let invitation = try invitation(name: String(repeating: "é", count: 100) + "\n")
        XCTAssertEqual(invitation.name, String(repeating: "é", count: 64))
        XCTAssertEqual(ServerInvitation(invitation.code), invitation)
    }
}
