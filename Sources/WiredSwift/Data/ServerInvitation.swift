import Foundation
import Crypto

/// Where a server answers: "host", or "host:port" when the port is not the usual one.
public struct ServerAddress: Hashable, Sendable, CustomStringConvertible {
    public static let defaultPort = 4871

    public let host: String
    public let port: Int

    public init?(host: String, port: Int = ServerAddress.defaultPort) {
        let host = host.lowercased()
        // Names and IPv4 addresses. The letters of a name in another alphabet are written as DNS does.
        guard (1...253).contains(host.utf8.count), (1...65535).contains(port),
              host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0) }),
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                  (1...63).contains($0.utf8.count) && $0.first != "-" && $0.last != "-"
              }) else { return nil }
        self.host = host
        self.port = port
    }

    public init?(_ string: String) {
        let parts = string.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        switch parts.count {
        case 1:
            self.init(host: String(parts[0]))
        case 2:
            guard parts[1].utf8.count <= 5, parts[1].utf8.allSatisfy({ (48...57).contains($0) }), let port = Int(parts[1]) else { return nil }
            self.init(host: String(parts[0]), port: port)
        default:
            return nil
        }
    }

    public var description: String { port == Self.defaultPort ? host : "\(host):\(port)" }
}

/// An invitation to link two servers, as one administrator sends it to another.
///
/// It is written in two ways that say the same. `code` is made to be pasted: letters and digits only,
/// whose case does not matter, on one line. Spaces, line breaks and quotation marks that a mail or a
/// chat adds are ignored, and a mistake or a missing end is noticed. `url` is made to be clicked.
///
/// Whoever holds it can use it, once: it is a secret until then.
public struct ServerInvitation: Equatable, Sendable {
    /// Public number of the invitation.
    public let number: UUID
    /// The secret, 32 bytes.
    public let token: Data
    /// Where the server that invites answers.
    public let address: ServerAddress
    /// Who must answer there.
    public let fingerprints: ServerFingerprints
    /// Name of the server that invites, to show before accepting.
    public let name: String

    public static let tokenLength = 32
    private static let longestName = 128

    public init?(number: UUID, token: Data, address: ServerAddress, fingerprints: ServerFingerprints, name: String) {
        guard token.count == Self.tokenLength else { return nil }
        self.number = number
        self.token = token
        self.address = address
        self.fingerprints = fingerprints
        self.name = Self.shortened(name)
    }

    /// Reads a code or a link.
    public init?(_ text: String) {
        // Neither is longer than a page: what is pasted here may be anything.
        guard text.utf8.count <= 8192 else { return nil }
        if text.range(of: "://") != nil {
            self.init(url: text)
        } else {
            self.init(code: text)
        }
    }

    // MARK: - Code

    /// Says what follows, and its version. `1` is not a digit of the rest: it cannot be part of it.
    private static let prefix = "WIRED1"
    private static let checksumLength = 4

    /// "WIRED1", then in base 32 (RFC 4648, without padding): number (16 bytes), token (32), the two
    /// fingerprints (32 each), port (2, big endian), length of the host (1), host, length of the name
    /// (1), name in UTF-8, and the first 4 bytes of the SHA-256 of all that.
    public var code: String {
        var data = Data()
        withUnsafeBytes(of: number.uuid) { data.append(contentsOf: $0) }
        data.append(token)
        data.append(Self.bytes(ofHexadecimal: fingerprints.identity) ?? Data())
        data.append(Self.bytes(ofHexadecimal: fingerprints.postQuantum) ?? Data())
        data.append(contentsOf: [UInt8(address.port >> 8), UInt8(address.port & 0xff)])
        for text in [address.host, name] {
            data.append(UInt8(text.utf8.count))
            data.append(contentsOf: text.utf8)
        }
        data.append(contentsOf: Self.checksum(of: data))
        return Self.prefix + Self.base32(data)
    }

