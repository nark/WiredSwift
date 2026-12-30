import Foundation
import WiredSwift

/// Answers what a linked server asks about the folders shared with it, on the connection of `IncomingLink`.
/// It has a thread of its own: a long list does not hold back the boards.
final class FolderAnswers {
    private let id: String
    private let controller: FederationController
    private let spec: P7Spec
    /// Writes in turn with all that goes through the connection.
    private let write: (P7Message) -> Bool
    private let queue = DispatchQueue(label: "fr.read-write.wired3.link-folders")
    private let lock = NSLock()
    private var pending = 0
    private static let maxPending = 16

    init(id: String, controller: FederationController, spec: P7Spec, write: @escaping (P7Message) -> Bool) {
        self.id = id
        self.controller = controller
        self.spec = spec
        self.write = write
    }

    var isIdle: Bool { lock.withLock { pending == 0 } }

    /// `wired.federation.folders`, as the folders are now.
    static func announcement(_ folders: SharedFolders, spec: P7Spec) -> P7Message {
        let message = P7Message(withName: "wired.federation.folders", spec: spec)
        message.addParameter(field: "wired.federation.folder_ids", value: folders.entries.map(\.folder.share.id))
        message.addParameter(field: "wired.federation.folder_names", value: folders.entries.map(\.name))
        return message
    }

    /// - Returns: `false` when the message is about something else.
    func answers(_ message: P7Message) -> Bool {
        guard message.name == "wired.federation.list_directory" || message.name == "wired.federation.get_info" else { return false }
        guard lock.withLock({ () -> Bool in
            guard pending < Self.maxPending else { return false }
            pending += 1
            return true
        }) else {
            _ = reply(FederationController.error("wired.error.internal_error", spec: spec), to: message)
            return true
        }
        queue.async {
            if message.name == "wired.federation.get_info" { self.sendInfo(for: message) } else { self.sendList(for: message) }
            self.lock.withLock { self.pending -= 1 }
        }
        return true
    }

    private func sendList(for request: P7Message) {
        guard let share = request.uuid(forField: "wired.federation.share") else { return sendFolders(for: request) }
        // The same answer for what does not exist and for what is not shared.
        var isShared = true
        guard let folder = LinkLimits.uuid(share).flatMap({ controller.sharedFolder($0, with: id) }),
              folder.list(request.string(forField: "wired.file.path") ?? "", recursive: request.bool(forField: "wired.file.recursive") ?? false, { file in
                  // It may be closed in the middle of a long list.
                  isShared = controller.isShared(folder: folder.share.id, with: id)
                  return isShared && send(file, to: request)
              }), isShared else { return refuse(request) }
        _ = reply(P7Message(withName: "wired.federation.file_list.done", spec: spec), to: request)
    }

    private func sendFolders(for request: P7Message) {
        for entry in controller.sharedFolders(with: id).entries {
            guard let item = entry.folder.item(at: "") else { continue }
            var file = entry.folder.describe(item)
            file.path = entry.name
            file.share = entry.folder.share.id
            guard send(file, to: request) else { return }
        }
        _ = reply(P7Message(withName: "wired.federation.file_list.done", spec: spec), to: request)
    }

    private func sendInfo(for request: P7Message) {
        guard let folder = LinkLimits.uuid(request.uuid(forField: "wired.federation.share")).flatMap({ controller.sharedFolder($0, with: id) }),
              let item = folder.item(at: request.string(forField: "wired.file.path") ?? "") else { return refuse(request) }
        guard send(folder.describe(item, withComment: true), to: request) else { return }
        _ = reply(P7Message(withName: "wired.federation.file_list.done", spec: spec), to: request)
    }

    private func send(_ file: SharedFile, to request: P7Message) -> Bool {
        let message = P7Message(withName: "wired.federation.file_list", spec: spec)
        file.write(to: message, path: file.path)
        if let share = file.share { message.addParameter(field: "wired.federation.share", value: share) }
        if !file.comment.isEmpty { message.addParameter(field: "wired.file.comment", value: LinkLimits.clip(file.comment, LinkLimits.fileComment)) }
        return reply(message, to: request)
    }

    private func refuse(_ request: P7Message) {
        _ = reply(FederationController.error("wired.error.file_not_found", spec: spec), to: request)
    }

    private func reply(_ reply: P7Message, to message: P7Message) -> Bool {
        if let transaction = message.uint32(forField: "wired.transaction") { reply.addParameter(field: "wired.transaction", value: transaction) }
        return write(reply)
    }
}
