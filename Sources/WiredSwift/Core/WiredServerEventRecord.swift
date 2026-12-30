import Foundation

public struct WiredServerEventRecord: Identifiable, Hashable, Sendable {
    public let eventCode: UInt32
    public let time: Date
    public let parameters: [String]
    public let nick: String
    public let login: String
    public let ip: String

    public init(
        eventCode: UInt32,
        time: Date,
        parameters: [String],
        nick: String,
        login: String,
        ip: String
    ) {
        self.eventCode = eventCode
        self.time = time
        self.parameters = parameters
        self.nick = nick
        self.login = login
        self.ip = ip
    }

    public init?(message: P7Message) {
        guard
            let eventCode = message.enumeration(forField: "wired.event.event"),
            let time = message.date(forField: "wired.event.time"),
            let nick = message.string(forField: "wired.user.nick"),
            let login = message.string(forField: "wired.user.login"),
            let ip = message.string(forField: "wired.user.ip")
        else {
            return nil
        }

        let parameters = (message.list(forField: "wired.event.parameters") as? [String]) ?? []
        self.init(
            eventCode: eventCode,
            time: time,
            parameters: parameters,
            nick: nick,
            login: login,
            ip: ip
        )
    }

    public var id: String {
        let joinedParameters = parameters.joined(separator: "\u{1F}")
        return "\(eventCode)|\(time.timeIntervalSince1970)|\(nick)|\(login)|\(ip)|\(joinedParameters)"
    }

    public var event: WiredServerEvent? {
        WiredServerEvent(rawValue: eventCode)
    }

    public var category: WiredServerEventCategory {
        event?.category ?? .administration
    }

    public var protocolName: String {
        event?.protocolName ?? "wired.event.unknown.\(eventCode)"
    }

    public var messageText: String {
        event?.formattedMessage(parameters: parameters)
            ?? [protocolName, parameters.joined(separator: ", ")]
                .filter { !$0.isEmpty }
                .joined(separator: " ")
    }
}
