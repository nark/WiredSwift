//
//  SpeedLimiter.swift
//  wired3
//

import Foundation

/// Keeps the transfers of one direction under the speed of the server and the speed of each account.
///
/// The thread of a transfer asks before each block, and sleeps here until it may go on. No lock is
/// held meanwhile, nor while the block travels. Without any limit, asking costs one lock per block.
final class SpeedLimiter {
    /// One running transfer.
    final class Flow {
        fileprivate let id: Int
        fileprivate let person: String
        fileprivate let wakeUp = DispatchSemaphore(value: 0)
        /// Bytes paid for and not used yet, or, below zero, used and not paid for yet.
        fileprivate var balance = 0

        fileprivate init(id: Int, person: String) {
            self.id = id
            self.person = person
        }
    }

    /// A speed shared by some transfers: those of the server, or those of one account.
    private final class Level {
        var pacer = Pacer()
        var flows = 0
    }

    /// Smallest and largest blocks, except at speeds where even the smallest would take too long.
    static let smallestBlock = 512
    static let largestBlock = 256 * 1024
    /// A block is sent at least this often, or the peer would take the silence for a loss.
    static let longestSilence: TimeInterval = 5
    /// How often a sleeping transfer checks that its client is still there.
    static let checkInterval: TimeInterval = 0.5

    private let lock = NSLock()
    private let clock: () -> TimeInterval
    private let server = Level()
    private var people: [String: Level] = [:]
    private var flows: [Int: Flow] = [:]
    private var nextID = 0

    init(clock: @escaping () -> TimeInterval = { TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1e9 }) {
        self.clock = clock
    }

    // MARK: Limits

    /// Applies to the transfers in progress too.
    func setServerRate(_ bytesPerSecond: UInt32) {
        lock.withLock {
            server.pacer.setRate(Double(bytesPerSecond), now: clock())
            wake(server)
        }
    }

    /// Does nothing for somebody who has no transfer running.
    func setRate(_ bytesPerSecond: UInt32, ofPerson person: String) {
        lock.withLock {
            guard let level = people[person] else { return }
            level.pacer.setRate(Double(bytesPerSecond), now: clock())
            wake(level)
        }
    }

    /// Lets sleeping transfers notice at once that their client was disconnected.
    func wakeAll() {
        lock.withLock { flows.values.forEach { $0.wakeUp.signal() } }
    }

    // MARK: Transfers

    func begin(person: String, rate: UInt32) -> Flow {
        lock.withLock {
            let flow = Flow(id: nextID, person: person)
            nextID += 1
            flows[flow.id] = flow
            let level = people[person] ?? Level()
            people[person] = level
            for level in [server, level] { level.flows += 1 }
            level.pacer.setRate(Double(rate), now: clock())
            return flow
        }
    }

    func end(_ flow: Flow) {
        lock.withLock {
            guard flows.removeValue(forKey: flow.id) != nil else { return }
            for level in [server, people[flow.person]].compactMap({ $0 }) {
                level.flows -= 1
                level.pacer.forget(flow.id)
                wakeFirst(of: level)
            }
            if people[flow.person]?.flows == 0 { people[flow.person] = nil }
        }
    }

    /// Size of the next block of `flow`, or `nil` when nothing limits it.
    func blockSize(for flow: Flow) -> Int? {
        lock.withLock { currentBlockSize(for: flow) }
    }

    /// Bytes per second `flow` may count on when all go on together, or `nil` when nothing limits it.
    func share(of flow: Flow) -> Double? {
        lock.withLock {
            [server, people[flow.person]].compactMap { $0 }.filter { $0.pacer.rate > 0 }.map { $0.pacer.rate / Double(max(1, $0.flows)) }.min()
        }
    }

    /// Call with `lock` held.
    private func currentBlockSize(for flow: Flow) -> Int? {
        [server, people[flow.person]].compactMap { $0 }.compactMap { Self.blockSize(rate: $0.pacer.rate, flows: $0.flows) }.min()
    }

