import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Keeps the server's footprint low under glibc.
///
/// glibc gives every thread its own pool and keeps what was freed there, so a server whose
/// live data fits in a few megabytes grows by tens of megabytes under load and never shrinks.
/// Fewer pools, and handing free pages back from time to time, keep it close to what it uses.
/// Other platforms return memory by themselves: nothing is done there.
enum MemoryRelief {
    /// Seconds between two releases of free memory.
    static let interval: TimeInterval = 120
    /// glibc's `M_ARENA_MAX`.
    private static let arenaMaxOption: Int32 = -8
    private static var timer: DispatchSourceTimer?
    private static let lock = NSLock()

    static func start() {
        #if canImport(Glibc)
        lock.lock(); defer { lock.unlock() }
        guard timer == nil else { return }
        // An explicit MALLOC_ARENA_MAX set by the administrator wins.
        if ProcessInfo.processInfo.environment["MALLOC_ARENA_MAX"] == nil {
            typealias Mallopt = @convention(c) (Int32, Int32) -> Int32
            if let symbol = dlsym(nil, "mallopt") {
                let pools = Int32(max(2, min(4, ProcessInfo.processInfo.activeProcessorCount)))
                _ = unsafeBitCast(symbol, to: Mallopt.self)(arenaMaxOption, pools)
            }
        }
        let source = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(10))
        source.setEventHandler { release() }
        source.resume()
        timer = source
        #endif
    }

    static func stop() {
        lock.lock(); defer { lock.unlock() }
        timer?.cancel(); timer = nil
    }

    /// Hands free memory back to the system. Returns whether anything was released.
    @discardableResult
    static func release() -> Bool {
        #if canImport(Glibc)
        // Looked up by name: the C library may not have it (musl).
        typealias Trim = @convention(c) (Int) -> Int32
        guard let symbol = dlsym(nil, "malloc_trim") else { return false }
        return unsafeBitCast(symbol, to: Trim.self)(0) == 1
        #else
        return false
        #endif
    }
}
