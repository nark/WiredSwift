import Foundation
import WiredSwift

/// Registers this server with remote trackers listed in `wired.settings.trackers`.
final class OutgoingTrackersController {
    private static let initialDelay: Duration = .seconds(2)
    private static let syncInterval: Duration = .seconds(240)

    private struct TrackerEndpoint: Hashable {
        let rawValue: String
        let host: String
        let port: Int
        let login: String
        let password: String
        let category: String

        var displayName: String {
            port == DEFAULT_PORT ? host : "\(host):\(port)"
        }

        var url: Url {
            var components = URLComponents()
            components.scheme = Wired.wiredScheme
            components.host = host
            components.port = port == DEFAULT_PORT ? nil : port
            components.user = login
            if !password.isEmpty {
                components.password = password
            }
            components.path = category.isEmpty ? "/" : "/\(category)"
            return Url(withString: components.string ?? "wired://\(displayName)/")
        }
    }

    private struct TrackerPayload {
        let isTracker: Bool
        let port: UInt32
        let users: UInt32
        let name: String
        let description: String
        let filesCount: UInt64
        let filesSize: UInt64
    }

    private let stateLock = Lock()
    private var syncTask: Task<Void, Never>?
    private var hasRegisteredTracker: Set<String> = []

    private lazy var trackerIdentities = KnownServerIdentities(
        fileURL: URL(fileURLWithPath: App.workingDirectoryPath).appendingPathComponent("known-trackers.json"))

    func start() {
        restartLoop(resetRegistrations: true)
    }

    func stop() {
        stateLock.exclusivelyWrite {
            syncTask?.cancel()
            syncTask = nil
            hasRegisteredTracker.removeAll()
        }
    }

    func refreshConfiguration(resetRegistrations: Bool = true) {
        restartLoop(resetRegistrations: resetRegistrations)
    }

    private func restartLoop(resetRegistrations: Bool) {
        stateLock.exclusivelyWrite {
            syncTask?.cancel()
            syncTask = nil
            if resetRegistrations {
                hasRegisteredTracker.removeAll()
            }

            syncTask = Task.detached(priority: .background) { [weak self] in
                guard let self else { return }

                try? await Task.sleep(for: Self.initialDelay)
                guard !Task.isCancelled else { return }

                while !Task.isCancelled {
                    await self.syncAllTrackers()
                    try? await Task.sleep(for: Self.syncInterval)
                }
            }
        }
    }

    private func syncAllTrackers() async {
        guard App.serverController.registerWithTrackers else { return }

        let endpoints = App.serverController.trackers.compactMap(parseEndpoint(from:))
        guard !endpoints.isEmpty else { return }

        for endpoint in endpoints {
            guard !Task.isCancelled else { return }
            await sync(endpoint: endpoint)
        }
    }

    private func sync(endpoint: TrackerEndpoint) async {
        let connection = AsyncConnection(withSpec: App.serverController.spec)
        // The tracker receives a login and password: it must be the one registered with before.
        let identities = trackerIdentities
        connection.serverTrustHandler = { fingerprint, _, _ in
            switch identities.decide(fingerprint: fingerprint, host: endpoint.url.hostname, port: endpoint.url.port) {
            case .known, .withoutIdentity:
                return true
            case .recorded:
                Logger.info("Recorded the identity of tracker \(endpoint.displayName)")
                return true
            case .refused:
                Logger.error("The identity of tracker \(endpoint.displayName) has changed: not registering. "
                    + "If the change is expected, remove it from \(identities.fileURL.path)")
                return false
            case .unreadable:
                Logger.error("Cannot read \(identities.fileURL.path): the identity of tracker \(endpoint.displayName) "
                    + "cannot be checked, not registering. Repair or remove the file, then restart the server.")
                return false
            }
        }
        // The same for its post-quantum identity: once shown, it is expected every time.
        connection.postQuantumTrustHandler = { fingerprint in
            switch identities.decidePostQuantum(fingerprint: fingerprint, host: endpoint.url.hostname, port: endpoint.url.port) {
            case .known, .withoutIdentity:
                return true
            case .recorded:
                Logger.info("Recorded the post-quantum identity of tracker \(endpoint.displayName)")
                return true
            case .refused:
                Logger.error("The post-quantum identity of tracker \(endpoint.displayName) has changed or is missing: "
                    + "not registering. If the change is expected, remove it from \(identities.fileURL.path)")
                return false
            case .unreadable:
                return false
            }
        }

        do {
            try connection.connect(
                withUrl: endpoint.url,
                cipher: .ECDH_CHACHA20_POLY1305,
                compression: .LZ4,
                checksum: .HMAC_256
            )
            defer { connection.disconnect() }

            let shouldTryUpdate = stateLock.concurrentlyRead {
                hasRegisteredTracker.contains(endpoint.rawValue)
            }

            if shouldTryUpdate {
                do {
                    try await sendUpdate(to: connection)
                    Logger.debug("Updated tracker registration for \(endpoint.displayName)")
                    return
                } catch let AsyncConnectionError.serverError(message)
                    where isNotRegisteredError(message) {
                    Logger.info("Tracker \(endpoint.displayName) forgot this server; registering again")
                } catch {
                    Logger.warning("Tracker update failed for \(endpoint.displayName): \(Self.describe(error))")
                }
            }

            try await sendRegister(to: connection, endpoint: endpoint)
            stateLock.exclusivelyWrite {
                hasRegisteredTracker.insert(endpoint.rawValue)
            }
            Logger.info("Registered this server with tracker \(endpoint.displayName)")
        } catch {
            Logger.warning("Tracker sync failed for \(endpoint.displayName): \(Self.describe(error))")
            stateLock.exclusivelyWrite {
                hasRegisteredTracker.remove(endpoint.rawValue)
            }
        }
    }

