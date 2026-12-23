import Foundation

/// Decoder of the LZ4 frames of Apple's Compression framework, for platforms without liblz4.
///
/// A frame is a series of blocks, each with its own signature: `bv41` for a compressed block (size
/// once decompressed, size compressed, data), `bv4-` for a stored one (size, data), and `bv4$` for
/// the end. Wired itself only sends stored blocks; compressed ones may come from other programs.
enum LZ4Decoder {
    /// - Returns: `nil` when the data is invalid or expands beyond `limit` bytes. Nothing is
    ///   allocated from the sizes the frame announces before they are checked against `limit`.
    static func decompressFrame(_ input: Data, limit: Int) -> Data? {
        let bytes = [UInt8](input)
        if bytes.isEmpty { return Data() }

        var output: [UInt8] = []
        var position = 0

        func size() -> Int? {
            guard bytes.count - position >= 4 else { return nil }
            defer { position += 4 }
            return (0..<4).reduce(0) { $0 | Int(bytes[position + $1]) << (8 * $1) }
        }

        while true {
            guard bytes.count - position >= 4, bytes[position..<position + 3].elementsEqual("bv4".utf8) else { return nil }
            let variant = bytes[position + 3]
            position += 4

            switch variant {
            case UInt8(ascii: "$"):
                return position == bytes.count ? Data(output) : nil
            case UInt8(ascii: "-"):
                guard let count = size(), count <= bytes.count - position, count <= limit - output.count else { return nil }
                output += bytes[position..<position + count]
                position += count
            case UInt8(ascii: "1"):
                guard let expected = size(), let count = size(),
                      count <= bytes.count - position, expected <= limit - output.count else { return nil }
                let end = output.count + expected
                guard decodeBlock(bytes[position..<position + count], into: &output, end: end), output.count == end else { return nil }
                position += count
            default:
                return nil
            }
        }
    }

    /// Decodes one block at the end of `output`, whose previous content the block may refer to.
    /// - Returns: `false` when the data is invalid or would go past `end`.
    private static func decodeBlock(_ block: ArraySlice<UInt8>, into output: inout [UInt8], end: Int) -> Bool {
        var position = block.startIndex

        /// The rest of a length whose first four bits are all set.
        func extended(_ length: Int) -> Int? {
            guard length == 15 else { return length }
            var total = length
            while position < block.endIndex {
                let byte = block[position]
                position += 1
                total += Int(byte)
                if total > end { return nil }
                if byte != 255 { return total }
            }
            return nil
        }

        while position < block.endIndex {
            let token = block[position]
            position += 1

            guard let literals = extended(Int(token >> 4)),
                  literals <= block.endIndex - position, literals <= end - output.count else { return false }
            output += block[position..<position + literals]
            position += literals
            // The last sequence stops after its literals.
            if position == block.endIndex { return true }

            guard block.endIndex - position >= 2 else { return false }
            let distance = Int(block[position]) | Int(block[position + 1]) << 8
            position += 2
            guard distance > 0, distance <= output.count,
                  let length = extended(Int(token & 15)), length + 4 <= end - output.count else { return false }
            // Byte by byte: the source may overlap what is being written.
            let start = output.count - distance
            for index in start..<start + length + 4 { output.append(output[index]) }
        }
        return false
    }
}
