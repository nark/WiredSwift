import Foundation
import WiredSwift

/// The connection this server keeps open to a linked one, to read what it shares. It has a thread of
/// its own, which comes back after each cut until `stop()`.
final class OutgoingLink {
    /// How a session ended.
    private enum End {
        /// After it was open.
        case closed
        case unreachable
        case refused
        /// Another server answers at its address.
        case identityChanged
        /// Nothing more to do: the link was undone.
        case over
    }

    private struct Request {
        let id: UInt32
        let thread: String
        var completions: [(RelayedThread?) -> Void]
        /// Who asked, as many as `completions`.
        var people: [String]
        var answer: RelayedThread?
        var icons = IconReader()
    }

    /// What became of something a user wrote.
    enum Answer: Equatable {
        case recorded
        case refused(String)
        /// Nobody answered: it may have been recorded, or not.
        case lost
    }

    let server: LinkedServer
    private let controller: FederationController
    /// Writes, and waits as long as the other server does not read.
    private let writer = DispatchQueue(label: "fr.read-write.wired3.link-out")
    /// Never waits: what is due after a while, or must be said at once to a user, does not depend on the writes.
    private let clock = DispatchQueue(label: "fr.read-write.wired3.link-clock")

    /// Protects all that follows, and wakes the thread up.
    private let condition = NSCondition()
    private var isStopped = false
    private var mustRetry = false
    private var lastKick = Date.distantPast
    private var socket: P7Socket?
    private var isOpen = false
    /// Threads asked for: the first one is being answered.
    private var requests: [Request] = []
    private var lastRequest: UInt32 = 0
    /// The questions about files.
    let files = RemoteFileRequests()
    private var submissions: [UInt32: (Answer) -> Void] = [:]
    /// Messages of `tell` that wait.
    private var untold = 0
    private static let maxUntold = 1000
    /// Reads the identifiers given to the users of this server.
    let seal: AuthorSeal?

    /// What the clients are sent on its behalf, by all the sessions one after the other: a client on a slow line
    /// must keep up with the worst of servers. Used by the thread of the link only.
    private var telling = LinkPace(perSecond: FederationTiming.current.telling, burst: 1000)

    init(server: LinkedServer, controller: FederationController) {
        self.server = server
        self.controller = controller
        seal = controller.identity.map { AuthorSeal(identity: $0, peer: server.fingerprints.identity) }
    }

    func start() {
        let thread = Foundation.Thread { self.run() }
        thread.name = "wired3.link"
        thread.stackSize = 1 << 20
        thread.start()
    }

    /// Ends the connection, for good.
    func stop(saying goodbye: Bool = false) {
        LeafLock.checkNoneIsHeld()
        condition.lock()
        isStopped = true
        let socket = isOpen ? self.socket : nil
        if !goodbye || socket == nil { self.socket?.abort() }
        condition.broadcast()
        condition.unlock()
        guard goodbye, let socket else { return }
        writer.async { _ = socket.write(P7Message(withName: "wired.federation.unlink", spec: socket.spec)) }
        // The other server closes once it has read it.
        clock.asyncAfter(deadline: .now() + 5) { socket.abort() }
    }

    /// The other server has just come: it can be reached again, no need to wait.
    func retryNow() {
        condition.lock()
        defer { condition.unlock() }
        guard Date().timeIntervalSince(lastKick) > 5 else { return }
        lastKick = Date()
        mustRetry = true
        condition.broadcast()
    }

    // MARK: - Connection

