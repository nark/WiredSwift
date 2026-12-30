//
//  Socket.swift
//  Socket.swift
//
//  Created by Orkhan Alikhanov on 7/3/17.
//  Copyright © 2017 BiAtoms. All rights reserved.
//

import Foundation
#if canImport(Android)
import Android
#endif

public typealias Byte = UInt8

open class Socket {
    /// The longest queue of connections not accepted yet that the system allows.
    public static let maxPendingConnections: Int32 = OS.maxPendingConnections

    public let fileDescriptor: FileDescriptor
    open var tls: TLS?
    private let stateLock = NSLock()
    private var isShutDown = false
    
    required public init(with fileDescriptor: FileDescriptor) {
        self.fileDescriptor = fileDescriptor
    }
    
    required public init(_ family: Family, type: Type = .stream, protocol: Protocol = .tcp) throws {
        self.fileDescriptor = try OS.open(family.rawValue, type.rawValue, `protocol`.rawValue)
    }
    
    open func close() {
        //Dont close after an error. see http://man7.org/linux/man-pages/man2/close.2.html#NOTES
        //TODO: Handle error on close
        tls?.close()
        OS.close(fileDescriptor)
    }

    /// Ends the connection in both directions without releasing the socket, which must still be
    /// closed. Threads that wait for it or read from it return.
    open func shutdown() {
        stateLock.lock()
        isShutDown = true
        stateLock.unlock()
        OS.shutdown(fileDescriptor)
    }

    #if os(Windows)
    /// Wakes up the threads that wait for the socket, as `shutdown()` does, but says nothing to the peer: once a
    /// connection was shut down, Windows sends all that waits to leave, whatever `close()` is told.
    open func abandon() {
        stateLock.lock()
        isShutDown = true
        stateLock.unlock()
    }

