//
//  TransfersController.swift
//  wired3
//
//  Created by Rafael Warnault on 26/03/2021.
//
// swiftlint:disable type_body_length

import Foundation
import WiredSwift
#if os(Linux)
import Glibc
import CXattr
#else
import Darwin
#endif

let WiredTransferTimeout = 30.0
let WiredTransferPartialExtension = "WiredTransfer"

public class TransfersController {
    let filesController: FilesController

    // MARK: Queue and speed
    //
    // Each transfer runs on the thread of its connection, which waits here for its turn. Downloads and
    // uploads have separate queues. Every limit may change while transfers run or wait.

    /// A transfer known to the queue, running or waiting.
    private final class Entry {
        let id: Int
        let transfer: Transfer
        let person: String
        var limits: TransferLimits
        var hasStarted = false
        var position = 0
        let wakeUp = DispatchSemaphore(value: 0)

        init(id: Int, transfer: Transfer, person: String, limits: TransferLimits) {
            self.id = id
            self.transfer = transfer
            self.person = person
            self.limits = limits
        }
    }

    /// Limits of an account, its groups included. Asked when a transfer begins and when an account changes.
    var accountLimits: (User) -> TransferLimits = { _ in .none }
    /// How often a waiting client is told its position even when it has not changed. Clients take a
    /// long silence for a loss.
    static let positionInterval: TimeInterval = 10
    /// How often a waiting transfer checks that its client is still there.
    static let presenceInterval: TimeInterval = 2

    private let queueLock = NSLock()
    private var entries: [Int: Entry] = [:]
    private var nextEntryID = 0
    private var downloadQueue = TransferQueue()
    private var uploadQueue = TransferQueue()
    private let downloadSpeed = SpeedLimiter()
    private let uploadSpeed = SpeedLimiter()

    private let uploadPathStateLock = NSLock()
    private var activeUploadTargets: [String: Transfer] = [:]

    public init(filesController: FilesController) {
        self.filesController = filesController
    }

    /// The transfers running or waiting, in order of arrival.
    var transfers: [Transfer] {
        queueLock.withLock { entries.values.sorted { $0.id < $1.id }.map(\.transfer) }
    }

    private func limiter(for type: Transfer.TransferType) -> SpeedLimiter {
        type == .download ? downloadSpeed : uploadSpeed
    }

    /// Who a transfer counts for. An account is one person, wherever it connects from: otherwise a second
    /// address would double its limits. `guest` is everyone without an account: each address is one person.
    static func person(for user: User, address: String?) -> String {
        let login = user.username ?? ""
        return OfflineDevices.canReceive(login) ? login : "\(login)@\(address ?? "")"
    }

    // MARK: Limits

    /// Applies the limits of the server, to the transfers running and waiting too. Those that run go on,
    /// even when they are now too many: none starts until enough have ended.
    func setServerLimits(_ limits: TransferLimits) {
        downloadSpeed.setServerRate(limits.downloadSpeed)
        uploadSpeed.setServerRate(limits.uploadSpeed)
        queueLock.withLock {
            downloadQueue.limit = limits.count(of: .download)
            uploadQueue.limit = limits.count(of: .upload)
            advanceQueues()
        }
    }

    /// Call after accounts or groups changed.
    func reloadAccountLimits() {
        let current = queueLock.withLock { Array(entries.values) }
        // Read from the database without the lock.
        for entry in current {
            guard let user = entry.transfer.client.user else { continue }
            let limits = accountLimits(user)
            limiter(for: entry.transfer.type).setRate(limits.speed(of: entry.transfer.type), ofPerson: entry.person)
            queueLock.withLock {
                entry.limits = limits
                self.setQueueLimit(limits.count(of: entry.transfer.type), of: entry)
                advanceQueues()
            }
        }
    }

    /// Wakes every transfer that waits, so that it notices that its connection was closed.
    func wakeAll() {
        downloadSpeed.wakeAll()
        uploadSpeed.wakeAll()
        queueLock.withLock { entries.values.forEach { $0.wakeUp.signal() } }
    }

    // MARK: Queue

    private func setQueueLimit(_ limit: Int, of entry: Entry) {
        if entry.transfer.type == .download {
            downloadQueue.setLimit(limit, ofPerson: entry.person)
        } else {
            uploadQueue.setLimit(limit, ofPerson: entry.person)
        }
    }

