//
//  Pacer.swift
//  wired3
//

import Foundation

/// Shares a speed between the transfers that ask for it. Only arithmetic: it is told the time, and
/// answers whether a block may leave or how long to wait. `SpeedLimiter` does the waiting.
///
/// Among the transfers ready to go on, the one that has had the fewest bytes goes first. One that is
/// not ready, because its link is slow, misses its turn without holding the others back: they use
/// what it leaves. It does not save up its share either, which would later come out as a burst.
struct Pacer {
    typealias FlowID = Int

    enum Answer: Equatable {
        /// So many bytes may leave now.
        case pass(Int)
        /// Nothing may leave for this many seconds.
        case wait(TimeInterval)
        /// Another transfer goes first: it will be told when.
        case behind
    }

    /// Time that may be caught up after a late wake-up. More would let bursts through.
    static let slack: TimeInterval = 0.1

    /// Bytes per second. Zero means no limit.
    private(set) var rate: Double = 0
    /// When the next block may leave.
    private var readyAt: TimeInterval = -.infinity
    /// Bytes each transfer has had, counted from where the others were when it arrived.
    private var had: [FlowID: Double] = [:]
    private var progress: Double = 0
    private var waiting: [Request] = []

    private struct Request {
        let flow: FlowID
        let start: Double
        let bytes: Int
    }

    /// The transfer whose turn is next.
    var first: FlowID? {
        waiting.min { $0.start < $1.start }?.flow
    }

    var waitingFlows: [FlowID] { waiting.map(\.flow) }

    /// What has just left at the former speed does not delay the next block by more than it would have.
    mutating func setRate(_ newRate: Double, now: TimeInterval) {
        guard newRate != rate else { return }
        if rate > 0, newRate > 0, readyAt > now {
            readyAt = now + (readyAt - now) * min(1, rate / newRate)
        } else {
            readyAt = -.infinity
        }
        rate = newRate
    }

    mutating func ask(_ flow: FlowID, bytes: Int) {
        waiting.append(Request(flow: flow, start: max(progress, had[flow] ?? 0), bytes: bytes))
    }

    /// - Parameter most: The most that may pass at once. The speed may have fallen since `flow` asked.
    mutating func answer(_ flow: FlowID, atMost most: Int = .max, now: TimeInterval) -> Answer {
        guard let index = waiting.firstIndex(where: { $0.flow == flow }) else { return .behind }
        guard rate > 0 else {
            return .pass(waiting.remove(at: index).bytes)
        }
        guard first == flow else { return .behind }
        if readyAt > now { return .wait(readyAt - now) }

        let request = waiting.remove(at: index)
        let bytes = min(request.bytes, most)
        progress = request.start
        had[flow] = request.start + Double(bytes)
        readyAt = max(readyAt, now - Self.slack) + Double(bytes) / rate
        return .pass(bytes)
    }

    /// Gives back what passed and was not used.
    mutating func refund(_ flow: FlowID, bytes: Int) {
        guard rate > 0, bytes > 0 else { return }
        readyAt -= Double(bytes) / rate
        if let count = had[flow] { had[flow] = count - Double(bytes) }
    }

    /// Stops waiting, without anything having been sent.
    mutating func withdraw(_ flow: FlowID) {
        waiting.removeAll { $0.flow == flow }
    }

    mutating func forget(_ flow: FlowID) {
        withdraw(flow)
        had[flow] = nil
    }
}
