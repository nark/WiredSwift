import SwiftUI

/// The choices offered when the application holds a newer server than the installed one.
@available(macOS 12.0, *)
struct ServerUpdateButtons: View {
    @EnvironmentObject private var model: WiredServerViewModel

    var body: some View {
        if model.isRunning {
            Button(L("server_update.now")) { Task { await model.updateServerNow() } }
            Button(L("server_update.when_idle")) { model.updateServerWhenNobodyIsConnected() }
        } else {
            Button(L("server_update.start")) { Task { await model.startServer() } }
        }
        // The Return key must not cut anyone off.
        Button(L("server_update.later"), role: .cancel) {}
            .keyboardShortcut(.defaultAction)
    }
}

/// Stays at the top of the dashboard for as long as the update of the server is to be made.
@available(macOS 12.0, *)
struct ServerUpdateBanner: View {
    @EnvironmentObject private var model: WiredServerViewModel

    var body: some View {
        if model.isReplacingServer {
            row(symbol: "arrow.triangle.2.circlepath") {
                Text(model.statusMessage)
                Spacer()
                ProgressView().controlSize(.small)
            }
        } else if model.waitsForIdleToUpdate {
            row(symbol: "hourglass") {
                Text(String(format: L("server_update.waiting"), model.dashboardConnectedUsers))
                Spacer()
                Button(L("server_update.waiting.cancel")) { model.waitsForIdleToUpdate = false }
            }
        } else if model.serverUpdateIsReady {
            row(symbol: "arrow.up.circle.fill") {
                Text(String(format: L("server_update.banner"), model.bundledServerVersion, model.installedServerVersion))
                Spacer()
                Button(L("server_update.choose")) { model.showServerUpdateAlert = true }
            }
        }
    }

    private func row<Content: View>(symbol: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(Color.accentColor)
            content()
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.10)))
    }
}

/// The updates of the application itself, in the General pane.
@available(macOS 12.0, *)
struct UpdatesSection: View {
    @EnvironmentObject private var updater: AppUpdater

    var body: some View {
        Section(L("updates.section")) {
            if updater.isAvailable {
                HStack {
                    Toggle(L("updates.automatic"), isOn: $updater.checksAutomatically)
                        .toggleStyle(.checkbox)
                    Spacer()
                    Button(L("updates.check")) { updater.checkForUpdates() }
                        .disabled(!updater.canCheckForUpdates)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(L("updates.betas"), isOn: $updater.receivesBetas)
                        .toggleStyle(.checkbox)
                    Text(L("updates.betas.help")).font(.footnote).foregroundStyle(.secondary)
                }
                Text(L("updates.explanation")).font(.footnote).foregroundStyle(.secondary)
            } else {
                Text(L("updates.unavailable")).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}
