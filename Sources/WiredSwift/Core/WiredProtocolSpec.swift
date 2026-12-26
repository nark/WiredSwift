import Foundation

public enum WiredProtocolSpec {
    public static func bundledSpecURL() -> URL? {
        #if os(Android)
        // An application gives the path of its own copy: see ANDROID.md. This is for a program run from
        // a shell, such as the tests, with the folder of SwiftPM beside it. Its name depends on the
        // system it was built from, and `Bundle` does not open it.
        let program = URL(fileURLWithPath: CommandLine.arguments.first ?? "").deletingLastPathComponent()
        return ["bundle", "resources"].lazy
            .map { program.appendingPathComponent("WiredSwift_WiredSwift.\($0)/wired.xml") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
        #else
        // Bundle.module crashes with fatalError when the .bundle directory is
        // missing (e.g. standalone wired3 binary without an app bundle alongside).
        // This replicates the same search but returns nil gracefully.
        // SwiftPM names the folder ".bundle" for Apple platforms and ".resources" for the others.
        let bundleName = "WiredSwift_WiredSwift"
        #if canImport(Darwin)
        let bundleExtension = "bundle"
        #else
        let bundleExtension = "resources"
        #endif

        // macOS app bundle: SPM places the resource bundle inside Contents/Resources/.
        if let resourceURL = Bundle.main.resourceURL {
            let candidate = resourceURL.appendingPathComponent("\(bundleName).\(bundleExtension)")
            if let b = Bundle(path: candidate.path),
               let url = b.url(forResource: "wired", withExtension: "xml") {
                return url
            }
        }

        // macOS swift test: executable lives at xctest/Contents/MacOS/<name>,
        // so the build-output directory (where the bundle actually is) is 4 hops up.
        // Linux swift test: executable is directly in the build dir (1 hop up).
        // Walk up from the executable until we find the bundle or exhaust candidates.
        let execURL = Bundle.main.executableURL
            ?? URL(fileURLWithPath: CommandLine.arguments[0])
        var searchDir = execURL
        for _ in 0..<5 {
            searchDir = searchDir.deletingLastPathComponent()
            let candidate = searchDir.appendingPathComponent("\(bundleName).\(bundleExtension)")
            if let b = Bundle(path: candidate.path),
               let url = b.url(forResource: "wired", withExtension: "xml") {
                return url
            }
        }

        return Bundle.main.url(forResource: "wired", withExtension: "xml")
        #endif
    }

    public static func bundledSpec() -> P7Spec? {
        guard let url = bundledSpecURL() else {
            return nil
        }

        return P7Spec(withUrl: url)
    }
}
