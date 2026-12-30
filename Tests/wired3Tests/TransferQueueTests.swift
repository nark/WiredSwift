import XCTest
@testable import wired3Lib

final class TransferQueueTests: XCTestCase {
    /// One transfer per letter, in this order.
    private func fill(_ queue: inout TransferQueue, _ people: String, limits: [String: Int] = [:]) {
        for (id, letter) in people.map(String.init).enumerated() {
            queue.add(id, person: letter, personLimit: limits[letter] ?? 0)
        }
    }

    func testWithoutLimitEverythingStarts() {
        var queue = TransferQueue()
        fill(&queue, "AAB")
        XCTAssertEqual(queue.startReady().sorted(), [0, 1, 2])
        XCTAssertTrue(queue.positions().isEmpty)
    }

    func testAPersonWithManyFilesDoesNotDelayTheOthers() {
        var queue = TransferQueue()
        queue.limit = 1
        queue.add(0, person: "A", personLimit: 0)
        XCTAssertEqual(queue.startReady(), [0])
        for id in 1...4 { queue.add(id, person: "A", personLimit: 0) }
        for id in 5...7 { queue.add(id, person: "B", personLimit: 0) }
        queue.add(8, person: "C", personLimit: 0)

        XCTAssertEqual(queue.positions(), [5: 1, 8: 2, 1: 3, 6: 4, 2: 5, 7: 6, 3: 7, 4: 8])
        var names = [8: "C"]
        for id in 0...4 { names[id] = "A" }
        for id in 5...7 { names[id] = "B" }
        var next: [Int] = [0], started = [0]
        while let id = next.first {
            queue.remove(id)
            next = queue.startReady()
            started += next
        }
        XCTAssertEqual(started.compactMap { names[$0] }.joined(), "ABCABABAA")
        XCTAssertTrue(queue.isEmpty)
    }

    func testSomebodyWhoComesBackDoesNotOvertakeThoseWhoWait() {
        var queue = TransferQueue()
        queue.limit = 1
        fill(&queue, "BA")
        XCTAssertEqual(queue.startReady(), [0])
        queue.remove(0)
        queue.add(10, person: "B", personLimit: 0)
        XCTAssertEqual(queue.startReady(), [1])
    }

    func testNeverMoreRunningThanAllowedAndNobodyForgotten() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            var queue = TransferQueue(), running: Set<Int> = [], waiting: Set<Int> = [], next = 0
            var person: [Int: String] = [:]
            let limits = ["A": 1, "B": 2, "C": 0]
            for _ in 0..<80 {
                switch Int.random(in: 0..<4, using: &generator) {
                case 0, 1:
                    person[next] = ["A", "B", "C"].randomElement()!
                    queue.add(next, person: person[next]!, personLimit: limits[person[next]!]!)
                    waiting.insert(next)
                    next += 1
                case 2:
                    if let id = running.union(waiting).randomElement() {
                        queue.remove(id); running.remove(id); waiting.remove(id)
                    }
                default:
                    queue.limit = Int.random(in: 0...4, using: &generator)
                }
                let before = running.count
                for id in queue.startReady() {
                    XCTAssertNotNil(waiting.remove(id))
                    running.insert(id)
                }
                XCTAssertEqual(queue.runningCount, running.count)
                XCTAssertEqual(queue.waitingCount, waiting.count)
                if queue.limit > 0, running.count > before { XCTAssertLessThanOrEqual(running.count, queue.limit) }
                for (name, limit) in limits where limit > 0 {
                    XCTAssertLessThanOrEqual(running.filter { person[$0] == name }.count, limit)
                }
                XCTAssertEqual(Set(queue.positions().keys), waiting)
                XCTAssertEqual(queue.positions().values.sorted(), Array(1..<(waiting.count + 1)))
            }
            queue.limit = 0
            while !waiting.isEmpty {
                let started = queue.startReady()
                started.forEach { waiting.remove($0) }
                running.formUnion(started)
                guard waiting.isEmpty || !running.isEmpty else { return XCTFail("forgotten: \(waiting)") }
                if let id = running.popFirst() { queue.remove(id) }
            }
        }
    }

    func testTheLimitOfAnAccountDoesNotHoldBackTheOthers() {
        var queue = TransferQueue()
        queue.limit = 2
        fill(&queue, "AAAB", limits: ["A": 1])
        XCTAssertEqual(queue.startReady(), [0, 3])
        XCTAssertEqual(queue.positions(), [1: 1, 2: 2])
        queue.setLimit(3, ofPerson: "A")
        queue.limit = 0
        XCTAssertEqual(queue.startReady(), [1, 2])
    }

    func testLoweringTheLimitStopsNobody() {
        var queue = TransferQueue()
        queue.limit = 3
        fill(&queue, "ABCD")
        XCTAssertEqual(queue.startReady(), [0, 1, 2])
        queue.limit = 1
        queue.remove(0)
        queue.remove(1)
        XCTAssertEqual(queue.startReady(), [])
        queue.remove(2)
        XCTAssertEqual(queue.startReady(), [3])
    }

    /// Half of the places, one at least: the only one there is may be taken by a linked server.
    func testPlacesOfALinkedServer() {
        for (limit, places) in [(1, 1), (2, 1), (3, 1), (4, 2), (0, 5)] {
            var queue = TransferQueue()
            queue.limit = limit
            for id in 0..<5 { queue.add(id, person: "link", personLimit: 0, isServer: true) }
            XCTAssertEqual(queue.startReady(), Array(0..<places), "\(limit)")
            // What is left is for the users, and only for them.
            for id in 10..<15 { queue.add(id, person: "A", personLimit: 0) }
            XCTAssertEqual(queue.startReady().count, limit == 0 ? 5 : limit - places, "\(limit)")
            // The one who waits for the only place is next, before the other files of that server.
            guard limit == 1 else { continue }
            queue.remove(0)
            XCTAssertEqual(queue.startReady(), [10])
        }
    }
}