    private func enter(_ transfer: Transfer, client: Client, user: User) -> Entry {
        let person = Self.person(for: user, address: client.ip ?? client.socket.getClientIP())
        let limits = accountLimits(user)
        let isServer = ReservedIdentifier.isReserved(user.username ?? "")
        return queueLock.withLock {
            let entry = Entry(id: nextEntryID, transfer: transfer, person: person, limits: limits)
            nextEntryID += 1
            entries[entry.id] = entry
            if transfer.type == .download {
                downloadQueue.add(entry.id, person: person, personLimit: limits.count(of: .download), isServer: isServer)
            } else {
                uploadQueue.add(entry.id, person: person, personLimit: limits.count(of: .upload))
            }
            advanceQueues()
            return entry
        }
    }

    private func leave(_ entry: Entry) {
        queueLock.withLock {
            guard entries.removeValue(forKey: entry.id) != nil else { return }
            if entry.transfer.type == .download { downloadQueue.remove(entry.id) } else { uploadQueue.remove(entry.id) }
            advanceQueues()
        }
    }

    /// Starts what may start and tells the others their place. Call with `queueLock` held.
    private func advanceQueues() {
        for id in downloadQueue.startReady() + uploadQueue.startReady() {
            guard let entry = entries[id] else { continue }
            entry.hasStarted = true
            entry.position = 0
            entry.transfer.queuePosition = 0
            entry.wakeUp.signal()
        }
        for (id, position) in downloadQueue.positions().merging(uploadQueue.positions(), uniquingKeysWith: { $1 }) {
            guard let entry = entries[id], entry.position != position else { continue }
            entry.position = position
            entry.transfer.queuePosition = position
            entry.wakeUp.signal()
        }
    }

    /// Returns `true` once it is the turn of `entry`, `false` when its client left.
    private func waitForTurn(_ entry: Entry, client: Client, message: P7Message) -> Bool {
        var toldPosition = 0
        var toldAt = ProcessInfo.processInfo.systemUptime

        while true {
            guard isWaiting(client, message) else { return false }
            let (hasStarted, position) = queueLock.withLock { (entry.hasStarted, entry.position) }
            if hasStarted { return true }

            let now = ProcessInfo.processInfo.systemUptime
            if position != toldPosition || now - toldAt >= Self.positionInterval {
                guard Self.tell(position, of: entry.transfer, to: client, message) else { return false }
                (toldPosition, toldAt) = (position, now)
            }

            _ = entry.wakeUp.wait(timeout: .now() + Self.presenceInterval)
        }
    }

    static func tell(_ position: Int, of transfer: Transfer, to client: Client, _ message: P7Message) -> Bool {
        let reply = P7Message(withName: "wired.transfer.queue", spec: message.spec)
        reply.addParameter(field: "wired.file.path", value: transfer.pathTold ?? transfer.path)
        reply.addParameter(field: "wired.transfer.queue_position", value: UInt32(position))
        if let transaction = message.uint32(forField: "wired.transaction") {
            reply.addParameter(field: "wired.transaction", value: transaction)
        }
        return client.socket.write(reply)
    }

    /// Whether a client whose transfer waits is still there.
    func isWaiting(_ client: Client, _ message: P7Message) -> Bool {
        guard client.state == .LOGGED_IN, client.socket.connected else { return false }
        switch client.socket.peerActivity() {
        case .silent: return true
        case .hasLeft: return false
        case .hasSentData: return answerWhileWaiting(client, message)
        }
    }

    /// A waiting client may only ask whether the server is still there.
    private func answerWhileWaiting(_ client: Client, _ message: P7Message) -> Bool {
        guard let incoming = try? client.socket.readMessage(timeout: 5, enforceDeadline: true) else { return false }
        guard incoming.name == "wired.send_ping" else {
            Logger.error("Could not accept message \(incoming.name ?? "nil") from \(client.user?.username ?? "?") while its transfer waits")
            return false
        }
        let pong = P7Message(withName: "wired.ping", spec: message.spec)
        if let transaction = incoming.uint32(forField: "wired.transaction") {
            pong.addParameter(field: "wired.transaction", value: transaction)
        }
        return client.socket.write(pong)
    }

    // MARK: - Running

