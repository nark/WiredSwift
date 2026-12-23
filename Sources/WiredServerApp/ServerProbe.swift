import Foundation

struct ProcessResult {
    let status: Int32
    let output: String
    let errorOutput: String

    /// Runs a program and waits for it. Not on the main thread when it can take time, as `lsof`
    /// does on a busy Mac.
    static func run(_ launchPath: String, _ arguments: [String]) -> ProcessResult {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: launchPath)
        task.arguments = arguments

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        task.standardOutput = outputPipe
        task.standardError = errorPipe

        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            return ProcessResult(status: 1, output: "", errorOutput: error.localizedDescription)
        }

        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        return ProcessResult(
            status: task.terminationStatus,
            output: String(data: outputData, encoding: .utf8) ?? "",
            errorOutput: String(data: errorData, encoding: .utf8) ?? ""
        )
    }
}

/// What the system says about the running server, asked away from the main thread: the updates
/// of the application need it, to quit and to open again.
struct ServerProbe {
    let databasePath: String
    let port: Int

    struct Snapshot {
        var pids: [Int32] = []
        /// Fields of `ps`: CPU, memory in kilobytes, time since the start.
        var usage: [String] = []
        var connections = 0
    }

    /// The servers that use this database, however they were started.
    func pids() -> [Int32] {
        ProcessResult.run("/usr/sbin/lsof", ["-t", databasePath]).output
            .split(separator: "\n")
            .compactMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { pid in
                let command = ProcessResult.run("/bin/ps", ["-p", String(pid), "-o", "command="]).output.lowercased()
                return command.contains("/wired3") || command.hasSuffix("wired3")
            }
    }

    func connections(of pid: Int32) -> Int {
        let result = ProcessResult.run("/usr/sbin/lsof", ["-a", "-p", String(pid), "-nP", "-iTCP:\(port)", "-sTCP:ESTABLISHED"])
        return result.status == 0 ? ServerConnections.count(inLsofOutput: result.output, port: port) : 0
    }

    func isListening(_ pid: Int32) -> Bool {
        ProcessResult.run("/usr/sbin/lsof", ["-nP", "-a", "-p", String(pid), "-iTCP:\(port)", "-sTCP:LISTEN"]).status == 0
    }

    func snapshot() -> Snapshot {
        var snapshot = Snapshot(pids: pids())
        guard let pid = snapshot.pids.first else { return snapshot }
        let usage = ProcessResult.run("/bin/ps", ["-p", String(pid), "-o", "%cpu=", "-o", "rss=", "-o", "etime="])
        if usage.status == 0 {
            snapshot.usage = usage.output.split(whereSeparator: \.isWhitespace).map(String.init)
        }
        snapshot.connections = connections(of: pid)
        return snapshot
    }
}
