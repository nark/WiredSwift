//
//  Socket.swift
//  Wired 3
//
//  Created by Rafael Warnault on 18/07/2019.
//  Copyright © 2019 Read-Write. All rights reserved.
//
// swiftlint:disable file_length type_body_length
// TODO: Split P7Socket I/O and handshake logic into separate types

import Foundation
import SocketSwift
#if os(Windows)
import CWiredWindows
#elseif os(Android)
import Android
#endif
import CryptoSwift
import Crypto
#if canImport(Compression)
import DataCompression
#endif

var sha2_256DigestLength  = 32
var sha2_384DigestLength  = 48
var sha3_256DigestLength  = 32
var sha3_384DigestLength  = 48
var hmac_256DigestLength  = 32
var hmac_384DigestLength  = 48

/// Supplies per-user credentials to a server-side `P7Socket` during key exchange.
public protocol SocketPasswordDelegate: AnyObject {
    /// Returns the stored (pre-hashed) password for the given username.
    ///
    /// - Parameter username: The username received from the client.
    /// - Returns: The stored password string, or `nil` if the user does not exist.
    func passwordForUsername(username: String) -> String?
    /// Returns the per-user stored salt (hex string) used to derive the base hash in key exchange.
    /// Return nil if the account has not yet been assigned a stored salt.
    func passwordSaltForUsername(username: String) -> String?
    /// Returns whether the account was migrated from Wired 2.5 and still holds a SHA1 password hash.
    /// The server uses this to signal the client that it must re-hash with SHA1 for this session
    /// and that a password upgrade is required.
    func isLegacyUser(username: String) -> Bool
}

/// Provides the server's persistent identity key for TOFU (Trust On First Use).
/// Set on the server-side P7Socket so that `acceptKeyExchange` can sign the
/// ephemeral ECDH public key with the identity key.
public protocol ServerIdentityProvider: AnyObject {
    /// Raw P256 public key (64 bytes).
    var identityPublicKey: Data { get }
    /// Whether clients must hard-fail on key mismatch (true) or may auto-update (false).
    var strictIdentity: Bool { get }
    /// Sign the given data with the persistent identity private key.
    func signWithIdentity(data: Data) -> Data?
    /// Raw ML-DSA-65 public key of the post-quantum identity, if the server has one.
    var postQuantumIdentityPublicKey: Data? { get }
    /// Sign the given data with the post-quantum identity key.
    func signWithPostQuantumIdentity(data: Data) -> Data?
}

public extension ServerIdentityProvider {
    var postQuantumIdentityPublicKey: Data? { nil }
    func signWithPostQuantumIdentity(data: Data) -> Data? { nil }
}

/// Full-duplex P7 socket providing TLS-style handshake, ECDH key exchange,
/// optional compression, and binary/XML message serialisation.
///
/// **Typical client usage:**
/// 1. Create with `init(hostname:port:spec:)` and configure `cipherType`, `checksum`, etc.
/// 2. Call `connect(withHandshake:)` to establish the TCP connection and run the P7 handshake.
/// 3. Use `write(_:)` / `readMessage()` to exchange `P7Message` objects.
/// 4. Call `disconnect()` when done.
///
/// **Typical server usage:**
/// 1. Accept an incoming TCP connection and create with `init(socket:spec:)`.
/// 2. Set `passwordProvider` (and optionally `identityProvider`).
/// 3. Call `accept(compression:cipher:checksum:)` to run the handshake.
/// 4. Use `write(_:)` / `readMessage()` to exchange messages.
public class P7Socket: NSObject {
    enum P7SocketError: Error {
        case interactiveSocketFailed
        case socketError(Error)
        case addressResolutionFailed(host: String, port: Int)
        case handshakeFailed(_ message: String? = nil, underlying: Error? = nil)
        case keyExchangeFailed(_ message: String? = nil)
        case remoteCompatibilityFailed(_ message: String? = nil)
        case localCompatibilityFailed(_ message: String? = nil)

        case writeFailed(_ message: String? = nil)
        case readFailed(_ message: String? = nil)

        case inflateError
        case deflateError
    }

    /// Maximum allowed P7 message size (64 MB) to prevent OOM from malicious length fields
    private static let maxMessageSize: UInt32 = 64 * 1024 * 1024
    /// Of `readOOB`, unless told otherwise.
    public static let largestBlock: UInt32 = 64 * 1024 * 1024

    /// Largest message accepted from the peer, as read and once decompressed.
    ///
    /// A server lowers it until the peer has logged in, so that an unauthenticated peer
    /// cannot make it allocate much. Never above 64 MB.
    public var incomingMessageLimit: UInt32 {
        get { incomingLimit }
        set { incomingLimit = min(newValue, Self.maxMessageSize) }
    }
    private var incomingLimit: UInt32 = P7Socket.maxMessageSize

    /// Maximum time (seconds) allowed for the entire accept/handshake path per read.
    /// Prevents thread-pool exhaustion from clients that connect but never complete auth.
    private static let handshakeTimeout: TimeInterval = 30.0

    /// Longest time a write may wait without the peer accepting a single byte.
    static let writeStallTimeout: TimeInterval = 30
    /// Longest time a client waits for a server that answers but reads nothing, and a server for a peer it is
    /// patient with. A server that connects to another one waits less.
    public var longestStall: TimeInterval = 3600
    /// Set on the side that opened the connection.
    private var opensConnection = false
    /// Set while a client sends a block, and for good when the block could not be sent whole.
    private var isInsideBlock = false

    /// Wire serialisation format used for P7 messages.
    public enum Serialization: Int {
        /// Human-readable XML framing (debug / legacy).
        case XML            = 0
        /// Compact binary TLV framing used in production.
        case BINARY         = 1
    }

    /// Compression algorithm negotiated during the P7 handshake.
    ///
    /// Represented as an `OptionSet` so that multiple algorithms can be
    /// advertised in a capability bitmask; only a single value is active
    /// after negotiation completes.
    public struct Compression: OptionSet, CustomStringConvertible {
        /// Raw bitmask value as transmitted on the wire.
        public let rawValue: UInt32

        /// Creates a `Compression` from a raw wire value.
        public init(rawValue: UInt32 ) {
            self.rawValue = rawValue
        }

        /// No compression.
        public static let NONE                              = Compression(rawValue: 1 << 0)
        public static let DEFLATE                           = Compression(rawValue: 1 << 1)
        public static let LZFSE                             = Compression(rawValue: 1 << 2)
        public static let LZ4                               = Compression(rawValue: 1 << 3)
        public static let ALL: Compression                   = [.NONE, .DEFLATE, .LZFSE, .LZ4]
        public static let COMPRESSION_ONLY: Compression      = [.DEFLATE, .LZFSE, .LZ4]

        public var description: String {
            switch self {
            case .NONE:
                return "None"
            case .DEFLATE:
                return "DEFLATE"
            case .LZFSE:
                return "LZFSE"
            case .LZ4:
                return "LZ4"
            case .COMPRESSION_ONLY:
                return "COMPRESSION_ONLY"
            case .ALL:
                return "ALL"
            default:
                return "None"
            }
        }
    }

    /// Message-authentication algorithm negotiated during the P7 handshake.
    ///
    /// Like `Compression`, represented as an `OptionSet` for capability
    /// advertising; only one value is active after negotiation.
    public struct Checksum: OptionSet, CustomStringConvertible, Collection {
        /// Raw bitmask value as transmitted on the wire.
        public let rawValue: UInt32

        /// Creates a `Checksum` from a raw wire value.
        public init(rawValue: UInt32 ) {
            self.rawValue = rawValue
        }

        /// No message authentication.
        public static let NONE      = Checksum(rawValue: 1 << 0)
        public static let SHA2_256  = Checksum(rawValue: 1 << 1)
        public static let SHA2_384  = Checksum(rawValue: 1 << 2)
        public static let SHA3_256  = Checksum(rawValue: 1 << 3)
        public static let SHA3_384  = Checksum(rawValue: 1 << 4)
        public static let HMAC_256  = Checksum(rawValue: 1 << 5)
        public static let HMAC_384  = Checksum(rawValue: 1 << 6)

        public static let ALL: Checksum = [
            .NONE,
            .SHA2_256,
            .SHA2_384,
            .SHA3_256,
            .SHA3_384,
            .HMAC_256,
            .HMAC_384
        ]
        public static let SECURE_ONLY: Checksum = [
            .SHA2_256,
            .SHA2_384,
            .SHA3_256,
            .SHA3_384,
            .HMAC_256,
            .HMAC_384
        ]

        public var description: String {
            switch self {
            case .NONE:
                return "None"
            case .SHA2_256:
                return "SHA2_256"
            case .SHA2_384:
                return "SHA2_384"
            case .SHA3_256:
                return "SHA3_256"
            case .SHA3_384:
                return "SHA3_384"
            case .HMAC_256:
                return "HMAC_256"
            case .HMAC_384:
                return "HMAC_384"
            case .SECURE_ONLY:
                return "SECURE_ONLY"
            case .ALL:
                return "ALL"
            default:
                return "None"
            }
        }
    }

    /// Cipher suite negotiated during the P7 ECDH key exchange.
    ///
    /// Represented as an `OptionSet` for capability advertising; the server
    /// selects one cipher from the intersection with the client's offer.
    /// AEAD suites (GCM, ChaCha20-Poly1305, XChaCha20-Poly1305) also provide
    /// message integrity, making a separate `Checksum` redundant.
    public struct CipherType: OptionSet, CustomStringConvertible, Collection {
        /// Raw bitmask value as transmitted on the wire.
        public let rawValue: UInt32

        /// Creates a `CipherType` from a raw wire value.
        public init(rawValue: UInt32 ) {
            self.rawValue = rawValue
        }

        /// No encryption.
        public static let NONE                      = CipherType(rawValue: 1 << 0)
        public static let ECDH_AES256_SHA256        = CipherType(rawValue: 1 << 1)
        public static let ECDH_AES128_GCM           = CipherType(rawValue: 1 << 2)
        public static let ECDH_AES256_GCM           = CipherType(rawValue: 1 << 3)
        public static let ECDH_CHACHA20_POLY1305    = CipherType(rawValue: 1 << 4)
        public static let ECDH_XCHACHA20_POLY1305   = CipherType(rawValue: 1 << 5)

        public static let ALL: CipherType = [
            .NONE,
            .ECDH_AES256_SHA256,
            .ECDH_AES128_GCM,
            .ECDH_AES256_GCM,
            .ECDH_CHACHA20_POLY1305,
            .ECDH_XCHACHA20_POLY1305
        ]
        public static let SECURE_ONLY: CipherType = [
            .ECDH_AES256_SHA256,
            .ECDH_AES128_GCM,
            .ECDH_AES256_GCM,
            .ECDH_CHACHA20_POLY1305,
            .ECDH_XCHACHA20_POLY1305
        ]

        public var description: String {
            switch self {
            case .NONE:
                return "None"
            case .ECDH_AES256_SHA256:
                return "ECDHE-ECDSA-AES256-SHA256"
            case .ECDH_AES128_GCM:
                return "ECDHE-ECDSA-AES128-GCM"
            case .ECDH_AES256_GCM:
                return "ECDHE-ECDSA-AES256-GCM"
            case .ECDH_CHACHA20_POLY1305:
                return "ECDHE-ECDSA-ChaCha20-Poly1305"
            case .ECDH_XCHACHA20_POLY1305:
                return "ECDHE-ECDSA-XChaCha20-Poly1305"
            case .ALL:
                return "ALL"
            case .SECURE_ONLY:
                return "SECURE_ONLY"
            default:
                return "None"
            }
        }
    }

    public var hostname: String!
    public var port: Int!
    public var spec: P7Spec!
    public var username: String = "guest"
    public var password: String!
    public var serialization: Serialization = .BINARY

    public var compression: Compression = .NONE
    public var cipherType: CipherType = .NONE
    public var checksum: Checksum = .NONE

    // if no consensus is found during the handshake
    // the server fallback to the following encryption settings
    public var compressionFallback: Compression = .DEFLATE
    public var cipherTypeFallback: CipherType = .ECDH_AES256_SHA256
    public var checksumFallback: Checksum = .SHA2_256

    public var sslCipher: Cipher!
    public var timeout: Int = 10
    public var errors: [WiredError] = []

    public var compressionEnabled: Bool = false
    public var compressionConfigured: Bool = false

    public var encryptionEnabled: Bool = false
    public var checksumEnabled: Bool = false

    public var localCompatibilityCheck: Bool = false
    public var remoteCompatibilityCheck: Bool = false

    public var remoteVersion: String!
    public var remoteName: String!
    public var remoteAddress: String?

    /// The Wired protocol version effectively negotiated for this session
    /// (`min(local, remote)`), set during `connectHandshake`/`acceptHandshake`.
    /// Senders use this to gate features added in newer minor versions.
    public var negotiatedProtocolVersion: ProtocolVersion?

    /// The P7 framing version effectively negotiated for this session
    /// (`min(local, remote)`).
    public var negotiatedBuiltinProtocolVersion: ProtocolVersion?

    /// The P7 framing version the peer announced, as it wrote it.
    public private(set) var remoteBuiltinProtocolVersion: String?

    /// First built-in protocol version in which each direction has its own keys, bound to
    /// what the two peers negotiated.
    public static let directionalKeysVersion = ProtocolVersion(major: 1, minor: 4)

