import XCTest
import WiredSwift
@testable import wired3Lib

/// The `[advanced]` values of the configuration: what the server accepts, and what it says
/// when it refuses one.
final class AdvancedSettingsTests: XCTestCase {
    func testAbsentValuesGiveTheDefaults() throws {
        let settings = try ServerController.resolveAdvancedSettings(compression: nil, cipher: nil, checksum: nil)
        XCTAssertEqual(settings.compression, .ALL)
        XCTAssertEqual(settings.cipher, .SECURE_ONLY)
        XCTAssertEqual(settings.checksum, .SECURE_ONLY)
        XCTAssertFalse(settings.cipher.contains(.NONE))
    }

    func testCipherNoneIsRefusedAndExplained() {
        for value in ["None", "NONE", " none ", "1"] {
            XCTAssertThrowsError(
                try ServerController.resolveAdvancedSettings(compression: nil, cipher: value, checksum: nil),
                "cipher '\(value)' must be refused"
            ) { error in
                let trimmed = value.trimmingCharacters(in: .whitespaces)
                XCTAssertEqual(error as? ServerStartError, .unencryptedCipher(value: trimmed))
                let text = "\(error)"
                XCTAssertTrue(text.contains("Invalid advanced.cipher value '\(trimmed)'"), text)
                XCTAssertTrue(text.contains("does not run without encryption"), text)
                XCTAssertTrue(text.contains("SECURE_ONLY"), text)
                let accepted = text.components(separatedBy: "Accepted values:").last ?? ""
                XCTAssertFalse(accepted.lowercased().contains("none"), "None must not be listed as accepted: \(text)")
            }
        }
    }

    func testNumericCipherNeverKeepsNone() throws {
        // 3 = NONE | ECDH_AES256_SHA256: the unencrypted bit is dropped, as before.
        let settings = try ServerController.resolveAdvancedSettings(compression: nil, cipher: "3", checksum: nil)
        XCTAssertEqual(settings.cipher, .ECDH_AES256_SHA256)
    }

    func testUnknownValuesNameTheKeyAndTheAcceptedValues() {
        XCTAssertThrowsError(try ServerController.resolveAdvancedSettings(compression: nil, cipher: "rot13", checksum: nil)) { error in
            XCTAssertEqual(
                error as? ServerStartError,
                .invalidAdvancedSetting(key: "cipher", value: "rot13", accepted: ServerStartError.acceptedCiphers)
            )
            XCTAssertTrue("\(error)".contains("Invalid advanced.cipher value 'rot13'. Accepted values: SECURE_ONLY, ALL, "))
        }
        XCTAssertThrowsError(try ServerController.resolveAdvancedSettings(compression: "zip", cipher: nil, checksum: nil)) { error in
            XCTAssertTrue("\(error)".contains("Invalid advanced.compression value 'zip'. Accepted values: ALL, "))
        }
        XCTAssertThrowsError(try ServerController.resolveAdvancedSettings(compression: nil, cipher: nil, checksum: "crc")) { error in
            XCTAssertTrue("\(error)".contains("Invalid advanced.checksum value 'crc'. Accepted values: SECURE_ONLY, "))
        }
    }

    /// Every value the server lists as accepted must be accepted.
    func testEveryListedValueIsAccepted() throws {
        for value in ServerStartError.acceptedCompressions {
            _ = try ServerController.resolveAdvancedSettings(compression: value, cipher: nil, checksum: nil)
        }
        for value in ServerStartError.acceptedCiphers {
            _ = try ServerController.resolveAdvancedSettings(compression: nil, cipher: value, checksum: nil)
        }
        for value in ServerStartError.acceptedChecksums {
            _ = try ServerController.resolveAdvancedSettings(compression: nil, cipher: nil, checksum: value)
        }
    }

    /// What the Wired Server application writes: the descriptions of the values of its pickers.
    func testTheValuesWrittenByTheMacApplicationAreAccepted() throws {
        let compressions: [P7Socket.Compression] = [.ALL, .COMPRESSION_ONLY, .NONE, .DEFLATE, .LZFSE, .LZ4]
        for value in compressions {
            let settings = try ServerController.resolveAdvancedSettings(compression: value.description, cipher: nil, checksum: nil)
            XCTAssertEqual(settings.compression, value)
        }
        let ciphers: [P7Socket.CipherType] = [
            .ALL, .SECURE_ONLY, .ECDH_AES256_SHA256, .ECDH_AES128_GCM, .ECDH_AES256_GCM,
            .ECDH_CHACHA20_POLY1305, .ECDH_XCHACHA20_POLY1305
        ]
        for value in ciphers {
            let settings = try ServerController.resolveAdvancedSettings(compression: nil, cipher: value.description, checksum: nil)
            XCTAssertTrue(settings.cipher.contains(value.subtracting(.NONE)), "\(value)")
        }
        let checksums: [P7Socket.Checksum] = [
            .ALL, .SECURE_ONLY, .NONE, .SHA2_256, .SHA2_384, .SHA3_256, .SHA3_384, .HMAC_256, .HMAC_384
        ]
        for value in checksums {
            let settings = try ServerController.resolveAdvancedSettings(compression: nil, cipher: nil, checksum: value.description)
            XCTAssertEqual(settings.checksum, value)
        }
    }

    func testTheWordAllNeverAdmitsASessionWithoutEncryption() throws {
        let parsed = try ServerController.parseCipherSetting("ALL")
        XCTAssertFalse(parsed.contains(.NONE))
        XCTAssertTrue(parsed.contains(.ECDH_CHACHA20_POLY1305))
        XCTAssertTrue(parsed.contains(.ECDH_AES256_SHA256))
    }
}