    private init?(code: String) {
        let kept = String(code.uppercased().unicodeScalars.filter { ("A"..."Z").contains($0) || ("0"..."9").contains($0) })
        guard let start = kept.range(of: Self.prefix), let data = Self.bytes(ofBase32: kept[start.upperBound...]),
              data.count > Self.checksumLength else { return nil }
        let bytes = [UInt8](data.dropLast(Self.checksumLength))
        guard [UInt8](data.suffix(Self.checksumLength)) == Self.checksum(of: Data(bytes)) else { return nil }

        var offset = 0
        func take(_ count: Int) -> [UInt8]? {
            guard bytes.count - offset >= count else { return nil }
            defer { offset += count }
            return Array(bytes[offset..<(offset + count)])
        }
        func takeText() -> String? {
            guard let length = take(1)?.first, let text = take(Int(length)) else { return nil }
            return String(bytes: text, encoding: .utf8)
        }
        guard let number = take(16), let token = take(Self.tokenLength), let identity = take(32), let postQuantum = take(32),
              let port = take(2), let host = takeText(), let name = takeText(), offset == bytes.count,
              let address = ServerAddress(host: host, port: Int(port[0]) << 8 | Int(port[1])),
              let fingerprints = ServerFingerprints(identity: Self.hexadecimal(identity), postQuantum: Self.hexadecimal(postQuantum)) else { return nil }
        self.init(number: NSUUID(uuidBytes: number) as UUID, token: Data(token), address: address, fingerprints: fingerprints, name: name)
    }

    // MARK: - Link

    /// `wired3://host:port/?invite=<number>.<token>&fp=<fingerprint>&fpq=<post-quantum fingerprint>&name=<name>`,
    /// the number and the token in hexadecimal.
    public var url: String {
        let digits = number.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        let name = self.name.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return "wired3://\(address)/?invite=\(digits).\(Self.hexadecimal(token))"
            + "&fp=\(fingerprints.identity)&fpq=\(fingerprints.postQuantum)&name=\(name)"
    }

    private init?(url: String) {
        guard let components = URLComponents(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(), scheme == "wired3" || scheme == "wired",
              components.user == nil, components.password == nil,
              let address = ServerAddress(host: components.host ?? "", port: components.port ?? ServerAddress.defaultPort) else { return nil }
        func value(_ name: String) -> String {
            components.queryItems?.first { $0.name == name }?.value ?? ""
        }
        let invite = value("invite").split(separator: ".", omittingEmptySubsequences: false)
        guard invite.count == 2, let number = Self.bytes(ofHexadecimal: String(invite[0])), number.count == 16,
              let token = Self.bytes(ofHexadecimal: String(invite[1])),
              let fingerprints = ServerFingerprints(identity: value("fp"), postQuantum: value("fpq")) else { return nil }
        self.init(number: NSUUID(uuidBytes: [UInt8](number)) as UUID, token: token, address: address,
                  fingerprints: fingerprints, name: value("name"))
    }

    // MARK: -

    private static func shortened(_ name: String) -> String {
        var name = String(String.UnicodeScalarView(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        while name.utf8.count > longestName { name.removeLast() }
        return name
    }

    private static func checksum(of data: Data) -> [UInt8] {
        Array(SHA256.hash(data: data).prefix(checksumLength))
    }

    private static func hexadecimal<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func bytes(ofHexadecimal text: String) -> Data? {
        let digits = Array(text.utf8)
        guard digits.count.isMultiple(of: 2) else { return nil }
        var data = Data()
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let high = Character(UnicodeScalar(digits[index])).hexDigitValue,
                  let low = Character(UnicodeScalar(digits[index + 1])).hexDigitValue else { return nil }
            data.append(UInt8(high << 4 | low))
        }
        return data
    }

    private static let base32Digits = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)

    private static func base32(_ data: Data) -> String {
        var text: [UInt8] = []
        var buffer: UInt32 = 0, bits = 0
        for byte in data {
            buffer = (buffer << 8 | UInt32(byte)) & 0xffff
            bits += 8
            while bits >= 5 {
                bits -= 5
                text.append(base32Digits[Int(buffer >> UInt32(bits)) & 31])
            }
        }
        if bits > 0 { text.append(base32Digits[Int(buffer << UInt32(5 - bits)) & 31]) }
        return String(bytes: text, encoding: .ascii) ?? ""
    }

    private static func bytes(ofBase32 text: Substring) -> Data? {
        var data = Data()
        var buffer: UInt32 = 0, bits = 0
        for digit in text.utf8 {
            guard let value = base32Digits.firstIndex(of: digit) else { return nil }
            buffer = (buffer << 5 | UInt32(value)) & 0xffff
            bits += 5
            if bits >= 8 {
                bits -= 8
                data.append(UInt8(buffer >> UInt32(bits) & 0xff))
            }
        }
        return data
    }
}
