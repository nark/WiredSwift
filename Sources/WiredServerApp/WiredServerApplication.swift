import SwiftUI

/// The licences of the software made by others, placed in the bundle by
/// Scripts/build-wired-server-app.sh. A build without it has nothing to open.
enum Licences {
    static var file: URL? { Bundle.main.url(forResource: "THIRD_PARTY_LICENSES", withExtension: "txt") }

    static func open() {
        guard let file else { return }
        NSWorkspace.shared.open(file)
    }
}

@available(macOS 14.0, *)
public struct WiredServerApplication: App {
    @StateObject private var model = WiredServerViewModel()
    @StateObject private var updater = AppUpdater()

    public init() {}

    public var body: some Scene {
        WindowGroup(L("window.title")) {
            ContentView()
                .environmentObject(model)
                .environmentObject(updater)
                .frame(width: 880, height: 580)
                .onAppear {
                    updater.postponeRelaunch = { model.holdRelaunchDuringReplacement($0) }
                    updater.start()
                }
        }
        .defaultSize(width: 880, height: 580)
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .appInfo) {
                Button(L("updates.check")) { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
            }

            // The Help Book is placed in the bundle by Scripts/build-wired-server-app.sh, which
            // also writes CFBundleHelpBookName. A build without it has no book to open.
            CommandGroup(replacing: .help) {
                Button(L("menu.help")) { NSApplication.shared.showHelp(nil) }
                    .keyboardShortcut("?", modifiers: .command)
                    .disabled(Bundle.main.object(forInfoDictionaryKey: "CFBundleHelpBookName") == nil)
                Button(L("menu.licences")) { Licences.open() }
                    .disabled(Licences.file == nil)
            }
        }
    }
}
