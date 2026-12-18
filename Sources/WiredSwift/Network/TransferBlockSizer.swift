import Foundation

/// Chooses the size of the blocks a transfer is sent in, from the speed actually reached.
///
/// Each block has a fixed cost on both sides, so large blocks suit fast links. On a slow link a
/// large block takes long to arrive: progress moves in jumps, a cancellation waits for the block
/// to end, and the peer may give up before it has all of it. The size therefore aims at about a
/// quarter of a second of data, within fixed bounds.
///
/// The size is measured over at least a quarter of a second, shrinks at once and grows at most twofold per
/// measure: the first blocks only fill the system's buffer and say nothing about the link.
public struct TransferBlockSizer {
    public static let minimum = 8 * 1024
    public static let initial = 16 * 1024
    public static let maximum = 256 * 1024
    static let measureInterval: TimeInterval = 0.25
    static let blocksPerSecond = 4.0

    /// Size to use for the next block.
    public private(set) var size = TransferBlockSizer.initial

    private var measureStart: TimeInterval?
    private var measuredBytes = 0

    public init() {}

    /// Records `bytes` handed to the connection, once the write has returned.
    public mutating func sent(_ bytes: Int, at now: TimeInterval = Date.timeIntervalSinceReferenceDate) {
        guard let start = measureStart else {
            // Time is counted from the first block: what came before was not spent sending.
            measureStart = now
            return
        }
        measuredBytes += bytes

        let elapsed = now - start
        guard elapsed >= Self.measureInterval else { return }

        let wanted = Self.size(forBytesPerSecond: Double(measuredBytes) / elapsed)
        size = min(wanted, size * 2)
        measureStart = now
        measuredBytes = 0
    }

    /// Largest power of two holding at most a quarter of a second of data, within the bounds.
    static func size(forBytesPerSecond speed: Double) -> Int {
        let target = speed / blocksPerSecond
        var size = minimum
        while size * 2 <= maximum && Double(size * 2) <= target { size *= 2 }
        return size
    }
}
