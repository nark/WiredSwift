import Foundation
import WiredSwift

/// One file read from a linked server, for one user of this one. Nothing of it is kept: at any moment it
/// holds one block.
///
/// All is called on one thread, but `stop()`.
final class Relay {
    /// What whoever wants the file does meanwhile.
    struct Listener {
        /// Called often. `false` ends everything.
        var isThere: () -> Bool
        /// Its place in the queue, here or on the other server.
        var isWaiting: (_ position: Int) -> Void = { _ in }
    }

    let link: String
    private let share: String
    private let path: String
    private let offset: UInt64
    /// Who wants it.
    let person: String
    private let controller: FederationController

    private let lock = NSLock()
    private var socket: P7Socket?
    private var isStopped = false

    /// Not read yet.
    private var block = Data()
    private var left: UInt64 = 0
    private(set) var finderInfo: Data?

    /// Largest block a server sends, with room for what goes around it.
    static let block: UInt32 = 1024 * 1024
    private static let step: TimeInterval = 0.25

    init(link: String, share: String, path: String, offset: UInt64, person: String, controller: FederationController) {
        self.link = link
        self.share = share
        self.path = path
        self.offset = offset
        self.person = person
        self.controller = controller
    }

    /// Ends it, from any thread.
    func stop() {
        lock.withLock {
            isStopped = true
            socket?.abort()
        }
    }

    private var stopped: Bool { lock.withLock { isStopped } }

    func close() {
        controller.leave(self)
        let socket = lock.withLock { () -> P7Socket? in
            defer { self.socket = nil }
            return self.socket
        }
        socket?.abort()
        socket?.disconnect()
        block = Data()
        left = 0
    }

    // MARK: - Opening

    /// Waits for a place among those of the link, then for the other server.
    /// - Returns: How many bytes come. Call `close()` in every case.
    func open(_ listener: Listener) throws -> UInt64 {
        guard controller.enter(self) else { throw RemoteFileError.away }
        while let position = controller.position(of: self), position > 0 {
            guard listener.isThere(), !stopped else { throw RemoteFileError.away }
            listener.isWaiting(position)
            Foundation.Thread.sleep(forTimeInterval: Self.step)
        }
        let socket = try connect()
        guard listener.isThere() else { throw RemoteFileError.away }
        return try start(on: socket, listener)
    }

    private func connect() throws -> P7Socket {
        guard let server = controller.link(link)?.server, let identity = controller.identity, let own = identity.fingerprints else {
            throw RemoteFileError.away
        }
        do {
            let socket = try LinkConnection.open(server.address, as: .peer(link), password: server.password, expecting: server.fingerprints,
                                                 spec: controller.spec) { socket in
                lock.withLock {
                    self.socket = socket
                    // `stop()` came first.
                    if isStopped { socket.abort() }
                }
            }
            guard !stopped, let statement = LinkStatement(.download, from: own, to: server.fingerprints, session: socket,
                                                          details: [link, share, path, String(offset)]),
                  let proof = identity.linkProof(for: statement) else { throw RemoteFileError.away }
            let request = P7Message(withName: "wired.federation.download_file", spec: socket.spec)
            request.add(proof)
            request.addParameter(field: "wired.federation.share", value: share)
            request.addParameter(field: "wired.file.path", value: path)
            request.addParameter(field: "wired.transfer.data_offset", value: offset)
            guard socket.write(request) else { throw RemoteFileError.away }
            return socket
        } catch {
            throw RemoteFileError.away
        }
    }

    private func start(on socket: P7Socket, _ listener: Listener) throws -> UInt64 {
        while true {
            // It says where the download is in its queue every ten seconds.
            guard waitForData(on: socket, FederationTiming.current.reply + TransfersController.positionInterval, listener),
                  let message = try? socket.readMessage(timeout: FederationTiming.current.reply, enforceDeadline: true) else {
                throw RemoteFileError.away
            }
            switch message.name {
            case "wired.transfer.queue":
                listener.isWaiting(Int(clamping: min(message.uint32(forField: "wired.transfer.queue_position") ?? 1, 10_000)))
                // The client is told each time: not faster than its place changes on an honest server.
                Foundation.Thread.sleep(forTimeInterval: Self.step)
            case "wired.transfer.download":
                guard let data = message.uint64(forField: "wired.transfer.data"), data <= UInt64(Int64.max) - min(offset, UInt64(Int64.max)),
                      message.uint64(forField: "wired.transfer.rsrc") ?? 0 == 0 else { throw RemoteFileError.failed }
                finderInfo = message.data(forField: "wired.transfer.finderinfo").flatMap { $0.count <= LinkLimits.finderInfo ? $0 : nil }
                try? socket.set(interactive: false)
                left = data
                return data
            case "wired.error":
                throw RemoteFileError(message.errorName)
            default:
                throw RemoteFileError.away
            }
        }
    }

