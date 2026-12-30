//
//  OS+POSIX.swift
//  SocketSwift
//

#if !os(Windows)
import Foundation //Darwin or Glibc
#if canImport(Android)
import Android
#endif

public typealias FileDescriptor = Int32
public typealias Port = in_port_t
public typealias SocketAddress = sockaddr
public typealias TimeValue = timeval

/// The system calls behind `Socket`. `OS+Windows.swift` has the same functions for Windows.
///
/// `Socket` defines instance methods having the same name as global functions (close, write...),
/// which hides those: here they can be called.
internal enum OS {
    static let readEvent = Int32(POLLIN)
    static let writeEvent = Int32(POLLOUT)
    static let maxPendingConnections = SOMAXCONN

    static func open(_ family: Int32, _ type: Int32, _ protocol: Int32) throws -> FileDescriptor {
        try ing { socket(family, type, `protocol`) }
    }

    static func close(_ fd: FileDescriptor) {
        #if os(Linux)
        _ = Glibc.close(fd)
        #elseif os(Android)
        _ = Android.close(fd)
        #else
        _ = Darwin.close(fd)
        #endif
    }

    static func shutdown(_ fd: FileDescriptor) {
        #if os(Linux)
        _ = Glibc.shutdown(fd, Int32(SHUT_RDWR))
        #elseif os(Android)
        _ = Android.shutdown(fd, Int32(SHUT_RDWR))
        #else
        _ = Darwin.shutdown(fd, SHUT_RDWR)
        #endif
    }

    static func receive(_ fd: FileDescriptor, _ buffer: UnsafeMutableRawPointer, _ size: Int) throws -> Int {
        try ing { recv(fd, buffer, size, 0) }
    }

    static func send(_ fd: FileDescriptor, _ buffer: UnsafeRawPointer, _ size: Int, waits: Bool = true) throws -> Int {
        #if os(Linux) || os(Android)
        let flags: Int32 = waits ? 0 : Int32(MSG_DONTWAIT)
        #endif
        #if os(Linux)
        // Linux has no per-socket option against SIGPIPE: it is asked for on each write.
        let written = Glibc.send(fd, buffer, size, Int32(MSG_NOSIGNAL) | flags)
        #elseif os(Android)
        // Linux has no per-socket option against SIGPIPE: it is asked for on each write.
        let written = Android.send(fd, buffer, size, Int32(MSG_NOSIGNAL) | flags)
        #else
        // Apple's systems take no notice of MSG_DONTWAIT here: the socket itself must not wait, for this once.
        // Whoever reads at the same time does so when there is something to read, and does not wait either.
        let status = waits ? 0 : fcntl(fd, F_GETFL, 0)
        if !waits, status == -1 || fcntl(fd, F_SETFL, status | O_NONBLOCK) == -1 { throw Socket.Error(errno: errno) }
        let written = Darwin.write(fd, buffer, size)
        if !waits {
            let error = errno
            _ = fcntl(fd, F_SETFL, status)
            errno = error
        }
        #endif
        if written <= 0 { //see http://man7.org/linux/man-pages/man2/write.2.html#RETURN_VALUE
            throw Socket.Error(errno: errno)
        }
        return written
    }

    static func set<T>(_ fd: FileDescriptor, option: Int32, _ value: T) throws {
        // setsockopt expects at least Int32 structure, meaning 4 bytes at least.
        // When the `value` variable is Bool, MemoryLayout<Bool>.size returns 1 and
        // bytes in memory are garbage except one of them. (eg. [0, 241, 49, 19], first indicates false)
        // Passing a pointer to `value` variable and size of Int32 (which is 4) into setsockopt
        // would be equal to always passing true since although the byte sequance [0, 241, 49, 19] of `value`
        // variable is false as Bool, it is non-zero as an Int32.
        // We avoid it by explicitly checking whether T is Bool and passing Int32 0 or 1.

        let size = value is Bool ? MemoryLayout<Int32>.size : MemoryLayout<T>.size
        var state: Any = value is Bool ? (value as! Bool == true ? 1 : 0) : value

        try ing { setsockopt(fd, SOL_SOCKET, option, &state, socklen_t(size)) }
    }

