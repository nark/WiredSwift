import XCTest
import WiredSwift
@testable import wired3Lib
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A server that cannot serve must say so and stop, not stay alive without listening.
final class ServerStartFailureIntegrationTests: SerializedIntegrationTestCase {
    func testStartFailsWhenThePortIsAlreadyInUse() throws {
        let occupant = try WildcardListener()
        defer { occupant.close() }

        let runtime = try IntegrationServerRuntime(port: occupant.port)
        defer { try? runtime.cleanupArtifacts() }

        let error = runtime.startExpectingFailure()

        guard case .cannotListen(let port, let reason)? = error as? ServerStartError else {
            return XCTFail("Expected cannotListen, got \(String(describing: error))")
        }
        XCTAssertEqual(port, occupant.port)
        XCTAssertFalse(reason.isEmpty)
        XCTAssertTrue("\(ServerStartError.cannotListen(port: port, reason: reason))".contains("Cannot listen on port \(port)"))
    }

    func testStartFailsWhenTheDatabaseCannotBeOpened() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wired3-integration-\(UUID().uuidString)", isDirectory: true)
        // A folder where the database file should be: it cannot be opened.
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("wired3.sqlite", isDirectory: true),
            withIntermediateDirectories: true
        )
        let runtime = try IntegrationServerRuntime(existingRoot: root)
        defer { try? runtime.cleanupArtifacts() }

        let error = runtime.startExpectingFailure()

        XCTAssertEqual(error as? ServerStartError, .databaseUnavailable(path: runtime.dbPath))
    }

    /// Written wrongly, it must not open the server to every address.
    func testStartFailsWhenTheAddressToListenToCannotBeRead() throws {
        let runtime = try IntegrationServerRuntime()
        defer { try? runtime.cleanupArtifacts() }
        let config = try String(contentsOfFile: runtime.configPath, encoding: .utf8)
        XCTAssertTrue(config.contains("[server]\n"))
        try config.replacingOccurrences(of: "[server]\n", with: "[server]\nlisten_address = 127.0.0.l\n")
            .write(toFile: runtime.configPath, atomically: true, encoding: .utf8)
        runtime.reloadConfigurationFile()

        let error = runtime.startExpectingFailure()

        guard case .cannotListen(_, let reason)? = error as? ServerStartError else {
            return XCTFail("Expected cannotListen, got \(String(describing: error))")
        }
        XCTAssertTrue(reason.contains("listen_address"))
    }

    func testStartFailsWhenTheConfigurationAsksForNoEncryption() throws {
        let runtime = try IntegrationServerRuntime()
        defer { try? runtime.cleanupArtifacts() }
        let config = try String(contentsOfFile: runtime.configPath, encoding: .utf8)
            .replacingOccurrences(of: "cipher = SECURE_ONLY", with: "cipher = None")
        try config.write(toFile: runtime.configPath, atomically: true, encoding: .utf8)
        runtime.reloadConfigurationFile()

        let error = runtime.startExpectingFailure()

        XCTAssertEqual(error as? ServerStartError, .unencryptedCipher(value: "None"))
    }
}

/// A listening socket on every address, on a port chosen by the system.
private final class WildcardListener {
    let port: Int
    private let fd: Int32

    init() throws {
        #if canImport(Darwin)
        let type = SOCK_STREAM
        #else
        let type = Int32(SOCK_STREAM.rawValue)
        #endif
        let fd = socket(AF_INET, type, 0)
        self.fd = fd
        guard fd >= 0 else { throw IntegrationTestError.socketCreationFailed }

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(0)
        address.sin_addr = in_addr(s_addr: in_addr_t(0))
        let bound = withUnsafePointer(to: &address) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 1) == 0 else {
            _ = Self.closeDescriptor(fd)
            throw IntegrationTestError.bindFailed
        }

        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &assigned) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard named == 0 else {
            _ = Self.closeDescriptor(fd)
            throw IntegrationTestError.getsocknameFailed
        }
        port = Int(UInt16(bigEndian: assigned.sin_port))
    }

    func close() {
        _ = Self.closeDescriptor(fd)
    }

    private static func closeDescriptor(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.close(fd)
        #else
        return Glibc.close(fd)
        #endif
    }
}