    /// Runs a prepared transfer once its turn has come, on the thread of its connection.
    ///
    /// - Parameter onChange: Called when the transfer starts to wait, and when it starts.
    public func run(transfer: Transfer, client: Client, message: P7Message, onChange: () -> Void = {}) -> Bool {
        guard let user = client.user else {
            release(transfer)
            return false
        }
        client.socket.giveUpOnSilentPeer(after: 60)

        let entry = enter(transfer, client: client, user: user)
        // Whatever happens, the place is given back.
        defer {
            leave(entry)
            release(transfer)
        }

        let mustWait = !queueLock.withLock { entry.hasStarted }
        if mustWait {
            // Nothing is held while waiting: neither a file nor the name it will take.
            suspend(transfer)
            onChange()
            guard waitForTurn(entry, client: client, message: message) else { return false }
        }
        if mustWait || transfer.source != nil {
            // The file may have changed, or be there already.
            if let error = prepare(transfer) {
                transfer.refusal = error
                return false
            }
        }
        guard client.state == .LOGGED_IN else { return false }

        transfer.begin()
        onChange()

        let limiter = limiter(for: transfer.type)
        let flow = limiter.begin(person: entry.person, rate: queueLock.withLock { entry.limits.speed(of: transfer.type) })
        defer { limiter.end(flow) }

        return transfer.type == .download
            ? runDownload(transfer: transfer, client: client, message: message, flow: flow)
            : runUpload(transfer: transfer, client: client, message: message, flow: flow)
    }

    private func release(_ transfer: Transfer) {
        try? transfer.dataFd?.close()
        transfer.dataFd = nil
        transfer.source?.close()
        releaseUploadTarget(of: transfer)
    }

    private func suspend(_ transfer: Transfer) {
        // Made a moment ago for this transfer: an empty file is not worth resuming.
        if transfer.type == .upload, let path = transfer.realDataPath, FileManager.sizeOfFile(atPath: path) == 0 {
            try? FileManager.default.removeItem(atPath: path)
        }
        release(transfer)
    }

    /// Opens the file of `transfer` and sets where it starts. Returns the error to answer with, if any.
    private func prepare(_ transfer: Transfer) -> String? {
        transfer.type == .download ? prepareDownload(transfer) : prepareUpload(transfer)
    }

    public func download(path: String, dataOffset: UInt64, rsrcOffset: UInt64, client: Client, message: P7Message) -> Transfer? {
        let transfer = Transfer(path: path, client: client, message: message, type: .download)
        transfer.dataOffset = dataOffset
        transfer.rsrcOffset = rsrcOffset
        return prepareDownload(transfer) == nil ? transfer : nil
    }

    private func prepareDownload(_ transfer: Transfer) -> String? {
        if let source = transfer.source { return source.open(for: transfer) }
        guard let dataOffset = transfer.dataOffset, let rsrcOffset = transfer.rsrcOffset else { return "wired.error.internal_error" }
        let realPath = filesController.resolvedVirtualPath(for: transfer.path).resolvedRealPath
        transfer.realDataPath = realPath

        let file: FileHandle
        do {
            file = try FileHandle(forReadingFrom: URL(fileURLWithPath: realPath))
        } catch let error {
            Logger.error("Error while reading file \(error)")
            return "wired.error.file_not_found"
        }

        transfer.rsrcFd = nil // not implemented
        let dataSize = File.size(path: realPath)
        let rsrcSize = UInt64(0)

        // Offsets come from the client.
        guard dataOffset <= dataSize, rsrcOffset <= rsrcSize else {
            try? file.close()
            Logger.error("Invalid download offset for \(realPath)")
            return "wired.error.internal_error"
        }

        transfer.describe(dataSize: dataSize, rsrcSize: rsrcSize, from: dataOffset + rsrcOffset)
        transfer.remainingDataSize = dataSize - dataOffset
        transfer.remainingRsrcSize = rsrcSize - rsrcOffset

        do {
            try file.seek(toOffset: dataOffset)
        } catch let error {
            try? file.close()
            Logger.error("Error \(error) seeking file \(realPath)")
            return "wired.error.internal_error"
        }

        transfer.dataFd = file
        return nil
    }

    /// Answers the client itself when it returns `nil`.
    public func upload(path: String, dataSize: UInt64, rsrcSize: UInt64, executable: Bool, client: Client, message: P7Message) -> Transfer? {
        let transfer = Transfer(path: path, client: client, message: message, type: .upload)
        transfer.requestedPath = path
        transfer.describe(dataSize: dataSize, rsrcSize: rsrcSize, from: 0)
        transfer.executable = executable

        if let error = prepareUpload(transfer) {
            App.serverController.replyError(client: client, error: error, message: message)
            return nil
        }
        return transfer
    }