    /// - Returns: `false` when nothing came for `silence` seconds, or nobody wants it any more.
    private func waitForData(on socket: P7Socket, _ silence: TimeInterval, _ listener: Listener) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + silence
        while ProcessInfo.processInfo.systemUptime < end, !stopped {
            // One that has left may have sent the end of the file first.
            guard socket.peerActivity(within: Self.step) == .silent else { return true }
            guard listener.isThere() else { return false }
        }
        return false
    }

    // MARK: - Reading

    /// Waits for the next block, when the last one is used up.
    /// - Returns: How many bytes are there. Zero at the end, or when the other server is gone.
    func wait(_ listener: Listener) -> Int {
        guard block.isEmpty else { return block.count }
        guard left > 0, let socket = lock.withLock({ self.socket }), waitForData(on: socket, WiredTransferTimeout * 2, listener),
              let next = try? socket.readOOB(timeout: WiredTransferTimeout * 2, limit: Self.block),
              !next.isEmpty, UInt64(next.count) <= left else { return 0 }
        left -= UInt64(next.count)
        block = next
        return next.count
    }

    func read(_ count: Int) -> Data {
        guard count < block.count else {
            defer { block = Data() }
            return block
        }
        let part = Data(block.prefix(count))
        block = block.dropFirst(count)
        return part
    }
}

/// A file of a linked server, as a download of one of the users of this one.
final class RelayedFileSource: DownloadSource {
    private let relay: Relay
    private let listener: Relay.Listener

    init(_ relay: Relay, _ listener: Relay.Listener) {
        self.relay = relay
        self.listener = listener
    }

    var finderInfo: Data? { relay.finderInfo }

    func open(for transfer: Transfer) -> String? {
        do {
            let offset = transfer.dataOffset ?? 0
            let size = try relay.open(listener)
            transfer.describe(dataSize: offset + size, rsrcSize: 0, from: offset)
            transfer.remainingDataSize = size
            transfer.remainingRsrcSize = 0
            return nil
        } catch {
            return (error as? RemoteFileError ?? .away).name
        }
    }

    func wait() -> Int { relay.wait(listener) }
    func read(_ count: Int) -> Data { relay.read(count) }
    func close() { relay.close() }
}

/// The relays of a link: so many at once, and so many for each person, in order of arrival.
extension FederationController {
    /// - Returns: `false` when the other server is away.
    fileprivate func enter(_ relay: Relay) -> Bool {
        change { state in
            guard state.isRunning, let link = state.links[relay.link], link.state == .connected else { return false }
            if !link.folders.relays.contains(where: { $0 === relay }) { state.links[relay.link]?.folders.relays.append(relay) }
            return true
        }
    }

    /// Zero when it has its place, `nil` when it has none.
    fileprivate func position(of relay: Relay) -> Int? {
        read { state in
            guard let relays = state.links[relay.link]?.folders.relays else { return nil }
            // One that has its place keeps it: those before it only become fewer.
            var running = 0, waiting = 0, people: [String: Int] = [:]
            for other in relays {
                let hasPlace = running < LinkLimits.downloads && people[other.person, default: 0] < LinkLimits.placesPerPerson
                if hasPlace {
                    running += 1
                    people[other.person, default: 0] += 1
                } else {
                    waiting += 1
                }
                if other === relay { return hasPlace ? 0 : waiting }
            }
            return nil
        }
    }

    fileprivate func leave(_ relay: Relay) {
        change { $0.links[relay.link]?.folders.relays.removeAll { $0 === relay } }
    }
}
