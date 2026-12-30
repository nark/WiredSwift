import Crypto
import Foundation
import WiredSwift

/// Who wrote a thread or a post that goes from one server to another.
struct RemoteAuthor: Equatable {
    /// Name of the server they are a user of. `nil` for the one that has the board.
    var server: String?
    /// Login recorded at the origin. It never leaves it.
    var login = ""
    /// On the server that reads: number of the account of one of its users, according to the other one. It
    /// proves nothing: see `FederationController.verify`.
    private(set) var claimed: Int64?
    /// The same once verified: they did write there under this identifier.
    var user: Int64?
    /// What is shown is not what they sent: it was changed on the server that has the board.
    var isChanged = false

    /// - Parameter peer: Fingerprint of the server this is for. Its own users are named to it by the
    ///   identifier it gave them; the others by the name of their server.
    func write(to message: P7Message, for peer: String) {
        if let id = RemoteLogin(login), id.server == peer {
            message.addParameter(field: "wired.federation.author_id", value: id.author)
        } else if let server {
            message.addParameter(field: "wired.federation.author", value: LinkLimits.line(server))
        }
    }

    /// - Parameter seal: What identifiers were made with here for the server that says this.
    init(from message: P7Message, seal: AuthorSeal?) {
        claimed = message.data(forField: "wired.federation.author_id").flatMap { seal?.user($0) }
        server = message.string(forField: "wired.federation.author").map { LinkLimits.line($0) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    init(server: String? = nil, login: String = "") {
        self.server = server
        self.login = login
    }
}

/// The login under which the origin records what a user of a linked server writes. No account can have
/// it: it begins with a reserved name.
struct RemoteLogin: Equatable {
    /// Fingerprint of the server they are a user of: it stays when the link is made again.
    let server: String
    /// The identifier that server gave them.
    let author: Data

    init(server: String, author: Data) {
        self.server = server
        self.author = author
    }

    init?(_ login: String) {
        let parts = login.split(separator: ":")
        guard parts.count == 3, parts[0] == "peer", let author = Data(hexadecimal: String(parts[2])) else { return nil }
        self.init(server: String(parts[1]), author: author)
    }

    var login: String { Self.prefix(server) + author.hexadecimal }

    static func prefix(_ server: String) -> String { "peer:" + server + ":" }
}

/// The identifier of a thread or a post that a linked server submits. Its proposal is not taken as it is: it could be
/// that of something on a third server, and stand in its way. Both ends find the same one.
enum SubmissionIdentifier {
    /// - Parameter fingerprint: That of the identity of the server that submits.
    /// - Parameter proposal: `wired.federation.submission`, in lower case.
    static func derived(from proposal: String, of fingerprint: String) -> String {
        var bytes = Array(SHA256.hash(data: Data("wired-federation-submission\u{0}\(fingerprint)\u{0}\(proposal)".utf8)).prefix(16))
        // As RFC 9562 wants for one that is made in one's own way.
        bytes[6] = bytes[6] & 0x0F | 0x80
        bytes[8] = bytes[8] & 0x3F | 0x80
        return NSUUID(uuidBytes: bytes).uuidString.lowercased()
    }
}

/// Makes the identifiers that stand for the accounts of this server towards a linked one, and reads
/// them back: it alone can. They hold the number of the account, which stays when the login changes and
/// is never given to another account.
struct AuthorSeal {
    static let length = 24

    private let key: SymmetricKey

    init(secret: Data) { key = SymmetricKey(data: secret) }

    init(identity: ServerIdentity, peer: String) {
        self.init(secret: identity.secret(for: "federation-author:" + peer))
    }

    func id(of user: Int64) -> Data {
        let number = withUnsafeBytes(of: user.bigEndian) { Data($0) }
        let tag = self.tag("tag", number)
        return tag + zip(number, self.tag("number", tag)).map { $0 ^ $1 }
    }

    /// `nil` for an identifier that was not made here.
    func user(_ id: Data) -> Int64? {
        guard id.count == Self.length else { return nil }
        let tag = Data(id.prefix(16))
        let number = Data(zip(id.suffix(8), self.tag("number", tag)).map { $0 ^ $1 })
        guard zip(tag, self.tag("tag", number)).reduce(0, { $0 | ($1.0 ^ $1.1) }) == 0 else { return nil }
        return number.reduce(Int64(0)) { $0 << 8 | Int64($1) }
    }

    /// Stands for the session of somebody who shares the account of the visitors with others.
    func visitor(_ session: UInt32) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data("visitor \(Self.run) \(session)".utf8), using: key))
    }

    /// The numbers of the sessions begin again with each start of the server.
    private static let run = UUID().uuidString

    private func tag(_ use: String, _ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(use.utf8) + data, using: key).prefix(16))
    }
}

extension Data {
    var hexadecimal: String { map { String(format: "%02x", $0) }.joined() }

    init?(hexadecimal text: String) {
        let digits = Array(text.utf8)
        guard digits.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let high = Character(UnicodeScalar(digits[index])).hexDigitValue,
                  let low = Character(UnicodeScalar(digits[index + 1])).hexDigitValue else { return nil }
            bytes.append(UInt8(high << 4 | low))
        }
        self.init(bytes)
    }
}