    private func run() {
        let timing = FederationTiming.current
        var delay = timing.firstRetry
        var refusals = 0
        while !stopped {
            let start = Date()
            let end = autoreleased { session() }
            closeSession()
            switch end {
            case .over:
                return
            case .closed:
                refusals = 0
                if Date().timeIntervalSince(start) > timing.ping { delay = timing.firstRetry }
                controller.linkChanged(server.id, to: .unreachable)
            case .unreachable:
                refusals = 0
                controller.linkChanged(server.id, to: .unreachable)
            case .identityChanged:
                // The address may have gone to another machine for a while: nothing was sent to it, and
                // the known server may come back.
                refusals = 0
                delay = timing.longestRetry
                controller.linkChanged(server.id, to: .identityChanged)
            case .refused:
                refusals += 1
                if refusals >= 3 { controller.linkChanged(server.id, to: .refused) }
            }
            // Servers that lost each other at the same moment must not all come back at the same one.
            pause(refusals >= 3 ? (refusals < 9 ? timing.refusedRetry : timing.longestRefusedRetry) : delay * Double.random(in: 0.75...1.25))
            delay = min(delay * 2, timing.longestRetry)
        }
    }

    private func autoreleased<T>(_ body: () -> T) -> T {
        #if canImport(ObjectiveC)
        return autoreleasepool(invoking: body)
        #else
        return body()
        #endif
    }

    private var stopped: Bool {
        condition.lock()
        defer { condition.unlock() }
        return isStopped
    }

    private func pause(_ delay: TimeInterval) {
        let end = Date().addingTimeInterval(delay)
        condition.lock()
        while !isStopped, !mustRetry, Date() < end { _ = condition.wait(until: end) }
        mustRetry = false
        condition.unlock()
    }

    private func closeSession() {
        condition.lock()
        let socket = self.socket
        self.socket = nil
        isOpen = false
        let abandoned = requests
        requests = []
        let unanswered = submissions
        submissions = [:]
        condition.unlock()
        socket?.disconnect()
        files.close()
        abandoned.flatMap(\.completions).forEach { $0(nil) }
        unanswered.values.forEach { $0(.lost) }
    }

    private func session() -> End {
        guard let identity = controller.identity, let own = identity.fingerprints else { return .unreachable }
        let socket: P7Socket
        do {
            socket = try LinkConnection.open(server.address, as: .peer(server.id), password: server.password, expecting: server.fingerprints,
                                             spec: controller.spec) { socket in
                condition.lock()
                self.socket = socket
                condition.unlock()
            }
        } catch LinkFailure.identityMismatch {
            return .identityChanged
        } catch LinkFailure.refused, LinkFailure.tooOld {
            return .refused
        } catch {
            return .unreachable
        }
        // `stop()` may have come before there was anything to end.
        guard !stopped else { return .over }

        guard let statement = LinkStatement(.hello, from: own, to: server.fingerprints, session: socket, details: [server.id]),
              let proof = identity.linkProof(for: statement) else { return .unreachable }
        let hello = P7Message(withName: "wired.federation.hello", spec: socket.spec)
        hello.add(proof)
        guard socket.write(hello), let reply = try? socket.readMessage(timeout: FederationTiming.current.reply, enforceDeadline: true) else {
            return .unreachable
        }
        switch reply.name {
        case "wired.okay":
            condition.lock()
            isOpen = true
            condition.unlock()
            files.open(spec: socket.spec) { message in self.writer.async { _ = socket.write(message) } }
            return read(socket)
        case "wired.federation.unlink":
            controller.peerUnlinked(server.id)
            return .over
        default:
            return .refused
        }
    }