    /// Refuse a peer too old for per-direction keys, instead of falling back to the historical
    /// scheme where both directions share key and nonces. Set before `connect()` or `accept()`.
    /// How long to wait for each answer of the server while connecting, in seconds.
    public var handshakeReplyTimeout: TimeInterval = 30

    /// How long to wait for the host to accept the connection, in seconds.
    public var connectTimeout: TimeInterval = 15

    public var requiresDirectionalKeys = false

    /// First built-in protocol version with the hybrid key exchange: the session keys depend
    /// on an ML-KEM-768 secret as well as on the ECDH one, so that traffic recorded today
    /// stays closed to whoever later breaks elliptic curves.
    public static let hybridKeyExchangeVersion = ProtocolVersion(major: 1, minor: 5)

    /// Refuse a peer too old for the hybrid key exchange. Set before `connect()` or `accept()`.
    public var requiresPostQuantumKeyExchange = false

    /// `true` once a handshake completed with the hybrid key exchange.
    public private(set) var usesPostQuantumKeyExchange = false

    /// Fingerprint of the server's post-quantum identity key, once it proved it holds it
    /// during the handshake. `nil` when the server has none or is older.
    public private(set) var serverPostQuantumFingerprint: String?

    /// Called once while connecting, after the server's keys were checked, with the fingerprint
    /// of its post-quantum identity or `nil` when the session has none (an older server, or one
    /// without such a key). Return `false` to abort: this is where a client that has already
    /// seen a post-quantum identity for this server refuses to go without it.
    public var postQuantumTrustHandler: ((_ fingerprint: String?) -> Bool)?

    /// The server's one-time ML-KEM key pair, while accepting.
    private var kemPrivateKey: WiredMLKEM768.PrivateKey?

    /// `true` once a handshake settled on per-direction keys. When it stays `false` on an
    /// encrypted connection, the peer is older and the session is weaker than it looks.
    public private(set) var usesDirectionalKeys = false

    /// What both peers must have seen of the handshake for their keys to match.
    private var keyScheduleContext: Data?

    /// What `exportedKey(label:)` derives from. Known to the two ends of this session only.
    private var exportSecret: Data?

    /// Checksum key of the receiving direction, when it differs from the sending one.
    private var receiveDigest: Digest?

    /// The peer's specification, parsed from the
    /// `p7.compatibility_check.specification` exchange. `nil` when the
    /// exchange did not happen (versions matched, or peer doesn't support
    /// it). Senders that need to gate features per peer should prefer
    /// `peerKnows(messageNamed:)` / `peerKnows(fieldNamed:)`.
    public var remoteSpec: P7Spec?

    /// The compatibility diff between local and remote specs, computed
    /// lazily from `remoteSpec`. Empty (`.identical`) when no exchange
    /// happened — in that case senders fall back on
    /// `negotiatedProtocolVersion` and the `version` attribute on
    /// individual spec items to decide what to send.
    public var compatibilityDiff: CompatibilityDiff = .identical

    /// Returns `true` if the peer's spec advertises the named message.
    /// When no spec was exchanged, returns `true` (optimistic fallback —
    /// callers can additionally consult `negotiatedProtocolVersion`).
    public func peerKnows(messageNamed name: String) -> Bool {
        guard let remote = self.remoteSpec else { return true }
        return remote.messagesByName[name] != nil
    }

    /// Returns `true` if the peer's spec advertises the named field.
    /// Same fallback semantics as `peerKnows(messageNamed:)`.
    public func peerKnows(fieldNamed name: String) -> Bool {
        guard let remote = self.remoteSpec else { return true }
        return remote.fieldsByName[name] != nil
    }

    /// Read by the thread that reads, by those that write and by whoever shows the state, while another ends the
    /// connection: a lock of its own, since `disconnect()` changes it with `connectionStateLock` held.
    public var connected: Bool {
        get { connectedLock.withLock { isConnected } }
        set { connectedLock.withLock { isConnected = newValue } }
    }
    private let connectedLock = NSLock()
    private var isConnected = false
    public var passwordProvider: SocketPasswordDelegate?
    /// Set to `true` after a successful key exchange in which the server indicated that the
    /// account uses a legacy SHA1 password hash (migrated from Wired 2.5).  Consumers should
    /// treat this as a signal to force the user to change their password after login.
    public var isLegacyAuth: Bool = false
    /// Set when the key exchange failed because the password did not match: the server counts it
    /// as a failed login, as it does for one refused by wired.send_login. On the side that
    /// connects, it is set when the server hung up on the proof of the password, which is all it says.
    public private(set) var rejectedPassword: Bool = false

    /// Server-side: provides the persistent identity key for TOFU signing.
    /// Set before calling `accept()` on the server side.
    public weak var identityProvider: ServerIdentityProvider?

    /// Client-side: called during `connectKeyExchange` when the server sends its identity key.
    ///
    /// Arguments:
    ///   - fingerprint: hex SHA-256 of the server's identity public key
    ///   - isNewKey: true on first connection (no stored fingerprint yet)
    ///   - strictIdentity: value advertised by the server
    ///
    /// Return true to continue the connection, false to abort.
    /// If nil, TOFU is not enforced (backward-compatible with pre-v1.3 servers).
    public var serverTrustHandler: ((_ fingerprint: String, _ isNewKey: Bool, _ strictIdentity: Bool) -> Bool)?

    private var socket: Socket?
    private let readLock = NSLock()
    private let writeLock = NSLock()
    private let connectionStateLock = NSLock()
    private var activeOperations = 0
    private var socketAwaitingClose: Socket?

    /// The key exchange of the session. Any thread may close the connection, which clears it.
    public var ecdh: ECDH! {
        get { connectionStateLock.withLock { currentExchange } }
        set {
            // The former one is released outside the lock.
            let former = connectionStateLock.withLock { () -> ECDH? in
                defer { currentExchange = newValue }
                return currentExchange
            }
            withExtendedLifetime(former) {}
        }
    }
    private var currentExchange: ECDH?
    public var digest: Digest = Digest(type: .SHA2_256)

    private var interactive: Bool = true

    private var cipherProvidesIntegrity: Bool {
           cipherType.contains(.ECDH_AES128_GCM)
        || cipherType.contains(.ECDH_AES256_GCM)
        || cipherType.contains(.ECDH_CHACHA20_POLY1305)
        || cipherType.contains(.ECDH_XCHACHA20_POLY1305)
    }

    private func normalizedCompression(_ value: Compression) -> Compression {
        #if os(Linux) || os(Windows) || os(Android)
        var normalized = value
        if !LinuxCompressionSupport.isLZFSEAvailable {
            normalized.remove(.LZFSE)
        }
        return normalized.rawValue == 0 ? .NONE : normalized
        #else
        return value
        #endif
    }

    private func compressionPreview(_ data: Data, limit: Int = 16) -> String {
        let prefix = data.prefix(limit)
        let hex = prefix.map { String(format: "%02x", $0) }.joined(separator: " ")
        return "\(hex) (len=\(data.count))"
    }

    // Keep LZ4 wire format deterministic across platforms:
    // use Apple-compatible stored frame (bv4- + size + payload + bv4$).
    private func encodeLZ4StoreFrame(_ data: Data) -> Data {
        let header: [UInt8] = [0x62, 0x76, 0x34, 0x2d] // "bv4-"
        let footer: [UInt8] = [0x62, 0x76, 0x34, 0x24] // "bv4$"

        var framed = Data()
        framed.append(contentsOf: header)
        var sizeLE = UInt32(data.count).littleEndian
        framed.append(Data(bytes: &sizeLE, count: MemoryLayout<UInt32>.size))
        framed.append(data)
        framed.append(contentsOf: footer)
        return framed
    }

    private func decodeLZ4StoreFrame(_ data: Data) -> Data? {
        let overhead = 4 + MemoryLayout<UInt32>.size + 4
        guard data.count >= overhead else { return nil }

        let prefix = Array(data.prefix(4))
        let suffix = Array(data.suffix(4))
        guard prefix.count == 4,
              prefix[0] == 0x62, // b
              prefix[1] == 0x76, // v
              prefix[2] == 0x34, // 4
              suffix == [0x62, 0x76, 0x34, 0x24] // bv4$
        else {
            return nil
        }

        let sizeData = data.subdata(in: 4..<(4 + MemoryLayout<UInt32>.size))
        let sizeBytes = Array(sizeData)
        guard sizeBytes.count == 4 else { return nil }
        let expectedSize = Int(
            UInt32(sizeBytes[0]) |
            (UInt32(sizeBytes[1]) << 8) |
            (UInt32(sizeBytes[2]) << 16) |
            (UInt32(sizeBytes[3]) << 24)
        )

        let payload = data.subdata(in: (4 + MemoryLayout<UInt32>.size)..<(data.count - 4))
        if payload.count == expectedSize {
            return payload
        }

        return nil
    }

    /// Creates a client-side socket that will connect to the given host.
    ///
    /// - Parameters:
    ///   - hostname: Remote host name or IP address.
    ///   - port: TCP port number.
    ///   - spec: The P7 protocol specification used for message serialisation.
    public init(hostname: String, port: Int, spec: P7Spec) {
        self.hostname = hostname
        self.port = port
        self.spec = spec
    }

    /// Creates a server-side socket wrapping an already-accepted TCP connection.
    ///
    /// - Parameters:
    ///   - socket: The raw TCP socket returned by the server's accept loop.
    ///   - spec: The P7 protocol specification used for message serialisation.
    public init(socket: Socket, spec: P7Spec) {
        self.socket     = socket
        self.spec       = spec
        self.isConnected = true
        super.init()
        configureDescriptor()
    }

    /// Also lets the system notice, within about two minutes, a peer that vanished without closing the
    /// connection (network loss, sleep). Waiting for its next message would otherwise never end.
    private func configureDescriptor() {
        guard let socket else { return }
        // Writing to a connection the peer just closed must fail, not terminate the process.
        socket.ignorePipeSignal()
        socket.enableKeepAlive(idleSeconds: 60, intervalSeconds: 10, count: 6)
        // Messages are small and each one expects an answer: none must wait for a fuller packet.
        // Matches the initial value of `interactive`.
        try? socket.set(noDelay: true)
    }

    /// Keeps little data waiting in the system before it can leave. It takes several megabytes otherwise:
    /// on a slow link, or when the server limits uploads, the progress and the speed shown run far ahead of
    /// what was sent. What is on its way is not limited, so a fast link stays as fast.
    private func limitUnsentData() {
        #if os(Windows)
        unsentData = UnsentData()
        #else
        withOpenSocket { socket in
            var bytes: Int32 = 128 * 1024
            #if canImport(Darwin)
            let option = TCP_NOTSENT_LOWAT
            #else
            let option: Int32 = 25 // TCP_NOTSENT_LOWAT
            #endif
            _ = setsockopt(socket.fileDescriptor, Int32(IPPROTO_TCP), option, &bytes, socklen_t(MemoryLayout<Int32>.size))
        }
        #endif
    }

    #if os(Windows)
    /// What was written and has not left yet, which Windows has no option to limit. It lets some
    /// `limit` wait, or what the link carries in half a second when that is more: a fast link never waits.
    struct UnsentData {
        private static let smallestWrite = 64 * 1024
        static let limit: UInt64 = 128 * 1024
        private static let longestWait: TimeInterval = 0.5
        private static let measureInterval: TimeInterval = 0.25
        /// As long as nothing is known of the link: it must not take all of it at once, nor be held for long.
        private static let firstInterval: TimeInterval = 0.01
        /// After a longer rest, the last measure says nothing of the link.
        private static let longestInterval: TimeInterval = 2

        /// Written since the connection opened. Under `writeLock`.
        var given: UInt64 = 0
        private var measured: (at: TimeInterval, sent: UInt64)?
        private var bytesPerSecond: Double?

        /// How much to write at once: what leaves in a twentieth of a second, on a fast link.
        var largestWrite: Int { max(Self.smallestWrite, Int(min(bytesPerSecond ?? 0, 1e9) / 20)) }

        /// How long to wait before writing more, `nil` when nothing prevents it.
        mutating func pause(on socket: Socket) -> TimeInterval? {
            guard given >= Self.limit else { return nil }
            var sent: UInt64 = 0
            // An older Windows does not tell: only the size of a write is limited then. Once the connection is over,
            // it is the write that says so.
            guard wired_win_socket_sent(socket.fileDescriptor, &sent) == 0 else { return nil }
            return pause(sent: sent, at: ProcessInfo.processInfo.systemUptime)
        }

        mutating func pause(sent: UInt64, at now: TimeInterval) -> TimeInterval? {
            if let last = measured, now - last.at < Self.longestInterval {
                if now - last.at >= (bytesPerSecond == nil ? Self.firstInterval : Self.measureInterval) {
                    bytesPerSecond = Double(sent &- min(last.sent, sent)) / (now - last.at)
                    measured = (now, sent)
                }
            } else {
                (measured, bytesPerSecond) = ((now, sent), nil)
            }
            let unsent = given > sent ? given - sent : 0
            guard unsent >= Self.limit else { return nil }
            guard let bytesPerSecond else { return Self.firstInterval }
            return Double(unsent) > bytesPerSecond * Self.longestWait ? 0.05 : nil
        }
    }
    private var unsentData = UnsentData()
    #endif

    /// Makes closing `socket` end the connection at once.
    private static func dropUnsentData(on socket: Socket) {
        #if os(Windows)
        _ = wired_win_socket_drop_unsent(socket.fileDescriptor)
        #else
        var value = linger(l_onoff: 1, l_linger: 0)
        _ = setsockopt(socket.fileDescriptor, SOL_SOCKET, SO_LINGER, &value, socklen_t(MemoryLayout.size(ofValue: value)))
        #endif
    }

