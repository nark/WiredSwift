//
//  Family.swift
//  SocketSwift
//
//  Created by Orkhan Alikhanov on 7/7/17.
//  Copyright © 2017 BiAtoms. All rights reserved.
//

import Foundation //silently Glibc
#if canImport(Android)
import Android
#endif
#if os(Windows)
import CWiredWindows

private let AF_INET = Int32(WIRED_WIN_AF_INET)
private let AF_INET6 = Int32(WIRED_WIN_AF_INET6)
private let AF_UNIX = Int32(WIRED_WIN_AF_UNIX)
#endif

extension Socket {
    public struct Family: RawRepresentable {
        public let rawValue: Int32
        public init(rawValue: Int32) { self.rawValue = rawValue }
        
        public static let inet = Family(rawValue: AF_INET)
        public static let inet6 = Family(rawValue: AF_INET6)
        public static let unix = Family(rawValue: AF_UNIX)
    }
}
