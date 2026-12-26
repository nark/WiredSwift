import GRDB
import XCTest
@testable import wired3Lib

final class SpeedLimiterTests: XCTestCase {
    /// Plays transfers against a clock that only exists here: the machine cannot change the result.
    /// `link` is the time a block of this transfer takes to leave, for a slow client.
    private func play(_ pacer: inout Pacer, seconds: TimeInterval, from start: TimeInterval = 100, blocks: [Int], links: [TimeInterval]? = nil,
                      during: (inout Pacer, TimeInterval) -> Void = { _, _ in }) -> [Double] {
        let links = links ?? Array(repeating: 0, count: blocks.count)
        var sent = Array(repeating: 0.0, count: blocks.count), busyUntil = Array(repeating: start, count: blocks.count)
        var asked = Set<Int>(), now = start
        while now < start + seconds {
            during(&pacer, now)
            for flow in blocks.indices where !asked.contains(flow) && busyUntil[flow] <= now {
                pacer.ask(flow, bytes: blocks[flow])
                asked.insert(flow)
            }
            var hasPassed = true
            while hasPassed {
                hasPassed = false
                for flow in blocks.indices where asked.contains(flow) {
                    guard case .pass(let bytes) = pacer.answer(flow, now: now) else { continue }
                    sent[flow] += Double(bytes)
                    asked.remove(flow)
                    busyUntil[flow] = now + links[flow]
                    if links[flow] == 0 {
                        pacer.ask(flow, bytes: blocks[flow])
                        asked.insert(flow)
                    }
                    hasPassed = true
                }
            }
            now += 0.001
        }
        return sent.map { $0 / seconds }
    }

    private func pacer(_ rate: Double) -> Pacer {
        var pacer = Pacer()
        pacer.setRate(rate, now: 0)
        return pacer
    }

    func testKeepsTheSpeed() {
        for rate in [1_000.0, 100_000, 10_000_000] {
            var pacer = pacer(rate)
            let block = SpeedLimiter.blockSize(rate: rate, flows: 1)!
            XCTAssertEqual(play(&pacer, seconds: 60, blocks: [block])[0], rate, accuracy: rate * 0.02)
        }
    }

    func testSharesEquallyWhateverTheSizeOfBlocks() {
        var pacer = pacer(100_000)
        for speed in play(&pacer, seconds: 60, blocks: [10_000, 1_000, 3_000, 512]) {
            XCTAssertEqual(speed, 25_000, accuracy: 750)
        }
    }

    func testASlowClientLeavesItsShareToTheOthers() {
        var pacer = pacer(100_000)
        // Its link needs two seconds for each block: 5 000 bytes a second.
        let speeds = play(&pacer, seconds: 100, blocks: [10_000, 10_000, 10_000], links: [2, 0, 0])
        XCTAssertEqual(speeds[0], 5_000, accuracy: 500)
        XCTAssertEqual(speeds[1], 47_500, accuracy: 1_500)
        XCTAssertEqual(speeds[2], 47_500, accuracy: 1_500)
    }

    func testAnIdleTimeDoesNotGiveABurst() {
        var pacer = pacer(100_000)
        _ = play(&pacer, seconds: 1, blocks: [1_000])
        pacer.withdraw(0)
        // A thousand seconds later, the first second is not faster than the others.
        XCTAssertLessThanOrEqual(play(&pacer, seconds: 1, from: 1_100, blocks: [1_000])[0], 115_000)
    }

    func testANewSpeedAppliesAtOnce() {
        var pacer = pacer(1_000)
        // A block of five seconds has just left: the next one does not wait for five seconds at the new speed.
        pacer.ask(0, bytes: 5_000)
        XCTAssertEqual(pacer.answer(0, now: 10), .pass(5_000))
        pacer.setRate(100_000, now: 10)
        pacer.ask(0, bytes: 1_000)
        guard case .wait(let delay) = pacer.answer(0, now: 10) else { return XCTFail("no wait") }
        XCTAssertLessThan(delay, 0.06)
        pacer.setRate(0, now: 10)
        XCTAssertEqual(pacer.answer(0, now: 10), .pass(1_000))
    }

    func testALowerSpeedDoesNotLeaveALongSilence() {
        var pacer = pacer(10_000_000)
        pacer.ask(0, bytes: 256_000)
        XCTAssertEqual(pacer.answer(0, now: 10), .pass(256_000))
        pacer.ask(0, bytes: 256_000)
        pacer.setRate(1_000, now: 10)
        // What left at the former speed is not paid at the new one, and the block that waits shrinks.
        XCTAssertEqual(pacer.answer(0, atMost: 512, now: 10.03), .pass(512))
        pacer.ask(0, bytes: 512)
        guard case .wait(let delay) = pacer.answer(0, atMost: 512, now: 10.03) else { return XCTFail("no wait") }
        XCTAssertEqual(delay, 0.412, accuracy: 0.001)
        // Half of it was not used.
        pacer.refund(0, bytes: 256)
        guard case .wait(let next) = pacer.answer(0, atMost: 512, now: 10.03) else { return XCTFail("no wait") }
        XCTAssertEqual(next, 0.156, accuracy: 0.001)
    }

