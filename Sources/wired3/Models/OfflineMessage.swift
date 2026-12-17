//
//  OfflineMessage.swift
//  wired3
//

import GRDB
import Foundation

struct OfflineMessage: Codable, FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "offline_messages"

    var id: Int64?
    var senderLogin: String
    var recipientLogin: String
    var body: String
    var sentAt: Date
    var isEncrypted: Bool
    /// Key the message was encrypted for, or `nil` for messages stored before it was recorded.
    var recipientKey: Data?
    /// Identifier shared by all the copies of one message.
    var messageID = UUID().uuidString

    enum CodingKeys: String, CodingKey {
        case id
        case senderLogin    = "sender_login"
        case recipientLogin = "recipient_login"
        case body
        case sentAt         = "sent_at"
        case isEncrypted    = "is_encrypted"
        case recipientKey   = "recipient_key"
        case messageID      = "message_id"
    }

    mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}
