//
//  ServerStartError.swift
//  wired3
//

import Foundation

/// Why the server could not start. Each case ends the process with a non-zero status, after
/// its description has been written to the log, so that systemd, launchd and the Wired Server
/// application see the failure instead of a process that runs without serving anyone.
public enum ServerStartError: Error, Equatable, CustomStringConvertible {
    /// A value of the `[advanced]` section is not one the server knows.
    case invalidAdvancedSetting(key: String, value: String, accepted: [String])
    /// `advanced.cipher` asks for no encryption, which the server never accepts.
    case unencryptedCipher(value: String)
    /// The database could not be opened or migrated.
    case databaseUnavailable(path: String)
    /// The listening socket could not be opened on the configured port.
    case cannotListen(port: Int, reason: String)

    public var description: String {
        switch self {
        case .invalidAdvancedSetting(let key, let value, let accepted):
            return "Invalid advanced.\(key) value '\(value)'. Accepted values: \(accepted.joined(separator: ", "))"
        case .unencryptedCipher(let value):
            return "Invalid advanced.cipher value '\(value)': the server does not run without encryption. "
                + "Accepted values: \(ServerStartError.acceptedCiphers.joined(separator: ", "))"
        case .databaseUnavailable(let path):
            return "Cannot open database at \(path): see the error above. The server cannot run without its database"
        case .cannotListen(let port, let reason):
            return "Cannot listen on port \(port): \(reason) "
                + "Check that no other server uses this port, or change server.port in the configuration"
        }
    }

    static let acceptedCompressions = ["ALL", "COMPRESSION_ONLY", "NONE", "DEFLATE", "LZFSE", "LZ4"]

    static let acceptedCiphers = [
        "SECURE_ONLY", "ALL",
        "ECDHE-ECDSA-AES256-SHA256", "ECDHE-ECDSA-AES128-GCM", "ECDHE-ECDSA-AES256-GCM",
        "ECDHE-ECDSA-ChaCha20-Poly1305", "ECDHE-ECDSA-XChaCha20-Poly1305"
    ]

    static let acceptedChecksums = [
        "SECURE_ONLY", "ALL", "NONE",
        "SHA2_256", "SHA2_384", "SHA3_256", "SHA3_384", "HMAC_256", "HMAC_384"
    ]
}
