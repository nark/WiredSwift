//
//  Option.swift
//  SocketSwift
//
//  Created by Orkhan Alikhanov on 7/7/17.
//  Copyright © 2017 BiAtoms. All rights reserved.
//

import Foundation //Darwin or Glibc
#if canImport(Android)
import Android
#endif
#if os(Windows)
import CWiredWindows
#endif

extension Socket {
    public class BaseOption: RawRepresentable {
        public let rawValue: Int32
        public required init(rawValue: Int32) {
            self.rawValue = rawValue
        }
    }
    
    public class Option<T>: BaseOption {}
}

extension Socket.BaseOption {
    private typealias Option = Socket.Option
    #if os(Windows)
    // What has no equivalent on Windows is absent rather than ignored. `SO_REUSEADDR` exists there
    // with another meaning, see `OS.reserveListeningPort`.
    public static let exclusiveAddress = Option<Bool>(rawValue: Int32(WIRED_WIN_SO_EXCLUSIVEADDRUSE))
    public static let keepAlive = Option<Bool>(rawValue: Int32(WIRED_WIN_SO_KEEPALIVE))
    public static let debug = Option<Bool>(rawValue: Int32(WIRED_WIN_SO_DEBUG))
    public static let dontRoute = Option<Bool>(rawValue: Int32(WIRED_WIN_SO_DONTROUTE))
    public static let broadcast = Option<Bool>(rawValue: Int32(WIRED_WIN_SO_BROADCAST))
    public static let sendBufferSize = Option<Int32>(rawValue: Int32(WIRED_WIN_SO_SNDBUF))
    public static let receiveBufferSize = Option<Int32>(rawValue: Int32(WIRED_WIN_SO_RCVBUF))
    public static let sendTimeout = Option<TimeValue>(rawValue: Int32(WIRED_WIN_SO_SNDTIMEO))
    public static let receiveTimeout = Option<TimeValue>(rawValue: Int32(WIRED_WIN_SO_RCVTIMEO))
    #else
    public static let reuseAddress = Option<Bool>(rawValue: SO_REUSEADDR)
    public static let reusePort = Option<Bool>(rawValue: SO_REUSEPORT)
    public static let keepAlive = Option<Bool>(rawValue: SO_KEEPALIVE)
    public static let debug = Option<Bool>(rawValue: SO_DEBUG)
    public static let dontRoute = Option<Bool>(rawValue: SO_DONTROUTE)
    public static let broadcast = Option<Bool>(rawValue: SO_BROADCAST)
    public static let sendBufferSize = Option<Int32>(rawValue: SO_SNDBUF)
    public static let receiveBufferSize = Option<Int32>(rawValue: SO_RCVBUF)
    public static let sendLowWaterMark = Option<Int32>(rawValue: SO_SNDLOWAT)
    public static let receiveLowWaterMark = Option<Int32>(rawValue: SO_RCVLOWAT)
    #if os(Android) && arch(arm)
    // Expressions in the headers of 32-bit Android, which Swift does not import: their values there.
    public static let sendTimeout = Option<TimeValue>(rawValue: 21)
    public static let receiveTimeout = Option<TimeValue>(rawValue: 20)
    #else
    public static let sendTimeout = Option<TimeValue>(rawValue: SO_SNDTIMEO)
    public static let receiveTimeout = Option<TimeValue>(rawValue: SO_RCVTIMEO)
    #endif
    #endif

    #if !os(Linux) && !os(Windows) && !os(Android)
    public static let noSignalPipe = Option<Bool>(rawValue: SO_NOSIGPIPE)
    #endif
    
}
