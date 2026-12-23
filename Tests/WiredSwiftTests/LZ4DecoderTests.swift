import XCTest
#if canImport(Compression)
import DataCompression
#endif
@testable import WiredSwift

final class LZ4DecoderTests: XCTestCase {
    private func size(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    private func compressed(_ expected: Int, _ block: [UInt8]) -> [UInt8] {
        Array("bv41".utf8) + size(expected) + size(block.count) + block
    }
    private let end = Array("bv4$".utf8)

    private func decode(_ frame: [UInt8], limit: Int = 1 << 20) -> String? {
        LZ4Decoder.decompressFrame(Data(frame), limit: limit).map { String(decoding: $0, as: UTF8.self) }
    }

    func testStoredAndCompressedBlocks() {
        let stored = Array("bv4-".utf8) + size(3) + Array("one".utf8)
        // Literals "ab", then 8 bytes taken 2 bytes back (an overlap), then the literal "!".
        let block: [UInt8] = [0x24, 0x61, 0x62, 0x02, 0x00, 0x10, 0x21]
        XCTAssertEqual(decode(stored + end), "one")
        XCTAssertEqual(decode(compressed(11, block) + end), "ababababab!")
        XCTAssertEqual(decode(stored + compressed(11, block) + end), "oneababababab!")
        // A block may refer to what the previous ones gave: 4 bytes taken 3 bytes back.
        XCTAssertEqual(decode(stored + compressed(5, [0x00, 0x03, 0x00, 0x10, 0x21]) + end), "oneoneo!")
        XCTAssertEqual(decode([]), "")
        XCTAssertEqual(decode(end), "")
    }

    func testInvalidFramesAreRefused() {
        let block: [UInt8] = [0x24, 0x61, 0x62, 0x02, 0x00, 0x10, 0x21]
        XCTAssertNil(decode(compressed(11, block)), "no end")
        XCTAssertNil(decode(compressed(11, block) + end + [0]), "something after the end")
        XCTAssertNil(decode(compressed(10, block) + end), "more than announced")
        XCTAssertNil(decode(compressed(12, block) + end), "less than announced")
        XCTAssertNil(decode(compressed(11, block) + end, limit: 10), "beyond the limit")
        XCTAssertNil(decode(compressed(11, [0x24, 0x61, 0x62, 0x03, 0x00, 0x10, 0x21]) + end), "before the start")
        XCTAssertNil(decode(compressed(11, [0x24, 0x61, 0x62, 0x00, 0x00, 0x10, 0x21]) + end), "no distance")
        XCTAssertNil(decode(compressed(1 << 19, [0xf0, 0xff, 0xff]) + end), "a length that never ends")
        XCTAssertNil(decode(Array("bv4-".utf8) + size(0xffff_ffff) + end), "a size of 4 GiB")
        XCTAssertNil(decode(Array("bv4?".utf8) + end))
    }

    /// Damaged data must be refused or decoded within the limit, and never read out of bounds.
    func testDamagedFramesNeverCrash() {
        let block: [UInt8] = [0x24, 0x61, 0x62, 0x02, 0x00, 0x1f, 0x21, 0x01, 0x00, 0xff, 0x10, 0x10, 0x21]
        let frame = compressed(11 + 288, block) + end
        var seed: UInt64 = 0x5749_5245_4433
        for _ in 0..<50_000 {
            var damaged = frame
            for _ in 0..<3 {
                seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
                damaged[Int(seed % UInt64(frame.count))] = UInt8(truncatingIfNeeded: seed >> 32)
            }
            if let output = LZ4Decoder.decompressFrame(Data(damaged), limit: 1000) { XCTAssertLessThanOrEqual(output.count, 1000) }
        }
    }

    #if canImport(Compression)
    /// What the reference encoder produces, from one block to many.
    func testFramesOfTheCompressionFramework() throws {
        let words = ["wired", "chat", "board", "files", "transfer", "\n", " ", "0123456789"]
        var seed: UInt64 = 42
        for count in [1, 5, 13, 100, 5_000, 70_000, 1_500_000] {
            var text = [UInt8]()
            while text.count < count {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                text += Array(words[Int(seed >> 61)].utf8)
            }
            let original = Data(text.prefix(count))
            let frame = try XCTUnwrap(original.compress(withAlgorithm: .lz4))
            XCTAssertEqual(LZ4Decoder.decompressFrame(frame, limit: count), original, "\(count) bytes")
            XCTAssertNil(LZ4Decoder.decompressFrame(frame, limit: count - 1), "\(count) bytes")
        }
    }
    #endif
}