    private func read(_ socket: P7Socket) -> End {
        let timing = FederationTiming.current
        let ping = DispatchSource.makeTimerSource(queue: writer)
        ping.schedule(deadline: .now() + timing.ping, repeating: timing.ping)
        ping.setEventHandler { _ = socket.write(P7Message(withName: "wired.send_ping", spec: socket.spec)) }
        ping.resume()
        defer { ping.cancel() }

        // A whole list of threads at once, then what a very busy server says.
        var pace = LinkPace(perSecond: timing.reading, burst: Double(LinkLimits.threads + LinkLimits.boards) * 1.5)
        var snapshot: RemoteBoards?
        var knowsChats = false
        while let message = try? socket.readMessage(timeout: timing.silence, enforceDeadline: true) {
            guard !stopped else { return .over }
            // Asked for: it costs nothing.
            guard !files.receive(message) else { continue }
            Self.rest(pace.spend(Self.cost(of: message)))
            switch message.name {
            case "wired.federation.unlink":
                controller.peerUnlinked(server.id)
                return .over
            case "wired.federation.shares":
                snapshot = RemoteBoards(from: message)
            case "wired.federation.thread_headers":
                guard snapshot?.add(message, seal: seal) != false else {
                    Logger.warning("Linked server \(server.name) lists too many threads: closing the connection")
                    return .closed
                }
            case "wired.federation.thread_headers.done":
                if let boards = snapshot { noteTold(controller.received(boards, from: server.id)) }
                snapshot = nil
            case "wired.okay", "wired.error":
                if !receiveOutcome(message) { receiveAnswer(message, on: socket) }
            case "wired.federation.thread", "wired.federation.post_list", "wired.federation.post_list.done":
                receiveAnswer(message, on: socket)
            case _ where receiveChat(message, knowsChats):
                knowsChats = knowsChats || message.name == "wired.federation.chats"
            case "wired.send_ping":
                writer.async { _ = socket.write(P7Message(withName: "wired.ping", spec: socket.spec)) }
            default:
                // Another message is one of a later version, or an announcement.
                noteTold(controller.receivedAnnouncement(message, from: server.id, seal: seal), message)
            }
        }
        return stopped ? .over : .closed
    }

    /// - Parameter isKnown: Whether the chats were already listed in this session.
    /// - Returns: `false` when it is not about chats.
    private func receiveChat(_ message: P7Message, _ isKnown: Bool) -> Bool {
        if message.name == "wired.federation.chats" {
            noteTold(controller.received(OfferedChats(from: message), from: server, isNewSession: !isKnown))
            return true
        }
        // Before the list, nothing is known to be shared in this session.
        guard message.name?.hasPrefix("wired.federation.chat_") == true else { return false }
        if isKnown { noteTold(controller.receivedChat(message, from: server, seal: seal), message) }
        return true
    }

    /// Slows down a server that makes the clients receive much.
    /// - Parameter count: How many messages each client was just sent.
    /// - Parameter message: What they hold the content of.
    private func noteTold(_ count: Int, _ message: P7Message? = nil) {
        guard count > 0 else { return }
        // A change of icon is as much as many words.
        Self.rest(telling.spend(Double(count) + (message.map { LinkPace.cost(of: $0) - 1 } ?? 0) * 4))
    }

    private static func rest(_ duration: TimeInterval) {
        if duration > 0 { Foundation.Thread.sleep(forTimeInterval: min(duration, 60)) }
    }

    private static func cost(of message: P7Message) -> Double {
        switch message.name {
        // Asked for, one at a time.
        case "wired.federation.thread", "wired.federation.post_list", "wired.federation.post_list.done": return 0
        default: return LinkPace.cost(of: message)
        }
    }

    // MARK: - What users write

    /// Sends what a user wrote. `completion` is called once, on another thread, soon when the other server is away.
    func submit(_ message: P7Message, completion: @escaping (Answer) -> Void) {
        LeafLock.checkNoneIsHeld()
        condition.lock()
        guard isOpen, let socket else {
            condition.unlock()
            return clock.async { completion(.refused("wired.error.link_unreachable")) }
        }
        guard submissions.count < LinkLimits.questions else {
            condition.unlock()
            return clock.async { completion(.refused("wired.error.link_busy")) }
        }
        lastRequest &+= 1
        let id = lastRequest
        submissions[id] = completion
        condition.unlock()
        message.addParameter(field: "wired.transaction", value: id)
        writer.async { _ = socket.write(message) }
        clock.asyncAfter(deadline: .now() + FederationTiming.current.thread) { [weak self] in self?.takeSubmission(id)?(.lost) }
    }

    /// Sends something that needs no answer, unless the other server is away. A server that does not read is
    /// not waited for.
    func tell(_ message: P7Message) {
        LeafLock.checkNoneIsHeld()
        let (socket, isDeaf) = condition.withLock { () -> (P7Socket?, Bool) in
            guard isOpen, let socket = self.socket else { return (nil, false) }
            guard untold < Self.maxUntold else { return (socket, true) }
            untold += 1
            writer.async {
                _ = socket.write(message)
                self.condition.withLock { self.untold -= 1 }
            }
            return (socket, false)
        }
        guard isDeaf else { return }
        Logger.warning("Linked server \(server.name) does not read what it is sent: closing the connection")
        socket?.abort()
    }