    func testBlocksNeitherTooLargeNorTooRare() {
        XCTAssertNil(SpeedLimiter.blockSize(rate: 0, flows: 3))
        for rate in [1.0, 100, 1_000, 10_000, 1_000_000, Double(UInt32.max)] {
            for flows in [1, 2, 10, 100] {
                let size = SpeedLimiter.blockSize(rate: rate, flows: flows)!
                XCTAssertGreaterThan(size, 0)
                XCTAssertLessThanOrEqual(size, SpeedLimiter.largestBlock)
                // One byte at least, whatever the speed.
                if size > 1 { XCTAssertLessThanOrEqual(Double(size) * Double(flows) / rate, SpeedLimiter.longestSilence) }
            }
        }
    }

    // MARK: Waiting

    func testNothingWaitsWithoutALimit() {
        let limiter = SpeedLimiter()
        let flow = limiter.begin(person: "alice", rate: 0)
        XCTAssertNil(limiter.blockSize(for: flow))
        XCTAssertEqual(limiter.pass(flow, bytes: .max) { false }, .max)
        limiter.end(flow)
        limiter.end(flow)
    }

    func testLiftingTheLimitAndLeavingWakeTheSleepers() {
        // Time stands still: nobody passes unless something changes.
        let limiter = SpeedLimiter(clock: { 100 })
        limiter.setServerRate(1)
        let flows = (0..<3).map { limiter.begin(person: "\($0)", rate: 0) }
        // The first byte is free, and the next one owes a second.
        XCTAssertEqual(limiter.pass(flows[0], bytes: 1) { false }, 1)
        let left = expectation(description: "left"), lifted = expectation(description: "lifted")
        lifted.expectedFulfillmentCount = 2
        let isGone = Flag(), hasPassed = Flag()
        Foundation.Thread { XCTAssertNil(limiter.pass(flows[0], bytes: 1) { isGone.isSet }); left.fulfill() }.start()
        for flow in flows.dropFirst() {
            Foundation.Thread { XCTAssertEqual(limiter.pass(flow, bytes: 1) { false }, 1); hasPassed.set(); lifted.fulfill() }.start()
        }
        isGone.set()
        limiter.wakeAll()
        wait(for: [left], timeout: 30)
        XCTAssertFalse(hasPassed.isSet)
        limiter.setServerRate(0)
        wait(for: [lifted], timeout: 30)
        flows.forEach(limiter.end)
    }

    func testWhatWasUsedInExcessIsPaid() {
        // Time goes by itself, a thousandth of a second at each look.
        let time = Flag()
        let limiter = SpeedLimiter(clock: { Double(time.count()) })
        limiter.setServerRate(1_000_000)
        let flow = limiter.begin(person: "alice", rate: 0)
        limiter.settle(flow, paid: 1_000, used: 900_000)
        var paid = 0
        XCTAssertTrue(limiter.payDebt(of: flow, isCancelled: { false }, onPaid: { paid += $0 }))
        XCTAssertEqual(paid, 899_000)
        // Paid in advance: nothing more to pay for this much.
        limiter.settle(flow, paid: 500, used: 0)
        XCTAssertEqual(limiter.pass(flow, bytes: 500) { false }, 500)
        limiter.end(flow)
    }

    func testSpeedShownFollowsChangesAndFallsToZero() {
        var meter = SpeedMeter(start: 0)
        var time = 0.0
        while time < 20 { time += 0.1; meter.add(1_000, at: time) }
        XCTAssertEqual(meter.speed(at: 20), 10_000, accuracy: 600)
        while time < 27 { time += 0.1; meter.add(100, at: time) }
        XCTAssertEqual(meter.speed(at: 27), 1_000, accuracy: 60)
        XCTAssertEqual(meter.speed(at: 60), 0)
    }

    func testLimitsLeftByTheFirstServersAreForgotten() throws {
        let queue = try DatabaseQueue()
        var migrator = DatabaseMigrator()
        WiredMigrations.register(into: &migrator)
        try migrator.migrate(queue, upTo: "v20_no_offline_messages_for_guest")
        try queue.write { db in
            for (id, values) in [(1, [1, 1, 1, 1]), (2, [1, 2, 0, 500_000]), (3, [1, 0, 1, 80_000])] {
                try db.execute(sql: "INSERT INTO users (id, username, password) VALUES (?, ?, '')", arguments: [id, "user\(id)"])
                for (field, value) in zip(["download_limit", "upload_limit", "download_speed_limit", "upload_speed_limit"], values) {
                    try db.execute(sql: "INSERT INTO user_privileges (name, value, user_id) VALUES (?, ?, ?)",
                                   arguments: ["wired.account.transfer.\(field)", value, id])
                }
            }
        }
        try migrator.migrate(queue)
        let limits = try queue.read { db in try [1, 2, 3].map { try TransferLimits.read(from: "user_privileges", owner: "user_id", id: $0, db) } }
        XCTAssertEqual(limits, [.none, TransferLimits(downloads: 1, uploads: 2, uploadSpeed: 500_000), TransferLimits(downloads: 1, downloadSpeed: 1, uploadSpeed: 80_000)])
    }

    func testLimitsKeepTheStrictest() {
        var limits = TransferLimits(downloads: 0, uploads: 4)
        limits.restrict(\.downloads, to: 3)
        limits.restrict(\.downloads, to: 0)
        limits.restrict(\.uploads, to: 9)
        XCTAssertEqual(limits, TransferLimits(downloads: 3, uploads: 4))
    }
}

private final class Flag {
    private let lock = NSLock()
    private var value = false, looks = 0
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
    func count() -> Int { lock.withLock { looks += 1; return looks } }
}
