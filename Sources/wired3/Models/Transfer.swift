//
//  Transfer.swift
//  wired3
//
//  Created by Rafael Warnault on 24/04/2021.
//

import Foundation
import WiredSwift

/// Represents an in-progress or queued file transfer (upload or download).
///
/// A `Transfer` is created when a client issues a file transfer request and
/// is attached to the owning `Client` for the duration of the transfer.
public class Transfer: Equatable {
    struct StatusSnapshot {
        let type: TransferType
        let path: String
        let dataSize: UInt64
        let rsrcSize: UInt64
        let transferred: UInt64
        let speed: UInt32
        let queuePosition: Int
    }

    /// Whether this transfer sends a file to the client or receives one from it.
    public enum TransferType: UInt32 {
        /// The server is sending a file to the client.
        case download = 0
        /// The client is sending a file to the server.
        case upload
    }

    /// Current execution state of the transfer.
    public enum TransferState: UInt32 {
        /// Transfer is waiting in the server queue.
        case queued = 0
        /// Transfer is actively transferring data.
        case running
    }

    var client: Client
    var path: String
    /// Where the client asked to put an upload. `path` differs when a synchronised folder has it already.
    var requestedPath: String?

    var key: String!
    var realDataPath: String!
    var realRsrcPath: String!

    var dataFd: FileHandle!
    var rsrcFd: FileHandle!
    /// Set when what is sent is not read from `dataFd`: a file of another server, or a file for another server.
    var source: DownloadSource?
    /// What a linked server knows the file by. `path` is for the users of this one.
    var pathTold: String?

    var state: TransferState
    var type: TransferType
    var executable: Bool = false

    /// Position told to the clients, from 1. Zero while the transfer runs.
    var queuePosition: Int {
        get { metricsLock.withLock { place } }
        set { metricsLock.withLock { place = newValue } }
    }
    private var place = 0
    /// Set when the transfer could not start once its turn came: the error to answer with.
    var refusal: String?
    /// Whether the transfer had its turn, and was not only waiting for it.
    var hasStarted: Bool { metricsLock.withLock { isStarted } }
    private var isStarted = false

    var dataOffset: UInt64!
    var rsrcOffset: UInt64!
    var dataSize: UInt64!
    var rsrcSize: UInt64!
    var remainingDataSize: UInt64!
    var remainingRsrcSize: UInt64!
    var transferred: UInt64!
    var actualTransferred: UInt64!
    private let metricsLock = NSLock()
    private var speedMeter = SpeedMeter()
    private var lastActivity: TimeInterval = Transfer.now
    /// Set while the transfer waits because of a speed limit: its silence is ours.
    private var isHeldBack = false

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

//    var speed
//    var finderinfo

    /// Creates a new `Transfer` in the queued state.
    ///
    /// - Parameters:
    ///   - path: Virtual server-side path of the file being transferred.
    ///   - client: The `Client` that initiated the transfer.
    ///   - message: The originating P7 protocol message carrying transfer parameters.
    ///   - type: Whether this is a `.download` or `.upload`.
    public init(path: String, client: Client, message: P7Message, type: TransferType) {
        self.path   = path
        self.client = client
        self.type   = type
        self.state  = .queued
    }

    /// Two `Transfer` instances are equal when they are the same object reference.
    ///
    /// - Returns: `true` if `lhs` and `rhs` are identical objects.
    public static func == (lhs: Transfer, rhs: Transfer) -> Bool {
        lhs === rhs
    }

    /// Time elapsed since the last byte went through. Waiting because of a limit is not idling.
    var idleDuration: TimeInterval {
        metricsLock.withLock { isHeldBack ? 0 : Self.now - lastActivity }
    }

    func setHeldBack(_ heldBack: Bool) {
        metricsLock.withLock {
            isHeldBack = heldBack
            lastActivity = Self.now
        }
    }

    /// The transfer has its turn: its speed is measured from now.
    func begin() {
        metricsLock.withLock {
            state = .running
            isStarted = true
            speedMeter = SpeedMeter(start: Self.now)
        }
    }

    func setPath(_ path: String) {
        metricsLock.withLock { self.path = path }
    }

    /// Sets what is to be transferred, which others may be reading.
    func describe(dataSize: UInt64, rsrcSize: UInt64, from offset: UInt64) {
        metricsLock.withLock {
            self.dataSize = dataSize
            self.rsrcSize = rsrcSize
            transferred = offset
            actualTransferred = 0
        }
    }

    /// Counts bytes as they pass, for the speed shown to users.
    func noteSpeed(bytes: Int) {
        metricsLock.withLock { speedMeter.add(bytes, at: Self.now) }
    }

    func noteTransferredBytes(_ bytes: UInt64) {
        metricsLock.withLock {
            transferred += bytes
            actualTransferred += bytes
            lastActivity = Self.now
        }
    }

    func statusSnapshot() -> StatusSnapshot {
        metricsLock.lock()
        let snapshot = StatusSnapshot(
            type: type,
            path: path,
            dataSize: dataSize ?? 0,
            rsrcSize: rsrcSize ?? 0,
            transferred: transferred ?? 0,
            speed: isStarted ? UInt32(clamping: Int(speedMeter.speed(at: Self.now).rounded())) : 0,
            queuePosition: place
        )
        metricsLock.unlock()
        return snapshot
    }
}

/// Speed over the last seconds. It falls when nothing passes any more, and follows a change of limit.
struct SpeedMeter {
    static let window: TimeInterval = 5
    private static let step: TimeInterval = 0.25

    private var start: TimeInterval
    private var samples: [(time: TimeInterval, bytes: Int)] = []

    init(start: TimeInterval = 0) {
        self.start = start
    }

    mutating func add(_ bytes: Int, at now: TimeInterval) {
        if let last = samples.last, now - last.time < Self.step {
            samples[samples.count - 1].bytes += bytes
        } else {
            samples.append((now, bytes))
            samples.removeAll { now - $0.time > Self.window + Self.step }
        }
    }

    func speed(at now: TimeInterval) -> Double {
        let duration = min(Self.window, now - start)
        guard duration > 0 else { return 0 }
        // A sample spreads over a step: one that is leaving the window counts for what is left of it.
        let bytes = samples.reduce(0.0) { sum, sample in
            sum + Double(sample.bytes) * max(0, min(1, (sample.time + Self.step - (now - Self.window)) / Self.step))
        }
        return bytes / max(Self.step, duration)
    }
}
