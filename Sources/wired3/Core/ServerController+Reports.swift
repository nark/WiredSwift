//
//  ServerController+Reports.swift
//  wired3
//
//  Reports of a person or of what they wrote, for those who may ban users.
//

import Foundation
import GRDB
import WiredSwift

/// Bounds how many reports are accepted. Anyone may send one, visitors included: without a limit,
/// a single person could bury the messages of those who look after the server.
final class ReportLimiter {
    static let lifetime: TimeInterval = 600
    static let perAddress = 5
    static let forEveryone = 60

    private let lock = NSLock()
    private var sent: [(address: String, date: Date)] = []

    func accepts(from address: String, now: Date = Date()) -> Bool {
        lock.withLock {
            sent.removeAll { now.timeIntervalSince($0.date) >= Self.lifetime }
            guard sent.count < Self.forEveryone, sent.filter({ $0.address == address }).count < Self.perAddress else { return false }
            sent.append((address, now))
            return true
        }
    }
}

/// What a report says, written for the person who reads it.
struct Report {
    static let maxQuoteLength = 2000
    static let maxCommentLength = 1000

    var reason: String
    var reporter: String
    var reporterLogin: String
    var nick: String
    var login: String?
    /// Name of the linked server the person comes from.
    var origin: String?
    var place: String
    /// False when only the reporter says what was written: the server does not keep it.
    var isQuoteFromServer: Bool
    var quote: String
    var comment: String

    var text: String {
        let server = origin.map { ", of linked server \(Self.line($0))" } ?? ""
        let account = login.map { " (account \(Self.line($0)))" } ?? ""
        var lines = ["Report: \(reason)", "", "About: \(Self.line(nick))\(server)\(account)",
                     "Where: \(Self.line(place))", "Sent by: \(Self.line(reporter)) (account \(Self.line(reporterLogin)))"]
        if !quote.isEmpty {
            lines += ["", isQuoteFromServer ? "What was written:" : "What was written, as sent by the person who reports:"]
            lines += Self.quoted(quote, limit: Self.maxQuoteLength)
        }
        if !comment.isEmpty { lines += ["", "Their comment:"] + Self.quoted(comment, limit: Self.maxCommentLength) }
        return lines.joined(separator: "\n")
    }

    /// Every line is marked, so that a text cannot pass for a line of the report.
    private static func quoted(_ text: String, limit: Int) -> [String] {
        let shown = text.count > limit ? text.prefix(limit) + "…" : text[...]
        return shown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { "> \($0)" }
    }

    private static func line(_ text: String) -> String {
        String(text.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(ServerController.nickLengthLimit))
    }

    /// In the order of the values of `wired.report.reason`.
    private static let reasons = ["other", "spam", "harassment", "hate or violence", "sexual content", "illegal content"]

    static func title(ofReason value: UInt32) -> String {
        reasons.indices.contains(Int(value)) ? reasons[Int(value)] : reasons[0]
    }
}

extension ServerController {
    static let reportPrivilege = "wired.account.user.ban_users"
    /// Reports that may wait for one account. Private messages need the rest of its queue.
    static let maxWaitingReports = 30