    static func setNoDelay(_ fd: FileDescriptor, _ enabled: Bool) throws {
        var value: Int32 = enabled ? 1 : 0
        try ing { setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &value, socklen_t(MemoryLayout<Int32>.size)) }
    }

    static func setKeepAlive(_ fd: FileDescriptor, idle: Int32, interval: Int32, count: Int32) {
        func set(_ level: Int32, _ option: Int32, _ value: Int32) {
            var value = value
            _ = setsockopt(fd, level, option, &value, socklen_t(MemoryLayout<Int32>.size))
        }
        set(SOL_SOCKET, SO_KEEPALIVE, 1)
        #if os(Linux) || os(Android)
        set(Int32(IPPROTO_TCP), TCP_KEEPIDLE, idle)
        #else
        set(Int32(IPPROTO_TCP), TCP_KEEPALIVE, idle)
        #endif
        set(Int32(IPPROTO_TCP), TCP_KEEPINTVL, interval)
        set(Int32(IPPROTO_TCP), TCP_KEEPCNT, count)
    }

    /// Writing to a connection the peer just closed must fail, not terminate the process.
    static func ignorePipeSignal(_ fd: FileDescriptor) {
        #if !os(Linux) && !os(Android)
        var value: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &value, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    static func reserveListeningPort(_ fd: FileDescriptor) throws {
        try set(fd, option: SO_REUSEADDR, true)
    }

    static func bind(_ fd: FileDescriptor, _ address: SocketAddress) throws {
        var addr = address
        #if os(Linux)
        try ing { Glibc.bind(fd, &addr, socklen_t(MemoryLayout<SocketAddress>.size)) }
        #elseif os(Android)
        try ing { Android.bind(fd, &addr, socklen_t(MemoryLayout<SocketAddress>.size)) }
        #else
        try ing { Darwin.bind(fd, &addr, socklen_t(MemoryLayout<SocketAddress>.size)) }
        #endif
    }

    static func connect(_ fd: FileDescriptor, _ address: SocketAddress) throws {
        var addr = address
        #if os(Linux)
        try ing { Glibc.connect(fd, &addr, socklen_t(MemoryLayout<SocketAddress>.size)) }
        #elseif os(Android)
        try ing { Android.connect(fd, &addr, socklen_t(MemoryLayout<SocketAddress>.size)) }
        #else
        try ing { Darwin.connect(fd, &addr, socklen_t(MemoryLayout<SocketAddress>.size)) }
        #endif
    }

    static func connect(_ fd: FileDescriptor, _ address: SocketAddress, timeout: TimeInterval) throws {
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags != -1, fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1 else {
            throw Socket.Error(errno: errno)
        }
        defer { _ = fcntl(fd, F_SETFL, flags) }

        do {
            try connect(fd, address)
            return
        } catch let error as Socket.Error where error.errno == EINPROGRESS {}
        guard try wait(fd, for: writeEvent, timeout: timeout, retryOnInterrupt: true, isEnded: { false }) else {
            throw Socket.Error(errno: ETIMEDOUT)
        }

        var pending: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        try ing { getsockopt(fd, SOL_SOCKET, SO_ERROR, &pending, &length) }
        if pending != 0 { throw Socket.Error(errno: pending) }
    }

    static func listen(_ fd: FileDescriptor, _ backlog: Int32) throws {
        #if os(Linux)
        try ing { Glibc.listen(fd, backlog) }
        #elseif os(Android)
        try ing { Android.listen(fd, backlog) }
        #else
        try ing { Darwin.listen(fd, backlog) }
        #endif
    }

    static func accept(_ fd: FileDescriptor) throws -> FileDescriptor {
        var addrlen: socklen_t = 0, addr = sockaddr()
        #if os(Linux)
        return try ing { Glibc.accept(fd, &addr, &addrlen) }
        #elseif os(Android)
        return try ing { Android.accept(fd, &addr, &addrlen) }
        #else
        return try ing { Darwin.accept(fd, &addr, &addrlen) }
        #endif
    }

    /// `isEnded` is not asked: here `shutdown` wakes up whoever waits.
    static func wait(_ fd: FileDescriptor, for events: Int32, timeout: TimeInterval, retryOnInterrupt: Bool,
                     isEnded: () -> Bool) throws -> Bool {
        var descriptor = pollfd() //swift zeroes out memory of any struct. no need to memset 0
        descriptor.fd = fd
        descriptor.events = Int16(events)

        var rc: Int32 = 0
        repeat {
            rc = poll(&descriptor, 1, Int32(timeout * 1000))
        } while retryOnInterrupt && rc == -1 && errno == EINTR //retry on interrupt

        //-1 will throw error, 0 means timeout, otherwise success
        return try ing { rc } != 0
    }

    static func addresses(for host: String, port: Port, family: Int32, type: Int32, protocol: Int32) throws -> [SocketAddress] {
        var hints = addrinfo()

        hints.ai_family = family
        hints.ai_socktype = type
        hints.ai_protocol = `protocol`

        var addrs: UnsafeMutablePointer<addrinfo>?
        if getaddrinfo(host, String(port), &hints, &addrs) != 0 {
            // unable to resolve
            throw Socket.Error(errno: 11) //TODO: fix this thing
        }
        defer { freeaddrinfo(addrs) }

        var result: [SocketAddress] = []
        for addr in sequence(first: addrs!, next: { $0.pointee.ai_next }) {
            result.append(addr.pointee.ai_addr.pointee)
        }
        return result
    }

    static func port(_ fd: FileDescriptor) throws -> Port {
        var address = sockaddr_in()
        var len = socklen_t(MemoryLayout.size(ofValue: address))
        try withUnsafeMutablePointer(to: &address) {
            _ = try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                try ing { getsockname(fd, pointer, &len) }
            }
        }
        return Port(address.sin_port.bigEndian)
    }

    static func peerIPAddress(_ fd: FileDescriptor) -> String? { ipAddress { getpeername(fd, $0, $1) } }
    static func localIPAddress(_ fd: FileDescriptor) -> String? { ipAddress { getsockname(fd, $0, $1) } }

    private static func ipAddress(_ name: (UnsafeMutablePointer<sockaddr>, UnsafeMutablePointer<socklen_t>) -> Int32) -> String? {
        var addr = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let result = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { name($0, &len) }
        }
        guard result == 0 else { return nil }

        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let text = withUnsafePointer(to: addr) { pointer -> UnsafePointer<CChar>? in
            switch pointer.pointee.ss_family {
            case sa_family_t(AF_INET):
                var number = pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                return inet_ntop(AF_INET, &number, &buffer, socklen_t(buffer.count))
            case sa_family_t(AF_INET6):
                var number = pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                return inet_ntop(AF_INET6, &number, &buffer, socklen_t(buffer.count))
            default:
                return nil
            }
        }
        return text == nil ? nil : String(cString: buffer)
    }
}

extension SocketAddress {
    public init(port: Port, address: String? = nil) {
        var addr = sockaddr_in() //no need to memset 0. Swift does it
        #if !os(Linux) && !os(Android)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.stride)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        
        if let address = address {
            let r = inet_pton(AF_INET, address, &addr.sin_addr)
            assert(r == 1, "\(address) is not converted.")
        }
        
        self = withUnsafePointer(to: &addr) {
            UnsafePointer<SocketAddress>(OpaquePointer($0)).pointee
        }
    }
}

extension TimeValue {
    public init(seconds: Int, milliseconds: Int = 0, microseconds: Int = 0) {
        #if !os(Linux) && !os(Android)
            let microseconds = Int32(microseconds)
            let milliseconds = Int32(milliseconds)
        #endif
        self.init(tv_sec: seconds, tv_usec: microseconds + milliseconds * 1000)
    }
}
#endif
