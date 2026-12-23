import XCTest
#if canImport(Compression)
import DataCompression
#endif
@testable import WiredSwift

final class BoundedDecompressionTests: XCTestCase {
    private func sample(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 / 7) })
    }

    func testDeflateRoundTripWithinTheLimit() throws {
        let original = sample(300_000)
        let compressed = try XCTUnwrap(original.deflate())

        XCTAssertEqual(BoundedDecompression.decompress(compressed, algorithm: .deflate, limit: 300_000), original)
    }

    func testDeflateLargerThanTheLimitIsRefused() throws {
        let original = sample(300_000)
        let compressed = try XCTUnwrap(original.deflate())

        XCTAssertNil(BoundedDecompression.decompress(compressed, algorithm: .deflate, limit: 299_999))
    }

    func testDeflateBombIsRefusedWithoutBeingExpanded() throws {
        // 200 MB of zeros fit in about 200 kB once compressed.
        let bomb = try XCTUnwrap(Data(count: 200 * 1024 * 1024).deflate())
        XCTAssertLessThan(bomb.count, 1024 * 1024)

        let start = Date()
        XCTAssertNil(BoundedDecompression.decompress(bomb, algorithm: .deflate, limit: 2 * 1024 * 1024))
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func testInvalidDeflateIsRefused() {
        XCTAssertNil(BoundedDecompression.decompress(Data(repeating: 0xff, count: 4096), algorithm: .deflate, limit: 1 << 20))
    }

    func testTruncatedDeflateIsRefused() throws {
        let compressed = try XCTUnwrap(sample(100_000).deflate())

        XCTAssertNil(BoundedDecompression.decompress(compressed.prefix(compressed.count / 2), algorithm: .deflate, limit: 1 << 20))
    }

    func testLZ4FrameAnnouncingMoreThanTheLimitIsRefused() {
        // "bv41", then an uncompressed size of 4 GiB - 1, a compressed size and nothing behind them.
        var frame = Data([0x62, 0x76, 0x34, 0x31, 0xff, 0xff, 0xff, 0xff, 0x10, 0x00, 0x00, 0x00])
        frame.append(Data(repeating: 0, count: 16))
        frame.append(contentsOf: [0x62, 0x76, 0x34, 0x24])

        XCTAssertNil(BoundedDecompression.decompress(frame, algorithm: .lz4, limit: 1 << 20))
    }
}