    private func prepareUpload(_ transfer: Transfer) -> String? {
        guard let path = transfer.requestedPath, let dataSize = transfer.dataSize, let rsrcSize = transfer.rsrcSize else {
            return "wired.error.internal_error"
        }
        let client = transfer.client
        var virtualPath = path
        var targetRealPath = filesController.resolvedVirtualPathByResolvingParent(for: virtualPath).resolvedRealPath
        let isSyncUpload = filesController.isWithinSyncTree(virtualPath: virtualPath)

        func targetIsTaken() -> Bool {
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: targetRealPath, isDirectory: &isDirectory)
            return exists && (!isSyncUpload || isDirectory.boolValue)
        }

        if targetIsTaken() {
            return "wired.error.file_exists"
        }

        if reserveUploadTarget(targetRealPath, for: transfer, waitingForOwnUpload: true) {
            // The previous upload may have completed while waiting for its end.
            if targetIsTaken() {
                releaseUploadTarget(targetRealPath)
                return "wired.error.file_exists"
            }
        } else {
            if !isSyncUpload {
                return "wired.error.file_exists"
            }

            virtualPath = conflictVirtualPath(for: path, username: client.user?.username ?? "unknown")
            targetRealPath = filesController.resolvedVirtualPathByResolvingParent(for: virtualPath).resolvedRealPath

            var conflictIsDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: targetRealPath, isDirectory: &conflictIsDirectory) ||
                conflictIsDirectory.boolValue ||
                !reserveUploadTarget(targetRealPath, for: transfer) {
                return "wired.error.file_exists"
            }
        }

        transfer.setPath(virtualPath)
        var realPath = targetRealPath

        if !realPath.hasSuffix(WiredTransferPartialExtension) {
            if let p = realPath.stringByAppendingPathExtension(ext: WiredTransferPartialExtension) {
                realPath = p
            }
        }

        var dataOffset = FileManager.sizeOfFile(atPath: realPath) ?? UInt64(0)

        let fd = open(realPath, O_WRONLY | O_APPEND | O_CREAT, S_IWUSR | S_IRUSR)

        if fd < 0 {
            Logger.error("Could not open upload \(realPath)")
            releaseUploadTarget(targetRealPath)
            return "wired.error.file_not_found"
        }

        // Resuming a partial file of another version would mix both: start over.
        if dataOffset > 0, !PartialUpload.matches(size: dataSize, fileDescriptor: fd) || dataOffset > dataSize {
            guard ftruncate(fd, 0) == 0 else {
                Logger.error("Could not reset partial upload \(realPath)")
                close(fd)
                releaseUploadTarget(targetRealPath)
                return "wired.error.internal_error"
            }
            dataOffset = 0
        }

        if dataOffset == 0 {
            PartialUpload.remember(size: dataSize, fileDescriptor: fd)
        }

        if lseek(fd, off_t(dataOffset), SEEK_SET) < 0 {
            Logger.error("Could not seek to \(dataOffset) in upload \(realPath)")
            close(fd)
            releaseUploadTarget(targetRealPath)
            return "wired.error.file_not_found"
        }

        let rsrcOffset = UInt64(0)

        if rsrcSize > 0 {
            // TODO: implement RSRC here
        } else {
            // realrsrcpath    = NULL;
            // rsrcOffset = 0
            // rsrcfd          = -1;
        }

        transfer.dataFd = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        transfer.dataOffset = dataOffset
        transfer.realDataPath = realPath
        transfer.rsrcOffset = UInt64(0)
        transfer.describe(dataSize: dataSize, rsrcSize: rsrcSize, from: dataOffset + rsrcOffset)
        transfer.remainingDataSize = dataSize - dataOffset
        transfer.remainingRsrcSize = rsrcSize - rsrcOffset

        return nil
    }

    // MARK: -
    private func runDownload(transfer: Transfer, client: Client, message: P7Message, flow: SpeedLimiter.Flow) -> Bool {
//        var remainingDataSize = Data()
//        remainingDataSize.append(uint64: transfer.remainingDataSize.bigEndian)
//
//        var remainingRsrcSize = Data()
//        remainingRsrcSize.append(uint64: transfer.remainingRsrcSize.bigEndian)

        let reply = P7Message(withName: "wired.transfer.download", spec: message.spec)
        reply.addParameter(field: "wired.file.path", value: transfer.pathTold ?? transfer.path)
        reply.addParameter(field: "wired.transfer.data", value: transfer.remainingDataSize)
        reply.addParameter(field: "wired.transfer.rsrc", value: transfer.remainingRsrcSize)
        reply.addParameter(field: "wired.transfer.finderinfo",
                           value: transfer.source.map(\.finderInfo) ?? FileManager.default.finderInfo(atPath: transfer.realDataPath))

        if let t = message.uint32(forField: "wired.transaction") {
            reply.addParameter(field: "wired.transaction", value: t)
        }

        if !transfer.client.socket.write(reply) {
            Logger.error("Could not write message \(reply.name!) to \(client.user!.username!)")
            return false
        }

        try? client.socket.set(interactive: false)

        let result = self.download(transfer: transfer, flow: flow)

        // Fails when the client already left, which does not change the result.
        try? client.socket.set(interactive: true)

        return result
    }

    #if canImport(Darwin)
    /// What the system receives ahead of what is read, on a new connection. It grants several times more by
    /// itself, and what was granted cannot be taken back when an upload turns out to be limited.
    static let firstBuffer: Int32? = 64 * 1024
    #else
    /// Small at first, then grows with what is read: just what is needed.
    static let firstBuffer: Int32? = nil
    #endif
    private static let largestBuffer: Int32 = 4 * 1024 * 1024

    /// Sets how far ahead of what is read the system receives an upload: when it is limited, two seconds of it.
    ///
    /// Otherwise the client believes that it has sent much more than what was read, and shows a progress and a
    /// speed that are not true; at a few KB per second, it then sees nothing move for minutes, and gives up.
    private func adaptBuffer(of client: Client, to flow: SpeedLimiter.Flow, current: inout Int32?) {
        let share = uploadSpeed.share(of: flow)
        // Without a limit, the system knows best, unless its choice was changed before.
        guard share != nil || current != nil else { return }
        let wanted = share.map { max(32_768, Int32(min(Double(Self.largestBuffer), $0 * 2))) } ?? Self.largestBuffer
        if let current, wanted == current || (wanted > current / 2 && wanted < current * 2) { return }
        #if !canImport(Darwin)
        // Asked for more than this, the system would give less than by itself.
        if current == nil, wanted > 131_072 { return }
        #endif
        current = wanted
        client.socket.setReceiveBuffer(bytes: wanted)
    }

    private func runUpload(transfer: Transfer, client: Client, message: P7Message, flow: SpeedLimiter.Flow) -> Bool {
        var buffer = Self.firstBuffer
        // Before the client is told to send.
        adaptBuffer(of: client, to: flow, current: &buffer)

        let reply = P7Message(withName: "wired.transfer.upload_ready", spec: message.spec)
        reply.addParameter(field: "wired.file.path", value: transfer.path)
        reply.addParameter(field: "wired.transfer.data_offset", value: transfer.dataOffset)
        reply.addParameter(field: "wired.transfer.rsrc_offset", value: transfer.rsrcOffset)

        if let t = message.uint32(forField: "wired.transaction") {
            reply.addParameter(field: "wired.transaction", value: t)
        }

        if !transfer.client.socket.write(reply) {
            Logger.error("Could not write message \(reply.name!) to \(client.user!.username!)")
            return false
        }

        var reply2: P7Message?
        while true {
            let incoming: P7Message
            do {
                incoming = try transfer.client.socket.readMessage(timeout: WiredTransferTimeout, enforceDeadline: true)
            } catch {
                Logger.error("Could not read message from \(client.user!.username!) while waiting for upload \(transfer.path): \(error)")
                return false
            }

            if incoming.name == "wired.transfer.upload" {
                reply2 = incoming
                break
            }

            if incoming.name == "wired.send_ping" {
                let pong = P7Message(withName: "wired.ping", spec: message.spec)
                if let t = incoming.uint32(forField: "wired.transaction") {
                    pong.addParameter(field: "wired.transaction", value: t)
                }
                if !transfer.client.socket.write(pong) {
                    Logger.error("Could not reply ping while waiting for upload \(transfer.path)")
                    return false
                }
                continue
            }

            Logger.error("Could not accept message \(incoming.name ?? "nil") from \(client.user!.username!): Expected 'wired.transfer.upload'")
            App.serverController.replyError(client: client, error: "wired.error.invalid_message", message: incoming)
            return false
        }

        guard let reply2 else {
            Logger.error("Missing 'wired.transfer.upload' payload from \(client.user!.username!) for \(transfer.path)")
            return false
        }

        // The client may not send more than it announced when requesting the upload.
        guard let remainingDataSize = reply2.uint64(forField: "wired.transfer.data"),
              let remainingRsrcSize = reply2.uint64(forField: "wired.transfer.rsrc"),
              remainingDataSize <= transfer.remainingDataSize,
              remainingRsrcSize <= transfer.remainingRsrcSize else {
            Logger.error("Invalid upload size from \(client.user!.username!) for \(transfer.path)")
            return false
        }

        transfer.remainingDataSize = remainingDataSize
        transfer.remainingRsrcSize = remainingRsrcSize

        // Fails when the client already left; what it sent before leaving is still to be read.
        try? client.socket.set(interactive: false)

        let result = self.upload(transfer: transfer, flow: flow, buffer: buffer)

        // Fails when the client already left, which is usual once everything is sent.
        try? client.socket.set(interactive: true)

        guard result else { return false }

        if transfer.transferred == (transfer.dataSize + transfer.rsrcSize) {
            let url = URL(fileURLWithPath: transfer.realDataPath.stringByDeletingPathExtension)

            do {
                // Some disks only report a failed write here.
                try transfer.dataFd.synchronize()
                guard FileManager.sizeOfFile(atPath: transfer.realDataPath) == transfer.dataSize else {
                    Logger.error("Upload of \(transfer.realDataPath!) is not complete on disk: " +
                        "\(FileManager.sizeOfFile(atPath: transfer.realDataPath) ?? 0) bytes, \(transfer.dataSize!) expected, " +
                        "resumed at \(transfer.dataOffset!)")
                    try? FileManager.default.removeItem(atPath: transfer.realDataPath)
                    return false
                }
                PartialUpload.forget(at: transfer.realDataPath)

                if filesController.isWithinSyncTree(virtualPath: transfer.path) {
                    // Replaces the previous version at once. If the file were missing, even briefly,
                    // another synchronised client could delete its own copy.
                    guard rename(transfer.realDataPath, url.path) == 0 else {
                        throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
                    }
                } else {
                    try FileManager.default.moveItem(at: URL(fileURLWithPath: transfer.realDataPath), to: url)
                }

                if transfer.executable {
                    if !FileManager.set(mode: 0o755, toPath: url.path) {
                        Logger.error("Could not set mode for executable \(url.path)")
                    }

//                    wd_files_move_comment(transfer->realdatapath, path, NULL, NULL);
//                    wd_files_move_label(transfer->realdatapath, path, NULL, NULL);
//
//                    if(wi_data_length(transfer->finderinfo) > 0)
//                        wi_fs_set_finder_info_for_path(transfer->finderinfo, path);

                    App.indexController.addIndex(forPath: url.path)
                }

                App.filesController.notifyDirectoryChanged(path: transfer.path.stringByDeletingLastPathComponent)
            } catch let error {
                Logger.error("Could not move \(transfer.realDataPath!) to \(url.path): \(error)")
                return false
            }
        } else {
            return false
        }

        return true
    }

    /// Waits until `flow` may go on, and returns how many of `bytes` may move. Returns `nil` as soon as the
    /// client is gone, so that its place is free for another.
    private func pass(_ transfer: Transfer, _ flow: SpeedLimiter.Flow, bytes: Int) -> Int? {
        transfer.setHeldBack(true)
        defer { transfer.setHeldBack(false) }
        return limiter(for: transfer.type).pass(flow, bytes: bytes) { Self.hasLeft(transfer.client) }
    }

    /// Whether this server ended the connection.
    private static func isEnded(_ client: Client) -> Bool {
        client.state != .LOGGED_IN || !client.socket.connected
    }

    private static func hasLeft(_ client: Client) -> Bool {
        isEnded(client) || client.socket.peerActivity() == .hasLeft
    }

    private struct ConnectionEnded: Error {}

    private func download(transfer: Transfer, flow: SpeedLimiter.Flow) -> Bool {
        var data = true
        var result = true
        var sendbytes: UInt64 = 0
        // let transfers = self.transfers[transfer.user.username!]
        // Small blocks on a slow link, large ones on a fast link.
        var blockSizer = TransferBlockSizer()

        while transfer.client.state == .LOGGED_IN {
            // One step per pool: without it the blocks of a whole transfer stay in memory on macOS.
            let goesOn: Bool = transferStep {
                if data && transfer.remainingDataSize == 0 {
                    data = false
                }

                if !data && transfer.remainingRsrcSize == 0 {
                    return false
                }

                // The file may have grown since its size was announced: never send more than that.
                var wanted = min(transfer.remainingDataSize, UInt64(blockSizer.size))
                if let source = transfer.source { wanted = min(wanted, UInt64(source.wait())) }
                if wanted > 0, let size = downloadSpeed.blockSize(for: flow) {
                    guard let allowed = pass(transfer, flow, bytes: Int(min(wanted, UInt64(size)))) else {
                        result = false
                        return false
                    }
                    wanted = UInt64(allowed)
                }
                let buffer = transfer.source?.read(Int(wanted)) ?? (try? transfer.dataFd.read(upToCount: Int(wanted))) ?? Data()
                let readbytes = UInt64(buffer.count)

                if readbytes <= 0 {
                    Logger.error("Could not read download from \(transfer.realDataPath ?? transfer.path)")

                    result = false
                    return false
                }

                // TODO: wait timeout ?

                if transfer.client.state != .LOGGED_IN {
                    result = false
                    return false
                }

                if data {
                    sendbytes = (transfer.remainingDataSize < readbytes) ? transfer.remainingDataSize : readbytes
                } else {
                    sendbytes = (transfer.remainingRsrcSize < readbytes) ? transfer.remainingRsrcSize : readbytes
                }

                do {
                    // A linked server reads as fast as its own user does.
                    try transfer.client.socket.writeOOB(data: buffer, timeout: WiredTransferTimeout, isPatient: transfer.pathTold != nil)
                } catch {
                    Logger.error("Could not write download to \(transfer.client.user!.username!)")

                    result = false
                    return false
                }

                if data {
                    transfer.remainingDataSize -= sendbytes
                } else {
                    transfer.remainingRsrcSize -= sendbytes
                }

                transfer.noteTransferredBytes(sendbytes)
                transfer.noteSpeed(bytes: Int(sendbytes))
                blockSizer.sent(Int(sendbytes))
                return true
            }
            if !goesOn { break }
        }

        return result
    }

    private func upload(transfer: Transfer, flow: SpeedLimiter.Flow, buffer: Int32?) -> Bool {
        var buffer = buffer
        var data = true
        var result = true
        let limiter = uploadSpeed

        while transfer.client.state == .LOGGED_IN {
            // One step per pool: without it the blocks of a whole transfer stay in memory on macOS.
            let goesOn: Bool = transferStep {
                if transfer.remainingDataSize == 0 {
                    data = false
                }

                if !data && transfer.remainingRsrcSize == 0 {
                    return false
                }

                // TODO: wait timeout ?

                if transfer.client.state != .LOGGED_IN {
                    result = false
                    return false
                }

                // A limited upload is read little by little. The client cannot send faster than this
                // once the buffers between both are full.
                let isLimited = limiter.blockSize(for: flow) != nil
                adaptBuffer(of: transfer.client, to: flow, current: &buffer)
                var paid = 0
                let allowance: (Int) throws -> Int = { [self] left in
                    // Lifted meanwhile: the rest of the block may come at once.
                    let part = min(left, limiter.blockSize(for: flow) ?? left)
                    guard let allowed = pass(transfer, flow, bytes: part) else {
                        if Self.isEnded(transfer.client) { throw ConnectionEnded() }
                        // The client left. What is still to be read has already arrived: waiting would only
                        // keep the place of another. It is kept, to be resumed.
                        return left
                    }
                    paid += allowed
                    transfer.noteSpeed(bytes: allowed)
                    return allowed
                }

                let inData: Data
                do {
                    inData = try transfer.client.socket.readOOB(timeout: WiredTransferTimeout, allowance: isLimited ? allowance : nil)
                } catch {
                    Logger.error("Could not read upload from \(transfer.realDataPath!): \(error)")
                    result = false
                    return false
                }

                let expectedBytes: UInt64 = data ? transfer.remainingDataSize : transfer.remainingRsrcSize
                guard UInt64(inData.count) <= expectedBytes else {
                    Logger.error("Upload of \(transfer.realDataPath!) exceeds its announced size")
                    result = false
                    return false
                }

                var readBytes: UInt64 = 0

                let written: Bool = inData.withUnsafeBytes { rawBuffer in
                    readBytes = UInt64(rawBuffer.count)
                    guard let baseAddress = rawBuffer.baseAddress else { return false }

                    // A nearly full disk may accept only part of the data.
                    var offset = 0
                    while offset < rawBuffer.count {
                        let count = write(transfer.dataFd.fileDescriptor, baseAddress + offset, rawBuffer.count - offset)
                        if count < 0 && errno == EINTR { continue }
                        guard count > 0 else { return false }
                        offset += count
                    }
                    return true
                }

                if !written {
                    Logger.error("Could not write upload \(transfer.realDataPath!): \(String(cString: strerror(errno)))")
                    result = false
                    return false
                }

                if data {
                    transfer.remainingDataSize -= readBytes
                } else {
                    transfer.remainingRsrcSize -= readBytes
                }

                transfer.noteTransferredBytes(readBytes)
                if isLimited, !Self.hasLeft(transfer.client) {
                    // What counts is the size in the file, which is larger when the block was compressed.
                    limiter.settle(flow, paid: paid, used: Int(readBytes))
                    transfer.setHeldBack(true)
                    _ = limiter.payDebt(of: flow, isCancelled: { Self.hasLeft(transfer.client) }, onPaid: { transfer.noteSpeed(bytes: $0) })
                    transfer.setHeldBack(false)
                } else if !isLimited {
                    transfer.noteSpeed(bytes: Int(readBytes))
                }
                return true
            }
            if !goesOn { break }
        }

        return result
    }
}

