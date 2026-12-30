import Foundation
import Crypto

/// The two fingerprints a server is recognised by: its identity key and its post-quantum one.
public struct ServerFingerprints: Hashable, Sendable {
    /// SHA-256 of the P-256 identity key, 64 lowercase hexadecimal digits.
    public let identity: String
    /// SHA-256 of the ML-DSA-65 identity key, 64 lowercase hexadecimal digits.
    public let postQuantum: String

    public init?(identity: String, postQuantum: String) {
        let identity = identity.lowercased(), postQuantum = postQuantum.lowercased()
        guard Self.isFingerprint(identity), Self.isFingerprint(postQuantum) else { return nil }
        self.identity = identity
        self.postQuantum = postQuantum
    }

    private static func isFingerprint(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// What a server signs to say who it is on a session it opened to another server. P7 proves the
/// identity of the server that accepts; this proves that of the one that connects.
///
/// It names the purpose, who is asking whom and the session itself (`P7Socket.exportedKey`), so that
/// a signature cannot be used in the other direction, for another purpose, or on another connection.
public struct LinkStatement {
    public enum Purpose: String {
        /// Accepting an invitation.
        case link = "wired-federation-link"
        /// Coming back on a link that exists.
        case hello = "wired-federation-hello"
        /// Downloading one file.
        case download = "wired-federation-download"
    }

    let data: Data

    /// - Parameter details: What else the message says, for the signature to cover it.
    public init?(_ purpose: Purpose, from requester: ServerFingerprints, to recipient: ServerFingerprints,
                 session: P7Socket, details: [String]) {
        guard let sessionKey = session.exportedKey(label: purpose.rawValue) else { return nil }
        self.init(purpose, from: requester, to: recipient, sessionKey: sessionKey, details: details)
    }

    init(_ purpose: Purpose, from requester: ServerFingerprints, to recipient: ServerFingerprints, sessionKey: Data, details: [String]) {
        var data = Data()
        // Each part comes after its length: none can be mistaken for the end of another.
        func add(_ part: Data) {
            data.append(uint32: UInt32(part.count), bigEndian: true)
            data.append(part)
        }
        add(Data(purpose.rawValue.utf8))
        add(sessionKey)
        for text in ["from", requester.identity, requester.postQuantum, "to", recipient.identity, recipient.postQuantum] + details {
            add(Data(text.utf8))
        }
        self.data = data
    }
}

/// The identity keys of a server and their signatures of a `LinkStatement`.
public struct LinkProof {
    /// Separates this use of the post-quantum identity key from the one P7 makes of it.
    static let context = Data("wired-federation".utf8)

    public let identityKey: Data
    public let postQuantumIdentityKey: Data
    public let signature: Data
    public let postQuantumSignature: Data

    public init(identityKey: Data, postQuantumIdentityKey: Data, signature: Data, postQuantumSignature: Data) {
        self.identityKey = identityKey
        self.postQuantumIdentityKey = postQuantumIdentityKey
        self.signature = signature
        self.postQuantumSignature = postQuantumSignature
    }

    /// The fingerprints of the keys presented. They mean something once `proves` said yes.
    public var fingerprints: ServerFingerprints? {
        ServerFingerprints(identity: ServerIdentity.computeFingerprint(identityKey),
                           postQuantum: ServerIdentity.computeFingerprint(postQuantumIdentityKey))
    }

    /// Whether whoever signed holds both keys.
    public func proves(_ statement: LinkStatement) -> Bool {
        guard identityKey.count == 64, signature.count == 64,
              let key = try? P256.Signing.PublicKey(rawRepresentation: identityKey),
              let ecdsa = try? P256.Signing.ECDSASignature(rawRepresentation: signature),
              key.isValidSignature(ecdsa, for: statement.data) else { return false }
        return WiredMLDSA65.isValidSignature(postQuantumSignature, for: statement.data, context: Self.context,
                                             publicKey: postQuantumIdentityKey)
    }
}

extension Data {
    /// `P7Socket.exportedKey(label:)`, from the secret of the session. It is here because CryptoSwift,
    /// which `P7Socket` imports as well, has an `HMAC` of its own.
    func exportedKey(label: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(label.utf8), using: SymmetricKey(data: self)))
    }
}
