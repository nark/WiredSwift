import Foundation
import WiredSwift

/// Choosing the linked servers a public chat is shared with.
extension ServerController {
    /// The chat of a message, when it can be shared: a public one of this server. Those of another one are
    /// not shared again.
    private func chatToShare(_ client: Client, _ message: P7Message, _ federation: FederationController) -> Chat? {
        guard let number = message.uint32(forField: "wired.chat.id") else {
            self.replyError(client: client, error: "wired.error.invalid_message", message: message)
            return nil
        }
        guard let chat = App.chatsController.chat(withID: number), !(chat is PrivateChat) else {
            let isRemote = federation.read { $0.chat.remote[number] != nil }
            self.replyError(client: client, error: isRemote ? "wired.error.permission_denied" : "wired.error.chat_not_found", message: message)
            return nil
        }
        return chat
    }

    func receiveGetChatShares(_ client: Client, _ message: P7Message, _ federation: FederationController) {
        guard let chat = chatToShare(client, message, federation) else { return }
        let reply = P7Message(withName: "wired.federation.chat_shares", spec: self.spec)
        reply.addParameter(field: "wired.chat.id", value: chat.chatID)
        // Written as clients read the other identifiers.
        reply.addParameter(field: "wired.federation.links", value: federation.shares(ofChat: chat.chatID).map { $0.uppercased() })
        reply.addParameter(field: "wired.federation.writable", value: federation.isShareWritable(chat: chat.chatID))
        self.reply(client: client, reply: reply, message: message)
    }

    func receiveSetChatShares(_ client: Client, _ message: P7Message, _ federation: FederationController) {
        guard let chat = chatToShare(client, message, federation) else { return }
        let links = (message.stringList(forField: "wired.federation.links") ?? []).filter { !$0.isEmpty }.map { LinkLimits.uuid($0) }
        let writable = message.bool(forField: "wired.federation.writable")
        federation.work.async {
            guard links.allSatisfy({ $0.flatMap(federation.link) != nil }) else {
                self.replyError(client: client, error: "wired.error.link_not_found", message: message)
                return
            }
            do {
                let (opened, closed) = try federation.setShares(ofChat: chat.chatID, with: Set(links.compactMap { $0 }), writable: writable)
                self.replyOK(client: client, message: message)
                for (servers, event) in [(opened, WiredServerEvent.federationOpenedShare), (closed, .federationClosedShare)] {
                    for server in servers {
                        self.recordEvent(event, client: client, parameters: [chat.name ?? "", server.name, server.address.description])
                    }
                }
            } catch {
                Logger.error("Cannot change the shares of a chat: \(error)")
                self.replyError(client: client, error: "wired.error.internal_error", message: message)
            }
        }
    }

    /// Completes `wired.federation.link_list`.
    func addChats(of link: FederationController.Link, to reply: P7Message, _ federation: FederationController) {
        let shared = link.chats.keys.compactMap { App.chatsController.chat(withID: $0)?.name }.sorted()
        reply.addParameter(field: "wired.federation.shared_chats", value: shared)
        let peer = link.server.fingerprints.identity
        let offered = federation.read { state in state.chat.remote.values.filter { $0.peer == peer }.map(\.name).sorted() }
        reply.addParameter(field: "wired.federation.offered_chats", value: offered)
    }
}
