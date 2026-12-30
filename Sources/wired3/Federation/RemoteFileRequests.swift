import Foundation
import WiredSwift

/// Why a file of another server cannot be shown.
enum RemoteFileError: Error {
    case notFound
    case denied
    /// The other server cannot be reached, or does not answer.
    case away
    /// It answers something else than what was asked.
    case failed

    /// - Parameter name: What the other server said.
    init(_ name: String?) {
        switch name {
        case "wired.error.file_not_found": self = .notFound
        case "wired.error.permission_denied": self = .denied
        default: self = .failed
        }
    }

    /// What the clients are told.
    var name: String {
        switch self {
        case .notFound: return "wired.error.file_not_found"
        case .denied: return "wired.error.permission_denied"
        case .away: return "wired.error.link_unreachable"
        case .failed: return "wired.error.internal_error"
        }
    }
}

/// Reads the answer to a question about files. What it says is checked: only what is under the folder that
/// was asked for, once, and not more than a server lists.
struct RemoteFileReader {
    private let query: RemoteFileQuery
    private(set) var files: [SharedFile] = []
    private var paths: Set<String> = []
    private var directories: Set<String> = []
    private var count = 0
    private var size = 0
    private var received = 0

    init(_ query: RemoteFileQuery) { self.query = query }

    /// - Returns: `false` when the answer is longer than any server makes.
    mutating func add(_ message: P7Message) -> Bool {
        count += 1
        received += message.size
        guard received <= LinkLimits.listSize * 2 else { return false }
        guard count <= LinkLimits.listedFiles, let file = SharedFile(from: message) else { return count <= LinkLimits.listedFiles }
        size += file.path.utf8.count + file.comment.utf8.count
        guard size <= LinkLimits.listSize else { return false }
        guard isExpected(file), paths.insert(file.path).inserted else { return true }
        if file.isDirectory { directories.insert(file.path) }
        files.append(file)
        return true
    }

    private func isExpected(_ file: SharedFile) -> Bool {
        switch query {
        case .folders:
            return file.share != nil && file.isDirectory && !file.path.isEmpty && !file.path.contains("/")
        case .list(_, let path, let recursive):
            guard let names = LinkLimits.fileNames(file.path) else { return false }
            let parent = names.dropLast().joined(separator: "/")
            // Folders come before what they hold.
            return parent == path || (recursive && directories.contains(parent))
        case .info(_, let path):
            return file.path == path && files.isEmpty
        case .preview:
            return false
        }
    }
}

/// The questions about files that wait for the answer of a linked server, on the connection of `OutgoingLink`.
final class RemoteFileRequests {
    typealias Completion = (Result<[SharedFile], RemoteFileError>) -> Void

    private struct Request {
        let query: RemoteFileQuery
        var completions: [Completion]
        /// Who asked, as many as `completions`.
        var people: [String]
        var reader: RemoteFileReader
        var heardAt = Date()
        let expires = Date().addingTimeInterval(RemoteFileRequests.longest)
    }

