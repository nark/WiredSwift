import Foundation
#if canImport(Compression)
import Compression
#endif

/// Decompression that refuses to produce more than a given size.
///
/// A few hundred kilobytes of compressed data can expand to gigabytes; a peer must not be
/// able to make this process allocate them.
public enum BoundedDecompression {
    public enum Algorithm {
        /// Raw RFC 1951 stream.
        case deflate
        case lzfse
        case lz4
    }

    /// - Returns: `nil` when the data is invalid or expands beyond `limit` bytes.
    public static func decompress(_ data: Data, algorithm: Algorithm, limit: Int) -> Data? {
        #if !canImport(Compression)
        return LinuxBoundedDecompression.decompress(data, algorithm: algorithm, limit: limit)
        #else
        let native: compression_algorithm
        switch algorithm {
        case .deflate: native = COMPRESSION_ZLIB
        case .lzfse: native = COMPRESSION_LZFSE
        case .lz4: native = COMPRESSION_LZ4
        }
        return stream(data, algorithm: native, limit: limit)
        #endif
    }

    #if canImport(Compression)
    private static func stream(_ data: Data, algorithm: compression_algorithm, limit: Int) -> Data? {
        if data.isEmpty { return Data() }
        let chunkSize = 64 * 1024
        let chunk = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { chunk.deallocate() }

        var stream = compression_stream(dst_ptr: chunk, dst_size: chunkSize, src_ptr: UnsafePointer(chunk), src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, algorithm) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(&stream) }

        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Data? in
            guard let source = raw.bindMemory(to: UInt8.self).baseAddress else { return Data() }
            stream.src_ptr = source
            stream.src_size = data.count
            var output = Data()

            while true {
                stream.dst_ptr = chunk
                stream.dst_size = chunkSize
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.dst_size
                guard produced <= limit - output.count else { return nil }
                output.append(chunk, count: produced)

                switch status {
                case COMPRESSION_STATUS_END:
                    return output
                case COMPRESSION_STATUS_OK:
                    if produced == 0 && stream.src_size == 0 { return nil }
                default:
                    return nil
                }
            }
        }
    }
    #endif
}
