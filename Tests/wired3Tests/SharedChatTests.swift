import XCTest
import GRDB
import WiredSwift
@testable import wired3Lib

final class SharedChatTests: XCTestCase {
    private func person(_ id: UInt32, _ number: UInt32, peer: String = "a", chat: UInt32 = 1, icon: Int = 0) -> RemotePerson {
        RemotePerson(id: id, key: RemotePerson.Key(peer: peer, chat: chat, number: number), server: "A", card: PersonCard(nick: "\(id)"),
                     icon: Data(count: icon), session: UUID())
    }

    func testPeople() {
        var people = RemotePeople()
        people.put(person(2, 20))
        people.put(person(1, 10))
        people.put(person(3, 10, peer: "b"))
        XCTAssertEqual(people.people(in: 1).map(\.id), [1, 2, 3])
        XCTAssertEqual(people[RemotePerson.Key(peer: "a", chat: 1, number: 10)]?.id, 1)
        XCTAssertNil(people[RemotePerson.Key(peer: "a", chat: 2, number: 10)])
        XCTAssertEqual(people.count(of: "a"), 2)
        XCTAssertEqual(people.remove { $0.key.peer == "a" }.map(\.id), [1, 2])
        XCTAssertNil(people[RemotePerson.Key(peer: "a", chat: 1, number: 10)])
        XCTAssertEqual(people.people(in: 1).map(\.id), [3])
    }

    func testIconsHaveALimit() {
        var people = RemotePeople()
        let icon = LinkLimits.icon, limit = LinkLimits.icons / icon
        for id in 1...UInt32(limit + 1) { people.put(person(id, id, icon: icon)) }
        XCTAssertEqual(people.people(in: 1).filter { $0.icon.isEmpty }.map(\.id), [UInt32(limit + 1)])
        people.put(person(1000, 1, peer: "b", icon: icon))
        XCTAssertEqual(people[1000]?.icon.count, icon, "another server has its own")
    }

    func testNumbersOfChats() {
        let number = RemoteChat.number(peer: "a", share: "x") { _ in false }
        XCTAssertEqual(number, RemoteChat.number(peer: "a", share: "x") { _ in false })
        XCTAssertNotEqual(number, RemoteChat.number(peer: "b", share: "x") { _ in false })
        XCTAssertNotEqual(number, RemoteChat.number(peer: "a", share: "x") { $0 == number })
        for share in 0..<1000 {
            // Some clients keep them in a signed number.
            XCTAssertTrue((0x4000_0000...0x7FFF_FFFF).contains(RemoteChat.number(peer: "a", share: "\(share)") { _ in false }))
        }
    }

    func testReactions() {
        var reactions = MirroredReactions()
        let me = Data([1])
        XCTAssertFalse(reactions.note("👍", on: "m", added: true, count: 1, nick: "Max", own: nil))
        reactions.register("m")
        XCTAssertTrue(reactions.note("👍", on: "m", added: true, count: 1, nick: "Max", own: nil))
        XCTAssertTrue(reactions.note("👍", on: "m", added: true, count: 2, nick: "Zoé", own: me))
        XCTAssertEqual(reactions.reactions(to: "m")?.first?.reaction, MirroredReactions.Reaction(count: 2, nicks: ["Max", "Zoé"], own: [me]))
        XCTAssertTrue(reactions.note("👍", on: "m", added: false, count: 1, nick: "Zoé", own: me))
        XCTAssertEqual(reactions.reactions(to: "m")?.first?.reaction, MirroredReactions.Reaction(count: 1, nicks: ["Max"]))
        XCTAssertTrue(reactions.note("👍", on: "m", added: false, count: 0, nick: "Max", own: nil))
        XCTAssertEqual(reactions.reactions(to: "m")?.count, 0)
        for number in 0..<100 { _ = reactions.note("\(number)", on: "m", added: true, count: 1, nick: "x", own: nil) }
        XCTAssertEqual(reactions.reactions(to: "m")?.count, LinkLimits.reactions)
        for number in 0..<MirroredReactions.limit { reactions.register("\(number)") }
        XCTAssertNil(reactions.reactions(to: "m"))
        XCTAssertNotNil(reactions.reactions(to: "0"))
    }

    func testNicksOfReactionsHaveALimit() {
        var reactions = MirroredReactions()
        func fill(_ message: String) {
            reactions.register(message)
            for emoji in 0..<LinkLimits.reactions {
                for nick in 0..<300 { XCTAssertTrue(reactions.note("\(emoji)", on: message, added: true, count: 300, nick: "\(nick)", own: nil)) }
            }
        }
        fill("a")
        fill("b")
        func nicks(_ message: String) -> Int { reactions.reactions(to: message)?.reduce(0) { $0 + $1.reaction.nicks.count } ?? 0 }
        XCTAssertEqual([nicks("a"), nicks("b"), reactions.nickCount], [LinkLimits.chatReactions, 0, LinkLimits.chatReactions])
        // Room comes back with what goes.
        XCTAssertTrue(reactions.note("0", on: "a", added: false, count: 299, nick: "5", own: nil))
        XCTAssertEqual(reactions.nickCount, LinkLimits.chatReactions - 1)
        XCTAssertTrue(reactions.note("0", on: "a", added: false, count: 0, nick: "6", own: nil))
        XCTAssertEqual(reactions.nickCount, LinkLimits.chatReactions - LinkLimits.reactionAuthors)
        for number in 0..<MirroredReactions.limit { reactions.register("\(number)") }
        XCTAssertEqual(reactions.nickCount, 0)
    }

    func testReactionsOfAServerAreCounted() {
        let store = ChatReactionsStore(capacity: 2)
        store.register(messageID: "a")
        store.register(messageID: "b")
        for (message, login) in [("a", "peer:x:1"), ("a", "peer:x:2"), ("b", "peer:x:1"), ("b", "peer:xy:1"), ("b", "zoe")] {
            _ = store.add(messageID: message, emoji: "👍", login: login, nick: "")
        }
        XCTAssertEqual(store.count(ofLoginsWithPrefix: "peer:x:"), 3)
        store.register(messageID: "c")
        XCTAssertEqual(store.count(ofLoginsWithPrefix: "peer:x:"), 1)
    }

    func testVisitorsAreNoAccounts() {
        let seal = AuthorSeal(secret: Data(repeating: 3, count: 32))
        XCTAssertEqual(seal.visitor(5), seal.visitor(5))
        XCTAssertNotEqual(seal.visitor(5), seal.visitor(6))
        XCTAssertNil(seal.user(seal.visitor(5)))
        XCTAssertTrue((16...64).contains(seal.visitor(5).count))
    }
}
