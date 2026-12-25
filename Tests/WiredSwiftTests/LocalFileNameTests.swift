import XCTest
@testable import WiredSwift

/// The rules of both systems, checked on all of them.
final class LocalFileNameTests: XCTestCase {
    func testOrdinaryNames() {
        for name in ["file.txt", ".hidden", "Été 2026 (1).zip", "a b", "100%.txt", "COMET", "com", "com10", "console.log", "nullable", "日本.txt"] {
            XCTAssertNil(LocalFileName.refusal(of: name, rules: .windows), name)
            XCTAssertNil(LocalFileName.refusal(of: name, rules: .posix), name)
            XCTAssertEqual(LocalFileName.usable(for: name, rules: .windows), name)
        }
    }

    func testNamesRefusedEverywhere() {
        for rules in [LocalFileName.Rules.posix, .windows] {
            XCTAssertEqual(LocalFileName.refusal(of: "", rules: rules), .empty)
            XCTAssertEqual(LocalFileName.refusal(of: ".", rules: rules), .relative)
            XCTAssertEqual(LocalFileName.refusal(of: "..", rules: rules), .relative)
            XCTAssertEqual(LocalFileName.refusal(of: "a/b", rules: rules), .character("/"))
            XCTAssertEqual(LocalFileName.refusal(of: "a\0b", rules: rules), .character("\0"))
            XCTAssertEqual(LocalFileName.refusal(of: String(repeating: "a", count: 256), rules: rules), .tooLong)
        }
        XCTAssertNil(LocalFileName.refusal(of: String(repeating: "é", count: 200), rules: .windows))
        XCTAssertEqual(LocalFileName.refusal(of: String(repeating: "é", count: 200), rules: .posix), .tooLong)
    }

    func testWhatWindowsWouldOpenInsteadOfTheFile() {
        let refused: [(String, LocalFileName.Refusal)] = [
            ("..\\..\\Startup\\x.exe", .character("\\")), ("C:evil", .character(":")), ("photo.jpg:stream", .character(":")),
            ("a\u{1}b", .character("\u{1}")), ("what?", .character("?")), ("a*b", .character("*")), ("a|b", .character("|")),
            ("a\"b", .character("\"")), ("<a>", .character("<")),
            ("file.txt.", .trailing), ("file.txt ", .trailing), ("...", .trailing),
            ("NUL", .reserved), ("nul", .reserved), ("Con.txt", .reserved), ("aux.tar.gz", .reserved), ("NUL .txt", .reserved), ("NUL.\u{301}", .reserved),
            ("com1", .reserved), ("LPT9.log", .reserved), ("COM0", .reserved), ("COM\u{B9}", .reserved), ("lpt\u{B3}.txt", .reserved),
            ("CONIN$", .reserved), ("conout$", .reserved)
        ]
        for (name, refusal) in refused {
            XCTAssertEqual(LocalFileName.refusal(of: name, rules: .windows), refusal, name)
            let usable = LocalFileName.usable(for: name, rules: .windows)
            XCTAssertNil(LocalFileName.refusal(of: usable, rules: .windows), "\(name) gave \(usable)")
        }
        XCTAssertNil(LocalFileName.refusal(of: "NUL", rules: .posix))
        XCTAssertNil(LocalFileName.refusal(of: "a:b", rules: .posix))
    }

    func testUsableNames() {
        XCTAssertEqual(LocalFileName.usable(for: "a:b?.txt", rules: .windows), "a_b_.txt")
        XCTAssertEqual(LocalFileName.usable(for: "nul.txt", rules: .windows), "_nul.txt")
        XCTAssertEqual(LocalFileName.usable(for: "file. .", rules: .windows), "file")
        XCTAssertEqual(LocalFileName.usable(for: "NUL.", rules: .windows), "_NUL")
        XCTAssertEqual(LocalFileName.usable(for: " . ", rules: .windows), "_")
        XCTAssertEqual(LocalFileName.usable(for: "..", rules: .posix), "_")
        XCTAssertEqual(LocalFileName.usable(for: "a/b", rules: .posix), "a_b")

        for rules in [LocalFileName.Rules.posix, .windows] {
            for long in [String(repeating: "é", count: 300) + ".jpeg", String(repeating: "a", count: 300), "a" + String(repeating: "\u{301}", count: 400)] {
                XCTAssertNil(LocalFileName.refusal(of: LocalFileName.usable(for: long, rules: rules), rules: rules))
            }
            XCTAssertTrue(LocalFileName.usable(for: String(repeating: "é", count: 300) + ".jpeg", rules: rules).hasSuffix("é.jpeg"))
        }
        // Shortening must not leave a final space.
        let spaced = String(repeating: "a", count: 254) + " b"
        XCTAssertNil(LocalFileName.refusal(of: LocalFileName.usable(for: spaced, rules: .windows), rules: .windows))
    }

    func testRemotePaths() {
        XCTAssertTrue(LocalFileName.accepts(remotePath: "/", rules: .windows))
        XCTAssertTrue(LocalFileName.accepts(remotePath: "/Uploads/a b.txt", rules: .windows))
        XCTAssertFalse(LocalFileName.accepts(remotePath: "/Uploads/..\\..\\x", rules: .windows))
        XCTAssertFalse(LocalFileName.accepts(remotePath: "/C:/Windows", rules: .windows))
        XCTAssertFalse(LocalFileName.accepts(remotePath: "/a/nul/b", rules: .windows))
        XCTAssertTrue(LocalFileName.accepts(remotePath: "/a/nul/b", rules: .posix))
        // The rules in force are those of the system, for the check the library makes itself.
        XCTAssertEqual(File.isValid(path: "/Uploads/a:b"), LocalFileName.Rules.current == .posix)
        XCTAssertEqual(File.isValid(path: "/Uploads/a%3Ab"), LocalFileName.Rules.current == .posix)
    }

    func testPathsOfFileURLs() {
        XCTAssertEqual(LocalFileName.withoutSlashBeforeDrive("/C:/Users/a"), "C:/Users/a")
        for path in ["C:/Users/a", "/etc/a", "//server/share", "/", "", "/é:/a"] {
            XCTAssertEqual(LocalFileName.withoutSlashBeforeDrive(path), path)
        }
    }
}