    /// Returns the underlying `SocketSwift` socket, if connected.
    public func getNativeSocket() -> Socket? {
        return self.socket
    }

    /// Returns whether the socket is currently in interactive (TCP_NODELAY) mode.
    public func isInteractive() -> Bool {
        return self.interactive
    }

    /// Enables or disables TCP_NODELAY (Nagle's algorithm) on the underlying socket.
    ///
    /// Set `interactive` to `true` for latency-sensitive chat sessions and `false`
    /// for bulk transfers.
    ///
    /// - Parameter interactive: `true` to disable Nagle's algorithm (low latency);
    ///   `false` to enable it (higher throughput).
    /// - Throws: `P7SocketError.interactiveSocketFailed` if `setsockopt` fails.
    public func set(interactive: Bool) throws {
        // Keep the flag right even if the peer is already gone: the option below then fails.
        self.interactive = interactive
        try withOpenSocket { socket in
            do {
                try socket.set(noDelay: interactive)
            } catch {
                Logger.error("Cannot setsockopt TCP_NODELAY (interactive socket)")
                throw P7SocketError.interactiveSocketFailed
            }
        }
    }

    // MARK: - CONNECTION
    /// Opens a TCP connection to `hostname:port` and, by default, runs the full
    /// P7 handshake (capability negotiation + ECDH key exchange).
    ///
    /// Configure `compression`, `cipherType`, and `checksum` before calling this.
    ///
    /// - Parameter handshake: Pass `false` to skip the P7 handshake (raw TCP only).
    /// - Throws: `NetworkError` or `P7SocketError` on connection or handshake failure.
    public func connect(withHandshake handshake: Bool = true) throws {
        self.compression = normalizedCompression(self.compression)
        self.compressionFallback = normalizedCompression(self.compressionFallback)

        opensConnection = true

        do {
            let opened = try Socket(.inet, type: .stream, protocol: .tcp)
            // `abort()` may look at it from another thread.
            connectionStateLock.lock()
            self.socket = opened
            connectionStateLock.unlock()

            try socket?.set(option: .receiveTimeout, TimeValue(seconds: 10, milliseconds: 0, microseconds: 0))
            try socket?.set(option: .sendTimeout, TimeValue(seconds: 10, milliseconds: 0, microseconds: 0))
            try socket?.set(option: .receiveBufferSize, 327680)
            try socket?.set(option: .sendBufferSize, 327680)

            // Résolution d’adresse
            guard let addr = try socket?
                .addresses(for: self.hostname, port: Port(self.port))
                .first
            else {
                throw P7SocketError.addressResolutionFailed(
                    host: hostname,
                    port: port
                )
            }

            configureDescriptor()
            limitUnsentData()
            try socket?.connect(address: addr, timeout: self.connectTimeout)
            self.connected = true

            guard handshake else { return }

            // Handshake
            try self.connectHandshake()

            if self.compression != .NONE {
                self.configureCompression()

                Logger.debug("Compression enabled for \(self.compression)")
            }

            if self.checksum != .NONE {
                self.configureChecksum()

                Logger.debug("Checksum enabled for \(self.checksum)")
            }

            if self.cipherType != .NONE {
                // Key Exchange
                try self.connectKeyExchange()

                Logger.debug("Connect with encryption enabled for \(self.cipherType)")
            }

            if self.remoteCompatibilityCheck {
                try self.sendCompatibilityCheck()
            }

            if self.localCompatibilityCheck {
                try self.receiveCompatibilityCheck()
            }

        } catch {
            // A connection that fails must give its descriptor back: a client that retries for hours
            // would otherwise run out of them.
            self.disconnect()
            if let socketError = error as? Socket.Error {
                throw NetworkError.fromErrno(socketError.errno, host: hostname, port: port)
            } else {
                throw error
            }
        }
    }

    /// Runs the server-side P7 handshake on an already-accepted TCP socket.
    ///
    /// The server advertises its supported `compression`, `cipher`, and `checksum`
    /// capabilities and negotiates a single algorithm for each with the client.
    ///
    /// - Parameters:
    ///   - compression: Compression algorithms the server is willing to accept.
    ///   - cipher: Cipher suites the server is willing to accept.
    ///   - checksum: Checksum algorithms the server is willing to accept.
    /// - Throws: `P7SocketError` on handshake or key-exchange failure.
    public func accept(compression: Compression, cipher: CipherType, checksum: Checksum) throws {
        self.remoteAddress = self.getClientIP()

        try self.acceptHandshake(timeout: timeout, compression: compression, cipher: cipher, checksum: checksum)

        if self.compression != .NONE {
            self.configureCompression()

            Logger.debug("Compression enabled for \(self.compression)")

        }

        if self.checksum != .NONE {
            self.configureChecksum()

            Logger.debug("Checksum enabled for \(self.checksum)")

        }

        if self.cipherType != .NONE {
            try self.acceptKeyExchange(timeout: timeout)

            Logger.debug("Accept with encryption enabled for \(self.cipherType)")
        }

        if self.localCompatibilityCheck {
            try self.receiveCompatibilityCheck()
        }

        if self.remoteCompatibilityCheck {
            try self.sendCompatibilityCheck()
        }
    }

    /// Closes the TCP connection and resets all session state.
    ///
    /// Safe to call from any thread and idempotent — subsequent calls are no-ops.
    public func disconnect() {
        // Disconnect can be triggered from multiple paths (client-side close,
        // server-side disconnect callbacks). Make it idempotent and thread-safe
        // to avoid double-closing guarded file descriptors on macOS.
        connectionStateLock.lock()
        let socketToClose = self.socket
        self.socket = nil
        self.connected = false
        if let socketToClose {
            // An upload given up in the middle of a block: what waits to leave is of no use, and would
            // hide the end of the connection from a server that reads slowly, for minutes.
            if isInsideBlock { Self.dropUnsentData(on: socketToClose) }
            if activeOperations == 0 {
                socketToClose.close()
            } else {
                // The system gives the number of a closed descriptor to the next file or connection
                // opened. Wake up the threads using it and let the last one close it.
                #if os(Windows)
                if isInsideBlock { socketToClose.abandon() } else { socketToClose.shutdown() }
                #else
                socketToClose.shutdown()
                #endif
                socketAwaitingClose = socketToClose
            }
        }
        self.compressionEnabled = false
        self.compressionConfigured = false
        self.encryptionEnabled = false
        self.checksumEnabled = false
        self.localCompatibilityCheck = false
        self.remoteCompatibilityCheck = false
        connectionStateLock.unlock()

        self.ecdh = nil
    }

    /// Runs `body` with the socket, which is not closed before `body` returns.
    func withOpenSocket<T>(_ body: (Socket) throws -> T) rethrows -> T? {
        connectionStateLock.lock()
        guard let socket = self.socket else {
            connectionStateLock.unlock()
            return nil
        }
        activeOperations += 1
        connectionStateLock.unlock()

        defer {
            connectionStateLock.lock()
            activeOperations -= 1
            if activeOperations == 0 {
                socketAwaitingClose?.close()
                socketAwaitingClose = nil
            }
            connectionStateLock.unlock()
        }
        return try body(socket)
    }

    /// Ends the connection in both directions without releasing the socket, so that a thread
    /// blocked while reading or writing returns and can call `disconnect()`.
    public func abort() {
        connectionStateLock.lock()
        defer { connectionStateLock.unlock() }
        if let socket = self.socket {
            #if os(Windows)
            if isInsideBlock { socket.abandon(); return }
            #endif
            socket.shutdown()
        }
    }

    /// Reads and drops whatever the peer still sends, until it closes or `duration` elapses.
    public func discardIncoming(for duration: TimeInterval) {
        let end = Date().addingTimeInterval(duration)
        var buffer = [UInt8](repeating: 0, count: 65536)
        _ = withOpenSocket { socket in
            while Date() < end, connected {
                guard let readable = try? socket.wait(for: .read, timeout: 1.0) else { return }
                guard readable else { continue }
                guard let count = try? socket.read(&buffer, size: buffer.count), count > 0 else { return }
            }
        }
    }

    #if !os(Windows)
    /// What a look at the connection tells, without reading from it.
    public enum PeerActivity {
        case silent
        /// Something is there to read.
        case hasSentData
        /// The peer closed, or the connection was lost. What it sent before may still be there to read.
        case hasLeft
    }

    /// Lets a server that does not read, because it is not the turn of its client or to keep a limit of
    /// speed, notice at once that the client left.
    /// - Parameter duration: How long to wait for something to happen.
    public func peerActivity(within duration: TimeInterval = 0) -> PeerActivity {
        withOpenSocket { socket in
            #if canImport(Darwin)
            // The system says that the peer closed with POLLHUP, data waiting or not.
            let closed: Int16 = 0
            #else
            let closed: Int16 = 0x2000 // POLLRDHUP
            #endif
            var descriptor = pollfd(fd: socket.fileDescriptor, events: Int16(POLLIN) | closed, revents: 0)
            let count = poll(&descriptor, 1, Int32(duration * 1000))
            guard count > 0 else { return .silent }
            if descriptor.revents & (closed | Int16(POLLHUP) | Int16(POLLERR) | Int16(POLLNVAL)) != 0 { return .hasLeft }
            return .hasSentData
        } ?? .hasLeft
    }

    /// Sets how much the system keeps of what was received and not read yet. A small amount makes it ask
    /// for more often: a peer whose data is read slowly sees it progress, and does not give up.
    public func setReceiveBuffer(bytes: Int32) {
        withOpenSocket { socket in
            var bytes = bytes
            _ = setsockopt(socket.fileDescriptor, SOL_SOCKET, SO_RCVBUF, &bytes, socklen_t(MemoryLayout<Int32>.size))
        }
    }

    /// Ends the connection when the peer acknowledges nothing for `seconds`. Without this, what is
    /// sent slowly to a client that vanished without closing goes on filling the buffers of the system
    /// for minutes.
    public func giveUpOnSilentPeer(after seconds: Int32) {
        withOpenSocket { socket in
            #if !canImport(Darwin)
            var milliseconds = UInt32(seconds) * 1000
            _ = setsockopt(socket.fileDescriptor, Int32(IPPROTO_TCP), 18 /* TCP_USER_TIMEOUT */, &milliseconds, socklen_t(MemoryLayout<UInt32>.size))
            #else
            var seconds = seconds
            _ = setsockopt(socket.fileDescriptor, IPPROTO_TCP, TCP_RXT_CONNDROPTIME, &seconds, socklen_t(MemoryLayout<Int32>.size))
            #endif
        }
    }
    #endif

