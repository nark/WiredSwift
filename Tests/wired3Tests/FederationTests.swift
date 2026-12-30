import Crypto
import Foundation
import GRDB
import XCTest
import WiredSwift
@testable import wired3Lib

final class FederationTests: XCTestCase {
    private var folder: URL!
    private let spec = P7Spec(withPath: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/WiredSwift/Resources/wired.xml").path)

    override func setUpWithError() throws { folder = try makeTemporaryDirectory() }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func server(_ digit: String = "a", name: String = "The Workshop") throws -> LinkedServer {
        LinkedServer(id: UUID().uuidString.lowercased(), secret: Data(repeating: 7, count: 32), name: name,
                     address: try XCTUnwrap(ServerAddress("workshop.example")),
                     fingerprints: try XCTUnwrap(ServerFingerprints(identity: String(repeating: digit, count: 64), postQuantum: String(repeating: digit, count: 64))),
                     createdAt: Date(timeIntervalSince1970: 1_000_000), shown: true, branch: LinkedServer.Branch(name: "Shared by " + name))
    }

    // MARK: - Names

    func testReservedNames() {
        for name in ["link:", "PEER:x", " peer:1", "Link:a"] { XCTAssertTrue(ReservedIdentifier.isReserved(name), name) }
        for name in ["linker", "peer", "a peer:", "guest", ""] { XCTAssertFalse(ReservedIdentifier.isReserved(name), name) }
        let number = UUID().uuidString
        XCTAssertEqual(ReservedIdentifier("peer:" + number), .peer(number.lowercased()))
        XCTAssertEqual(ReservedIdentifier("link:" + number)?.name, "link:" + number.lowercased())
        for name in ["peer:x", "link:", "Peer:" + number, number] { XCTAssertNil(ReservedIdentifier(name), name) }
    }

    // MARK: - What is shared

    private func shown(_ boards: [String: Bool], _ ticked: String...) -> [String: String] {
        let shares = Dictionary(uniqueKeysWithValues: ticked.map { ($0, "share of " + $0) })
        return Dictionary(uniqueKeysWithValues: SharedBoards(boards: boards, shares: shares).entries.map { ($0.path, $0.shownPath) })
    }

    func testWhatIsSharedWithABoard() {
        let boards = ["A": true, "A/Open": true, "A/Open/Deep": true, "A/Staff": false, "A/Staff/Open": true, "B": true, "B/A": true, "Alone": true]
        XCTAssertEqual(shown(boards, "A"), ["A": "A", "A/Open": "A/Open", "A/Open/Deep": "A/Open/Deep"])
        // The boards above are not named.
        XCTAssertEqual(shown(boards, "A/Open"), ["A/Open": "Open", "A/Open/Deep": "Open/Deep"])
        // Ticked itself, a private board is shared, inside its parent when that one is too.
        XCTAssertEqual(shown(boards, "A/Staff"), ["A/Staff": "Staff", "A/Staff/Open": "Staff/Open"])
        XCTAssertEqual(shown(boards, "A", "A/Staff")["A/Staff/Open"], "A/Staff/Open")
        XCTAssertEqual(shown(boards, "A", "B/A")["B/A"], "A (2)")
        XCTAssertEqual(shown(boards), [:])
        XCTAssertEqual(shown(boards, "Gone"), [:])
        // A child left behind by a parent that was renamed has nobody to vouch for it.
        XCTAssertEqual(shown(["A": true, "A/Gone/Child": true], "A"), ["A": "A"])
    }

    func testWhereTheOthersMayWrite() {
        let boards = ["A": true, "A/Open": true, "A/News": true, "A/News/Open": true, "B": true, "B/Open": true]
        let shared = SharedBoards(boards: boards, shares: ["A": "1", "B": "2"], writable: ["A"], writableByAll: ["A", "A/Open", "A/News/Open", "B", "B/Open"])
        XCTAssertEqual(shared.entries.filter(\.isWritable).map(\.path), ["A", "A/Open"])
        XCTAssertFalse(shared.isWritable("B"))
        // A tick on the board itself is enough.
        XCTAssertTrue(SharedBoards(boards: ["A": false], shares: ["A": "1"], writable: ["A"]).isWritable("A"))
    }

    // MARK: - Authors

    func testIdentifiersOfAuthors() throws {
        let seal = AuthorSeal(secret: Data(repeating: 1, count: 32)), other = AuthorSeal(secret: Data(repeating: 2, count: 32))
        for user in [Int64(1), 2, 300, .max] {
            let id = seal.id(of: user)
            XCTAssertEqual(id, seal.id(of: user))
            XCTAssertEqual(seal.user(id), user)
            XCTAssertNil(other.user(id))
            for index in id.indices {
                var changed = id
                changed[index] ^= 1
                XCTAssertNil(seal.user(changed))
            }
        }
        for id in [Data(), Data(count: 24), Data(count: 100)] { XCTAssertNil(seal.user(id)) }

        let login = RemoteLogin(server: String(repeating: "a", count: 64), author: seal.id(of: 7))
        XCTAssertEqual(RemoteLogin(login.login), login)
        XCTAssertTrue(ReservedIdentifier.isReserved(login.login))
        for text in ["guest", "peer:", "peer:a:xyz", "link:a:00", "peer:a:0"] { XCTAssertNil(RemoteLogin(text), text) }
    }

    func testPaceRefusesWithoutSpending() {
        let start = Date()
        var pace = LinkPace(perSecond: 1, burst: 3)
        XCTAssertTrue(pace.accepts(3, now: start))
        for _ in 0..<5 { XCTAssertFalse(pace.accepts(1, now: start)) }
        XCTAssertTrue(pace.accepts(1, now: start.addingTimeInterval(1.1)))
    }

    func testSharedBoardsAreBounded() {
        let boards = Dictionary(uniqueKeysWithValues: (0..<800).map { ("A/\($0)", true) } + [("A", true)])
        XCTAssertEqual(SharedBoards(boards: boards, shares: ["A": "x"]).entries.count, SharedBoards.limit)
    }

    // MARK: - What another server sends

    private func shares(_ paths: [String]) -> P7Message {
        let message = P7Message(withName: "wired.federation.shares", spec: spec)
        message.addParameter(field: "wired.federation.share_ids", value: paths.map { _ in UUID().uuidString })
        message.addParameter(field: "wired.federation.share_paths", value: paths)
        return message
    }

    private func header(_ board: String, uuid: String = UUID().uuidString.lowercased(), subject: String = "Subject", date: Date = Date(timeIntervalSince1970: 1_000_000)) -> ThreadHeader {
        ThreadHeader(uuid: uuid, board: board, subject: subject, nick: "Inès", postDate: date, replies: 2, emojis: "👍|❤️")
    }

    func testHostileBoardsAreLeftOut() {
        let deep = Array(repeating: "a", count: 17).joined(separator: "/")
        let boards = RemoteBoards(from: shares(["Good", "Good", "Good/Child", "", "/Root", "a//b", "..", "a/../b", "bad\u{202E}name", "line\nbreak", deep,
                                                String(repeating: "x", count: 2000)]))
        XCTAssertEqual(boards.boards.map(\.path), ["Good", "Good/Child"])
        XCTAssertEqual(RemoteBoards(from: shares((0..<900).map { "B\($0)" })).boards.count, LinkLimits.boards)
        let uneven = shares(["A"])
        uneven.addParameter(field: "wired.federation.share_ids", value: [String]())
        XCTAssertEqual(RemoteBoards(from: uneven).boards.count, 0)
    }

    func testHeaderGoesThroughUnchanged() throws {
        var sent = header("Here")
        sent.latestReply = UUID().uuidString.lowercased()
        sent.latestReplyDate = Date(timeIntervalSince1970: 1_000_100)
        let message = P7Message(withName: "wired.federation.thread_put", spec: spec)
        sent.write(to: message, board: "There")
        sent.board = "There"
        XCTAssertEqual(ThreadHeader(from: P7Message(withData: message.bin(), spec: spec)), sent)
    }

    func testHostileHeadersAreCleaned() throws {
        let message = P7Message(withName: "wired.federation.thread_put", spec: spec)
        header("B", subject: "a\u{202E}b\n" + String(repeating: "é", count: 5000)).write(to: message, board: "B")
        message.addParameter(field: "wired.board.replies", value: UInt32.max)
        message.addParameter(field: "wired.board.post_date", value: Date(timeIntervalSince1970: 1e12))
        let read = try XCTUnwrap(ThreadHeader(from: message))
        XCTAssertTrue(read.subject.hasPrefix("abéé"))
        XCTAssertLessThanOrEqual(read.subject.utf8.count, LinkLimits.subject)
        XCTAssertEqual(read.replies, 1_000_000)
        XCTAssertLessThan(read.postDate, Date().addingTimeInterval(90_000))
        message.addParameter(field: "wired.board.post_date", value: Date(timeIntervalSince1970: .nan))
        XCTAssertNil(ThreadHeader(from: message))
        message.addParameter(field: "wired.board.post_date", value: Date())
        message.addParameter(field: "wired.board.board", value: "../x")
        XCTAssertNil(ThreadHeader(from: message))
    }

    func testThreadsAreBounded() {
        var boards = RemoteBoards(from: shares(["A"]))
        XCTAssertFalse(boards.put(header("B")), "in a board that is not shared")
        for second in 0..<LinkLimits.threads { boards.put(header("A", date: Date(timeIntervalSince1970: 1_000 + Double(second)))) }
        let quietest = boards.threads.values.min { $0.lastActivity < $1.lastActivity }?.uuid ?? ""
        XCTAssertTrue(boards.put(header("A")))
        XCTAssertEqual(boards.threads.count, LinkLimits.threads)
        XCTAssertNil(boards.threads[quietest])
        XCTAssertFalse(boards.put(header("A", date: Date(timeIntervalSince1970: 1))), "older than all the others")
        let message = P7Message(withName: "wired.federation.thread_headers", spec: spec)
        header("A").write(to: message, board: "A")
        XCTAssertFalse(boards.add(message))
    }

    func testTextIsCutOnACharacter() {
        XCTAssertEqual(LinkLimits.clip("été", 4), "ét")
        XCTAssertEqual(LinkLimits.clip("été", 5), "été")
        XCTAssertEqual(LinkLimits.clip("été", 0), "")
        XCTAssertEqual(LinkLimits.clip("a👍", 3), "a")
        XCTAssertEqual(LinkLimits.line(" 👩‍🔧 a\u{200F}\u{7}b "), "👩‍🔧 ab")
    }

    func testNamesOfFilesAfterAText() {
        XCTAssertEqual(RelayedPost.text("Text", files: []), "Text")
        XCTAssertEqual(RelayedPost.text("Text", files: ["a.txt", "b\nc\u{202E}.txt"]), "Text\n\n📎 a.txt\n📎 bc.txt")
        XCTAssertEqual(RelayedPost.text(" \n", files: ["a.txt"]), "📎 a.txt")
        XCTAssertEqual(RelayedPost.text("", files: (0..<50).map { "\($0)" }).split(separator: "\n").count, AttachmentsController.maxAttachmentsPerMessage)
        XCTAssertLessThanOrEqual(RelayedPost.text("", files: [String(repeating: "é", count: 4000)]).utf8.count, LinkLimits.fileName + 5)
        // They are not what a long text loses.
        let long = RelayedPost.text(String(repeating: "é", count: LinkLimits.text), files: ["a.txt"])
        XCTAssertLessThanOrEqual(long.utf8.count, LinkLimits.text)
        XCTAssertTrue(long.hasSuffix("é\n\n📎 a.txt"))
    }

    func testIconsTravelOnce() {
        var writer = IconWriter(), reader = IconReader()
        let icons = [Data([1]), Data([2]), Data([1]), Data(), Data(count: LinkLimits.icon + 1), Data([2])]
        let messages = icons.map { icon -> P7Message in
            let message = P7Message(withName: "wired.federation.post_list", spec: spec)
            writer.write(icon, to: message)
            return message
        }
        XCTAssertEqual(messages.filter { $0.data(forField: "wired.user.icon") != nil }.count, 2)
        XCTAssertEqual(messages.map { reader.read(from: $0) }, [Data([1]), Data([2]), Data([1]), Data(), Data(), Data([2])])
    }

    func testReactions() {
        let message = P7Message(withName: "wired.federation.post_list", spec: spec)
        RelayedPost.Reaction.write([RelayedPost.Reaction(emoji: "👍", count: 3)], to: message)
        XCTAssertEqual(RelayedPost.Reaction.read(from: message), [RelayedPost.Reaction(emoji: "👍", count: 3)])
        message.addParameter(field: "wired.federation.reactions", value: ["", "x", "0 👍", "-1 👍", "99999999999 👍", "2 ", "2 ❤️"])
        XCTAssertEqual(RelayedPost.Reaction.read(from: message), [RelayedPost.Reaction(emoji: "❤️", count: 2)])
    }

    func testCacheIsBounded() {
        func thread(_ size: Int) -> RelayedThread { RelayedThread(text: String(repeating: "a", count: size), icon: Data()) }
        var cache = ThreadCache()
        for number in 0..<100 { cache.put(thread(10), for: "\(number)") }
        XCTAssertEqual(cache.count, LinkLimits.cachedThreads)
        XCTAssertNotNil(cache.thread("99"))
        XCTAssertNil(cache.thread("0"))
        // The one read last stays longest.
        _ = cache.thread("68")
        cache.put(thread(10), for: "new")
        XCTAssertNotNil(cache.thread("68"))
        XCTAssertNil(cache.thread("69"))
        cache.put(thread(LinkLimits.cacheSize - 300), for: "large")
        XCTAssertEqual(cache.count, 1)
        cache.put(thread(LinkLimits.cacheSize), for: "larger")
        XCTAssertNil(cache.thread("larger"))
    }

    func testPace() {
        var pace = LinkPace(perSecond: 10, burst: 5)
        let now = Date()
        XCTAssertEqual((0..<5).map { _ in pace.spend(1, now: now) }, [0, 0, 0, 0, 0])
        XCTAssertGreaterThan(pace.spend(1, now: now), 0.05)
        XCTAssertEqual(pace.spend(1, now: now.addingTimeInterval(10)), 0)
    }

    func testAttemptsAreForgotten() {
        let attempts = LinkAttempts(), now = Date()
        for _ in 0..<LinkAttempts.limit { attempts.noteFailure(from: "a", now: now) }
        XCTAssertTrue(attempts.isHeldBack("a", now: now))
        XCTAssertFalse(attempts.isHeldBack("b", now: now))
        XCTAssertFalse(attempts.isHeldBack("a", now: now.addingTimeInterval(LinkAttempts.duration + 1)))
    }

    func testAnswerAboutAThread() throws {
        func received(_ name: String, _ fields: [String: Any]) -> P7Message {
            let message = P7Message(withName: "wired.federation." + name, spec: spec)
            fields.forEach { message.addParameter(field: $0.key, value: $0.value) }
            return P7Message(withData: message.bin(), spec: spec)
        }
        func text(_ text: String = "x") -> P7Message { received("thread", ["wired.board.text": text]) }
        func post(_ fields: [String: Any] = [:]) -> P7Message {
            received("post_list", ["wired.board.post": UUID().uuidString, "wired.board.text": "", "wired.user.nick": "", "wired.board.post_date": Date()]
                .merging(fields) { $1 })
        }
        func reader(_ messages: P7Message...) -> (ThreadReader, [Bool]) {
            var reader = ThreadReader()
            return (reader, messages.map { reader.add($0) })
        }
        XCTAssertEqual(reader(text(), post(), post()).1, [true, true, true])
        XCTAssertEqual(reader(post()).1, [false])
        XCTAssertEqual(reader(text(), text()).1, [true, false])
        for wrong in [["wired.board.post": UUID().uuidString], ["wired.board.text": "x"], [:]] { XCTAssertEqual(reader(text(), received("post_list", wrong)).1, [true, false]) }
        XCTAssertEqual(reader(text(), post(["wired.board.post_date": Date(timeIntervalSince1970: 0)])).1, [true, false])

        // All that comes counts, kept or not: the icons under new numbers, and what is too large to be one.
        for size in [LinkLimits.icon, LinkLimits.icon * 8] {
            var reader = ThreadReader(), count: UInt32 = 0
            XCTAssertTrue(reader.add(text()))
            while count < 3000, reader.add(post(["wired.federation.icon": count, "wired.user.icon": Data(count: size)])) { count += 1 }
            XCTAssertEqual(Int(count), LinkLimits.threadAnswer / size - 1, accuracy: 1)
        }
        var short = ThreadReader(), count = 0
        XCTAssertTrue(short.add(text()))
        while count < 3000, short.add(post()) { count += 1 }
        XCTAssertEqual(count, LinkLimits.posts)

        // What an honest server sends at most is read, however many reacted.
        for (reacted, expected) in [(20, LinkLimits.posts), (LinkLimits.reactionAuthors, 300)] {
            let read = try honestAnswer(reactedBy: (0..<reacted).map { String(repeating: "f", count: 48) + " \($0)" }, first: text(String(repeating: "a", count: LinkLimits.text)))
            XCTAssertGreaterThanOrEqual(read, expected)
        }
    }

    /// - Returns: How many posts are read of a very long thread.
    private func honestAnswer(reactedBy authors: [String], first: P7Message) throws -> Int {
        var honest = ThreadReader(), writer = IconWriter()
        let posts = (0..<LinkLimits.posts).map { number in
            RelayedPost(uuid: UUID().uuidString.lowercased(), text: String(repeating: "a", count: 3000), nick: "Zoé", icon: Data(repeating: UInt8(number % 50), count: 900),
                        postDate: Date(), reactions: (0..<LinkLimits.reactions).map { RelayedPost.Reaction(emoji: "👍🏽\($0)", count: 9) })
        }
        XCTAssertTrue(honest.add(first))
        for post in IncomingLink.latest(posts, within: LinkLimits.threadSize, reactedBy: Dictionary(uniqueKeysWithValues: posts.map { ($0.uuid, authors) })) {
            let message = P7Message(withName: "wired.federation.post_list", spec: spec)
            post.write(to: message, thread: UUID().uuidString)
            writer.write(post.icon, to: message)
            RelayedPost.Reaction.write(post.reactions, by: authors, to: message)
            XCTAssertTrue(honest.add(P7Message(withData: message.bin(), spec: spec)))
        }
        return honest.thread?.posts.count ?? 0
    }

    func testWhatIsReceivedCounts() {
        let message = P7Message(withName: "wired.federation.chat_topic", spec: spec)
        message.addParameter(field: "wired.chat.topic.topic", value: String(repeating: "a", count: 1_000_000))
        XCTAssertGreaterThan(LinkPace.cost(of: P7Message(withData: message.bin(), spec: spec)), 60)
    }

    func testLatestPostsThatFit() {
        let posts = (0..<10).map { RelayedPost(uuid: "\($0)", text: String(repeating: "a", count: 744), nick: "", icon: Data(), postDate: Date()) }
        XCTAssertEqual(IncomingLink.latest(posts, within: 3500).map(\.uuid), ["7", "8", "9"])
        XCTAssertEqual(IncomingLink.latest(posts, within: 100).count, 0)
        XCTAssertEqual(IncomingLink.latest(posts, within: 1_000_000).count, 10)
    }

    // MARK: - Database

    func testAnOlderDatabaseOpensUnchanged() throws {
        let queue = try DatabaseQueue()
        var migrator = DatabaseMigrator()
        WiredMigrations.register(into: &migrator)
        try migrator.migrate(queue, upTo: "v21_no_limits_from_first_servers")
        func schema() throws -> [String] {
            try queue.read { try String.fetchAll($0, sql: "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL AND tbl_name NOT LIKE 'federation%' ORDER BY name") }
        }
        try queue.write { try $0.execute(sql: "INSERT INTO users (id, username, password) VALUES (1, 'link:old', 'x')") }
        let before = try schema()
        try migrator.migrate(queue)
        XCTAssertEqual(try schema(), before)
        XCTAssertEqual(try queue.read { try String.fetchOne($0, sql: "SELECT username FROM users") }, "link:old")
    }

    func testInvitationsFromBeforeTokensAreCancelled() throws {
        let queue = try DatabaseQueue()
        var migrator = DatabaseMigrator()
        WiredMigrations.register(into: &migrator)
        try migrator.migrate(queue, upTo: "v29_nicks_may_change")
        try queue.write { db in
            for status in ["pending", "used"] {
                try db.execute(sql: "INSERT INTO federation_invitations VALUES (?, 'v', 'a.example', ?, 0, 0)", arguments: [status, status])
            }
        }
        try migrator.migrate(queue)
        let after = try queue.read { try Row.fetchAll($0, sql: "SELECT status, token_digest FROM federation_invitations ORDER BY id") }
        XCTAssertEqual(after.map { $0["status"] as String }, ["cancelled", "used"])
        // No token has this digest.
        XCTAssertEqual(after.map { $0["token_digest"] as Data }, [Data(), Data()])
    }

    func testIdentifierOfWhatIsSubmitted() {
        let proposal = "0f8fad5b-d9cb-469f-a165-70867728950e"
        let one = SubmissionIdentifier.derived(from: proposal, of: "aa")
        XCTAssertEqual(one, "980bbd8f-9491-8ef4-b6eb-4a3974ee594a")
        XCTAssertEqual(LinkLimits.uuid(one), one)
        XCTAssertNotEqual(SubmissionIdentifier.derived(from: proposal, of: "ab"), one)
        XCTAssertNotEqual(SubmissionIdentifier.derived(from: "0f8fad5b-d9cb-469f-a165-70867728950f", of: "aa"), one)
        // A server cannot ask for one: neither that of something else, nor its own again.
        XCTAssertNotEqual(SubmissionIdentifier.derived(from: one, of: "aa"), one)
    }

    func testNobodyKeepsTheirNickWithoutKnowing() throws {
        let queue = try DatabaseQueue()
        var migrator = DatabaseMigrator()
        WiredMigrations.register(into: &migrator)
        try migrator.migrate(queue, upTo: "v28_federation_versions")
        try queue.write { db in
            for (id, name, edits) in [(1, "admin", true), (2, "kiosk", false)] {
                try db.execute(sql: "INSERT INTO users (id, username, password) VALUES (?, ?, 'x')", arguments: [id, name])
                try db.execute(sql: "INSERT INTO groups (id, name) VALUES (?, ?)", arguments: [id, name])
                for (table, owner) in [("user_privileges", "user_id"), ("group_privileges", "group_id")] {
                    for (right, value) in [("wired.account.user.cannot_set_nick", true), ("wired.account.account.edit_users", edits)] {
                        try db.execute(sql: "INSERT INTO \(table) (name, value, \(owner)) VALUES (?, ?, ?)", arguments: [right, value, id])
                    }
                }
            }
        }
        try migrator.migrate(queue)
        for (table, owner) in [("user_privileges", "user_id"), ("group_privileges", "group_id")] {
            let kept = try queue.read { try Int.fetchAll($0, sql: "SELECT \(owner) FROM \(table) WHERE name = 'wired.account.user.cannot_set_nick' AND value = 1") }
            XCTAssertEqual(kept, [], table)
            XCTAssertEqual(try queue.read { try Int.fetchAll($0, sql: "SELECT \(owner) FROM \(table) WHERE name = 'wired.account.account.edit_users' AND value = 1") }, [1])
        }
    }

    func testWhatWasWrittenBeforeVersionsIsStillKnown() throws {
        let queue = try DatabaseQueue()
        var migrator = DatabaseMigrator()
        WiredMigrations.register(into: &migrator)
        try migrator.migrate(queue, upTo: "v27_federation_hidden")
        func digest(_ part: String, _ content: String) -> Data { Data(SHA256.hash(data: Data("\(part)\u{0}\(content)".utf8)).prefix(16)) }
        let digests = [("subject", "Roses"), ("text", "Red"), ("icon", "face"), ("text", "Black")].map(digest).reduce(Data(), +)
        try queue.write { try $0.execute(sql: "INSERT INTO federation_written VALUES ('peer', 'thread', 7, 'Inès', ?, 0)", arguments: [digests]) }
        try migrator.migrate(queue)
        var written = WrittenText(user: 7, nick: "Inès", data: try XCTUnwrap(queue.read { try Data.fetchOne($0, sql: "SELECT digests FROM federation_written") }))
        func known() -> [Bool] { [written.holds(.subject, "Roses"), written.holds(.text, "Red"), written.holds(.text, "Black"), written.holds(.icon, "face")] }
        XCTAssertEqual(known(), [true, true, true, true])
        XCTAssertFalse(written.holds(.text, "Roses"))
        // The next change settles it, but for what it does not touch.
        var change = WrittenText(user: 7, nick: "Inès")
        change.add(.subject, Data("Roses".utf8))
        change.add(.text, Data("White".utf8))
        let number = written.append(change)
        XCTAssertEqual(known(), [true, true, true, true])
        written = WrittenText(user: 7, nick: "Inès", data: written.data)
        written.confirm(number)
        XCTAssertEqual(known(), [true, false, false, true])
        XCTAssertTrue(written.holds(.text, "White"))
    }

    func testOnlyTheLastVersionRecordedCounts() {
        var written = WrittenText(user: 1, nick: "")
        func send(_ text: String) -> UInt32 {
            var change = WrittenText(user: 1, nick: "")
            change.add(.text, Data(text.utf8))
            return written.append(change)
        }
        func known() -> String { "ABCD".filter { written.holds(.text, String($0)) } }
        _ = send("A")
        let second = send("B"), third = send("C")
        // Two at once, one refused.
        XCTAssertEqual(known(), "ABC")
        written.withdraw(second)
        XCTAssertEqual(known(), "AC")
        written.confirm(third)
        XCTAssertEqual(known(), "C")
        // An answer about something forgotten changes nothing.
        written.confirm(second)
        XCTAssertEqual(known(), "C")
        // Without any answer, the one that was recorded is not lost, nor are the last ones.
        for number in 0..<1000 { _ = send("\(number)") }
        _ = send("D")
        XCTAssertEqual(known(), "CD")
        XCTAssertLessThan(written.data.count, 6000)
        written.withdraw(send("C"))
        XCTAssertEqual(known(), "CD")
    }

    func testStoreKeepsLinksAndShares() throws {
        let database = makeDatabaseController(tempDir: folder), store = FederationStore(database: database)
        let first = try server(), other = try server("b", name: "Other")
        XCTAssertTrue(try store.add(first))
        XCTAssertTrue(try store.add(other))
        XCTAssertEqual(try store.servers().filter { $0.id == first.id }, [first])
        try store.setShares(of: "A", with: [first.id, other.id])
        let share = try XCTUnwrap(store.shares()[first.id]?["A"])
        // Renamed, or shared with one less, a share keeps its identifier.
        try store.moveShares(from: "A", to: "B")
        try store.setShares(of: "B", with: [first.id])
        XCTAssertEqual(try store.shares(), [first.id: ["B": share]])

        // Linked again, the same server keeps its shares under its new number.
        let again = try server()
        XCTAssertTrue(try store.add(again))
        XCTAssertEqual(try store.servers().count, 2)
        XCTAssertEqual(try store.shares(), [again.id: ["B": share]])

        // Undone, it keeps its secret for a while and nothing else.
        try store.setStatus(.unlinked, of: again.id)
        XCTAssertEqual(try store.shares(), [:])
        try store.purge()
        XCTAssertEqual(try store.servers().first { $0.id == again.id }?.status, .unlinked)
        try store.purge(now: Date().addingTimeInterval(FederationStore.memory + 60))
        XCTAssertEqual(try store.servers().map(\.id), [other.id])
    }

    func testInvitationIsUsedOnce() throws {
        let database = makeDatabaseController(tempDir: folder), store = FederationStore(database: database)
        let invitation = StoredInvitation(id: "i", verifier: "v", tokenDigest: Data("t".utf8), address: try XCTUnwrap(ServerAddress("a.example")),
                                          createdAt: Date(timeIntervalSince1970: 1_000), expiresAt: Date().addingTimeInterval(60))
        try store.add(invitation)
        XCTAssertEqual(try store.pendingInvitations().map(\.id), ["i"])
        XCTAssertTrue(try store.add(server(), using: "i"))
        XCTAssertFalse(try store.add(server("b"), using: "i"))
        XCTAssertEqual(try store.servers().count, 1)
        XCTAssertFalse(try store.cancelInvitation("i"))
        XCTAssertEqual(try store.invitation("i")?.status, .used)
    }

    func testFilesWithSecretsAreForTheServerOnly() throws {
        let database = makeDatabaseController(tempDir: folder), store = FederationStore(database: database)
        func mode(_ suffix: String) throws -> Int? {
            let path = database.baseURL.path + suffix
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            return (try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue
        }
        try database.createSnapshot()
        XCTAssertNotEqual(try mode(""), 0o600)
        XCTAssertTrue(try store.add(server()))
        let snapshot = try FileManager.default.attributesOfItem(atPath: database.snapshotURL.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(snapshot?.intValue, 0o600)
        try database.createSnapshot()
        let later = try FileManager.default.attributesOfItem(atPath: database.snapshotURL.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(later?.intValue, 0o600)
        for suffix in ["", "-wal", "-shm"] { XCTAssertTrue([nil, 0o600].contains(try mode(suffix)), suffix) }
    }
}
