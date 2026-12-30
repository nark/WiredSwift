//
//  TransferQueue.swift
//  wired3
//

import Foundation

/// Decides which transfers run and which ones wait, in one direction. Holds no lock and knows no
/// clock: `TransfersController` does.
///
/// A free place goes to the person who has the fewest transfers running; between equals, to the one
/// whose arrival or last transfer is the oldest. Each person's transfers start in the order they were
/// asked for. So a person with a hundred files does not delay another one with a single file.
/// A linked server counts as one person, and never has more than half of the places, one at least: when there is
/// a single place, it may have it.
struct TransferQueue {
    typealias RequestID = Int

    private struct Request {
        let id: RequestID
        let person: String
        var isRunning = false
    }

    private struct Person {
        /// Most transfers this person may have at once. Zero means no limit.
        var limit: Int
        var isServer = false
        /// When this person arrived, or last had a transfer start or end.
        var turn: Int
        var running = 0
    }

    /// Most transfers at once. Zero means no limit.
    var limit = 0
    /// In order of arrival.
    private var requests: [Request] = []
    private var people: [String: Person] = [:]
    private var nextTurn = 0

    private(set) var runningCount = 0
    var isEmpty: Bool { requests.isEmpty }
    var waitingCount: Int { requests.count - runningCount }

    mutating func add(_ id: RequestID, person: String, personLimit: Int, isServer: Bool = false) {
        requests.append(Request(id: id, person: person))
        if people[person] == nil { people[person] = Person(limit: personLimit, turn: takeTurn()) }
        people[person]?.limit = personLimit
        people[person]?.isServer = isServer
    }

    /// Forgets a transfer, whether it ran or waited. Its place, if it had one, is free.
    mutating func remove(_ id: RequestID) {
        guard let index = requests.firstIndex(where: { $0.id == id }) else { return }
        let request = requests.remove(at: index)
        if request.isRunning {
            let turn = takeTurn()
            runningCount -= 1
            people[request.person]?.running -= 1
            people[request.person]?.turn = turn
        }
        if !requests.contains(where: { $0.person == request.person }) { people[request.person] = nil }
    }

    mutating func setLimit(_ limit: Int, ofPerson person: String) {
        people[person]?.limit = limit
    }

    /// Starts every transfer that may start now, and returns them in order.
    mutating func startReady() -> [RequestID] {
        var started: [RequestID] = []
        while limit == 0 || runningCount < limit {
            guard let index = next(in: requests, people, honouringLimits: true) else { break }
            requests[index].isRunning = true
            runningCount += 1
            let turn = takeTurn()
            people[requests[index].person]?.running += 1
            people[requests[index].person]?.turn = turn
            started.append(requests[index].id)
        }
        return started
    }

    /// Place of each waiting transfer, from 1: the order in which they would start if everything
    /// running went on.
    func positions() -> [RequestID: Int] {
        guard waitingCount > 0 else { return [:] }
        var places: [RequestID: Int] = [:]
        var requests = requests, people = people, turn = nextTurn
        while let index = next(in: requests, people, honouringLimits: false) {
            requests[index].isRunning = true
            people[requests[index].person]?.running += 1
            people[requests[index].person]?.turn = turn
            turn += 1
            places[requests[index].id] = places.count + 1
        }
        return places
    }

    private mutating func takeTurn() -> Int {
        defer { nextTurn += 1 }
        return nextTurn
    }

    private func next(in requests: [Request], _ people: [String: Person], honouringLimits: Bool) -> Int? {
        var best: (index: Int, person: Person)?
        var seen = Set<String>()
        for (index, request) in requests.enumerated() where !request.isRunning {
            // Only the oldest waiting transfer of a person is a candidate.
            guard seen.insert(request.person).inserted, let person = people[request.person] else { continue }
            if honouringLimits, person.limit > 0, person.running >= person.limit { continue }
            if honouringLimits, person.isServer, limit > 0, person.running >= max(1, limit / 2) { continue }
            if let best, (best.person.running, best.person.turn) <= (person.running, person.turn) { continue }
            best = (index, person)
        }
        return best?.index
    }
}
