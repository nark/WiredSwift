import Foundation
import WiredSwift

/// Why a linked server, or one to link with, could not be talked to.
enum LinkFailure: Error {
    /// Nobody answers there, or not in time.
    case unreachable
    /// It answers, and refuses the number or the secret.
    case refused
    /// Another server answers there.
    case identityMismatch
    /// It is older than Wired 3.6 or P7 1.5.
    case tooOld
}

/// Opens a session with another server.
enum LinkConnection {
    /// First version of Wired with links between servers.
    static let firstVersion = ProtocolVersion(major: 3, minor: 6)

    static func isRecent(_ socket: P7Socket) -> Bool {
        guard let version = ProtocolVersion(socket.remoteVersion ?? "") else { return false }
        return version >= firstVersion
    }

    /// - Parameter prepare: Given the connection before it opens, to be able to end it from elsewhere.
    static func open(_ address: ServerAddress, as identifier: ReservedIdentifier, password: String, expecting fingerprints: ServerFingerprints,
                     spec: P7Spec, prepare: (P7Socket) -> Void = { _ in }) throws -> P7Socket {
        let socket = P7Socket(hostname: address.host, port: address.port, spec: spec)
        socket.username = identifier.name
        socket.password = password
        socket.cipherType = .ECDH_CHACHA20_POLY1305
        socket.compression = .LZ4
        socket.checksum = .HMAC_256
        socket.connectTimeout = FederationTiming.current.connect
        socket.handshakeReplyTimeout = FederationTiming.current.reply
        socket.incomingMessageLimit = LinkLimits.message
        socket.longestStall = FederationTiming.current.stall
        socket.requiresPostQuantumKeyExchange = true
        // Both are checked before the number or the password are sent.
        var isExpected = true
        socket.postQuantumTrustHandler = { shown in
            isExpected = isExpected && shown?.lowercased() == fingerprints.postQuantum
            return isExpected
        }
        socket.serverTrustHandler = { shown, _, _ in
            isExpected = isExpected && shown.lowercased() == fingerprints.identity
            return isExpected
        }
        prepare(socket)

        do {
            try socket.connect()
        } catch {
            if !isExpected { throw LinkFailure.identityMismatch }
            if socket.remoteVersion != nil, !isRecent(socket) { throw LinkFailure.tooOld }
            throw socket.rejectedPassword ? LinkFailure.refused : LinkFailure.unreachable
        }
        guard isRecent(socket), socket.usesPostQuantumKeyExchange else {
            socket.disconnect()
            throw LinkFailure.tooOld
        }
        return socket
    }
}

/// The delays of the links. The tests shorten them.
struct FederationTiming {
    static var current = FederationTiming()

    /// To reach a server.
    var connect: TimeInterval = 10
    /// For it to answer, at each step.
    var reply: TimeInterval = 20
    /// For it to call back and make the link.
    var linking: TimeInterval = 90
    /// Before a new attempt: doubles each time, up to the longest.
    var firstRetry: TimeInterval = 1
    var longestRetry: TimeInterval = 300
    /// Before a new attempt with a server that refuses. It closes the connection, as one that restarts at that
    /// moment does: only after a few of these is it left alone for longer.
    var refusedRetry: TimeInterval = 3600
    var longestRefusedRetry: TimeInterval = 86400
    var ping: TimeInterval = 60
    /// Without a word from the other server, its connection is dead.
    var silence: TimeInterval = 180
    /// A cut shorter than this is not shown to the users.
    var grace: TimeInterval = 15
    /// For the text of a thread to come.
    var thread: TimeInterval = 10
    /// A server that reads nothing of what it is sent for so long is no longer waited for.
    var stall: TimeInterval = 30
    /// The same for a file: its own user may read slowly, or not at all for a moment.
    var transferStall: TimeInterval = 150
    /// How many messages of a linked server are read each second, and how many each client is sent for it.
    var reading = 100.0
    var telling = 20.0
}

extension P7Message {
    func add(_ proof: LinkProof) {
        addParameter(field: "wired.federation.identity_key", value: proof.identityKey)
        addParameter(field: "wired.federation.identity_pq_key", value: proof.postQuantumIdentityKey)
        addParameter(field: "wired.federation.identity_sig", value: proof.signature)
        addParameter(field: "wired.federation.identity_pq_sig", value: proof.postQuantumSignature)
    }

    var linkProof: LinkProof? {
        guard let key = data(forField: "wired.federation.identity_key"), let postQuantumKey = data(forField: "wired.federation.identity_pq_key"),
              let signature = data(forField: "wired.federation.identity_sig"),
              let postQuantumSignature = data(forField: "wired.federation.identity_pq_sig") else { return nil }
        return LinkProof(identityKey: key, postQuantumIdentityKey: postQuantumKey, signature: signature, postQuantumSignature: postQuantumSignature)
    }

    /// Name of the error of a `wired.error`.
    var errorName: String? {
        guard name == "wired.error", let code = enumeration(forField: "wired.error") else { return nil }
        return spec.errorsByName.first { Int($0.value.id) == Int(code) }?.key
    }
}

extension ServerIdentity {
    /// `nil` without a post-quantum identity, which links need.
    var fingerprints: ServerFingerprints? {
        postQuantumFingerprint.flatMap { ServerFingerprints(identity: fingerprint, postQuantum: $0) }
    }
}