private extension TransfersController {
    /// Reserves `path`, which only one upload may write at a time.
    ///
    /// After a network loss, the interrupted upload may still hold the path when its user
    /// resumes it. In that case wait for it to end, and end it if nothing arrives any more.
    func reserveUploadTarget(_ path: String, for transfer: Transfer, waitingForOwnUpload: Bool = false) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while true {
            let holder: Transfer? = uploadPathStateLock.withLock {
                if let holder = activeUploadTargets[path] { return holder }
                activeUploadTargets[path] = transfer
                return nil
            }
            guard let holder else { return true }
            guard waitingForOwnUpload, Date() < deadline,
                  let login = transfer.client.user?.username,
                  holder.client.user?.username == login else { return false }

            if holder.idleDuration > 3 { holder.client.socket.abort() }
            usleep(50_000)
        }
    }

    func releaseUploadTarget(_ path: String) {
        uploadPathStateLock.lock()
        activeUploadTargets[path] = nil
        uploadPathStateLock.unlock()
    }

    func releaseUploadTarget(of transfer: Transfer) {
        uploadPathStateLock.withLock {
            activeUploadTargets = activeUploadTargets.filter { $0.value !== transfer }
        }
    }

    func conflictVirtualPath(for path: String, username: String) -> String {
        let base = path.stringByDeletingPathExtension
        let ext = path.pathExtension
        let stamp = Int(Date().timeIntervalSince1970)
        let safeUser = username.replacingOccurrences(of: " ", with: "_")
        var candidate = "\(base).conflict.\(safeUser).\(stamp)"
        if !ext.isEmpty {
            candidate += ".\(ext)"
        }
        return candidate
    }
}