    /// What went wrong, in words an administrator can act on: a refusal by the tracker names
    /// its reason (a guest without the right to register servers is the usual one).
    static func describe(_ error: Error) -> String {
        if case AsyncConnectionError.serverError(let reply) = error {
            let reason = App.serverController.spec.error(forMessage: reply)?.name ?? "unknown reason"
            return "the tracker refused (\(reason))"
        }
        return error.localizedDescription
    }

    private func sendRegister(to connection: AsyncConnection, endpoint: TrackerEndpoint) async throws {
        let message = P7Message(withName: "wired.tracker.send_register", spec: App.serverController.spec)
        let payload = currentPayload()

        message.addParameter(field: "wired.tracker.tracker", value: payload.isTracker)
        message.addParameter(field: "wired.tracker.category", value: endpoint.category)
        message.addParameter(field: "wired.tracker.port", value: payload.port)
        message.addParameter(field: "wired.tracker.users", value: payload.users)
        message.addParameter(field: "wired.info.name", value: payload.name)
        message.addParameter(field: "wired.info.description", value: payload.description)
        message.addParameter(field: "wired.info.files.count", value: payload.filesCount)
        message.addParameter(field: "wired.info.files.size", value: payload.filesSize)

        let reply = try await connection.sendAsync(message)
        guard reply?.name == "wired.okay" else {
            throw AsyncConnectionError.writeFailed
        }
    }

    private func sendUpdate(to connection: AsyncConnection) async throws {
        let payload = currentPayload()
        let message = P7Message(withName: "wired.tracker.send_update", spec: App.serverController.spec)
        message.addParameter(field: "wired.tracker.users", value: payload.users)
        message.addParameter(field: "wired.info.files.count", value: payload.filesCount)
        message.addParameter(field: "wired.info.files.size", value: payload.filesSize)

        let reply = try await connection.sendAsync(message)
        guard reply?.name == "wired.okay" else {
            throw AsyncConnectionError.writeFailed
        }
    }

    private func parseEndpoint(from rawValue: String) -> TrackerEndpoint? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let normalized = trimmed.contains("://") ? trimmed : "wired://\(trimmed)"
        guard let components = URLComponents(string: normalized),
              let host = components.host,
              !host.isEmpty else {
            Logger.warning("Ignoring invalid tracker URL '\(rawValue)'")
            return nil
        }

        let login = (components.user?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? components.user!.trimmingCharacters(in: .whitespacesAndNewlines)
            : "guest"

        let category = components.path
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }
            .joined(separator: "/")

        return TrackerEndpoint(
            rawValue: trimmed,
            host: host,
            port: components.port ?? DEFAULT_PORT,
            login: login,
            password: components.password ?? "",
            category: category
        )
    }

    private func isNotRegisteredError(_ message: P7Message) -> Bool {
        let errorString = message.string(forField: "wired.error.string")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        return errorString == "wired.error.not_registered" || errorString == "not_registered"
    }

    private func currentPayload() -> TrackerPayload {
        let users = UInt32(clamping: App.clientsController.connectedClientsSnapshot().filter {
            $0.state == .LOGGED_IN
        }.count)

        return TrackerPayload(
            isTracker: App.serverController.trackerEnabled,
            port: UInt32(clamping: App.serverController.port),
            users: users,
            name: App.serverController.serverName,
            description: App.serverController.serverDescription,
            filesCount: App.indexController.totalFilesCount,
            filesSize: App.indexController.totalFilesSize
        )
    }
}
