import XCTest
@testable import WiredSwift

final class TransferBlockSizerTests: XCTestCase {
    func testSizeFollowsSpeedWithinBounds() {
        XCTAssertEqual(TransferBlockSizer.size(forBytesPerSecond: 0), 8 * 1024)
        XCTAssertEqual(TransferBlockSizer.size(forBytesPerSecond: 5_000), 8 * 1024)
        XCTAssertEqual(TransferBlockSizer.size(forBytesPerSecond: 100_000), 16 * 1024)
        XCTAssertEqual(TransferBlockSizer.size(forBytesPerSecond: 1_000_000), 128 * 1024)
        XCTAssertEqual(TransferBlockSizer.size(forBytesPerSecond: 500_000_000), 256 * 1024)
    }

    func testSlowLinkShrinksAtOnce() {
        var sizer = TransferBlockSizer()
        XCTAssertEqual(sizer.size, 16 * 1024)
        sizer.sent(16 * 1024, at: 0)
        // 16 KB in four seconds: 4 KB/s.
        sizer.sent(16 * 1024, at: 4)
        XCTAssertEqual(sizer.size, 8 * 1024)
    }

    func testFastLinkGrowsOneStepPerMeasure() {
        var sizer = TransferBlockSizer()
        var now: TimeInterval = 0
        sizer.sent(sizer.size, at: now)
        var sizes: [Int] = []
        for _ in 0..<6 {
            // 100 MB/s for a little more than a quarter of a second.
            now += 0.26
            sizer.sent(26_000_000, at: now)
            sizes.append(sizer.size)
        }
        XCTAssertEqual(sizes, [32, 64, 128, 256, 256, 256].map { $0 * 1024 })
    }

    func testBurstIntoTheSystemBufferDoesNotCount() {
        var sizer = TransferBlockSizer()
        // 320 KB swallowed by the buffer in a few milliseconds, then the link's real pace.
        for step in 0..<20 { sizer.sent(16 * 1024, at: Double(step) * 0.001) }
        XCTAssertEqual(sizer.size, 16 * 1024)
        sizer.sent(16 * 1024, at: 3.2)
        XCTAssertLessThanOrEqual(sizer.size, 32 * 1024)
        sizer.sent(sizer.size, at: 6.4)
        XCTAssertEqual(sizer.size, 8 * 1024)
    }
}
