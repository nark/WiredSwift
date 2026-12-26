//
//  Protocol.swift
//  Socket.swift
//
//  Created by Orkhan Alikhanov on 7/10/17.
//  Copyright © 2017 BiAtoms. All rights reserved.
//


import Foundation //Darwin or Glibc
#if canImport(Android)
import Android
#endif
#if os(Windows)
import CWiredWindows

private let IPPROTO_TCP = Int32(WIRED_WIN_IPPROTO_TCP)
private let IPPROTO_UDP = Int32(WIRED_WIN_IPPROTO_UDP)
#endif

extension Socket {
    public struct `Protocol`: RawRepresentable {
        public let rawValue: Int32
        public init(rawValue: Int32) { self.rawValue = rawValue }
        
        public static let tcp = Protocol(rawValue: Int32(IPPROTO_TCP))
        public static let udp = Protocol(rawValue: Int32(IPPROTO_UDP))
    }
}
