//
//  TransactionStore.swift
//  WiredSwift
//
//  Created by Rafaël Warnault on 05/01/2026.
//

import Foundation

/// Routes replies to the stream of their transaction. Thread-safe, and synchronous so that
/// replies keep their order.
final class TransactionManager: @unchecked Sendable {

    typealias Continuation = AsyncThrowingStream<P7Message, Error>.Continuation

    private let lock = NSLock()
    private var streams: [UInt32: Continuation] = [:]

    func register(transaction: UInt32, continuation: Continuation) {
        lock.lock()
        defer { lock.unlock() }
        streams[transaction] = continuation
    }

    func yield(transaction: UInt32, message: P7Message) {
        stream(for: transaction)?.yield(message)
    }

    func finish(transaction: UInt32) {
        removeStream(for: transaction)?.finish()
    }

    func fail(transaction: UInt32, error: Error) {
        removeStream(for: transaction)?.finish(throwing: error)
    }

    func failAll(error: Error) {
        lock.lock()
        let pending = Array(streams.values)
        streams = [:]
        lock.unlock()
        pending.forEach { $0.finish(throwing: error) }
    }

    /// Forgets a stream that nobody reads any more.
    func forget(transaction: UInt32) {
        _ = removeStream(for: transaction)
    }

    private func stream(for transaction: UInt32) -> Continuation? {
        lock.lock()
        defer { lock.unlock() }
        return streams[transaction]
    }

    private func removeStream(for transaction: UInt32) -> Continuation? {
        lock.lock()
        defer { lock.unlock() }
        return streams.removeValue(forKey: transaction)
    }
}