    private func takeSubmission(_ id: UInt32) -> ((Answer) -> Void)? {
        condition.lock()
        defer { condition.unlock() }
        return submissions.removeValue(forKey: id)
    }

    /// - Returns: `false` when it does not answer something a user wrote.
    private func receiveOutcome(_ message: P7Message) -> Bool {
        guard let completion = message.uint32(forField: "wired.transaction").flatMap(takeSubmission) else { return false }
        completion(message.name == "wired.okay" ? .recorded : .refused(message.errorName ?? "wired.error.internal_error"))
        return true
    }

    // MARK: - Text of threads

    /// Asks for a thread. `completion` is called once, on another thread, with `nil` when it did not come.
    func read(thread: String, for person: String, completion: @escaping (RelayedThread?) -> Void) {
        condition.lock()
        let people = requests.flatMap(\.people)
        guard isOpen, let socket, people.count < LinkLimits.questions,
              people.filter({ $0 == person }).count < LinkLimits.questionsPerPerson else {
            condition.unlock()
            clock.async { completion(nil) }
            return
        }
        // Several users open the same thread at the same time, most often when it has just changed.
        if let index = requests.firstIndex(where: { $0.thread == thread }) {
            requests[index].completions.append(completion)
            requests[index].people.append(person)
            condition.unlock()
            return
        }
        lastRequest &+= 1
        let id = lastRequest
        requests.append(Request(id: id, thread: thread, completions: [completion], people: [person]))
        if requests.count == 1 { ask(requests[0], on: socket) }
        condition.unlock()

        clock.asyncAfter(deadline: .now() + FederationTiming.current.thread) { [weak self] in self?.finish(id, with: nil, on: socket) }
    }

    private func ask(_ request: Request, on socket: P7Socket) {
        let message = P7Message(withName: "wired.federation.get_thread", spec: socket.spec)
        message.addParameter(field: "wired.transaction", value: request.id)
        message.addParameter(field: "wired.board.thread", value: request.thread)
        writer.async { _ = socket.write(message) }
    }

    private func finish(_ id: UInt32, with answer: RelayedThread?, on socket: P7Socket) {
        condition.lock()
        guard let index = requests.firstIndex(where: { $0.id == id }) else {
            condition.unlock()
            return
        }
        let request = requests.remove(at: index)
        if index == 0, let next = requests.first { ask(next, on: socket) }
        condition.unlock()
        let answer = answer.flatMap { controller.receivedText($0, of: request.thread, from: server.id) }
        request.completions.forEach { $0(answer) }
    }

    private func receiveAnswer(_ message: P7Message, on socket: P7Socket) {
        condition.lock()
        // One that came too late has nobody waiting for it any more.
        guard var request = requests.first, message.uint32(forField: "wired.transaction") == request.id else {
            condition.unlock()
            return
        }
        var isOver = false
        switch message.name {
        case "wired.federation.thread":
            let icon = request.icons.read(from: message)
            request.answer = RelayedThread(text: LinkLimits.clip(message.string(forField: "wired.board.text") ?? "", LinkLimits.text), icon: icon,
                                           reactions: RelayedPost.Reaction.read(from: message, seal: seal))
        case "wired.federation.post_list":
            let icon = request.icons.read(from: message)
            if let post = RelayedPost(from: message, icon: icon, seal: seal) { request.answer?.posts.append(post) }
            if let answer = request.answer, answer.posts.count > LinkLimits.posts || answer.size > LinkLimits.threadSize * 2 {
                request.answer = nil
                isOver = true
            }
        default:
            if message.name != "wired.federation.post_list.done" { request.answer = nil }
            isOver = true
        }
        requests[0] = request
        condition.unlock()
        if isOver { finish(request.id, with: request.answer, on: socket) }
    }
}
