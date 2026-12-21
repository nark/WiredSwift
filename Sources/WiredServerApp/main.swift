import SwiftUI

if #available(macOS 14.0, *) {
    WiredServerApplication.main()
} else {
    fputs("WiredServerApp requires macOS 14.0 or newer.\n", stderr)
}

@available(macOS 14.0, *)
struct WiredServerApplication: App {
    @StateObject private var model = WiredServerViewModel()

    var body: some Scene {
        WindowGroup(L("window.title")) {
            ContentView()
                .environmentObject(model)
                .frame(width: 880, height: 580)
        }
        .defaultSize(width: 880, height: 580)
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified)
        .commands {
            // The Help Book is placed in the bundle by Scripts/build-wired-server-app.sh, which
            // also writes CFBundleHelpBookName. A build without it has no book to open.
            CommandGroup(replacing: .help) {
                Button(L("menu.help")) { NSApplication.shared.showHelp(nil) }
                    .keyboardShortcut("?", modifiers: .command)
                    .disabled(Bundle.main.object(forInfoDictionaryKey: "CFBundleHelpBookName") == nil)
            }
        }
    }
}
