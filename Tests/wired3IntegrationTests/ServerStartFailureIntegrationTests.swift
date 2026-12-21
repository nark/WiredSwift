import XCTest
import WiredSwift
@testable import wired3Lib

/// A server that cannot serve must say so and stop, not stay alive without listening.
final class ServerStartFailureIntegrationTests: SerializedIntegrationTestCase {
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
