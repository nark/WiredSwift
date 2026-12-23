import AppKit
import Combine
import Foundation
import Sparkle

/// What this build knows about updates, read from Info.plist. A build made by hand has no
/// public key: it cannot check what it downloads, so it does not look for updates at all.
struct UpdateConfiguration: Equatable {
    static let betaChannel = "beta"

    let feedURL: URL?
    let publicKey: String
    /// "beta" or "stable": the kind of release this build is.
    let releaseChannel: String
    /// "3.0 beta 26": betas and the final version all have 3.0 as their version.
    let releaseName: String?

    init(info: [String: Any]) {
        func text(_ key: String) -> String {
            (info[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        feedURL = URL(string: text("SUFeedURL"))
        publicKey = text("SUPublicEDKey")
        releaseChannel = text("WiredReleaseChannel")
        releaseName = text("WiredReleaseName").isEmpty ? nil : text("WiredReleaseName")
    }

    var isUsable: Bool {
        guard let feedURL, let host = feedURL.host, !host.isEmpty else { return false }
        // The loopback address is for rehearsals: nothing leaves the Mac.
        guard feedURL.scheme == "https" || (feedURL.scheme == "http" && host == "127.0.0.1") else { return false }
        return Data(base64Encoded: publicKey)?.count == 32
    }

    /// Someone who runs a beta is offered the next ones, and the final version when it is out.
    /// That final version then stops offering betas, unless the person asked for them.
    func receivesBetas(chosen: Bool?) -> Bool {
        chosen ?? (releaseChannel == Self.betaChannel)
    }

    func allowedChannels(chosen: Bool?) -> Set<String> {
        receivesBetas(chosen: chosen) ? [Self.betaChannel] : []
    }

    /// The two names shown side by side, with the build numbers when they would read the same.
    static func names(update: String, updateBuild: String, current: String, currentBuild: String) -> (update: String, current: String) {
        guard update == current else { return (update, current) }
        return ("\(update) (\(updateBuild))", "\(current) (\(currentBuild))")
    }
}

/// Updates of the application, with Sparkle. Every archive and the list of versions itself are
/// signed with a key only the author of Wired holds. Nothing is installed without a click, and
/// nothing about this Mac is sent.
@MainActor
final class AppUpdater: NSObject, ObservableObject {
    static let betaPreferenceKey = "ReceiveBetaUpdates"

    let configuration: UpdateConfiguration
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var isAvailable = false

    /// Holds the restart of the application back, for as long as it must not quit.
    /// Returns true when it did, and calls the closure later.
    var postponeRelaunch: ((@escaping () -> Void) -> Bool)?

    private let defaults: UserDefaults
    private let versionNames: VersionNames
    private var controller: SPUStandardUpdaterController?

    init(configuration: UpdateConfiguration = UpdateConfiguration(info: Bundle.main.infoDictionary ?? [:]),
         defaults: UserDefaults = .standard) {
        self.configuration = configuration
        self.defaults = defaults
        self.versionNames = VersionNames(releaseName: configuration.releaseName)
        super.init()
    }

    func start() {
        guard controller == nil, configuration.isUsable else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        do {
            try controller.updater.start()
        } catch {
            NSLog("Updates are not available: %@", error.localizedDescription)
            return
        }
        self.controller = controller
        isAvailable = true
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }

    var checksAutomatically: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set {
            objectWillChange.send()
            controller?.updater.automaticallyChecksForUpdates = newValue
        }
    }

    var receivesBetas: Bool {
        get { configuration.receivesBetas(chosen: chosenBetas) }
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: Self.betaPreferenceKey)
            controller?.updater.resetUpdateCycleAfterShortDelay()
        }
    }

    private var chosenBetas: Bool? {
        defaults.object(forKey: Self.betaPreferenceKey) as? Bool
    }
}

extension AppUpdater: SPUUpdaterDelegate {
    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        configuration.allowedChannels(chosen: chosenBetas)
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        postponeRelaunch?(installHandler) ?? false
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        // An open alert keeps an application from quitting: Install and Relaunch would do nothing.
        NSApp.windows.forEach { $0.preventsApplicationTerminationWhenModal = false }
    }
}

extension AppUpdater: @preconcurrency SPUStandardUserDriverDelegate {
    func standardUserDriverRequestsVersionDisplayer() -> (any SUVersionDisplay)? {
        versionNames
    }
}

/// Betas and the final version all have the same version number: names them apart.
final class VersionNames: NSObject, SUVersionDisplay {
    private let releaseName: String?

    init(releaseName: String?) {
        self.releaseName = releaseName
    }

    func formatUpdateVersion(
        fromUpdate update: SUAppcastItem,
        andBundleDisplayVersion inOutBundleDisplayVersion: AutoreleasingUnsafeMutablePointer<NSString>,
        withBundleVersion bundleVersion: String
    ) -> String {
        let names = UpdateConfiguration.names(
            update: update.displayVersionString,
            updateBuild: update.versionString,
            current: releaseName ?? inOutBundleDisplayVersion.pointee as String,
            currentBuild: bundleVersion
        )
        inOutBundleDisplayVersion.pointee = names.current as NSString
        return names.update
    }

    func formatBundleDisplayVersion(_ bundleDisplayVersion: String, withBundleVersion bundleVersion: String,
                                    matchingUpdate: SUAppcastItem?) -> String {
        releaseName ?? bundleDisplayVersion
    }
}
