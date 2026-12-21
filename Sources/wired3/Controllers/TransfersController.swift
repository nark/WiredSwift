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

    var transfers: [Transfer] = []
    var usersDownloadTransfers: [String: [Transfer]] = [:]
    var usersUploadTransfers: [String: [Transfer]] = [:]

    let transfersLock = Lock()

    // MARK: - Queueing (Wired 2/3 style)
    //
    // The original Wired transfers queue is not a simple FIFO: it recomputes queue positions
    // with fairness between users (round-robin) while respecting global and per-user
    // concurrency limits separately for downloads and uploads.
    //
    // Each transfer runs on the thread of its connection. By default, limits are *disabled*:
    // no queue messages, immediate start.
    // Configure limits externally if/when needed.
    public var totalDownloadLimit: Int?
    public var totalUploadLimit: Int?
    public var perUserDownloadLimit: Int?
    public var perUserUploadLimit: Int?

    private struct QueueEntry {
        let queuedAt: Date
        let userKey: String
        let isDownload: Bool
        let condition: NSCondition
        var position: Int            // 0 = ready, >0 = queued position
        var reserved: Bool           // counted as active (slot reserved)
    }

    private let queueStateLock = NSLock()
    private var queueEntries: [ObjectIdentifier: QueueEntry] = [:]

    private let queueRecalcDispatchQueue = DispatchQueue(label: "wired3.transfers.queue-recalc")
    private let queueRecalcStateLock = NSLock()
    private var queueNeedsRecalc: Bool = false
    private var queueRecalcScheduled: Bool = false

    private var activeDownloads: Int = 0
    private var activeUploads: Int = 0
    private var userActiveDownloads: [String: Int] = [:]
    private var userActiveUploads: [String: Int] = [:]
    private let uploadPathStateLock = NSLock()
    private var activeUploadTargets: [String: Transfer] = [:]

    private func effectiveLimit(_ value: Int?) -> Int? {
        guard let value else { return nil }
        // Wired semantics: 0 means unlimited.
        return value > 0 ? value : nil
    }

    public init(filesController: FilesController) {
        self.filesController = filesController
    }

    // MARK: -
    private func add(transfer: Transfer, user: User) {
        self.transfersLock.exclusivelyWrite {
            var dictionary = transfer.type == .download ? self.usersDownloadTransfers : self.usersUploadTransfers

            if dictionary[user.username!] == nil {
                dictionary[user.username!] = []
            }

            self.transfers.append(transfer)
            dictionary[user.username!]?.append(transfer)

            if transfer.type == .download {
                self.usersDownloadTransfers = dictionary
            } else {
                self.usersUploadTransfers   = dictionary
            }

            // Register queue entry.
            self.registerQueueEntry(for: transfer, user: user)
        }

        self.signalQueueRecalc()
    }

    private func remove(transfer: Transfer, user: User) {
        self.transfersLock.exclusivelyWrite {
            if let index = self.transfers.firstIndex(of: transfer) {
                self.transfers.remove(at: index)

                if transfer.type == .download {
                    self.usersDownloadTransfers[user.username!] = nil
                } else {
                    self.usersUploadTransfers[user.username!] = nil
                }
            }

            self.unregisterQueueEntry(for: transfer)
        }

        self.signalQueueRecalc()
    }

    // MARK: - Internal queue helpers
    private func userKey(for user: User) -> String {
        // Wired 2 uses login + ip. Here, we keep the existing mapping based on username
        // (this controller already keys dictionaries by username) to avoid breaking behaviour.
        return user.username ?? "unknown"
    }

    private func registerQueueEntry(for transfer: Transfer, user: User) {
        let id = ObjectIdentifier(transfer)
        queueStateLock.lock()
        defer { queueStateLock.unlock() }

        if queueEntries[id] != nil { return }

        let entry = QueueEntry(
            queuedAt: Date(),
            userKey: userKey(for: user),
            isDownload: (transfer.type == .download),
            condition: NSCondition(),
            position: 1,
            reserved: false
        )

        queueEntries[id] = entry
    }

    private func unregisterQueueEntry(for transfer: Transfer) {
        let id = ObjectIdentifier(transfer)
        queueStateLock.lock()
        defer { queueStateLock.unlock() }

        guard var entry = queueEntries[id] else { return }

        // If this transfer had reserved a slot, release it.
        if entry.reserved {
            if entry.isDownload {
                activeDownloads = max(0, activeDownloads - 1)
                let cur = userActiveDownloads[entry.userKey] ?? 0
                userActiveDownloads[entry.userKey] = max(0, cur - 1)
            } else {
                activeUploads = max(0, activeUploads - 1)
                let cur = userActiveUploads[entry.userKey] ?? 0
                userActiveUploads[entry.userKey] = max(0, cur - 1)
            }
            entry.reserved = false
        }

        // Wake any waiter.
        entry.condition.lock()
        entry.condition.broadcast()
        entry.condition.unlock()

        queueEntries.removeValue(forKey: id)
    }

    private func signalQueueRecalc() {
        queueRecalcStateLock.lock()
        queueNeedsRecalc = true
        let shouldSchedule = !queueRecalcScheduled
        if shouldSchedule {
            queueRecalcScheduled = true
        }
        queueRecalcStateLock.unlock()

        guard shouldSchedule else { return }

        queueRecalcDispatchQueue.async { [weak self] in
            self?.drainQueueRecomputes()
        }
    }

    private func drainQueueRecomputes() {
        while true {
            queueRecalcStateLock.lock()
            let shouldRecompute = queueNeedsRecalc
            queueNeedsRecalc = false

            if !shouldRecompute {
                queueRecalcScheduled = false
                queueRecalcStateLock.unlock()
                return
            }

            queueRecalcStateLock.unlock()

            recomputeQueuePositions()
        }
    }

    private func recomputeQueuePositions() {
        // Snapshot queued entries.
        queueStateLock.lock()
        var entries = queueEntries
        // We will mutate back under the same lock.

        // Build per-user queues (only entries that are not already ready).
        var perUser: [String: [(ObjectIdentifier, QueueEntry)]] = [:]
        for (id, entry) in entries {
            if entry.position == 0 { continue }
            perUser[entry.userKey, default: []].append((id, entry))
        }

        // Sort each user's queue by queuedAt.
        for key in perUser.keys {
            perUser[key]?.sort { $0.1.queuedAt < $1.1.queuedAt }
        }

        // Sort user keys by the oldest queued transfer in their queue.
        let sortedUserKeys = perUser.keys.sorted { a, b in
            let da = perUser[a]!.first!.1.queuedAt
            let db = perUser[b]!.first!.1.queuedAt
            return da < db
        }

        // Compute the maximum queue length.
        let longest = perUser.values.map { $0.count }.max() ?? 0
        var positionCounter = 1

        // Local counters start from current reserved slots.
        var newActiveDownloads = activeDownloads
        var newActiveUploads = activeUploads
        var newUserDownloads = userActiveDownloads
        var newUserUploads = userActiveUploads

        let totalDownloadLimit = effectiveLimit(self.totalDownloadLimit)
        let totalUploadLimit = effectiveLimit(self.totalUploadLimit)
        let perUserDownloadLimit = effectiveLimit(self.perUserDownloadLimit)
        let perUserUploadLimit = effectiveLimit(self.perUserUploadLimit)

        func canReserve(_ e: QueueEntry) -> Bool {
            if e.isDownload {
                if let lim = totalDownloadLimit, newActiveDownloads >= lim { return false }
                if let lim = perUserDownloadLimit, (newUserDownloads[e.userKey] ?? 0) >= lim { return false }
            } else {
                if let lim = totalUploadLimit, newActiveUploads >= lim { return false }
                if let lim = perUserUploadLimit, (newUserUploads[e.userKey] ?? 0) >= lim { return false }
            }
            return true
        }

        // Round-robin across users.
        for i in 0..<longest {
            for userKey in sortedUserKeys {
                guard let queue = perUser[userKey], i < queue.count else { continue }
                let (id, oldEntry) = queue[i]

                var updated = oldEntry
                let shouldBeReady = canReserve(oldEntry)

                if shouldBeReady {
                    updated.position = 0

                    if !updated.reserved {
                        updated.reserved = true
                        if updated.isDownload {
                            newActiveDownloads += 1
                            newUserDownloads[updated.userKey] = (newUserDownloads[updated.userKey] ?? 0) + 1
                        } else {
                            newActiveUploads += 1
                            newUserUploads[updated.userKey] = (newUserUploads[updated.userKey] ?? 0) + 1
                        }
                    }
                } else {
                    updated.position = positionCounter
                    positionCounter += 1
                }

                // Store updated entry.
                entries[id] = updated
                if let transfer = self.transfers.first(where: { ObjectIdentifier($0) == id }) {
                    transfer.queuePosition = updated.position
                }

                // Notify waiters if position changed.
                if updated.position != oldEntry.position {
                    updated.condition.lock()
                    updated.condition.broadcast()
                    updated.condition.unlock()
                }
            }
        }

        // Commit updated entries and counters.
        queueEntries = entries
        activeDownloads = newActiveDownloads
        activeUploads = newActiveUploads
        userActiveDownloads = newUserDownloads
        userActiveUploads = newUserUploads

        queueStateLock.unlock()
    }

    // MARK: -
    public func run(transfer: Transfer, client: Client, message: P7Message) -> Bool {
        var result = false

        self.add(transfer: transfer, user: client.user!)

        // Runs on the thread of this connection, so a slow client does not take another one's turn.
        if self.wait(untilReady: transfer, client: client, message: message) {
            transfer.state = .running

            if transfer.type == .download {
                result = self.runDownload(transfer: transfer, client: client, message: message)
            } else {
                result = self.runUpload(transfer: transfer, client: client, message: message)
            }
        }

        self.remove(transfer: transfer, user: client.user!)
        try? transfer.dataFd?.close()
        releaseUploadTarget(of: transfer)

        return result
    }

    public func download(path: String, dataOffset: UInt64, rsrcOffset: UInt64, client: Client, message: P7Message) -> Transfer? {
        let transfer = Transfer(path: path, client: client, message: message, type: .download)

        transfer.dataOffset = dataOffset
        transfer.rsrcOffset = rsrcOffset
        transfer.realDataPath = filesController.resolvedVirtualPath(for: path).resolvedRealPath

        do {
            transfer.dataFd = try FileHandle(forReadingFrom: URL(fileURLWithPath: transfer.realDataPath))
        } catch let error {
            Logger.error("Error while reading file \(error)")
            return nil
        }

        transfer.rsrcFd = nil // not implemented
        transfer.dataSize = File.size(path: transfer.realDataPath)
        transfer.rsrcSize = UInt64(0)

        // Offsets come from the client.
        guard dataOffset <= transfer.dataSize, rsrcOffset <= transfer.rsrcSize else {
            try? transfer.dataFd.close()
            Logger.error("Invalid download offset for \(transfer.realDataPath ?? "")")
            return nil
        }

        transfer.transferred = dataOffset + rsrcOffset
        transfer.remainingDataSize = transfer.dataSize - dataOffset
        transfer.remainingRsrcSize = transfer.rsrcSize - rsrcOffset
        transfer.actualTransferred = UInt64(0)

        do {
            try transfer.dataFd.seek(toOffset: dataOffset)
        } catch let error {
            try? transfer.dataFd.close()
            Logger.error("Error \(error) seeking file \(transfer.realDataPath ?? "")")
            return nil
        }

        return transfer
    }

    public func upload(path: String, dataSize: UInt64, rsrcSize: UInt64, executable: Bool, client: Client, message: P7Message) -> Transfer? {
        let transfer = Transfer(path: path, client: client, message: message, type: .upload)
        var virtualPath = path
        var targetRealPath = filesController.resolvedVirtualPathByResolvingParent(for: virtualPath).resolvedRealPath
        let isSyncUpload = filesController.isWithinSyncTree(virtualPath: virtualPath)

        func targetIsTaken() -> Bool {
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: targetRealPath, isDirectory: &isDirectory)
            return exists && (!isSyncUpload || isDirectory.boolValue)
        }

        if targetIsTaken() {
            App.serverController.replyError(client: client, error: "wired.error.file_exists", message: message)
            return nil
        }

        if reserveUploadTarget(targetRealPath, for: transfer, waitingForOwnUpload: true) {
            // The previous upload may have completed while waiting for its end.
            if targetIsTaken() {
                releaseUploadTarget(targetRealPath)
                App.serverController.replyError(client: client, error: "wired.error.file_exists", message: message)
                return nil
            }
        } else {
            if !isSyncUpload {
                App.serverController.replyError(client: client, error: "wired.error.file_exists", message: message)
                return nil
            }

            virtualPath = conflictVirtualPath(for: path, username: client.user?.username ?? "unknown")
            targetRealPath = filesController.resolvedVirtualPathByResolvingParent(for: virtualPath).resolvedRealPath

            var conflictIsDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: targetRealPath, isDirectory: &conflictIsDirectory) ||
                conflictIsDirectory.boolValue ||
                !reserveUploadTarget(targetRealPath, for: transfer) {
                App.serverController.replyError(client: client, error: "wired.error.file_exists", message: message)
                return nil
            }
        }

        transfer.path = virtualPath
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
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            releaseUploadTarget(targetRealPath)
            return nil
        }

        // Resuming a partial file of another version would mix both: start over.
        if dataOffset > 0, !PartialUpload.matches(size: dataSize, fileDescriptor: fd) || dataOffset > dataSize {
            guard ftruncate(fd, 0) == 0 else {
                Logger.error("Could not reset partial upload \(realPath)")
                close(fd)
                App.serverController.replyError(client: client, error: "wired.error.internal_error", message: message)
                releaseUploadTarget(targetRealPath)
                return nil
            }
            dataOffset = 0
        }

        if dataOffset == 0 {
            PartialUpload.remember(size: dataSize, fileDescriptor: fd)
        }

        if lseek(fd, off_t(dataOffset), SEEK_SET) < 0 {
            Logger.error("Could not seek to \(dataOffset) in upload \(realPath)")
            close(fd)
            App.serverController.replyError(client: client, error: "wired.error.file_not_found", message: message)
            releaseUploadTarget(targetRealPath)
            return nil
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
        transfer.dataSize = dataSize
        transfer.rsrcSize = rsrcSize
        transfer.dataOffset = dataOffset
        transfer.rsrcOffset = UInt64(0)
        transfer.transferred = dataOffset + rsrcOffset
        transfer.executable = executable
        transfer.remainingDataSize = dataSize - dataOffset
        transfer.remainingRsrcSize = rsrcSize - rsrcOffset
        transfer.actualTransferred = UInt64(0)

        return transfer
    }

    // MARK: -
    private func wait(untilReady transfer: Transfer, client: Client, message: P7Message) -> Bool {
        // If no queue limits are active, transfers are immediately ready.
        let hasActiveLimits =
            effectiveLimit(totalDownloadLimit) != nil ||
            effectiveLimit(totalUploadLimit) != nil ||
            effectiveLimit(perUserDownloadLimit) != nil ||
            effectiveLimit(perUserUploadLimit) != nil

        if !hasActiveLimits {
            return true
        }

        // Make sure we have at least one recompute pass.
        self.signalQueueRecalc()

        let id = ObjectIdentifier(transfer)

        while client.state == .LOGGED_IN {
            // Snapshot current queue position.
            queueStateLock.lock()
            guard let entry = queueEntries[id] else {
                queueStateLock.unlock()
                return false
            }
            let position = entry.position
            let cond = entry.condition
            queueStateLock.unlock()

            if position == 0 {
                return true
            }

            // Only send queue messages when we are actually queued.
            let reply = P7Message(withName: "wired.transfer.queue", spec: message.spec)
            reply.addParameter(field: "wired.file.path", value: transfer.path)
            reply.addParameter(field: "wired.transfer.queue_position", value: UInt32(position))
            if let t = message.uint32(forField: "wired.transaction") {
                reply.addParameter(field: "wired.transaction", value: t)
            }
            if !client.socket.write(reply) {
                return false
            }

            // Wait until the queue thread recomputes (or timeout to re-send position).
            cond.lock()
            _ = cond.wait(until: Date().addingTimeInterval(1.0))
            cond.unlock()
        }

        return false

    }

    private func runDownload(transfer: Transfer, client: Client, message: P7Message) -> Bool {
//        var remainingDataSize = Data()
//        remainingDataSize.append(uint64: transfer.remainingDataSize.bigEndian)
//
//        var remainingRsrcSize = Data()
//        remainingRsrcSize.append(uint64: transfer.remainingRsrcSize.bigEndian)

        let reply = P7Message(withName: "wired.transfer.download", spec: message.spec)
        reply.addParameter(field: "wired.file.path", value: transfer.path)
        reply.addParameter(field: "wired.transfer.data", value: transfer.remainingDataSize)
        reply.addParameter(field: "wired.transfer.rsrc", value: transfer.remainingRsrcSize)
        reply.addParameter(field: "wired.transfer.finderinfo", value: FileManager.default.finderInfo(atPath: transfer.realDataPath))

        if let t = message.uint32(forField: "wired.transaction") {
            reply.addParameter(field: "wired.transaction", value: t)
        }

        if !transfer.client.socket.write(reply) {
            Logger.error("Could not write message \(reply.name!) to \(client.user!.username!)")
            return false
        }

        try? client.socket.set(interactive: false)

        let result = self.download(transfer: transfer)

        // Fails when the client already left, which does not change the result.
        try? client.socket.set(interactive: true)

        return result
    }

    private func runUpload(transfer: Transfer, client: Client, message: P7Message) -> Bool {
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

        let result = self.upload(transfer: transfer)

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

    private func download(transfer: Transfer) -> Bool {
        var data = true
        var result = true
        var sendbytes: UInt64 = 0
        // let transfers = self.transfers[transfer.user.username!]
        transfer.beginSpeedMeasurement()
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
                let wanted = min(transfer.remainingDataSize, UInt64(blockSizer.size))
                let buffer = (try? transfer.dataFd.read(upToCount: Int(wanted))) ?? Data()
                let readbytes = UInt64(buffer.count)

                if readbytes <= 0 {
                    Logger.error("Could not read download from \(transfer.realDataPath!)")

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
                    let write = try transfer.client.socket.writeOOB(data: buffer, timeout: WiredTransferTimeout)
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
                blockSizer.sent(Int(sendbytes))
                return true
            }
            if !goesOn { break }
        }

        transfer.finishSpeedMeasurement()

        return result
    }

    private func upload(transfer: Transfer) -> Bool {
        var data = true
        var result = true
        transfer.beginSpeedMeasurement()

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

                let inData: Data
                do {
                    inData = try transfer.client.socket.readOOB(timeout: WiredTransferTimeout)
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
                return true
            }
            if !goesOn { break }
        }

        transfer.finishSpeedMeasurement()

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