/// Size announced for a partial upload, kept with the file to recognise it when resuming.
private enum PartialUpload {
    private static let attribute = "user.fr.read-write.wired.upload-size"

    static func remember(size: UInt64, fileDescriptor: Int32) {
        let value = Array(String(size).utf8)
        #if os(Linux)
        _ = fsetxattr(fileDescriptor, attribute, value, value.count, 0)
        #else
        _ = fsetxattr(fileDescriptor, attribute, value, value.count, 0, 0)
        #endif
    }

    /// Without a known size, only file systems unable to store it are trusted as before.
    static func matches(size: UInt64, fileDescriptor: Int32) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 32)
        #if os(Linux)
        let count = fgetxattr(fileDescriptor, attribute, &buffer, buffer.count)
        // `count` is the result of a system call: negative means failure.
        // swiftlint:disable:next empty_count
        let unsupported = count < 0 && (errno == EOPNOTSUPP || errno == ENOTSUP)
        #else
        let count = fgetxattr(fileDescriptor, attribute, &buffer, buffer.count, 0, 0)
        let unsupported = count < 0 && errno == ENOTSUP
        #endif
        guard count >= 0 else { return unsupported }
        return String(decoding: buffer.prefix(count), as: UTF8.self) == String(size)
    }

    static func forget(at path: String) {
        #if os(Linux)
        _ = removexattr(path, attribute)
        #else
        _ = removexattr(path, attribute, 0)
        #endif
    }
}

/// Runs one step of a transfer. On Apple systems the blocks read, encrypted and sent in a step are
/// released when a pool drains; a transfer thread has none of its own, so a download of 1.5 GB held
/// more than 1 GB until it ended.
private func transferStep(_ body: () -> Bool) -> Bool {
    #if canImport(Darwin)
    return autoreleasepool(invoking: body)
    #else
    return body()
    #endif
}
