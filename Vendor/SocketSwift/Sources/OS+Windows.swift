//
//  OS+Windows.swift
//  SocketSwift
//

#if os(Windows)
import CWiredWindows
import Foundation

/// A Winsock `SOCKET`, which is as wide as a pointer.
public typealias FileDescriptor = Int
public typealias Port = UInt16
public typealias SocketAddress = wired_win_address

/// A duration, with the precision of a millisecond.
public struct TimeValue {
    let milliseconds: Int32

    /// A duration that is not zero stays so: Windows takes zero for "no limit".
    public init(seconds: Int, milliseconds: Int = 0, microseconds: Int = 0) {
        let total = seconds * 1000 + milliseconds + (microseconds + 999) / 1000
        self.milliseconds = Int32(clamping: total)
    }
}

/// The system calls behind `Socket`, by way of `CWiredWindows`, which gives errors as `errno` values.
/// `OS+POSIX.swift` has the same functions for the other platforms.
internal enum OS {
    static let readEvent: Int32 = 1
    static let writeEvent: Int32 = 4
    static let maxPendingConnections = Int32(WIRED_WIN_SOMAXCONN)

    /// How long a thread waits before it looks whether another one ended the connection: on Windows
    /// it is not woken up for that.
    private static let slice: TimeInterval = 0.25

    static func open(_ family: Int32, _ type: Int32, _ protocol: Int32) throws -> FileDescriptor {
        try ing { wired_win_socket_open(family, type, `protocol`) }
    }

    static func close(_ fd: FileDescriptor) {
        _ = wired_win_socket_close(fd)
    }

    static func shutdown(_ fd: FileDescriptor) {
        _ = wired_win_socket_shutdown(fd)
    }

    static func receive(_ fd: FileDescriptor, _ buffer: UnsafeMutableRawPointer, _ size: Int) throws -> Int {
        try ing { wired_win_socket_receive(fd, buffer, size) }
    }

    static func send(_ fd: FileDescriptor, _ buffer: UnsafeRawPointer, _ size: Int) throws -> Int {
        let written = try ing { wired_win_socket_send(fd, buffer, size) }
        guard written > 0 else { throw Socket.Error(errno: EPIPE) }
        return written
    }

    static func set<T>(_ fd: FileDescriptor, option: Int32, _ value: T) throws {
        let setting: Int32
        switch value {
        case let value as Bool: setting = value ? 1 : 0
        case let value as Int32: setting = value
        case let value as TimeValue: setting = value.milliseconds
        default: throw Socket.Error(errno: EINVAL)
        }
        try ing { wired_win_socket_set_option(fd, option, setting) }
    }

    static func setNoDelay(_ fd: FileDescriptor, _ enabled: Bool) throws {
        try ing { wired_win_socket_set_no_delay(fd, enabled ? 1 : 0) }
    }

    static func setKeepAlive(_ fd: FileDescriptor, idle: Int32, interval: Int32, count: Int32) {
        _ = wired_win_socket_set_keepalive(fd, idle, interval, count)
    }

    /// Windows has no such signal.
    static func ignorePipeSignal(_ fd: FileDescriptor) {}

    /// On Windows a port just closed can be taken again at once, and `SO_REUSEADDR` would let any
    /// other program listen on the port of this one: the opposite is asked for.
    static func reserveListeningPort(_ fd: FileDescriptor) throws {
        try set(fd, option: Int32(WIRED_WIN_SO_EXCLUSIVEADDRUSE), true)
    }

    static func bind(_ fd: FileDescriptor, _ address: SocketAddress) throws {
        var addr = address
        try ing { wired_win_socket_bind(fd, &addr) }
    }

    static func connect(_ fd: FileDescriptor, _ address: SocketAddress) throws {
        var addr = address
        try ing { wired_win_socket_connect(fd, &addr) }
    }

    static func connect(_ fd: FileDescriptor, _ address: SocketAddress, timeout: TimeInterval) throws {
        var addr = address
        try ing { wired_win_socket_connect_timeout(fd, &addr, Int32(timeout * 1000)) }
    }

    static func listen(_ fd: FileDescriptor, _ backlog: Int32) throws {
        try ing { wired_win_socket_listen(fd, backlog) }
    }

    static func accept(_ fd: FileDescriptor) throws -> FileDescriptor {
        try ing { wired_win_socket_accept(fd) }
    }

    static func wait(_ fd: FileDescriptor, for events: Int32, timeout: TimeInterval, retryOnInterrupt: Bool,
                     isEnded: () -> Bool) throws -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while true {
            // Ready in the sense that reading will not block: it tells that the connection is over.
            if isEnded() { return true }
            let left = timeout < 0 ? slice : end.timeIntervalSinceNow
            let milliseconds = Int32(max(0, min(left, slice)) * 1000)
            let ready = try ing { wired_win_socket_wait(fd, events & readEvent, events & writeEvent, milliseconds) }
            if ready != 0 { return true }
            if timeout >= 0, left <= slice { return isEnded() }
        }
    }

    /// `CWiredWindows` only looks for addresses of the one kind Wired uses, TCP over IPv4.
    static func addresses(for host: String, port: Port, family: Int32, type: Int32, protocol: Int32) throws -> [SocketAddress] {
        var found = [SocketAddress](repeating: SocketAddress(), count: 64)
        let count = try host.withCString(encodedAs: UTF16.self) { name in
            try ing { wired_win_resolve(name, port, &found, Int32(found.count)) }
        }
        return Array(found.prefix(Int(count)))
    }

    static func port(_ fd: FileDescriptor) throws -> Port {
        Port(try ing { wired_win_socket_port(fd) })
    }

    static func peerIPAddress(_ fd: FileDescriptor) -> String? {
        ipAddress { wired_win_socket_peer_ip(fd, $0, $1) }
    }

    static func localIPAddress(_ fd: FileDescriptor) -> String? {
        ipAddress { wired_win_socket_local_ip(fd, $0, $1) }
    }

    private static func ipAddress(_ name: (UnsafeMutablePointer<CChar>, Int) -> Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 64)
        let size = buffer.count
        let result = buffer.withUnsafeMutableBufferPointer { name($0.baseAddress!, size) }
        return result < 0 ? nil : String(cString: buffer)
    }
}

extension SocketAddress {
    /// An address that cannot be understood gives an empty one, which no socket accepts.
    public init(port: Port, address: String? = nil) {
        self.init()
        let result = address.map { wired_win_address_ipv4(&self, $0, port) } ?? wired_win_address_ipv4(&self, nil, port)
        assert(result == 0, "\(address ?? "") is not converted.")
    }
}
#endif