    // MARK: - MESSAGE READ/WRITE
    /// Serialises and sends a `P7Message` over the wire.
    ///
    /// Applies compression and encryption according to the negotiated session
    /// parameters, then appends a checksum if required.
    ///
    /// - Parameter message: The message to send.
    /// - Returns: `true` if the message was written successfully; `false` on error.
    public func write(_ message: P7Message) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }

        // Forward-compat: silently drop messages the peer's spec doesn't
        // know about. This only happens after a successful
        // `compatibility_check` exchange — without one, the diff is empty
        // and nothing is dropped (peerKnows() returns true optimistically).
        if let messageIDStr = message.id,
           let messageID = UInt32(messageIDStr),
           self.compatibilityDiff.messagesUnknownToRemote.contains(messageID) {
            Logger.warning("Dropping outbound message '\(message.name ?? "?")' (\(messageID)) — unknown to peer's spec")
            return true
        }

        do {
            if self.serialization == .XML {
                let xml = message.xml()

                if let xmlData = xml.data(using: .utf8) {
                    try self.socket?.write(Array(xmlData))
                }
            } else if self.serialization == .BINARY {
                var lengthData = Data()
                var messageData = message.bin(omittingFieldIDs: self.compatibilityDiff.fieldsUnknownToRemote)

                lengthData.append(uint32: UInt32(messageData.count))

                Logger.debug("WRITE [\(self.hash)]: \(message.name!) \(messageData.count)")
                // Logger.debug("\n\(message.xml())\n")

                // deflate
                if self.compressionEnabled {
                    messageData = try self.compress(messageData)

                    lengthData = Data()
                    lengthData.append(uint32: UInt32(messageData.count))
                }

                // Logger.info("data after comp : \(messageData.toHexString())")

                // encryption
                if self.encryptionEnabled {
                    guard let encryptedMessageData = try? self.sslCipher.encrypt(data: messageData) else {
                        Logger.error("Cannot encrypt data")
                        return false
                    }

                    messageData = encryptedMessageData

                    lengthData = Data()
                    lengthData.append(uint32: UInt32(messageData.count))
                }

                // print("write data : \(messageData.toHexString())")

                // One write per message: sent in pieces, a small message waits for the peer's
                // acknowledgement of the previous piece before it leaves.
                var frame = [UInt8]()
                frame.reserveCapacity(lengthData.count + messageData.count + 64)
                frame.append(contentsOf: lengthData)
                frame.append(contentsOf: messageData)

                // checksum
                if self.checksumEnabled {
                    do {
                        let c = try self.checksumData(messageData)
                        frame.append(contentsOf: c.prefix(self.checksumLength(self.digest.type)))
                    } catch let error {
                        Logger.error("Checksum failed abnormally \(error)")
                    }
                }

                if self.write(frame, maxLength: frame.count) != frame.count {
                    // The peer cannot make sense of what follows a truncated message.
                    self.abort()
                    return false
                }
            }

        } catch let error {
            if let socketError = error as? Socket.Error {
                Logger.error(socketError.description)
            } else {
                Logger.error(error.localizedDescription)
            }
        }

        return true
    }

    /// Reads the next `P7Message` from the wire.
    ///
    /// Validates the length header, decrypts, decompresses, and verifies the
    /// checksum before deserialising the binary TLV payload into a `P7Message`.
    ///
    /// - Parameters:
    ///   - timeout: Per-read I/O timeout in seconds.
    ///   - enforceDeadline: When `true`, the cumulative read time is capped at
    ///     `timeout` seconds across all internal read calls for this message.
    /// - Returns: The next decoded message.
    /// - Throws: `P7SocketError.readFailed` on I/O error, length validation
    ///   failure, decryption error, or checksum mismatch.
    public func readMessage(
        timeout: TimeInterval = 1.0,
        enforceDeadline: Bool = false
    ) throws -> P7Message {
        readLock.lock()
        defer { readLock.unlock() }

        guard connected else {
            throw P7SocketError.readFailed("Not connected")
        }

        guard serialization == .BINARY else {
            throw P7SocketError.readFailed("Not binary serialization")
        }

        // 1️⃣ Read message length (4 bytes)
        let lengthData = try readExactly(size: 4, timeout: timeout, enforceDeadline: enforceDeadline)
        guard let messageLength = lengthData.uint32 else {
            let errorMessage = "Cannot read message length"
            Logger.error(errorMessage)
            throw P7SocketError.readFailed(errorMessage)
        }

        // 2️⃣ Validate message length before allocation
        // SECURITY (FUZZ_001): A declared length of 0 (or < 4) causes P7Message to crash
        // trying to read the 4-byte msg_id from an empty payload.
        guard messageLength >= 4 else {
            let errorMessage = "Message length \(messageLength) too small (minimum 4 bytes for msg_id)"
            Logger.error(errorMessage)
            throw P7SocketError.readFailed(errorMessage)
        }
        guard messageLength <= incomingLimit else {
            let errorMessage = "Message length \(messageLength) exceeds maximum allowed size (\(incomingLimit))"
            Logger.error(errorMessage)
            throw P7SocketError.readFailed(errorMessage)
        }

        // 3️⃣ Read payload
        let encryptedPayload = try readExactly(size: Int(messageLength), timeout: timeout, enforceDeadline: enforceDeadline)
        let originalPayload = encryptedPayload
        var payload = encryptedPayload

        // 3️⃣ Decrypt
        if encryptionEnabled {
            guard let decrypted = try? sslCipher.decrypt(data: payload) else {
                let errorMessage = "Decryption failed"
                Logger.error(errorMessage)
                throw P7SocketError.readFailed(errorMessage)
            }
            payload = decrypted
        }

        // 4️⃣ Inflate
        if compressionEnabled {
            payload = try decompress(payload)
        }

        // 5️⃣ Checksum (STRICT framing)
        if checksumEnabled {
            let remoteChecksum = try readExactly(size: checksumLength(self.digest.type), timeout: timeout, enforceDeadline: enforceDeadline)
            let localChecksum = try checksumData(originalPayload, received: true)

            if localChecksum != remoteChecksum {
                let errorMessage = "Checksum failed"
                Logger.error(errorMessage)
                throw P7SocketError.readFailed(errorMessage)
            }
        }

        // 6️⃣ Build message
        let message = P7Message(withData: payload, spec: spec)
        Logger.debug("READ [\(hash)]: \(message.name)")

        return message

    }

    // MARK: - PRIVATE READ/WRITE
    private func write(
        _ buffer: [UInt8],
        maxLength len: Int,
        timeout: TimeInterval = 1.0,
        enforceDeadline: Bool = false,
        isPatient: Bool = false
    ) -> Int {
        guard len > 0 else { return 0 }
        return withOpenSocket { socket in
            write(buffer, to: socket, maxLength: len, timeout: timeout, enforceDeadline: enforceDeadline, isPatient: isPatient)
        } ?? 0
    }

    private func write(
        _ buffer: [UInt8],
        to socket: Socket,
        maxLength len: Int,
        timeout: TimeInterval,
        enforceDeadline: Bool,
        isPatient: Bool
    ) -> Int {
        var written = 0
        let stallTimeout = min(isPatient ? max(timeout, Self.writeStallTimeout) : Self.writeStallTimeout, longestStall)
        let watch = !enforceDeadline && (opensConnection || isPatient) ? PeerWatch() : nil
        let start = Date()
        var lastProgress = start
        while self.connected == true && written < len {
            if enforceDeadline && Date().timeIntervalSince(start) >= timeout {
                break
            }

            // A peer that stopped reading must not hold this thread forever.
            let stall = Date().timeIntervalSince(lastProgress)
            if stall >= stallTimeout {
                // Only a client, or a server that passes a file on, waits longer, and only while the system of the server still answers.
                guard let watch, stall < longestStall, watch.isAnswering(on: socket) else {
                    Logger.error("Peer stopped reading, giving up")
                    break
                }
            }

            // Looked at from time to time, even while nothing can be sent.
            let slice = watch == nil ? timeout : min(timeout, 10)
            guard let available = try? socket.wait(for: .write, timeout: slice) else {
                break
            }
            guard available else {
                watch?.look(at: socket)
                continue
            }

            #if os(Windows)
            if socket.isAbandoned { break }
            // Windows takes whatever a write holds, several megabytes if need be, as soon as there is some room.
            if opensConnection, let pause = unsentData.pause(on: socket) {
                Thread.sleep(forTimeInterval: pause)
                continue
            }
            let remaining = min(len - written, unsentData.largestWrite)
            #else
            let remaining = len - written
            #endif
            let sent: Int? = buffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return nil }
                let ptr = base.advanced(by: written)
                #if os(Windows)
                return try? socket.write(ptr, size: remaining)
                #else
                // Only what there is room for: otherwise the system would wait for the peer to read, and no
                // limit of time would hold.
                return try? socket.writeWithoutWaiting(ptr, size: remaining)
                #endif
            }
            guard let n = sent, n >= 0 else { break }
            guard n > 0 else {
                #if os(Windows)
                break
                #else
                // Said to have room, and had none after all.
                usleep(1000)
                continue
                #endif
            }

            written += n
            lastProgress = Date()
            #if os(Windows)
            unsentData.given += UInt64(n)
            #endif
        }

        return written
    }

    /// Tells a server that reads slowly from one that is gone: while a client cannot send, its system asks
    /// the other one from time to time whether there is room, at most two minutes apart.
    private final class PeerWatch {
        private static let longestSilence: TimeInterval = 150
        private var received: UInt64?
        private var heardAt = Date()

        func look(at socket: Socket) {
            #if canImport(Darwin)
            var info = tcp_connection_info()
            var size = socklen_t(MemoryLayout<tcp_connection_info>.size)
            guard getsockopt(socket.fileDescriptor, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &size) == 0 else { return }
            if info.tcpi_rxpackets != received { heardAt = Date() }
            received = info.tcpi_rxpackets
            #elseif !os(Windows)
            // `struct tcp_info`: the time since the last acknowledgement, in milliseconds, is its 15th word.
            var info = [UInt32](repeating: 0, count: 64)
            var size = socklen_t(info.count * 4)
            guard getsockopt(socket.fileDescriptor, Int32(IPPROTO_TCP), 11 /* TCP_INFO */, &info, &size) == 0, size >= 60 else { return }
            heardAt = Date(timeIntervalSinceNow: -Double(info[14]) / 1000)
            #endif
        }

        func isAnswering(on socket: Socket) -> Bool {
            #if os(Windows)
            // Windows asks at most a minute apart, and ends the connection by itself after five questions
            // without an answer: writing then fails. As long as it does not, the server answers.
            return true
            #else
            look(at: socket)
            return Date().timeIntervalSince(heardAt) < Self.longestSilence
            #endif
        }
    }

    private func readExactly(
        size: Int,
        timeout: TimeInterval = 1.0,
        enforceDeadline: Bool = false,
        allowance: ((Int) throws -> Int)? = nil
    ) throws -> Data {
        guard let data = try withOpenSocket({ socket in
            try readExactly(from: socket, size: size, timeout: timeout, enforceDeadline: enforceDeadline, allowance: allowance)
        }) else {
            throw Socket.Error(errno: -1)
        }
        return data
    }

    private func readExactly(
        from socket: Socket,
        size: Int,
        timeout: TimeInterval,
        enforceDeadline: Bool,
        allowance: ((Int) throws -> Int)? = nil
    ) throws -> Data {
        // Received straight into its final place: a temporary buffer per read was filled with
        // zeroes up to the remaining size each time, which made large blocks costly.
        var buffer = Data(count: size)
        var received = 0
        var start = Date()
        var allowed = allowance == nil ? size : 0

        while received < size {
            if let allowance, allowed == received {
                let asked = Date()
                allowed += max(1, min(size - received, try allowance(size - received)))
                // The peer is not to blame for the time spent here.
                start += Date().timeIntervalSince(asked)
            }

            if enforceDeadline && Date().timeIntervalSince(start) >= timeout {
                throw P7SocketError.readFailed("Timed out while reading data")
            }

            // Vérifie la connexion de façon thread-safe
            guard connected else { throw Socket.Error(errno: ECONNRESET) }

            // Attend que le socket soit lisible
            let available = try socket.wait(for: .read, timeout: timeout)
            guard available else { continue }

            let remaining = allowed - received
            let bytesRead: Int
            do {
                bytesRead = try buffer.withUnsafeMutableBytes { rawBuffer in
                    guard let base = rawBuffer.baseAddress else { throw Socket.Error(errno: EFAULT) }
                    return try socket.read(base + received, size: remaining)
                }
            } catch let error as Socket.Error where [EINTR, EAGAIN, EWOULDBLOCK].contains(error.errno) {
                continue // interruption : réessaye
            }

            // Socket fermé proprement
            guard bytesRead > 0 else { throw Socket.Error(errno: ECONNRESET) }

            received += bytesRead
        }

        return buffer
    }

    // MARK: - OOB DATA
    /// Reads a raw out-of-band (OOB) data blob from the wire.
    ///
    /// OOB transfers share the same length-prefixed framing and session
    /// encryption/compression/checksum as regular messages but carry opaque
    /// `Data` rather than a `P7Message`.  Used for file transfers.
    ///
    /// - Parameters:
    ///   - timeout: Per-read I/O timeout in seconds.
    ///   - allowance: Given the number of bytes left in the block, returns how many may be read
    ///     now. It may sleep first: this is how a server slows an upload down, by leaving the
    ///     data in the connection. That time does not count in `timeout`.
    ///   - limit: The most a block may take on the wire.
    /// - Returns: Decrypted, decompressed payload.
    /// - Throws: `P7SocketError.readFailed` on any I/O or integrity error.
    public func readOOB(timeout: TimeInterval = 1.0, limit: UInt32 = P7Socket.largestBlock, allowance: ((Int) throws -> Int)? = nil) throws -> Data {
        let lengthData = try readExactly(size: 4, timeout: timeout, enforceDeadline: true)

        guard let messageLength = Data(lengthData).uint32 else {
            Logger.error("Cannot read message length")
            throw P7SocketError.readFailed("Cannot read message length")
        }

        guard messageLength <= min(limit, Self.maxMessageSize) else {
            Logger.error("OOB message length \(messageLength) exceeds maximum \(min(limit, Self.maxMessageSize))")
            throw P7SocketError.readFailed("OOB message too large: \(messageLength) bytes")
        }

        var messageData = try self.readExactly(size: Int(messageLength), timeout: timeout, enforceDeadline: true, allowance: allowance)
        let originalPayload = messageData

        if self.encryptionEnabled {
            messageData = try self.sslCipher.decrypt(data: messageData)
        }

        if self.compressionEnabled {
            messageData = try self.decompress(messageData)
        }

        if self.checksumEnabled {
            let remoteChecksum = try readExactly(size: checksumLength(self.digest.type), timeout: timeout, enforceDeadline: true)
            let localChecksum = try checksumData(originalPayload, received: true)

            if localChecksum != remoteChecksum {
                let errorMessage = "Checksum failed"
                Logger.error(errorMessage)
                throw P7SocketError.readFailed(errorMessage)
            }
        }

        return messageData
    }

    /// Sends a raw out-of-band (OOB) data blob over the wire.
    ///
    /// The data is compressed and encrypted according to the current session
    /// parameters and framed with a 4-byte big-endian length prefix.
    ///
    /// - Parameters:
    ///   - data: Raw payload to send (e.g. a file chunk).
    ///   - timeout: On a server, the most the whole block may take, in seconds. On a client, the
    ///     longest time without any progress (30 seconds at least).
    ///   - isPatient: Makes a server wait like a client, as long as the peer answers: for one that passes the
    ///     data on, and reads no faster than whoever it is for.
    /// - Throws: `P7SocketError.writeFailed` if the socket write fails.
    public func writeOOB(data: Data, timeout: TimeInterval = 1.0, isPatient: Bool = false) throws {
        guard connected else {
            throw P7SocketError.readFailed("Not connected")
        }

        guard serialization == .BINARY else {
            throw P7SocketError.readFailed("Not binary serialization")
        }

        var messageData = data
        let originalData = messageData

        // deflate
        if self.compressionEnabled {
            messageData = try self.compress(messageData)
        }

        // encryption
        if self.encryptionEnabled {
            messageData = try self.sslCipher.encrypt(data: messageData)
        }

        // SECURITY (FINDING_P_008): compute length AFTER compression/encryption
        var lengthData = Data()
        lengthData.append(uint32: UInt32(messageData.count))

        var frame = [UInt8]()
        frame.reserveCapacity(lengthData.count + messageData.count + 64)
        frame.append(contentsOf: lengthData)
        frame.append(contentsOf: messageData)

        // checksum
        if self.checksumEnabled {
            let c = try self.checksumData(messageData)
            frame.append(contentsOf: c.prefix(self.checksumLength(self.digest.type)))
        }

        // A server that limits the speed of uploads reads them slowly, down to a few bytes per second.
        // A client therefore goes on as long as the block progresses, however long it takes in all.
        let isUpload = opensConnection || isPatient
        connectionStateLock.withLock { isInsideBlock = isUpload }
        guard self.write(frame, maxLength: frame.count, timeout: timeout, enforceDeadline: !isUpload, isPatient: isUpload) == frame.count else {
            throw P7SocketError.writeFailed("Cannot write OOB data")
        }
        connectionStateLock.withLock { isInsideBlock = false }
    }

    // MARK: - Handshake
    private func connectHandshake() throws {
        var serverCipher: P7Socket.CipherType?
        var serverChecksum: P7Socket.Checksum?
        var serverCompression: P7Socket.Compression?

        var message = P7Message(withName: "p7.handshake.client_handshake", spec: self.spec)
        message.addParameter(field: "p7.handshake.version", value: self.spec.builtinProtocolVersion ?? "1.2")
        message.addParameter(field: "p7.handshake.protocol.name", value: self.spec.protocolName ?? "Wired")
        message.addParameter(field: "p7.handshake.protocol.version", value: self.spec.protocolVersion ?? "3.0")

        // handshake settings
        if self.serialization == .BINARY {
            if self.cipherType != .NONE {
                message.addParameter(field: "p7.handshake.encryption", value: self.cipherType.rawValue)
            }

            if self.compression != .NONE {
                message.addParameter(field: "p7.handshake.compression", value: self.compression.rawValue)
            }

            if self.checksum != .NONE {
                message.addParameter(field: "p7.handshake.checksum", value: self.checksum.rawValue)
            }
        }

        _ = self.write(message)

        let response = try self.readHandshakeReply()

        if response.name != "p7.handshake.server_handshake" {
            let message = "Handshake Failed: Unexpected message \(response.name ?? "unknown") instead of p7.handshake.server_handshake"
            Logger.error(message)
            throw P7SocketError.handshakeFailed(message)
        }

        guard let p7Version = response.string(forField: "p7.handshake.version") else {
            let message = "Handshake Failed: Built-in protocol version field is missing (p7.handshake.version)"
            Logger.error(message)
            throw P7SocketError.handshakeFailed(message)
        }

        guard let localBuiltin = spec.parsedBuiltinProtocolVersion,
              let remoteBuiltin = ProtocolVersion(p7Version) else {
            let message = "Handshake Failed: Cannot parse P7 version (local=\(spec.builtinProtocolVersion ?? "nil") remote=\(p7Version))"
            Logger.error(message)
            throw P7SocketError.handshakeFailed(message)
        }

        if !localBuiltin.isCompatible(with: remoteBuiltin) {
            let message = "Handshake Failed: Incompatible P7 framing version — local=\(localBuiltin) remote=\(remoteBuiltin)"
            Logger.error(message)
            throw P7SocketError.handshakeFailed(message)
        }

        self.negotiatedBuiltinProtocolVersion = .negotiated(localBuiltin, remoteBuiltin)
        self.remoteBuiltinProtocolVersion = p7Version

        self.remoteName = response.string(forField: "p7.handshake.protocol.name")
        self.remoteVersion = response.string(forField: "p7.handshake.protocol.version")

        if let localProto = spec.parsedProtocolVersion,
           let remoteProto = ProtocolVersion(self.remoteVersion ?? "") {
            self.negotiatedProtocolVersion = .negotiated(localProto, remoteProto)
        }

        // Major-version mismatch is a hard incompatibility — the binary
        // wire format may have diverged (field IDs reused, types changed,
        // etc.). We refuse to proceed to avoid silent data corruption.
        if !spec.isCompatibleWithProtocol(withName: self.remoteName, version: self.remoteVersion) {
            let local = "\(spec.protocolName ?? "?") \(spec.protocolVersion ?? "?")"
            let remote = "\(self.remoteName ?? "?") \(self.remoteVersion ?? "?")"
            let message = "Handshake Failed: Incompatible Wired protocol — local=\(local) remote=\(remote)"
            Logger.error(message)
            throw P7SocketError.handshakeFailed(message)
        }

        // Same-major but different minor → trigger the compatibility_check
        // exchange so the resulting `CompatibilityDiff` lets senders skip
        // features the peer doesn't know about. The exchange is now
        // non-blocking — incompatibility is logged, never thrown. See
        // COMPATIBILITY.md.
        self.localCompatibilityCheck = (self.remoteVersion != self.spec.protocolVersion)

        if self.serialization == .BINARY {
            if let comp = response.enumeration(forField: "p7.handshake.compression") {
                serverCompression = P7Socket.Compression(rawValue: comp)
            } else {
                serverCompression = .NONE
            }

            if let cip = response.enumeration(forField: "p7.handshake.encryption") {
                serverCipher = P7Socket.CipherType(rawValue: cip)
            } else {
                serverCipher = .NONE
            }

            if let chs = response.enumeration(forField: "p7.handshake.checksum") {
                serverChecksum = P7Socket.Checksum(rawValue: chs)
            } else {
                serverChecksum = .NONE
            }

            if serverCompression != self.compression {
                throw P7SocketError.handshakeFailed("Compression configure failed")
            }

            if serverCipher != self.cipherType {
                throw P7SocketError.handshakeFailed("Cipher configure failed")
            }

            if serverChecksum != self.checksum {
                throw P7SocketError.handshakeFailed("Checksum configure failed")
            }
        }

        if let bool = response.bool(forField: "p7.handshake.compatibility_check") {
            self.remoteCompatibilityCheck = bool
        }

        try self.settleKeySchedule(clientVersion: self.spec.builtinProtocolVersion ?? "1.2",
                                   serverVersion: p7Version,
                                   clientProtocol: "\(self.spec.protocolName ?? "Wired") \(self.spec.protocolVersion ?? "3.0")",
                                   serverProtocol: "\(self.remoteName ?? "") \(self.remoteVersion ?? "")")

        message = P7Message(withName: "p7.handshake.acknowledge", spec: self.spec)

        if self.localCompatibilityCheck {
            message.addParameter(field: "p7.handshake.compatibility_check", value: true)
        }

        _ = self.write(message)
    }

    private func acceptHandshake(timeout: Int, compression: Compression, cipher: CipherType, checksum: Checksum) throws {
        var clientCipher: P7Socket.CipherType       = .NONE
        var clientChecksum: P7Socket.Checksum       = .NONE
        var clientCompression: P7Socket.Compression = .NONE

        self.compression = normalizedCompression(compression)
        self.compressionFallback = normalizedCompression(self.compressionFallback)
        self.cipherType = cipher
        self.checksum = checksum

        // client handshake message (with deadline to prevent thread-pool exhaustion)
        let response = try self.readMessage(timeout: P7Socket.handshakeTimeout, enforceDeadline: true)

        if response.name != "p7.handshake.client_handshake" {
            let message = "Message should be 'p7.handshake.client_handshake', not '\(response.name ?? "unknown")'"
            Logger.error(message)
            throw P7SocketError.handshakeFailed(message)
        }

        // hadshake version
        guard let version = response.string(forField: "p7.handshake.version") else {
            let message = "Message has no 'p7.handshake.version', field"
            Logger.error(message)
            throw P7SocketError.handshakeFailed(message)
        }

        guard let localBuiltin = self.spec.parsedBuiltinProtocolVersion,
              let remoteBuiltin = ProtocolVersion(version) else {
            let message = "Remote P7 protocol \(version) cannot be parsed (local=\(self.spec.builtinProtocolVersion ?? "nil"))"
            Logger.error(message)
            throw P7SocketError.handshakeFailed(message)
        }

        if !localBuiltin.isCompatible(with: remoteBuiltin) {
            let message = "Remote P7 protocol \(remoteBuiltin) is not compatible with local \(localBuiltin)"
            Logger.error(message)
            throw P7SocketError.handshakeFailed(message)
        }

        self.negotiatedBuiltinProtocolVersion = .negotiated(localBuiltin, remoteBuiltin)
        self.remoteBuiltinProtocolVersion = version

        // protocol compatibility check
        guard let remoteName = response.string(forField: "p7.handshake.protocol.name") else {
            let message = "Message has no 'p7.handshake.protocol.name', field"
            Logger.error(message)
            throw P7SocketError.handshakeFailed(message)
        }

        guard let remoteVersion = response.string(forField: "p7.handshake.protocol.version") else {
            let message = "Message has no 'p7.handshake.protocol.version', field"
            Logger.error(message)
            throw P7SocketError.handshakeFailed(message)
        }

        self.remoteName = remoteName
        self.remoteVersion = remoteVersion

        if let localProto = self.spec.parsedProtocolVersion,
           let remoteProto = ProtocolVersion(remoteVersion) {
            self.negotiatedProtocolVersion = .negotiated(localProto, remoteProto)
        }

        // Major mismatch is a hard incompatibility — see client-side comment.
        if !self.spec.isCompatibleWithProtocol(withName: self.remoteName, version: self.remoteVersion) {
            let local = "\(self.spec.protocolName ?? "?") \(self.spec.protocolVersion ?? "?")"
            let remote = "\(self.remoteName ?? "?") \(self.remoteVersion ?? "?")"
            let message = "Handshake Failed: Incompatible Wired protocol — local=\(local) remote=\(remote)"
            Logger.error(message)
            throw P7SocketError.handshakeFailed(message)
        }

        // Same-major but different minor — trigger compat exchange.
        self.localCompatibilityCheck = (self.remoteVersion != self.spec.protocolVersion)

        if self.serialization == .BINARY {
            if let compression = response.enumeration(forField: "p7.handshake.compression") {
                clientCompression = P7Socket.Compression(rawValue: compression)
            }

            if let encryption = response.enumeration(forField: "p7.handshake.encryption") {
                clientCipher = P7Socket.CipherType(rawValue: encryption)
            }

            if let checksum = response.enumeration(forField: "p7.handshake.checksum") {
                clientChecksum = P7Socket.Checksum(rawValue: checksum)
            }
        }

        let message = P7Message(withName: "p7.handshake.server_handshake", spec: self.spec)
        // Peers older than 1.4 are answered with their own version, which is the one the session
        // uses. Up to 3.0 beta 23 they hang up on any other, a newer minor version included.
        let announced = remoteBuiltin < Self.directionalKeysVersion ? version : self.spec.builtinProtocolVersion
        message.addParameter(field: "p7.handshake.version", value: announced)
        message.addParameter(field: "p7.handshake.protocol.name", value: self.spec.protocolName)
        message.addParameter(field: "p7.handshake.protocol.version", value: self.spec.protocolVersion)

        if self.serialization == .BINARY {
            // compression
            if self.compression.contains(clientCompression) {
                self.compression = clientCompression
            } else {
                Logger.error("Compression not supported (\(clientCompression)), fallback to \(self.compressionFallback)")

                self.compression = self.compressionFallback
            }

            if self.compression != .NONE {
                message.addParameter(field: "p7.handshake.compression", value: self.compression.rawValue)
            }

            // cipher
            if self.cipherType.contains(clientCipher) {
                self.cipherType = clientCipher
            } else if clientCipher == .NONE {
                // Client explicitly requested no encryption but server requires it.
                // Reject with a clear error instead of silently upgrading the cipher.
                let msg = "Server requires encryption but client requested NONE. Please configure your client to use encryption."
                Logger.error(msg)
                throw P7SocketError.handshakeFailed(msg)
            } else {
                Logger.error("Encryption cipher not supported (\(clientCipher)), fallback to \(self.cipherTypeFallback)")
                self.cipherType = self.cipherTypeFallback
            }

            if self.cipherType != .NONE {
                message.addParameter(field: "p7.handshake.encryption", value: self.cipherType.rawValue)
            }

            // checksum
            if self.checksum.contains(clientChecksum) {
                self.checksum = clientChecksum
            } else {
                Logger.error("Checksum not supported (\(clientChecksum)), fallback to \(self.checksumFallback)")
                self.checksum = self.checksumFallback
            }

            if self.checksum != .NONE {
                message.addParameter(field: "p7.handshake.checksum", value: self.checksum.rawValue)
            }
        }

        if self.localCompatibilityCheck {
            message.addParameter(field: "p7.handshake.compatibility_check", value: true)
        }

        if !self.write(message) {
            throw P7SocketError.writeFailed()
        }

        try self.settleKeySchedule(clientVersion: version,
                                   serverVersion: self.spec.builtinProtocolVersion ?? "",
                                   clientProtocol: "\(remoteName) \(remoteVersion)",
                                   serverProtocol: "\(self.spec.protocolName ?? "") \(self.spec.protocolVersion ?? "")")

        let acknowledge = try self.readMessage(timeout: P7Socket.handshakeTimeout, enforceDeadline: true)

        if acknowledge.name != "p7.handshake.acknowledge" {
            let message = "Message should be 'p7.handshake.acknowledge', not '\(response.name ?? "unknown")'"
            Logger.error(message)
            throw P7SocketError.handshakeFailed(message)
        }

        if let remoteCompatibilityCheck = acknowledge.bool(forField: "p7.handshake.compatibility_check") {
            self.remoteCompatibilityCheck = remoteCompatibilityCheck
        } else {
            self.remoteCompatibilityCheck = false
        }
    }

    // MARK: - KEY EXCHANGE
    // P7 v1.2 key exchange flow (client side):
    //   1. Receive server_key {public_key}
    //   2. Setup ECDH cipher from server public key
    //   3. Send username_request {cipher.key, encrypted username}
    //   4. Receive server_challenge {encrypted stored_salt}
    //   5. Derive base_hash: SHA256(stored_salt || passwordData) if salt present, else passwordData
    //   6. Generate session_salt (32 random bytes)
    //   7. Compute saltedPasswordData = SHA256(session_salt || base_hash)
    //   8. Send client_key {ECDSA signature over saltedPasswordData+serverKey, session_salt}
    //   9. Receive acknowledge, verify server signature, derive final session keys
    // The steps of the exchange are kept in one function, in the order of the protocol, so that it can be read against the specification.
    // swiftlint:disable:next function_body_length cyclomatic_complexity
    private func connectKeyExchange() throws {
        // Held here to the end: the connection may be closed by another thread meanwhile.
        let ecdh = ECDH()
        self.ecdh = ecdh
        self.digest = Digest(type: .SHA2_256)

        // Step 1: receive server_key
        let serverKeyMsg = try self.readHandshakeReply()
        if serverKeyMsg.name != "p7.encryption.server_key" {
            let message = "Message should be 'p7.encryption.server_key', not '\(serverKeyMsg.name ?? "unknown")'"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        guard let serverPublicKey = serverKeyMsg.data(forField: "p7.encryption.public_key") else {
            let message = "Message has no 'p7.encryption.public_key' field"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }

        // P7 1.5: the server's one-time ML-KEM key, and what its identity keys sign.
        let hybrid = self.negotiatesHybridKeyExchange
        var kemPublicKey = Data()
        var postQuantumIdentityKey = Data()
        var identitySignedData = serverPublicKey
        if hybrid {
            guard let key = serverKeyMsg.data(forField: "p7.encryption.kem_public_key"),
                  WiredMLKEM768.isValidPublicKey(key) else {
                let message = "Server announced P7 1.5 without a valid post-quantum key"
                Logger.error(message)
                throw P7SocketError.keyExchangeFailed(message)
            }
            kemPublicKey = key
            postQuantumIdentityKey = serverKeyMsg.data(forField: "p7.encryption.server_identity_pq_key") ?? Data()
            identitySignedData = Self.serverKeySignedData(
                ecdhKey: serverPublicKey, kemKey: kemPublicKey,
                identityKey: serverKeyMsg.data(forField: "p7.encryption.server_identity_key") ?? Data(),
                postQuantumIdentityKey: postQuantumIdentityKey)

            if !postQuantumIdentityKey.isEmpty {
                // A public key proves nothing by itself: only its signature over this session's
                // keys shows that the peer holds it.
                guard let signature = serverKeyMsg.data(forField: "p7.encryption.server_identity_pq_sig"),
                      WiredMLDSA65.isValidSignature(signature, for: identitySignedData,
                                                    context: Self.postQuantumIdentityContext,
                                                    publicKey: postQuantumIdentityKey) else {
                    let message = "Server post-quantum identity signature missing or invalid — possible MITM"
                    Logger.error(message)
                    throw P7SocketError.keyExchangeFailed(message)
                }
                self.serverPostQuantumFingerprint = ServerIdentity.computeFingerprint(postQuantumIdentityKey)
            }
        }
        if let handler = self.postQuantumTrustHandler, !handler(self.serverPostQuantumFingerprint) {
            let message = "Server post-quantum identity rejected (fingerprint: \(self.serverPostQuantumFingerprint ?? "none"))"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }

        // SECURITY (A_009): TOFU — verify server identity if provided
        if let trustHandler = self.serverTrustHandler {
            let strictIdentity = serverKeyMsg.bool(forField: "p7.encryption.strict_identity") ?? true
            var fingerprint = ""

            if let identityKeyData = serverKeyMsg.data(forField: "p7.encryption.server_identity_key") {
                // The identity key is public: only its signature over this session's key shows
                // that the peer holds it. Without one, anybody could present that key.
                guard let sigData = serverKeyMsg.data(forField: "p7.encryption.server_identity_sig"),
                      let identityPubKey = try? P256.Signing.PublicKey(rawRepresentation: identityKeyData),
                      let ecdsaSig = try? P256.Signing.ECDSASignature(rawRepresentation: sigData),
                      identityPubKey.isValidSignature(ecdsaSig, for: identitySignedData) else {
                    let message = "Server identity signature missing or invalid — possible MITM"
                    Logger.error(message)
                    throw P7SocketError.keyExchangeFailed(message)
                }
                fingerprint = ServerIdentity.computeFingerprint(identityKeyData)
            }

            // A server presenting no identity is reported with an empty fingerprint, so that
            // the caller notices when a server it knows stops proving who it is.
            if !trustHandler(fingerprint, false, strictIdentity) {
                let message = "Server identity rejected by trust handler (fingerprint: \(fingerprint.isEmpty ? "none" : fingerprint))"
                Logger.error(message)
                throw P7SocketError.keyExchangeFailed(message)
            }
        }

        // Step 2: setup cipher from ECDH shared secret
        guard let serverSharedSecret = ecdh.computeSecret(withPublicKey: serverPublicKey) else {
            let message = "Cannot compute shared secret"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        // P7 1.5: a second secret, for the server's ML-KEM key, enters every key from here on.
        var kemCiphertext: Data?
        if hybrid {
            guard let ownPublicKey = ecdh.publicKeyData(),
                  let encapsulated = try? WiredMLKEM768.encapsulate(to: kemPublicKey) else {
                let message = "Cannot encapsulate to the server's post-quantum key"
                Logger.error(message)
                throw P7SocketError.keyExchangeFailed(message)
            }
            ecdh.addPostQuantumSecret(encapsulated.sharedSecret,
                                      binding: Self.hybridBinding(kemKey: kemPublicKey, ciphertext: encapsulated.ciphertext,
                                                                  serverKey: serverPublicKey, clientKey: ownPublicKey))
            kemCiphertext = encapsulated.ciphertext
            self.usesPostQuantumKeyExchange = true
        }
        guard let ecdhSaltData = serverSharedSecret.data(using: .utf8),
              let (derivedKey, derivedIV) = ecdh.derivedKey(withSalt: ecdhSaltData,
                                                             andIVofLength: Cipher.IVlength(forCipher: self.cipherType)) else {
            let message = "Cannot derive key from shared secret"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        do {
            self.sslCipher = try self.sessionCipher(key: derivedKey, iv: derivedIV, salt: ecdhSaltData, stage: "first", isClient: true)
        } catch let error {
            let message = "Cipher cannot be created: \(error)"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }

        // Keep the raw password for deferred hashing: the hash algorithm (SHA1 vs SHA256) is
        // determined only after receiving the server_challenge in step 4.
        let rawPassword: String = self.password ?? ""

        guard let ecdsa = ECDSA(privateKey: try self.proofKey(key: derivedKey, salt: ecdhSaltData)) else {
            let message = "Cannot init ECDSA"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }

        // Step 3: send username_request {cipher.key, encrypted username}
        guard var clientPublicKey = ecdh.publicKeyData() else {
            let message = "Cannot read client public key"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        guard let usernameBytes = self.username.data(using: .utf8),
              let encryptedUsername = try? self.sslCipher.encrypt(data: usernameBytes) else {
            let message = "Cannot encrypt username"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        clientPublicKey.append(ecdsa.publicKey.rawRepresentation)

        let usernameRequest = P7Message(withName: "p7.encryption.username_request", spec: self.spec)
        usernameRequest.addParameter(field: "p7.encryption.cipher.key", value: clientPublicKey.base64EncodedData())
        usernameRequest.addParameter(field: "p7.encryption.username", value: encryptedUsername)
        if let kemCiphertext {
            usernameRequest.addParameter(field: "p7.encryption.kem_ciphertext", value: kemCiphertext)
        }
        _ = self.write(usernameRequest)

        // The server keys its checksums as soon as it has read the request: so must the client,
        // or a keyed checksum never matches on the reply.
        try self.installSessionDigests(key: derivedKey, salt: ecdhSaltData, stage: "first", isClient: true)

        // Step 4: receive server_challenge {encrypted stored_salt}
        let challengeMsg = try self.readHandshakeReply()
        if challengeMsg.name != "p7.encryption.server_challenge" {
            let message = "Message should be 'p7.encryption.server_challenge', not '\(challengeMsg.name ?? "unknown")'"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }

        // Step 5: derive base_hash
        // Check whether the server flagged this as a legacy SHA1 account (migrated from Wired 2.5).
        // If so, hash the password with SHA1; otherwise use SHA256.
        let isLegacy = challengeMsg.bool(forField: "p7.encryption.legacy_password") ?? false
        let hashedPassword: String = isLegacy
            ? (rawPassword.isEmpty ? "".sha1() : rawPassword.sha1())
            : (rawPassword.isEmpty ? "".sha256() : rawPassword.sha256())
        let passwordData = hashedPassword.data(using: .utf8)!
        if isLegacy { self.isLegacyAuth = true }

        // If server provided a per-user stored_salt, derive: SHA256(storedSalt || hashedPassword.utf8).
        // We replicate that derivation so both sides produce the same proof value.
        let baseHashData: Data
        if let encryptedStoredSalt = challengeMsg.data(forField: "p7.encryption.stored_salt"),
           let storedSaltData = try? self.sslCipher.decrypt(data: encryptedStoredSalt),
           !storedSaltData.isEmpty {
            var combined = storedSaltData
            combined.append(passwordData)
            baseHashData = combined.sha256().toHexString().data(using: .utf8)!
        } else {
            baseHashData = passwordData
        }

        // Step 6-7: generate session_salt and derive saltedPasswordData
        var rng = SystemRandomNumberGenerator()
        let sessionSalt = Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &rng) })

        var saltedInput = sessionSalt
        saltedInput.append(baseHashData)
        let saltedPasswordData = saltedInput.sha256().toHexString().data(using: .utf8)!

        var clientPassword1 = saltedPasswordData
        clientPassword1.append(serverPublicKey)
        clientPassword1 = clientPassword1.sha256().toHexString().data(using: .utf8)!

        var clientPassword2 = serverPublicKey
        clientPassword2.append(saltedPasswordData)
        clientPassword2 = clientPassword2.sha256().toHexString().data(using: .utf8)!

        // Step 8: send client_key {signature, session_salt}
        guard let passwordSignature = ecdsa.sign(data: clientPassword1) else {
            let message = "Cannot sign client password"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        let clientKeyMsg = P7Message(withName: "p7.encryption.client_key", spec: self.spec)
        clientKeyMsg.addParameter(field: "p7.encryption.client_password", value: try self.sealedProof(passwordSignature))
        clientKeyMsg.addParameter(field: "p7.encryption.password_salt", value: sessionSalt)
        _ = self.write(clientKeyMsg)


        // Step 9: receive acknowledge, verify server signature
        let acknowledgeMsg: P7Message
        do {
            acknowledgeMsg = try self.readHandshakeReply()
        } catch let error as Socket.Error where error.errno == ECONNRESET {
            // The connection was closed on the proof: a wrong password is told in no other way.
            self.rejectedPassword = true
            throw error
        }
        if acknowledgeMsg.name == "p7.encryption.authentication_error" {
            self.rejectedPassword = true
            let message = "Authentication failed for '\(self.username)'"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        if acknowledgeMsg.name != "p7.encryption.acknowledge" {
            let message = "Message should be 'p7.encryption.acknowledge', not '\(acknowledgeMsg.name ?? "unknown")'"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        guard let sealedServerPassword = acknowledgeMsg.data(forField: "p7.encryption.server_password") else {
            let message = "Message has no 'p7.encryption.server_password' field"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        let serverPasswordSignature = try self.openedProof(sealedServerPassword)
        if !ecdsa.verify(data: clientPassword2, withSignature: serverPasswordSignature) {
            let message = "Server password mismatch for '\(self.username)' during key exchange"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }

        // Derive final session keys from clientPassword2
        guard let (derivedKey2, derivedIV2) = ecdh.derivedKey(withSalt: clientPassword2,
                                                                andIVofLength: Cipher.IVlength(forCipher: self.cipherType)) else {
            let message = "Cannot derive final session key"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        try self.installSessionDigests(key: derivedKey2, salt: clientPassword2, stage: "final", isClient: true)
        self.installExportSecret(salt: clientPassword2)
        do {
            self.sslCipher = try self.sessionCipher(key: derivedKey2, iv: derivedIV2, salt: clientPassword2, stage: "final", isClient: true)
        } catch let error {
            let message = "Cipher cannot be created: \(error)"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        self.encryptionEnabled = true
    }

    // P7 v1.2 key exchange flow (server side):
    //   1. Send server_key {public_key}
    //   2. Receive username_request {cipher.key, encrypted username} — setup ECDH cipher
    //   3. Look up per-user stored_salt; send server_challenge {encrypted stored_salt}
    //   4. Receive client_key {ECDSA signature, session_salt}
    //   5. Derive base_hash (mirror client): SHA256(storedSalt || passwordData) if salt present
    //   6. Derive saltedPasswordData = SHA256(session_salt || base_hash), verify ECDSA
    //   7. Send acknowledge {server ECDSA signature over reversed proof}, derive final session keys
    // The steps of the exchange are kept in one function, in the order of the protocol, so that it can be read against the specification.
    // swiftlint:disable:next function_body_length cyclomatic_complexity
    private func acceptKeyExchange(timeout: Int) throws {
        // Step 1: send server_key
        // Held here to the end: the connection may be closed by another thread meanwhile.
        let ecdh = ECDH()
        self.ecdh = ecdh
        self.digest = Digest(type: .SHA2_256)

        guard let serverPublicKey = ecdh.publicKeyData() else {
            let message = "Failed to generate ECDH public key"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        let serverKeyMsg = P7Message(withName: "p7.encryption.server_key", spec: self.spec)
        serverKeyMsg.addParameter(field: "p7.encryption.public_key", value: serverPublicKey)

        // P7 1.5: a one-time ML-KEM key. Its fields only go to a peer that announced 1.5, an
        // older one would stop reading the message at the first field it does not know.
        let hybrid = self.negotiatesHybridKeyExchange
        var kemPublicKey = Data()
        if hybrid {
            guard let kemKey = try? WiredMLKEM768.PrivateKey() else {
                let message = "Failed to generate the post-quantum key"
                Logger.error(message)
                throw P7SocketError.keyExchangeFailed(message)
            }
            self.kemPrivateKey = kemKey
            kemPublicKey = kemKey.publicKey
        }

        // SECURITY (A_009): Attach persistent identity key + signature for TOFU
        if let identity = self.identityProvider {
            let postQuantumIdentityKey = hybrid ? (identity.postQuantumIdentityPublicKey ?? Data()) : Data()
            let signedData = hybrid
                ? Self.serverKeySignedData(ecdhKey: serverPublicKey, kemKey: kemPublicKey,
                                           identityKey: identity.identityPublicKey,
                                           postQuantumIdentityKey: postQuantumIdentityKey)
                : serverPublicKey
            serverKeyMsg.addParameter(field: "p7.encryption.server_identity_key",
                                      value: identity.identityPublicKey)
            if let sig = identity.signWithIdentity(data: signedData) {
                serverKeyMsg.addParameter(field: "p7.encryption.server_identity_sig", value: sig)
            }
            serverKeyMsg.addParameter(field: "p7.encryption.strict_identity",
                                      value: identity.strictIdentity)
            if hybrid {
                serverKeyMsg.addParameter(field: "p7.encryption.kem_public_key", value: kemPublicKey)
            }
            if !postQuantumIdentityKey.isEmpty {
                guard let signature = identity.signWithPostQuantumIdentity(data: signedData) else {
                    let message = "Failed to sign with the post-quantum identity key"
                    Logger.error(message)
                    throw P7SocketError.keyExchangeFailed(message)
                }
                serverKeyMsg.addParameter(field: "p7.encryption.server_identity_pq_key", value: postQuantumIdentityKey)
                serverKeyMsg.addParameter(field: "p7.encryption.server_identity_pq_sig", value: signature)
            }
        } else if hybrid {
            serverKeyMsg.addParameter(field: "p7.encryption.kem_public_key", value: kemPublicKey)
        }

        if !self.write(serverKeyMsg) {
            let message = "Failed to send server public key"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }

        // Step 2: receive username_request {cipher.key, encrypted username}
        let usernameRequestMsg = try self.readMessage(timeout: P7Socket.handshakeTimeout, enforceDeadline: true)
        if usernameRequestMsg.name != "p7.encryption.username_request" {
            let message = "Message should be 'p7.encryption.username_request', not '\(usernameRequestMsg.name ?? "unknown")'"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        guard let combinedBase64Keys = usernameRequestMsg.data(forField: "p7.encryption.cipher.key"),
              let combinedKeys = Data(base64Encoded: combinedBase64Keys) else {
            let message = "Client public key not found in username_request"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        let clientPublicKey = combinedKeys.dropLast(64)
        if clientPublicKey.count != 132 {
            let message = "Invalid public key length in username_request"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        let publicSigningKey = combinedKeys.dropFirst(132)
        if publicSigningKey.count != 64 {
            let message = "Invalid signing key length in username_request"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }

        // Setup ECDH cipher from client's public key (needed to decrypt username)
        guard let serverSharedSecret = ecdh.computeSecret(withPublicKey: clientPublicKey) else {
            let message = "Cannot compute shared secret"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        // P7 1.5: the secret the client encapsulated for our one-time key enters every key.
        if hybrid {
            defer { self.kemPrivateKey = nil }
            guard let kemKey = self.kemPrivateKey,
                  let ciphertext = usernameRequestMsg.data(forField: "p7.encryption.kem_ciphertext"),
                  let kemSecret = try? kemKey.decapsulate(ciphertext) else {
                let message = "Post-quantum ciphertext missing or invalid in username_request"
                Logger.error(message)
                throw P7SocketError.keyExchangeFailed(message)
            }
            ecdh.addPostQuantumSecret(kemSecret,
                                      binding: Self.hybridBinding(kemKey: kemPublicKey, ciphertext: ciphertext,
                                                                  serverKey: serverPublicKey, clientKey: Data(clientPublicKey)))
            self.usesPostQuantumKeyExchange = true
        }
        guard let ecdhSaltData = serverSharedSecret.data(using: .utf8),
              let (derivedKey, derivedIV) = ecdh.derivedKey(withSalt: ecdhSaltData,
                                                             andIVofLength: Cipher.IVlength(forCipher: self.cipherType)) else {
            let message = "Cannot derive key from shared secret"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        do {
            self.sslCipher = try self.sessionCipher(key: derivedKey, iv: derivedIV, salt: ecdhSaltData, stage: "first", isClient: false)
        } catch let error {
            let message = "Cipher cannot be created: \(error)"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        try self.installSessionDigests(key: derivedKey, salt: ecdhSaltData, stage: "first", isClient: false)

        // Decrypt username
        guard let encryptedUsernameData = usernameRequestMsg.data(forField: "p7.encryption.username"),
              let usernameData = try? self.sslCipher.decrypt(data: encryptedUsernameData),
              let username = usernameData.stringUTF8 else {
            let message = "Cannot decrypt username from username_request"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        self.username = username

        // Look up password and per-user stored salt
        if self.passwordProvider != nil {
            if let password = self.passwordProvider?.passwordForUsername(username: self.username) {
                self.password = password
            } else {
                // SECURITY (FINDING_A_014): Use dummy password to prevent username enumeration
                // via timing differences. Key exchange proceeds and fails at ECDSA verification,
                // matching the timing of a valid user with wrong password.
                self.password = UUID().uuidString.sha256()
            }
        } else {
            self.password = "".sha256()
        }
        // Per-user stored salt for base_hash derivation (nil = not yet assigned)
        let storedSalt = self.passwordProvider?.passwordSaltForUsername(username: self.username)

        // Detect legacy SHA1 accounts migrated from Wired 2.5 via the dedicated DB flag.
        let isLegacyUser = self.passwordProvider?.isLegacyUser(username: self.username) ?? false

        // Step 3: send server_challenge {encrypted stored_salt [, legacy_password flag]}
        let storedSaltBytes: Data = storedSalt.flatMap { $0.isEmpty ? nil : $0.data(using: .utf8) } ?? Data()
        guard let encryptedStoredSalt = try? self.sslCipher.encrypt(data: storedSaltBytes) else {
            let message = "Cannot encrypt stored_salt for server_challenge"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        let challengeMsg = P7Message(withName: "p7.encryption.server_challenge", spec: self.spec)
        challengeMsg.addParameter(field: "p7.encryption.stored_salt", value: encryptedStoredSalt)
        if isLegacyUser {
            challengeMsg.addParameter(field: "p7.encryption.legacy_password", value: true)
        }
        if !self.write(challengeMsg) {
            let message = "Failed to send server_challenge"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }

        // Step 4: receive client_key {signature, session_salt}
        let clientKeyMsg = try self.readMessage(timeout: P7Socket.handshakeTimeout, enforceDeadline: true)
        if clientKeyMsg.name != "p7.encryption.client_key" {
            let message = "Message should be 'p7.encryption.client_key', not '\(clientKeyMsg.name ?? "unknown")'"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        guard let sealedClientPassword = clientKeyMsg.data(forField: "p7.encryption.client_password") else {
            let message = "Message has no 'p7.encryption.client_password' field"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        let clientPasswordSignature = try self.openedProof(sealedClientPassword)

        // Step 5-6: derive base_hash then saltedPasswordData (mirror client derivation)
        let passwordData = self.password.data(using: .utf8)!
        let baseHashData: Data
        if !storedSaltBytes.isEmpty {
            // Mirror: base_hash = SHA256(storedSaltBytes || SHA256(plain).utf8)
            var combined = storedSaltBytes
            combined.append(passwordData)
            baseHashData = combined.sha256().toHexString().data(using: .utf8)!
        } else {
            baseHashData = passwordData
        }

        let saltedPasswordData: Data
        if let sessionSalt = clientKeyMsg.data(forField: "p7.encryption.password_salt") {
            var saltedInput = sessionSalt
            saltedInput.append(baseHashData)
            saltedPasswordData = saltedInput.sha256().toHexString().data(using: .utf8)!
        } else {
            saltedPasswordData = baseHashData
        }

        var serverPassword1Data = saltedPasswordData
        serverPassword1Data.append(serverPublicKey)
        serverPassword1Data = serverPassword1Data.sha256().toHexString().data(using: .utf8)!

        var serverPassword2Data = serverPublicKey
        serverPassword2Data.append(saltedPasswordData)
        serverPassword2Data = serverPassword2Data.sha256().toHexString().data(using: .utf8)!

        // Verify client ECDSA signature
        guard let ecdsa = ECDSA(publicKey: publicSigningKey) else {
            let message = "Cannot init ECDSA with public signing key"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        if !ecdsa.verify(data: serverPassword1Data, withSignature: clientPasswordSignature) {
            let message = "Password mismatch for '\(self.username)' during key exchange, ECDSA validation failed"
            Logger.error(message)
            self.rejectedPassword = true
            throw P7SocketError.keyExchangeFailed(message)
        }

        // Record whether this session used legacy SHA1 auth so the application layer can
        // skip the redundant wired.send_login password check and prompt for a password upgrade.
        if isLegacyUser { self.isLegacyAuth = true }

        // Step 7: send acknowledge {server ECDSA signature}
        guard let ecdsa2 = ECDSA(privateKey: try self.proofKey(key: derivedKey, salt: ecdhSaltData)) else {
            let message = "Cannot init ECDSA with private signing key"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        guard let serverPasswordSignature = ecdsa2.sign(data: serverPassword2Data) else {
            let message = "Cannot sign server password"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        let acknowledgeMsg = P7Message(withName: "p7.encryption.acknowledge", spec: self.spec)
        acknowledgeMsg.addParameter(field: "p7.encryption.server_password", value: try self.sealedProof(serverPasswordSignature))
        if !self.write(acknowledgeMsg) {
            let message = "Cannot write acknowledge message"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }

        // Derive final session keys from serverPassword2Data
        guard let (derivedKey2, derivedIV2) = ecdh.derivedKey(withSalt: serverPassword2Data,
                                                                andIVofLength: Cipher.IVlength(forCipher: self.cipherType)) else {
            let message = "Cannot derive final session key"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        try self.installSessionDigests(key: derivedKey2, salt: serverPassword2Data, stage: "final", isClient: false)
        self.installExportSecret(salt: serverPassword2Data)
        do {
            self.sslCipher = try self.sessionCipher(key: derivedKey2, iv: derivedIV2, salt: serverPassword2Data, stage: "final", isClient: false)
        } catch let error {
            let message = "Cipher cannot be created: \(error)"
            Logger.error(message)
            throw P7SocketError.keyExchangeFailed(message)
        }
        self.encryptionEnabled = true
    }

    // MARK: - COMPATIBILITY CHECK
    //
    // Originally an all-or-nothing reject-on-divergence handshake step. Now
    // a non-blocking spec exchange: each side ships its full XML spec, the
    // peer parses it, computes a `CompatibilityDiff` against its own spec,
    // and stores it on the socket for senders to consult. The status field
    // is preserved on the wire (always `true`) for backwards compatibility
    // with peers that still expect it. See COMPATIBILITY.md.
    private func sendCompatibilityCheck() throws {
        let message = P7Message(withName: "p7.compatibility_check.specification", spec: self.spec)

        message.addParameter(field: "p7.compatibility_check.specification", value: self.spec.xml!)

        _ = self.write(message)

        let response = try self.readHandshakeReply()

        if response.name != "p7.compatibility_check.status" {
            let message = "Message should be 'p7.compatibility_check.status', not '\(response.name ?? "unknown")'"
            Logger.error(message)
            throw P7SocketError.remoteCompatibilityFailed(message)
        }

        // We no longer treat `status == false` as a session-fatal error.
        // Peers running an older WiredSwift may still reject on divergence —
        // in that case the connection is closed by the peer regardless and
        // the read loop will surface the disconnect.
        if let status = response.bool(forField: "p7.compatibility_check.status"), status == false {
            Logger.warning("Peer reported spec incompatibility — proceeding anyway, behaviour will be gated by the local diff")
        }
    }

    private func receiveCompatibilityCheck() throws {
        let response = try self.readMessage(timeout: P7Socket.handshakeTimeout, enforceDeadline: true)

        if response.name != "p7.compatibility_check.specification" {
            let message = "Message should be 'p7.compatibility_check.specification', not '\(response.name ?? "unknown")'"
            Logger.error(message)
            throw P7SocketError.localCompatibilityFailed(message)
        }

        // Parse the peer's spec and compute a diff. We never reject the
        // session on divergence anymore — minor-version drift is expected.
        if let xml = response.string(forField: "p7.compatibility_check.specification"),
           let parsed = P7Spec.peerSpec(parsing: xml) {
            self.remoteSpec = parsed
            self.compatibilityDiff = CompatibilityDiff.diff(local: self.spec, remote: parsed)

            if !self.compatibilityDiff.isEmpty {
                Logger.info(
                    "Spec diff with peer: " +
                    "msgs unknown to remote=\(self.compatibilityDiff.messagesUnknownToRemote.count), " +
                    "msgs unknown to local=\(self.compatibilityDiff.messagesUnknownToLocal.count), " +
                    "fields unknown to remote=\(self.compatibilityDiff.fieldsUnknownToRemote.count), " +
                    "fields unknown to local=\(self.compatibilityDiff.fieldsUnknownToLocal.count)"
                )
            }
        } else {
            Logger.warning("Could not parse peer specification — falling back to optimistic peerKnows() semantics")
        }

        // Always reply `true` — the diff is now informational. The boolean
        // field is kept on the wire for compatibility with older peers that
        // would otherwise close the connection.
        let reply = P7Message(withName: "p7.compatibility_check.status", spec: self.spec)
        reply.addParameter(field: "p7.compatibility_check.status", value: true)
        _ = self.write(reply)
    }

    // MARK: - SESSION KEYS

    /// Decides between per-direction keys and the historical shared ones, once the handshake
    /// messages have been exchanged.
    private func settleKeySchedule(clientVersion: String, serverVersion: String, clientProtocol: String, serverProtocol: String) throws {
        self.receiveDigest = nil
        self.exportSecret = nil
        self.usesPostQuantumKeyExchange = false
        self.serverPostQuantumFingerprint = nil
        self.kemPrivateKey = nil
        if self.requiresPostQuantumKeyExchange && self.cipherType != .NONE && !self.negotiatesHybridKeyExchange {
            let message = "Peer speaks P7 \(self.negotiatedBuiltinProtocolVersion?.wireFormat ?? "?"), too old for the post-quantum key exchange"
            Logger.error(message)
            throw P7SocketError.handshakeFailed(message)
        }
        guard let negotiated = self.negotiatedBuiltinProtocolVersion, negotiated >= Self.directionalKeysVersion else {
            self.usesDirectionalKeys = false
            self.keyScheduleContext = nil
            if self.requiresDirectionalKeys && self.cipherType != .NONE {
                let message = "Peer speaks P7 \(self.negotiatedBuiltinProtocolVersion?.wireFormat ?? "?"), too old for per-direction keys"
                Logger.error(message)
                throw P7SocketError.handshakeFailed(message)
            }
            return
        }
        self.usesDirectionalKeys = true
        // Everything the keys depend on: a peer that was shown another negotiation derives others.
        let context = ["wired-p7-keys-1.4", clientVersion, serverVersion, clientProtocol, serverProtocol,
                       "\(self.cipherType.rawValue)", "\(self.compression.rawValue)", "\(self.checksum.rawValue)"]
        self.keyScheduleContext = context.joined(separator: "\u{1f}").data(using: .utf8)
    }

    private enum SessionKey { case cipher, checksum, proof }

    // MARK: - HYBRID KEY EXCHANGE

    /// Both peers announced a version that has the hybrid key exchange.
    private var negotiatesHybridKeyExchange: Bool {
        guard let negotiated = self.negotiatedBuiltinProtocolVersion else { return false }
        return negotiated >= Self.hybridKeyExchangeVersion
    }

    private static func lengthPrefixed(_ label: String, _ parts: [Data]) -> Data {
        var data = Data(label.utf8)
        for part in parts {
            var length = UInt32(part.count).bigEndian
            data.append(Data(bytes: &length, count: 4))
            data.append(part)
        }
        return data
    }

    /// What the server's identity keys sign from P7 1.5 on: every public value the server
    /// presents, so that none can be swapped, the identity keys themselves included.
    static func serverKeySignedData(ecdhKey: Data, kemKey: Data, identityKey: Data, postQuantumIdentityKey: Data) -> Data {
        lengthPrefixed("wired-p7-server-key-1.5", [ecdhKey, kemKey, identityKey, postQuantumIdentityKey])
    }

    /// Separates this use of the post-quantum identity key from any other.
    static let postQuantumIdentityContext = Data("wired-p7-identity".utf8)

    /// Ties the session keys to the public values of the exchange.
    static func hybridBinding(kemKey: Data, ciphertext: Data, serverKey: Data, clientKey: Data) -> Data {
        Data(SHA256.hash(data: lengthPrefixed("wired-p7-hybrid-binding", [kemKey, ciphertext, serverKey, clientKey])))
    }

    /// Key material of one stage of the key exchange, cut into its independent parts:
    /// cipher keys and nonce bases, then checksum keys, each for client to server then server
    /// to client, then the key of the password proof.
    private func sessionKeyMaterial(salt: Data, stage: String) throws -> (cipher: [(key: Data, iv: Data)], checksum: [Data], proof: Data)? {
        guard let context = self.keyScheduleContext else { return nil }
        let ivLength = Cipher.IVlength(forCipher: self.cipherType)
        let total = 2 * (32 + ivLength) + 2 * 32 + 32
        var info = context
        info.append(0x1f)
        info.append(Data(stage.utf8))
        guard let material = self.ecdh?.derivedKeyMaterial(withSalt: salt, info: info, count: total), material.count == total else {
            throw P7SocketError.keyExchangeFailed("Cannot derive session keys")
        }
        var offset = material.startIndex
        func take(_ count: Int) -> Data {
            defer { offset += count }
            return Data(material[offset..<(offset + count)])
        }
        let toServer = (key: take(32), iv: take(ivLength)), toClient = (key: take(32), iv: take(ivLength))
        return ([toServer, toClient], [take(32), take(32)], take(32))
    }

    private func sessionCipher(key: Data, iv: Data, salt: Data, stage: String, isClient: Bool) throws -> Cipher {
        guard let keys = try self.sessionKeyMaterial(salt: salt, stage: stage)?.cipher else {
            return try Cipher(cipher: self.cipherType, keyData: key, iv: iv)
        }
        let sending = keys[isClient ? 0 : 1], receiving = keys[isClient ? 1 : 0]
        return try Cipher(cipher: self.cipherType, sendKey: sending.key, sendIV: sending.iv, receiveKey: receiving.key, receiveIV: receiving.iv)
    }

    private func installSessionDigests(key: Data, salt: Data, stage: String, isClient: Bool) throws {
        guard let keys = try self.sessionKeyMaterial(salt: salt, stage: stage)?.checksum else {
            self.digest = Digest(type: self.checksum, key: key.hexEncodedString())
            self.receiveDigest = nil
            return
        }
        self.digest = Digest(type: self.checksum, key: keys[isClient ? 0 : 1].hexEncodedString())
        self.receiveDigest = Digest(type: self.checksum, key: keys[isClient ? 1 : 0].hexEncodedString())
    }

    private func installExportSecret(salt: Data) {
        guard var info = self.keyScheduleContext else { return }
        info.append(0x1f)
        info.append(Data("export".utf8))
        self.exportSecret = self.ecdh?.derivedKeyMaterial(withSalt: salt, info: info, count: 32)
    }

    /// 32 bytes that only the two ends of this session can compute, different for each session and
    /// each `label`, and that say nothing of the keys of the session. A signature that covers them
    /// is worth nothing on any other connection.
    ///
    /// `nil` before the key exchange is over, and with a peer older than P7 1.4.
    public func exportedKey(label: String) -> Data? {
        guard self.encryptionEnabled, let exportSecret else { return nil }
        return exportSecret.exportedKey(label: label)
    }

    /// Reads what the server answers while connecting. A server that stops answering in the
    /// middle of the exchange must not hold the caller for ever.
    private func readHandshakeReply() throws -> P7Message {
        try self.readMessage(timeout: self.handshakeReplyTimeout, enforceDeadline: true)
    }

    /// From P7 1.4 on the password proofs travel encrypted with the keys of the exchange: anyone
    /// who could read one could try passwords against it at leisure, without asking the server.
    private func sealedProof(_ proof: Data) throws -> Data {
        guard self.usesDirectionalKeys else { return proof }
        do {
            return try self.sslCipher.encrypt(data: proof)
        } catch {
            throw P7SocketError.keyExchangeFailed("Cannot encrypt the password proof")
        }
    }

    private func openedProof(_ sealed: Data) throws -> Data {
        guard self.usesDirectionalKeys else { return sealed }
        do {
            return try self.sslCipher.decrypt(data: sealed)
        } catch {
            throw P7SocketError.keyExchangeFailed("Cannot decrypt the password proof")
        }
    }

    /// Both peers build the same key here: the proof it signs shows knowledge of the password.
    private func proofKey(key: Data, salt: Data) throws -> Data {
        try self.sessionKeyMaterial(salt: salt, stage: "first")?.proof ?? key
    }

    // MARK: - CHECKSUM
    private func checksumData(_ data: Data, received: Bool = false) throws -> Data {
        if received, let receiveDigest = self.receiveDigest {
            return try receiveDigest.authenticate(data: data)
        }
        if self.digest != nil {
            return try self.digest.authenticate(data: data)
        }

        return try Digest(type: .SHA2_256).authenticate(data: data)
    }

    private func configureChecksum() {
        // AEAD already authenticates; checksum here is redundant (and currently over ciphertext)
        if cipherProvidesIntegrity {
            self.checksumEnabled = false
        } else {
            self.checksumEnabled = (self.checksum != .NONE)
        }
    }

    /// Returns the byte length of the authentication tag for the given checksum type.
    ///
    /// - Parameter type: The negotiated `Checksum` variant.
    /// - Returns: Tag length in bytes (e.g. 32 for SHA2-256, 48 for SHA2-384), or 0 for `.NONE`.
    public func checksumLength(_ type: Checksum) -> Int {
        if type == .SHA2_256 {
            sha2_256DigestLength

        } else if type == .SHA2_384 {
            sha2_384DigestLength

        } else if type == .SHA3_256 {
            sha3_256DigestLength

        } else if type == .SHA3_384 {
            sha3_384DigestLength

        } else if type == .HMAC_256 {
            hmac_256DigestLength

        } else if type == .HMAC_384 {
            hmac_384DigestLength

        } else {
            0
        }
    }

    // MARK: - COMPRESSION
    private func configureCompression() {
        if self.compression != .NONE {
            self.compressionEnabled = true

        } else {
            self.compressionEnabled = false
        }
    }

    private func compress(_ data: Data) throws -> Data {
        if compression == .DEFLATE {
            if let out = data.deflate() {
                return out
            }
        } else if compression == .LZFSE {
            if let out = data.compress(withAlgorithm: .lzfse) {
                return out
            }

        } else if compression == .LZ4 {
            return encodeLZ4StoreFrame(data)

        } else if compression == .NONE {
            return data
        }
        Logger.error("Compression encode failed for \(compression). input=\(compressionPreview(data))")
        throw P7SocketError.inflateError
    }

    private func decompress(_ data: Data) throws -> Data {
        let limit = Int(incomingLimit)
        switch compression {
        case .NONE:
            return data
        case .DEFLATE:
            if let out = BoundedDecompression.decompress(data, algorithm: .deflate, limit: limit) { return out }
        case .LZFSE:
            if let out = BoundedDecompression.decompress(data, algorithm: .lzfse, limit: limit) { return out }
        case .LZ4:
            if let out = decodeLZ4StoreFrame(data) { return out }
            if let out = BoundedDecompression.decompress(data, algorithm: .lz4, limit: limit) { return out }
        default:
            break
        }
        Logger.error("Compression decode failed for \(compression), or its result exceeds \(limit) bytes. input=\(compressionPreview(data))")
        throw P7SocketError.deflateError
    }

    // MARK: -

    private func handleConnectionError(_ error: Error) {
        if let socketError = error as? Socket.Error {
            self.errors.append(
                WiredError(withTitle: "Socket Error",
                           message: socketError.description)
            )
            Logger.error(socketError.description)
        } else {
            self.errors.append(
                WiredError(withTitle: "Connection Error",
                           message: error.localizedDescription)
            )
            Logger.error(error.localizedDescription)
        }
    }

    // MARK: -

    /// Returns the remote peer's IP address as a string (IPv4 or IPv6).
    ///
    /// - Returns: Dotted-decimal IPv4 or colon-separated IPv6 string, or `nil` on failure.
    public func getClientIP() -> String? {
        return withOpenSocket { $0.peerIPAddress() } ?? nil
    }

    /// Returns the remote peer's hostname via reverse DNS, falling back to the IP address.
    ///
    /// - Returns: Hostname string, or `nil` on failure.
    public func getClientHostname() -> String? {
        return withOpenSocket { $0.peerIPAddress() } ?? nil
    }

    /// Returns the local socket address as a numeric IP string.
    ///
    /// - Returns: Numeric IP of the local end of the connection, or `nil` on failure.
    public func clientAddress() -> String? {
        return socket?.localIPAddress()
    }
}