    open var isAbandoned: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isShutDown
    }
    #endif
    
    open func read() throws -> Byte {
        var byte: Byte = 0
        _ = try read(&byte, size: 1)
        return byte
    }
    
    open func read(_ buffer: UnsafeMutableRawPointer, size: Int) throws -> Int {
        if let tls = tls {
            return try tls.read(buffer, size: size)
        }
        return try OS.receive(fileDescriptor, buffer, size)
    }
    
    /// Writes all `length` of the `buffer` into the socket by calling
    /// write(_:size:) in a loop.
    ///
    /// - Parameters:
    ///   - buffer: Raw pointer to the buffer.
    ///   - length: Length of the buffer to be written.
    /// - Throws: `Socket.Error` holding `errno`
    open func write(_ buffer: UnsafeRawPointer, length: Int) throws {
        var totalWritten = 0
        while totalWritten < length {
            let written = try write(buffer + totalWritten, size: length - totalWritten)
            totalWritten += written
        }
    }
    
    /// Writes bytes to socket
    ///
    /// - Parameters:
    ///   - buffer: Raw pointer to the buffer.
    ///   - size: Maximum number of bytes to write.
    /// - Returns: Number of written bytes.
    /// - Throws: `Socket.Error` holding `errno`
    open func write(_ buffer: UnsafeRawPointer, size: Int) throws -> Int {
        if let ssl = tls {
            return try ssl.write(buffer, size: size)
        }
        
        return try OS.send(fileDescriptor, buffer, size)
    }
    
    #if !os(Windows)
    /// Writes what the system has room for, without waiting: `write` waits until all of it is taken, for as
    /// long as the other side does not read.
    /// - Returns: Number of written bytes, 0 when there is no room.
    open func writeWithoutWaiting(_ buffer: UnsafeRawPointer, size: Int) throws -> Int {
        do {
            return try OS.send(fileDescriptor, buffer, size, waits: false)
        } catch let error as Socket.Error where [EAGAIN, EWOULDBLOCK, EINTR, ENOBUFS].contains(error.errno) {
            return 0
        }
    }
    #endif

    open func set<T>(option: Option<T>, _ value: T) throws {
        try OS.set(fileDescriptor, option: option.rawValue, value)
    }

    /// Sends small messages at once instead of waiting for a fuller packet (TCP_NODELAY).
    open func set(noDelay: Bool) throws {
        try OS.setNoDelay(fileDescriptor, noDelay)
    }

    /// Asks the system to probe a silent peer, and to end the connection when it does not answer.
    /// Applied as far as the system can.
    open func enableKeepAlive(idleSeconds: Int32, intervalSeconds: Int32, count: Int32) {
        OS.setKeepAlive(fileDescriptor, idle: idleSeconds, interval: intervalSeconds, count: count)
    }

    /// Makes a write to a connection the peer just closed fail instead of ending the process.
    open func ignorePipeSignal() {
        OS.ignorePipeSignal(fileDescriptor)
    }
    
    open func bind(port: Port, address: String? = nil) throws {
        try bind(address: SocketAddress(port: port, address: address))
    }
    
    open func bind(address: SocketAddress) throws {
        try OS.bind(fileDescriptor, address)
    }
    
    open func connect(port: Port, address: String? = nil) throws {
        try connect(address: SocketAddress(port: port, address: address))
    }
    
    open func connect(address: SocketAddress) throws {
        try OS.connect(fileDescriptor, address)
    }
    
    open func listen(backlog: Int32 = Socket.maxPendingConnections) throws {
        try OS.listen(fileDescriptor, backlog)
    }
    
    open func accept() throws -> Self {
        let client = try OS.accept(fileDescriptor)
        return type(of: self).init(with: client)
    }
    
    public struct WaitOption: OptionSet {
        public let rawValue: Int32
        public init(rawValue: Int32) { self.rawValue = rawValue }
        
        public static let read = WaitOption(rawValue: OS.readEvent)
        public static let write = WaitOption(rawValue: OS.writeEvent)
    }
    		
    
    /// Connects, giving up after `timeout` seconds instead of the minute or more the system waits
    /// for a host that does not answer.
    open func connect(address: SocketAddress, timeout: TimeInterval) throws {
        try OS.connect(fileDescriptor, address, timeout: timeout)
    }

    /// Wating for socket to become ready to perform I/O.
    ///
    /// - Parameters:
    ///   - option: `option` to wait for. The option can be masked.
    ///   - timeout: Number of seconds to wait at most.
    ///   - retryOnInterrupt: If enabled, will retry polling when EINTR error happens.
    /// - Returns: Boolean indicating availability of `option`, false means timeout.
    /// - Throws: Socket.Error holding `errno`
    open func wait(for option: WaitOption, timeout: TimeInterval, retryOnInterrupt: Bool = true) throws -> Bool {
        return try OS.wait(fileDescriptor, for: option.rawValue, timeout: timeout, retryOnInterrupt: retryOnInterrupt) {
            stateLock.lock()
            defer { stateLock.unlock() }
            return isShutDown
        }
    }
    
    
    /// Resolves domain into connectable addresses.
    ///
    /// - Parameters:
    ///   - host: The hostname to dns lookup.
    ///   - port: The port for SocketAddress.
    /// - Returns: An array of connectable addresses
    /// - Throws: Domain name not resolved
    open func addresses(for host: String, port: Port) throws -> [SocketAddress] {
        //TODO: set correct values of current socket
        let result = try OS.addresses(for: host, port: port, family: Family.inet.rawValue,
                                      type: Type.stream.rawValue, protocol: Protocol.tcp.rawValue)
        assert(!result.isEmpty)
        return result
    }

    /// The numeric address of the other end, `nil` when there is none.
    open func peerIPAddress() -> String? {
        return OS.peerIPAddress(fileDescriptor)
    }

    /// The numeric address of this end.
    open func localIPAddress() -> String? {
        return OS.localIPAddress(fileDescriptor)
    }
    
    
    open func startTls(_ config: TLS.Configuration) throws {
        tls = try TLS(self.fileDescriptor, config)
        try tls?.handshake()
    }

    /// Returns the local port number to which the socket is bound.
    ///
    /// - Returns: Local port to which the socket is bound.
    open func port() throws -> Port {
        return try OS.port(fileDescriptor)
    }
}

extension Socket {
    open class func tcpListening(port: Port, address: String? = nil, maxPendingConnection: Int32 = Socket.maxPendingConnections) throws -> Self {
        
        let socket = try self.init(.inet)
        try OS.reserveListeningPort(socket.fileDescriptor)
        try socket.bind(port: port, address: address)
        try socket.listen(backlog: maxPendingConnection)
        
        return socket
    }
}


extension Socket {
    open func write(_ bytes: [Byte]) throws {
        try self.write(bytes, length: bytes.count)
    }
}