    /// A tenth of a second of data, so that the speed is even; less when many transfers share it, so
    /// that none stays silent for long.
    static func blockSize(rate: Double, flows: Int) -> Int? {
        guard rate > 0 else { return nil }
        let share = rate / Double(max(1, flows))
        let size = max(min(rate * 0.1, share * 2), min(Double(smallestBlock), share * longestSilence))
        return max(1, min(largestBlock, Int(size)))
    }

    /// Waits until `flow` may go on, and returns how much it may move: `bytes`, or less when a limit
    /// fell meanwhile. Returns `nil` when `isCancelled` says so first.
    func pass(_ flow: Flow, bytes: Int, isCancelled: () -> Bool) -> Int? {
        // What is already paid for goes first.
        let paid: Int = lock.withLock {
            let paid = max(0, min(flow.balance, bytes))
            flow.balance -= paid
            return paid
        }
        guard paid < bytes else { return paid }

        // The account first: a transfer it holds back does not take a turn of the server meanwhile.
        guard let ofAccount = pass(flow, bytes: bytes - paid, isCancelled: isCancelled, throughServer: false),
              let ofServer = pass(flow, bytes: ofAccount, isCancelled: isCancelled, throughServer: true) else { return nil }
        if ofServer < ofAccount {
            lock.withLock { people[flow.person]?.pacer.refund(flow.id, bytes: ofAccount - ofServer) }
        }
        return paid + ofServer
    }

    /// Corrects what was counted for a block whose size was not known in advance.
    func settle(_ flow: Flow, paid: Int, used: Int) {
        lock.withLock { flow.balance += paid - used }
    }

    /// Pays, block by block, for what `flow` used in excess. `onPaid` receives each amount.
    func payDebt(of flow: Flow, isCancelled: () -> Bool, onPaid: (Int) -> Void) -> Bool {
        while true {
            let debt = lock.withLock { max(0, -flow.balance) }
            guard debt > 0 else { return true }
            guard let size = blockSize(for: flow) else {
                // The limit was lifted, and the debt with it.
                lock.withLock { flow.balance = 0 }
                return true
            }
            guard let part = pass(flow, bytes: min(debt, size), isCancelled: isCancelled) else { return false }
            lock.withLock { flow.balance += part }
            onPaid(part)
        }
    }

    // MARK: Waiting

    private enum Step {
        case go(Int)
        case sleep(TimeInterval)
        case giveUp
    }

    /// Goes through the limit of the server, or through that of the account.
    private func pass(_ flow: Flow, bytes: Int, isCancelled: () -> Bool, throughServer: Bool) -> Int? {
        var hasAsked = false
        while true {
            // Asked outside the lock: the answer may take another one.
            let cancelled = isCancelled()
            let step: Step = lock.withLock {
                guard let level = throughServer ? server : people[flow.person] else { return .giveUp }
                if cancelled {
                    level.pacer.withdraw(flow.id)
                    wakeFirst(of: level)
                    return .giveUp
                }
                if !hasAsked {
                    // Without a limit, nothing is written down.
                    guard level.pacer.rate > 0 else { return .go(bytes) }
                    level.pacer.ask(flow.id, bytes: bytes)
                    hasAsked = true
                }
                switch level.pacer.answer(flow.id, atMost: currentBlockSize(for: flow) ?? .max, now: clock()) {
                case .pass(let bytes):
                    wakeFirst(of: level)
                    return .go(bytes)
                case .wait(let delay):
                    return .sleep(min(delay, Self.checkInterval))
                case .behind:
                    return .sleep(Self.checkInterval)
                }
            }
            switch step {
            case .go(let bytes): return bytes
            case .giveUp: return nil
            case .sleep(let delay): _ = flow.wakeUp.wait(timeout: .now() + delay)
            }
        }
    }

    private func wakeFirst(of level: Level) {
        if let first = level.pacer.first { flows[first]?.wakeUp.signal() }
    }

    private func wake(_ level: Level) {
        level.pacer.waitingFlows.forEach { flows[$0]?.wakeUp.signal() }
    }
}
