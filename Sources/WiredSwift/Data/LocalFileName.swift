import Foundation

/// Whether a name that comes from the network can become the name of a local file.
///
/// A name accepted by the server may be anything on Windows: `NUL` is a device, `a.txt:b` a hidden
/// stream of `a.txt`, `a.txt.` is `a.txt`, and `..\x` leaves the folder. Opening one of them does
/// not fail there, it opens something else. A client must therefore pass every name it receives
/// through here before it writes to the disk.
public enum LocalFileName {
    /// The rules to apply. Both can be checked on any platform.
    public enum Rules {
        case posix, windows

        /// Those of the system this program runs on.
        public static var current: Rules {
            #if os(Windows)
            return .windows
            #else
            return .posix
            #endif
        }
    }

    public enum Refusal: Equatable {
        case empty
        /// `.` or `..`
        case relative
        /// A character that separates, that names a stream or that the system forbids.
        case character(Unicode.Scalar)
        /// A device of Windows, such as `NUL` or `COM1.txt`.
        case reserved
        /// A final space or dot, which Windows drops.
        case trailing
        case tooLong
    }

    /// Why `name`, one component of a path, cannot be used as it is. `nil` when it can.
    public static func refusal(of name: String, rules: Rules = .current) -> Refusal? {
        if name.isEmpty { return .empty }
        if name == "." || name == ".." { return .relative }
        if let scalar = name.unicodeScalars.first(where: { isForbidden($0, rules: rules) }) { return .character(scalar) }
        switch rules {
        case .posix:
            return name.utf8.count > 255 ? .tooLong : nil
        case .windows:
            if name.unicodeScalars.last == "." || name.unicodeScalars.last == " " { return .trailing }
            if isDevice(name) { return .reserved }
            return name.utf16.count > 255 ? .tooLong : nil
        }
    }

    /// A name that can be used, as close as possible to `name`, which is returned as it is when it
    /// can be. Two names may give the same one: check for an existing file as usual.
    public static func usable(for name: String, rules: Rules = .current) -> String {
        guard refusal(of: name, rules: rules) != nil else { return name }

        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars { scalars.append(isForbidden(scalar, rules: rules) ? "_" : scalar) }
        if rules == .windows {
            while let last = scalars.last, last == "." || last == " " { scalars.removeLast() }
        }
        var result = String(scalars)
        if result.isEmpty || result == "." || result == ".." { return "_" }
        if rules == .windows, isDevice(result) { result = "_" + result }
        return shortened(result, rules: rules)
    }

    /// Whether every component of a path sent by a peer, whose separator is always `/`, can be used.
    static func accepts(remotePath path: String, rules: Rules = .current) -> Bool {
        path.split(separator: "/").allSatisfy { refusal(of: String($0), rules: rules) == nil }
    }

    /// `/C:/folder`, as the path of a file URL may be written, without its first slash.
    static func withoutSlashBeforeDrive(_ path: String) -> String {
        let start = Array(path.unicodeScalars.prefix(3))
        guard start.count == 3, start[0] == "/", start[1].isASCII, start[1].properties.isAlphabetic, start[2] == ":" else { return path }
        return String(path.dropFirst())
    }

    // MARK: - Private

    private static func isForbidden(_ scalar: Unicode.Scalar, rules: Rules) -> Bool {
        if scalar == "/" || scalar.value == 0 { return true }
        return rules == .windows && (scalar.value < 0x20 || "<>:\"\\|?*".unicodeScalars.contains(scalar))
    }

    /// Windows looks at what comes before the first dot, without its final spaces and without case.
    private static func isDevice(_ name: String) -> Bool {
        // By scalars: a dot followed by a combining accent is still a dot for the system.
        var scalars = name.unicodeScalars.prefix { $0 != "." }
        while scalars.last == " " { scalars.removeLast() }
        let stem = String(scalars).uppercased()
        if ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"].contains(stem) { return true }
        guard stem.count == 4, stem.hasPrefix("COM") || stem.hasPrefix("LPT"), let digit = stem.last else { return false }
        return "0123456789\u{B9}\u{B2}\u{B3}".contains(digit)
    }

    /// Cut to 255 units, before the extension when there is a short one.
    private static func shortened(_ name: String, rules: Rules) -> String {
        func size(_ text: String) -> Int { rules == .windows ? text.utf16.count : text.utf8.count }
        guard size(name) > 255 else { return name }

        var stem = name, ending = ""
        if let dot = name.lastIndex(of: "."), dot != name.startIndex, size(String(name[dot...])) <= 32 {
            stem = String(name[..<dot])
            ending = String(name[dot...])
        }
        while !stem.isEmpty, size(stem) + size(ending) > 255 || (ending.isEmpty && (stem.hasSuffix(" ") || stem.hasSuffix("."))) {
            stem.removeLast()
        }
        // One character can be longer than the limit.
        return stem.isEmpty ? "_" : stem + ending
    }
}
