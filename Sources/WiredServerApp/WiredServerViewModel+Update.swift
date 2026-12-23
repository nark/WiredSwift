import Foundation

/// Replacing the installed server program by the one this application contains.
///
/// An update of the application changes nothing for a running server. The administrator then
/// chooses when to restart it: now, when nobody is connected, or later. Only then is the program
/// replaced, after a copy of the previous one and of the database. If the new program ends
/// before it accepts connections, both are put back and the previous server starts again.
@available(macOS 12.0, *)
extension WiredServerViewModel {
    /// Set while the server is stopped for its update: if the application ends meanwhile, the
    /// server that was running is started at the next opening, the way it was ("launchd" or "app").
    private static let interruptedKey = "wiredswift.server.updateInterrupted"

    private var programInstaller: ServerProgramInstaller {
        ServerProgramInstaller(workingDirectory: URL(fileURLWithPath: workingDirectory, isDirectory: true))
    }

    // MARK: What is ready

    var bundledServerVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let build = info["CFBundleVersion"] as? String ?? "-"
        let name = UpdateConfiguration(info: info).releaseName ?? (info["CFBundleShortVersionString"] as? String ?? "-")
        return "\(name) (\(build))"
    }

    func serverProgramState() -> ServerProgramState {
        guard let bundled = bundledServerBinaryPath(),
              let bundledSHA256 = try? ServerProgramInstaller.sha256(of: URL(fileURLWithPath: bundled)) else {
            return .current
        }
        guard fileManager.isExecutableFile(atPath: installedBinaryPath) else { return .missing }
        let installedSHA256 = (try? ServerProgramInstaller.sha256(of: URL(fileURLWithPath: installedBinaryPath))) ?? ""
        guard installedSHA256 != bundledSHA256 else { return .current }
        return ServerProgramState.compare(
            installedSHA256: installedSHA256,
            bundledSHA256: bundledSHA256,
            installedBuild: ServerProgramState.build(fromVersionLine: runCommand(installedBinaryPath, ["--version"])),
            bundledBuild: (Bundle.main.infoDictionary?["CFBundleVersion"] as? String).flatMap { Int($0) }
        )
    }

    func refreshServerUpdateState() {
        serverUpdateIsReady = serverProgramState() == .updateReady
        if !serverUpdateIsReady { waitsForIdleToUpdate = false }
    }

    func announceServerUpdateOrFinishInterruptedOne() {
        guard !isReplacingServer else { return }
        if let starter = userDefaults.string(forKey: Self.interruptedKey) {
            userDefaults.removeObject(forKey: Self.interruptedKey)
            if !isRunning {
                appendRuntimeLog("binary-update: the last update was interrupted, starting the server again")
                let asLaunchAgent = starter == "launchd" && isLaunchAtLoginEnabled()
                Task {
                    if serverUpdateIsReady {
                        await replaceServerProgramAndStart(asLaunchAgent: asLaunchAgent)
                    } else {
                        await startAgain(asLaunchAgent: asLaunchAgent)
                    }
                }
                return
            }
        }
        guard serverUpdateIsReady, !didAnnounceServerUpdate else { return }
        didAnnounceServerUpdate = true
        showServerUpdateAlert = true
    }

    var serverUpdateMessage: String {
        let versions = String(format: L("server_update.versions"), bundledServerVersion, installedServerVersion)
        guard isRunning else { return "\(versions)\n\n\(L("server_update.message.stopped"))" }
        return "\(versions)\n\n\(String(format: L("server_update.message.running"), dashboardConnectedUsers))"
    }

    // MARK: When

    func updateServerWhenNobodyIsConnected() {
        guard serverUpdateIsReady, !waitsForIdleToUpdate else { return }
        waitsForIdleToUpdate = true
        appendRuntimeLog("binary-update: waiting for the last connection to end")
        Task {
            var quietChecks = 0
            while waitsForIdleToUpdate {
                let probe = self.probe
                let snapshot = await Task.detached { probe.snapshot() }.value
                // Stopped meanwhile by the administrator: nothing starts it again for him.
                guard !snapshot.pids.isEmpty else {
                    waitsForIdleToUpdate = false
                    return
                }
                dashboardConnectedUsers = snapshot.connections
                quietChecks = snapshot.connections == 0 ? quietChecks + 1 : 0
                // Twice in a row: between two transfers a client may have no connection open.
                if quietChecks >= 2, waitsForIdleToUpdate {
                    waitsForIdleToUpdate = false
                    await updateServerNow()
                    return
                }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    func updateServerNow() async {
        waitsForIdleToUpdate = false
        refreshRunningStatus()
        guard isRunning else {
            await startServer()
            return
        }
        guard !isReplacingServer else { return }
        await replaceServerProgramAndStart(asLaunchAgent: launchAgentServerPID() != nil)
    }

    // MARK: How

    func replaceServerProgramAndStart(asLaunchAgent: Bool) async {
        guard let bundled = bundledServerBinaryPath() else { return }
        isReplacingServer = true
        isBusy = true
        userDefaults.set(asLaunchAgent ? "launchd" : "app", forKey: Self.interruptedKey)
        defer {
            userDefaults.removeObject(forKey: Self.interruptedKey)
            isReplacingServer = false
            isBusy = false
            refreshInstallStatus()
            refreshInstalledVersion()
            refreshServerUpdateState()
            refreshRunningStatus()
            let waiting = whenServerIsReplaced
            whenServerIsReplaced = []
            waiting.forEach { $0() }
        }

        let installer = programInstaller
        let previousVersion = installedServerVersion
        do {
            statusMessage = L("server_update.status.stopping")
            guard await stopServerAndWait() else { throw WiredServerError.serverDidNotStop }

            statusMessage = L("server_update.status.replacing")
            let expected = try ServerProgramInstaller.sha256(of: URL(fileURLWithPath: bundled))
            if let recorded = bundledBinaryExpectedSHA256(), recorded != expected {
                throw WiredServerError.binaryIntegrityCheckFailed("bundled program")
            }
            try await Task.detached {
                try installer.saveCurrentState()
                try installer.install(from: URL(fileURLWithPath: bundled), expectedSHA256: expected)
            }.value
            copyBundledRuntimeAssetsIfNeeded()
            appendRuntimeLog("binary-update: program replaced (\(expected.prefix(8))), previous one kept in \(installer.savedFolder.path)")
        } catch {
            // The previous program is still in place: a failure here changes nothing but the pause.
            appendRuntimeLog("binary-update: update abandoned (\(error.localizedDescription))")
            await startAgain(asLaunchAgent: asLaunchAgent)
            publishError("\(L("error.server_update.abandoned"))\n\n\(error.localizedDescription)")
            return
        }

        do {
            statusMessage = L("server_update.status.starting")
            let logLength = logFileLength()
            try await launch(asLaunchAgent: asLaunchAgent)
            guard await serverStarted() else {
                // Started by launchd, the server writes to its log only.
                if asLaunchAgent { rememberServerOutput(logText(from: logLength)) }
                throw WiredServerError.newServerDidNotRun(serverExitReason() ?? L("error.server_exited.see_logs"))
            }
            appendRuntimeLog("binary-update: the new server runs")
            statusMessage = L("status.server_started")
        } catch {
            await goBack(with: installer, asLaunchAgent: asLaunchAgent, previousVersion: previousVersion, reason: error)
        }
    }

    private func goBack(with installer: ServerProgramInstaller, asLaunchAgent: Bool,
                        previousVersion: String, reason: Error) async {
        appendRuntimeLog("binary-update: the new server did not run (\(reason.localizedDescription)), going back")
        await stopServerAndWait()
        do {
            try await Task.detached { try installer.restoreSavedState() }.value
        } catch {
            publishError("\(L("error.server_update.rollback_failed"))\n\n\(installer.savedFolder.path)\n\n\(error.localizedDescription)")
            return
        }
        let runs = await startAgain(asLaunchAgent: asLaunchAgent)
        appendRuntimeLog("binary-update: previous program restored, server \(runs ? "running" : "not running")")
        let outcome = String(format: L(runs ? "error.server_update.rolled_back" : "error.server_update.rolled_back.stopped"), previousVersion)
        publishError("\(outcome)\n\n\(reason.localizedDescription)")
    }

    @discardableResult
    private func startAgain(asLaunchAgent: Bool) async -> Bool {
        do {
            try await launch(asLaunchAgent: asLaunchAgent)
            return await serverStarted()
        } catch {
            appendRuntimeLog("binary-update: start failed (\(error.localizedDescription))")
            return false
        }
    }

    /// A server launchd had started stays under launchd: it keeps its log and its place at login.
    private func launch(asLaunchAgent: Bool) async throws {
        serverOutputTail = []
        guard asLaunchAgent else {
            try await launchServerProcess()
            return
        }
        let result = runProcess("/bin/launchctl", ["kickstart", launchctlService])
        guard result.status == 0 else {
            throw WiredServerError.launchAgentCommandFailed(result.errorOutput)
        }
    }

    /// True once the server accepts connections, or while it still works after a minute, on a
    /// long change of the database for example. False when it ended.
    private func serverStarted() async -> Bool {
        var absences = 0
        for _ in 0..<120 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            let started = process.flatMap { $0.isRunning ? $0.processIdentifier : nil }
            let probe = self.probe
            guard let pid = await firstPID(startedHere: started) else {
                absences += 1
                if absences >= 3 { return false }
                continue
            }
            absences = 0
            if await Task.detached(operation: { probe.isListening(pid) }).value { return true }
        }
        return true
    }

    /// Stops the server and waits for it to be gone, so that nothing uses the database any more.
    @discardableResult
    func stopServerAndWait() async -> Bool {
        stopServer()
        for _ in 0..<40 {
            if await firstPID(startedHere: nil) == nil { return true }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return false
    }

    private func firstPID(startedHere started: Int32?) async -> Int32? {
        if let started { return started }
        if let pid = launchAgentServerPID() { return pid }
        let probe = self.probe
        return await Task.detached { probe.pids().first }.value
    }

    private func logFileLength() -> UInt64 {
        (try? fileManager.attributesOfItem(atPath: logPath)[.size] as? UInt64) ?? 0
    }

    private func logText(from offset: UInt64) -> String {
        guard let handle = FileHandle(forReadingAtPath: logPath) else { return "" }
        defer { try? handle.close() }
        try? handle.seek(toOffset: offset)
        return String(data: (try? handle.readToEnd()) ?? Data(), encoding: .utf8) ?? ""
    }

    private func launchAgentServerPID() -> Int32? {
        guard isLaunchAtLoginEnabled() else { return nil }
        return LaunchAgentStatus.pid(inPrintOutput: runCommand("/bin/launchctl", ["print", launchctlService]))
    }

    // MARK: The application restarts for its own update

    /// The application must not quit in the middle of the replacement of the server.
    func holdRelaunchDuringReplacement(_ relaunch: @escaping () -> Void) -> Bool {
        guard isReplacingServer else { return false }
        whenServerIsReplaced.append(relaunch)
        return true
    }
}

enum LaunchAgentStatus {
    /// The process of a job, in the output of `launchctl print`. Only the first level counts.
    static func pid(inPrintOutput output: String) -> Int32? {
        for line in output.split(separator: "\n") where line.hasPrefix("\tpid = ") {
            return Int32(line.dropFirst("\tpid = ".count).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }
}