    func receiveReportSend(client: Client, message: P7Message) {
        guard let user = client.user, let reporterLogin = user.username, client.state == .LOGGED_IN else {
            return replyError(client: client, error: "wired.error.message_out_of_sequence", message: message)
        }
        guard let nick = message.string(forField: "wired.user.nick"), !nick.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let reason = message.enumeration(forField: "wired.report.reason") else {
            return replyError(client: client, error: "wired.error.invalid_message", message: message)
        }
        var report = Report(reason: Report.title(ofReason: reason), reporter: client.nick ?? reporterLogin, reporterLogin: reporterLogin,
                            nick: nick, login: nil, place: "private messages, or their profile", isQuoteFromServer: false,
                            quote: message.string(forField: "wired.report.quote") ?? "",
                            comment: message.string(forField: "wired.report.comment") ?? "")

        if let threadID = message.uuid(forField: "wired.board.thread") {
            if let federation = App.federationController,
               federation.completes(report, onThread: threadID, message, user, from: client,
                                    then: { self.finishReport($0, client: client, message: message) }) { return }
            // The same rule as for reading: a report must not tell whether a hidden thread exists.
            guard user.hasPrivilege(name: "wired.account.board.read_boards"),
                  let thread = App.boardsController.getThread(uuid: threadID),
                  let board = App.boardsController.getBoardInfo(path: thread.board),
                  board.canRead(user: reporterLogin, group: user.group ?? "") else {
                return replyError(client: client, error: "wired.error.thread_not_found", message: message)
            }
            report.place = "boards, \(thread.board), thread “\(thread.subject)”"
            report.isQuoteFromServer = true
            if let postID = message.uuid(forField: "wired.board.post") {
                guard let post = App.boardsController.getPosts(forThread: thread.uuid).first(where: { $0.uuid.lowercased() == postID.lowercased() }) else {
                    return replyError(client: client, error: "wired.error.post_not_found", message: message)
                }
                (report.nick, report.login, report.quote, report.origin) = (post.nick, post.origin == nil ? post.login : nil, post.text, post.origin)
            } else {
                (report.nick, report.login, report.quote, report.origin) = (thread.nick, thread.origin == nil ? thread.login : nil, thread.text, thread.origin)
            }
        } else {
            report.origin = message.string(forField: "wired.federation.author").flatMap { $0.isEmpty ? nil : $0 }
            if let person = message.uint32(forField: "wired.user.id").flatMap({ App.federationController?.person($0) }) {
                report.origin = person.server
                if person.card.nick != nick { report.nick = "\(nick), now \(person.card.nick)" }
            } else if report.origin == nil, let userID = message.uint32(forField: "wired.user.id"), let subject = App.clientsController.user(withID: userID) {
                report.login = subject.user?.username
                if let current = subject.nick, current != nick { report.nick = "\(nick), now \(current)" }
            }
            if let chatID = message.uint32(forField: "wired.chat.id") {
                let name = App.chatsController.publicChats.first { $0.chatID == chatID }.map { $0.name ?? "" }
                    ?? App.federationController?.title(ofChat: chatID)
                report.place = name.map { "chat “\($0)”" } ?? "private chat"
            }
        }
        finishReport(report, client: client, message: message)
    }

    /// Gives a report to those who may ban. `nil` when what it is about does not exist.
    private func finishReport(_ report: Report?, client: Client, message: P7Message) {
        guard let report else { return replyError(client: client, error: "wired.error.post_not_found", message: message) }
        let reporterLogin = report.reporterLogin

        // Several visitors share the guest account: it is not the person reported.
        let recipients = App.usersController.users().filter {
            guard let login = $0.username, OfflineDevices.canReceive(login), login != reporterLogin, login != report.login else { return false }
            return $0.hasPrivilege(name: Self.reportPrivilege)
        }.compactMap(\.username)
        guard !recipients.isEmpty else {
            return replyError(client: client, error: "wired.error.user_not_found", message: message)
        }
        guard reportLimiter.accepts(from: client.ip ?? reporterLogin) else {
            Logger.warning("Too many reports from user \(client.userID)")
            return replyError(client: client, error: "wired.error.permission_denied", message: message)
        }

        let stored = recipients.filter { store(report, for: $0) }
        guard !stored.isEmpty else {
            return replyError(client: client, error: "wired.error.internal_error", message: message)
        }
        replyOK(client: client, message: message)
        Logger.info("Report from '\(reporterLogin)' given to \(stored.count) account(s)")
        for login in stored {
            for recipient in App.clientsController.messagingClients(withLogin: login) { deliverOfflineMessages(to: recipient) }
        }
    }

    /// One copy for each known device, and one for a device that is not known yet.
    private func store(_ report: Report, for login: String) -> Bool {
        do {
            return try App.databaseController.dbQueue.write { db in
                // Only reports are kept in clear.
                let waiting = try Int.fetchOne(db, sql: """
                    SELECT COUNT(DISTINCT message_id) FROM offline_messages WHERE recipient_login = ? AND is_encrypted = 0
                """, arguments: [login]) ?? 0
                guard waiting < Self.maxWaitingReports else { return false }

                let messageID = UUID().uuidString
                let date = Date()
                var isStored = false
                for key in [nil] + (try OfflineDevices.keys(of: login, db)).map(Optional.some) {
                    var copy = OfflineMessage(senderLogin: report.reporterLogin, recipientLogin: login, body: report.text,
                                              sentAt: date, isEncrypted: false, recipientKey: key, messageID: messageID)
                    // The queue of an unused device may be full: the others must still receive it.
                    if (try? copy.insert(db)) != nil { isStored = true }
                }
                return isStored
            }
        } catch {
            Logger.error("Failed to store a report for '\(login)': \(error)")
            return false
        }
    }
}
