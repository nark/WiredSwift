import XCTest
@testable import WiredSwift

/// The cases are in Fixtures/hidden-people.json, which the clients in other languages read too.
final class HiddenPeopleTests: XCTestCase {
    private struct Table: Decodable {
        struct Case: Decodable { let hidden, nick: String; let hiddenOrigin, origin: String?; let hides: Bool }
        let cases: [Case]
    }

    func testWhatIsHidden() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/hidden-people.json")
        for line in try JSONDecoder().decode(Table.self, from: Data(contentsOf: url)).cases {
            var hidden = HiddenPeople()
            hidden.hide(nick: line.hidden, origin: line.hiddenOrigin)
            XCTAssertEqual(hidden.hides(nick: line.nick, origin: line.origin), line.hides,
                           "\(line.hidden) \(line.hiddenOrigin ?? "") / \(line.nick) \(line.origin ?? "")")
        }
    }

    func testSomebodyHiddenStaysSoWithAnotherNickname() {
        var hidden = HiddenPeople()
        hidden.hide(nick: "Rude", userID: 4)
        hidden.follow(userID: 4, nick: "Nice")
        XCTAssertTrue(hidden.hides(nick: "Nice", userID: 4))
        XCTAssertFalse(hidden.hides(nick: "Nice", userID: 5))

        hidden.show(nick: "Nice", userID: 4)
        XCTAssertEqual(hidden, HiddenPeople())
        XCTAssertFalse(hidden.hides(nick: "Rude", userID: 4))
    }

    func testSomebodyWhoComesBackIsRecognised() {
        var hidden = HiddenPeople()
        hidden.hide(nick: "Rude", userID: 4)
        hidden.forget(userID: 4)
        // The number now belongs to somebody else.
        hidden.follow(userID: 4, nick: "Alice")
        XCTAssertFalse(hidden.hides(nick: "Alice", userID: 4))
        hidden.follow(userID: 9, nick: "rude")
        XCTAssertTrue(hidden.hides(nick: "Other", userID: 9))
        // Shown again from the list of the settings, which knows no number.
        hidden.show(nick: "Rude")
        XCTAssertFalse(hidden.hides(nick: "Other", userID: 9))
    }

    func testAnAccountIsRememberedButNotThatOfTheVisitors() {
        var hidden = HiddenPeople()
        hidden.hide(nick: "Rude", login: "rude")
        hidden.hide(nick: "Visitor", login: "guest")
        XCTAssertTrue(hidden.hides(nick: "New name", login: "rude"))
        XCTAssertFalse(hidden.hides(nick: "Another visitor", login: "guest"))
        hidden.show(nick: "New name", login: "rude")
        XCTAssertEqual(hidden.people.map(\.nick), ["Visitor"])
    }

    func testOneselfIsNeverHiddenAndNobodyTwice() {
        var hidden = HiddenPeople()
        XCTAssertFalse(hidden.hide(nick: "me", ownNick: "Me"))
        XCTAssertTrue(hidden.hide(nick: "Rude"))
        XCTAssertTrue(hidden.hide(nick: "rude"))
        XCTAssertEqual(hidden.people.count, 1)
    }

    func testSomebodyOfAnotherServer() throws {
        var hidden = HiddenPeople()
        // They may have the nickname of the user, who is not them.
        XCTAssertTrue(hidden.hide(nick: "Me", origin: "The Workshop", login: "me", userID: 4, ownNick: "Me"))
        XCTAssertEqual(hidden.people, [HiddenPeople.Person(nick: "Me", login: nil, origin: "The Workshop")])
        XCTAssertFalse(hidden.hides(nick: "Me", login: "me"))
        hidden.follow(userID: 4, nick: "You", origin: "The Workshop")
        XCTAssertTrue(hidden.hides(nick: "You", origin: "The Workshop", userID: 4))
        hidden.show(nick: "Me")
        XCTAssertEqual(hidden.people.count, 1)
        let read = try JSONDecoder().decode(HiddenPeople.self, from: JSONEncoder().encode(hidden))
        XCTAssertTrue(read.hides(nick: "me", origin: "The Workshop"))
        hidden.show(nick: "You", origin: "The Workshop", userID: 4)
        XCTAssertEqual(hidden, HiddenPeople())
        // What was saved before there were linked servers.
        let former = try JSONDecoder().decode(HiddenPeople.self, from: Data(#"{"people":[{"nick":"Rude"}]}"#.utf8))
        XCTAssertTrue(former.hides(nick: "rude"))
    }

    func testNumbersAreNotSaved() throws {
        var hidden = HiddenPeople()
        hidden.hide(nick: "Rude", login: "rude", userID: 4)
        let read = try JSONDecoder().decode(HiddenPeople.self, from: JSONEncoder().encode(hidden))
        XCTAssertEqual(read.people, hidden.people)
        XCTAssertFalse(read.hides(nick: "Nice", userID: 4))
    }
}
