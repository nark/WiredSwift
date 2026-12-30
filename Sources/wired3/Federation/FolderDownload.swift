import Foundation
import WiredSwift

/// Where the bytes of a download come from, when it is not from a file of this server for one of its users.
/// All is called on the thread of the transfer.
protocol DownloadSource: AnyObject {
    /// Prepares the file once the transfer has its turn, and describes it to `transfer`.
    /// - Returns: The error to answer with, if any.
    func open(for transfer: Transfer) -> String?
    /// Waits for bytes.
    /// - Returns: How many can be read at once, zero when no more come.
    func wait() -> Int
    /// - Parameter count: At most what `wait()` said.
    func read(_ count: Int) -> Data
    /// Comes at the end, and before each time the transfer has to wait.
    func close()
    var finderInfo: Data? { get }
}

/// A file of a shared folder, for a linked server.
final class SharedFileSource: DownloadSource {
    private let controller: FederationController
    private let link: String
    private let share: String
    private let path: String
    private var file: FileHandle?
    private(set) var finderInfo: Data?

    init(controller: FederationController, link: String, share: String, path: String) {
        self.controller = controller
        self.link = link
        self.share = share
        self.path = path
    }

    /// Where it is on this server, for its administrators.
    var pathHere: String? { controller.folderShares(with: link).first { $0.id == share }.map { $0.path + "/" + path } }

    /// Asked from another thread when the shares or the rights change.
    func isStillShared(with link: String) -> Bool { controller.sharedFolder(share, with: link)?.item(at: path) != nil }

    func open(for transfer: Transfer) -> String? {
        guard let offset = transfer.dataOffset, let opened = controller.sharedFolder(share, with: link)?.open(path) else {
            return "wired.error.file_not_found"
        }
        guard offset <= opened.size, (try? opened.handle.seek(toOffset: offset)) != nil else {
            try? opened.handle.close()
            return "wired.error.internal_error"
        }
        file = opened.handle
        finderInfo = FileManager.default.finderInfo(atPath: opened.diskPath)
        transfer.describe(dataSize: opened.size, rsrcSize: 0, from: offset)
        transfer.remainingDataSize = opened.size - offset
        transfer.remainingRsrcSize = 0
        return nil
    }

    func wait() -> Int { file == nil ? 0 : Int.max }

    func read(_ count: Int) -> Data { (try? file?.read(upToCount: count)) ?? Data() }

    func close() {
        try? file?.close()
        file = nil
    }
}

extension FederationController {
    /// Sends one file to a linked server, for one of its users, whom it does not name. It goes through the same
    /// queue and the same limits as the others.
    func serveDownload(_ message: P7Message, link id: String, socket: P7Socket) {
        let share = LinkLimits.uuid(message.uuid(forField: "wired.federation.share")) ?? "", path = message.string(forField: "wired.file.path") ?? ""
        let offset = message.uint64(forField: "wired.transfer.data_offset") ?? 0
        guard let server = recognized(message, .download, link: id, details: [id, share, path, String(offset)], socket: socket) else { return }
        func refuse(_ error: String) { _ = socket.write(Self.error(error, spec: socket.spec)) }
        guard let transfers = App?.transfersController, let users = App?.usersController,
              LinkLimits.fileNames(path) != nil else { return refuse("wired.error.file_not_found") }

        let source = SharedFileSource(controller: self, link: id, share: share, path: path)
        guard let pathHere = source.pathHere else { return refuse("wired.error.file_not_found") }
        // It is no user: it is in no list but that of the transfers.
        let client = Client(userID: users.nextUserID(), socket: socket)
        client.user = User(username: ReservedIdentifier.peer(id).name, password: "")
        client.nick = server.name
        client.ip = socket.getClientIP()
        client.loginTime = Date()
        client.servingThread = Foundation.Thread.current
        client.state = .LOGGED_IN
        let transfer = Transfer(path: pathHere, client: client, message: message, type: .download)
        socket.longestStall = FederationTiming.current.transferStall
        transfer.source = source
        transfer.pathTold = path
        transfer.dataOffset = offset
        transfer.rsrcOffset = 0
        client.setTransfer(transfer)

        // Known before the file is opened: from then on, a share that closes ends it.
        guard change({ state -> Bool in
            guard state.isRunning, let link = state.links[id], link.server.status == .active,
                  link.folders.downloads.count < LinkLimits.downloads * 2 else { return false }
            state.links[id]?.folders.downloads.append(client)
            return true
        }) else { return refuse("wired.error.internal_error") }
        defer { change { $0.links[id]?.folders.downloads.removeAll { $0 === client } } }

        let isComplete = transfers.run(transfer: transfer, client: client, message: message)
        if !transfer.hasStarted, let error = transfer.refusal { refuse(error) }
        if transfer.hasStarted {
            perform("count a download") { try store.noteDownload(by: id, bytes: transfer.actualTransferred ?? 0, isComplete: isComplete) }
        }
    }

    /// The linked servers that download files of this one.
    var downloadingClients: [Client] {
        read { state in state.links.values.flatMap(\.folders.downloads) }.sorted { $0.userID < $1.userID }
    }
}