    /// Numbers of these questions have this bit, those about threads do not.
    private static let mark: UInt32 = 0x8000_0000
    /// How many the other server is asked at once: each may bring a long list.
    static let atOnce = 4
    static let longest: TimeInterval = 60

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "fr.read-write.wired3.link-files")
    private var send: ((P7Message) -> Void)?
    private var spec: P7Spec?
    private var last: UInt32 = 0
    private var asked: [UInt32: Request] = [:]
    private var waiting: [UInt32] = []
    private var requests: [UInt32: Request] = [:]

    // MARK: - Connection

    func open(spec: P7Spec, send: @escaping (P7Message) -> Void) {
        lock.withLock { (self.spec, self.send) = (spec, send) }
    }

    func close() {
        let abandoned = lock.withLock { () -> [Request] in
            defer { (send, asked, waiting, requests) = (nil, [:], [], [:]) }
            return Array(asked.values) + Array(requests.values)
        }
        abandoned.flatMap(\.completions).forEach { $0(.failure(.away)) }
    }

    // MARK: - Questions

    /// `completion` is called once, on a thread that must not be kept.
    func ask(_ query: RemoteFileQuery, for person: String, completion: @escaping Completion) {
        lock.lock()
        let people = (Array(asked.values) + Array(requests.values)).flatMap(\.people)
        let isFull = people.count >= LinkLimits.questions || people.filter { $0 == person }.count >= LinkLimits.questionsPerPerson
        guard send != nil, !isFull else {
            lock.unlock()
            queue.async { completion(.failure(.away)) }
            return
        }
        defer { lock.unlock() }
        // Several users open the same folder at the same time, or one insists.
        if let id = asked.first(where: { $0.value.query == query })?.key {
            asked[id]?.completions.append(completion)
            asked[id]?.people.append(person)
        } else if let id = requests.first(where: { $0.value.query == query })?.key {
            requests[id]?.completions.append(completion)
            requests[id]?.people.append(person)
        } else {
            last = (last &+ 1) & ~Self.mark
            let id = last | Self.mark
            requests[id] = Request(query: query, completions: [completion], people: [person], reader: RemoteFileReader(query))
            waiting.append(id)
            askNext()
            watch(id)
        }
    }

    /// Call with `lock` held.
    private func askNext() {
        while asked.count < Self.atOnce, !waiting.isEmpty {
            let id = waiting.removeFirst()
            guard var request = requests.removeValue(forKey: id), let send, let spec else { continue }
            request.heardAt = Date()
            asked[id] = request
            send(Self.message(for: request.query, id, spec))
        }
    }

    private static func message(for query: RemoteFileQuery, _ id: UInt32, _ spec: P7Spec) -> P7Message {
        let message: P7Message
        switch query {
        case .folders:
            message = P7Message(withName: "wired.federation.list_directory", spec: spec)
        case .list(let share, let path, let recursive):
            message = P7Message(withName: "wired.federation.list_directory", spec: spec)
            message.addParameter(field: "wired.federation.share", value: share)
            message.addParameter(field: "wired.file.path", value: path)
            message.addParameter(field: "wired.file.recursive", value: recursive)
        case .info(let share, let path), .preview(let share, let path):
            message = P7Message(withName: "wired.federation.get_info", spec: spec)
            message.addParameter(field: "wired.federation.share", value: share)
            message.addParameter(field: "wired.file.path", value: path)
        }
        message.addParameter(field: "wired.transaction", value: id)
        return message
    }

    /// Gives up on a server that says nothing, or takes for ever.
    private func watch(_ id: UInt32) {
        let silence = FederationTiming.current.thread
        queue.asyncAfter(deadline: .now() + silence / 4) { [weak self] in
            guard let self else { return }
            let isOver = self.lock.withLock { () -> Bool? in
                if let request = self.asked[id] {
                    return Date() > request.expires || Date().timeIntervalSince(request.heardAt) > silence
                }
                return self.requests[id].map { Date() > $0.expires }
            }
            guard let isOver else { return }
            if isOver { self.finish(id, .failure(.away)) } else { self.watch(id) }
        }
    }

    private func finish(_ id: UInt32, _ result: Result<[SharedFile], RemoteFileError>) {
        lock.lock()
        let request = asked.removeValue(forKey: id) ?? requests.removeValue(forKey: id)
        askNext()
        lock.unlock()
        request?.completions.forEach { $0(result) }
    }

    // MARK: - Answers

    /// - Returns: `false` when the message is not the answer to one of these questions.
    func receive(_ message: P7Message) -> Bool {
        guard let id = message.uint32(forField: "wired.transaction"), id & Self.mark != 0 else { return false }
        lock.lock()
        guard asked[id] != nil else {
            lock.unlock()
            return false
        }
        asked[id]?.heardAt = Date()
        var result: Result<[SharedFile], RemoteFileError>?
        switch message.name {
        case "wired.federation.file_list":
            if asked[id]?.reader.add(message) == false { result = .failure(.failed) }
        case "wired.federation.file_list.done":
            result = .success(asked[id]?.reader.files ?? [])
        case "wired.error":
            result = .failure(RemoteFileError(message.errorName))
        default:
            lock.unlock()
            return false
        }
        lock.unlock()
        if let result { finish(id, result) }
        return true
    }
}
