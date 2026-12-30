import Foundation
import XCTest
import WiredSwift
@testable import wired3Lib
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// What can be reached through a shared folder, and above all what cannot.
final class SharedFolderTests: XCTestCase {
    private var base: URL!
    private var files: FilesController!

    private var root: URL { base.appendingPathComponent("files") }

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("wired3-shared-\(UUID().uuidString)")
        try write("Tools/Plans/lathe.txt", "lathe")
        try write("Tools/notes.txt", "notes")
        try write("Tools/.hidden/secret.txt", "secret")
        try write("Tools/.secret", "secret")
        try write("Private/secret.txt", "secret")
        try write("../outside/secret.txt", "secret")
        files = FilesController(rootPath: root.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    private func path(_ path: String) -> String { root.path + "/" + path }

    private func write(_ name: String, _ text: String) throws {
        let url = URL(fileURLWithPath: path(name)).standardizedFileURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func link(_ name: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: path(name), withDestinationPath: target)
    }

    private func manage(_ name: String, _ type: File.FileType = .dropbox, _ mode: File.FilePermissions) throws {
        try FileManager.default.createDirectory(atPath: path(name) + "/.wired", withIntermediateDirectories: true)
        XCTAssertTrue(File.FileType.set(type: type, path: path(name)))
        XCTAssertTrue(FilePrivilege.set(privileges: FilePrivilege(owner: "admin", group: "staff", mode: mode), path: path(name)))
    }

    private func shared(_ path: String = "/Tools", restricted: Bool = false) -> SharedFolder? {
        SharedFolder(FolderShare(id: "1", path: path, isRestricted: restricted), files: files)
    }

    private func list(_ folder: SharedFolder?, _ path: String = "", recursive: Bool = true) -> [String] {
        var paths: [String] = []
        XCTAssertEqual(folder?.list(path, recursive: recursive) { paths.append($0.path); return true }, true)
        return paths
    }

    private func text(_ folder: SharedFolder?, _ path: String) -> String? {
        guard let file = folder?.open(path) else { return nil }
        defer { try? file.handle.close() }
        return (try? file.handle.readToEnd()).flatMap { String(data: $0, encoding: .utf8) }
    }

    // MARK: - Staying inside

    func testReading() throws {
        let folder = try XCTUnwrap(shared())
        XCTAssertEqual(list(folder), ["Plans", "Plans/lathe.txt", "notes.txt"])
        XCTAssertEqual(list(folder, recursive: false), ["Plans", "notes.txt"])
        XCTAssertEqual(list(folder, "Plans"), ["Plans/lathe.txt"])
        XCTAssertEqual(text(folder, "Plans/lathe.txt"), "lathe")
        let plans = try XCTUnwrap(folder.item(at: "Plans").map { folder.describe($0) })
        XCTAssertTrue(plans.isDirectory)
        XCTAssertEqual(plans.count, 1)
        // What is hidden is not counted either.
        XCTAssertEqual(folder.item(at: "").map { folder.describe($0).count }, 2)
        XCTAssertNil(folder.open("Plans"))
        XCTAssertNil(folder.open(""))
        XCTAssertFalse(folder.list("notes.txt", recursive: false) { _ in true })
    }

    func testPathsThatLeadElsewhere() throws {
        let folder = try XCTUnwrap(shared())
        for path in ["..", "../Private", "../Private/secret.txt", "../../outside/secret.txt", "Plans/../../Private/secret.txt", "Plans/..", ".", "./notes.txt",
                     "Plans/./lathe.txt", "Plans//lathe.txt", "/notes.txt", "notes.txt/", "/etc/passwd", "/", "//", "~", "~root", ".hidden",
                     ".hidden/secret.txt", ".secret", ".wired", "notes.txt\0", "\0", "notes.txt\n", "%2e%2e/Private/secret.txt", "..%2fPrivate",
                     "\u{2024}\u{2024}/Private/secret.txt", "..\u{301}/Private/secret.txt", "Icon\r", String(repeating: "a/", count: 100) + "a",
                     String(repeating: "a", count: 5000), root.path + "/Private/secret.txt"] {
            XCTAssertNil(folder.item(at: path), path)
            XCTAssertNil(folder.open(path), path)
            XCTAssertFalse(folder.list(path, recursive: true) { _ in true }, path)
        }
    }

    func testLinksThatLeadElsewhere() throws {
        try link("Tools/up", to: "..")
        try link("Tools/private", to: "../Private")
        try link("Tools/file", to: "../Private/secret.txt")
        try link("Tools/absolute", to: base.appendingPathComponent("outside").path)
        try link("Tools/hidden", to: ".hidden")
        try link("Tools/dot.txt", to: ".secret")
        try link("Tools/nowhere", to: "nothing")
        try link("Tools/turns", to: "turns")
        // Out, and back in.
        try link("../outside/back", to: path("Tools/Plans"))
        try link("Tools/Drawings", to: "Plans")
        try link("Tools/draft.txt", to: "Plans/lathe.txt")
        let folder = try XCTUnwrap(shared())
        XCTAssertEqual(list(folder), ["Drawings", "Drawings/lathe.txt", "Plans", "Plans/lathe.txt", "draft.txt", "notes.txt"])
        for path in ["up", "up/Private/secret.txt", "up/Tools/notes.txt", "private/secret.txt", "file", "absolute/secret.txt", "absolute/back/lathe.txt",
                     "hidden/secret.txt", "dot.txt", "nowhere", "turns"] {
            XCTAssertNil(folder.item(at: path), path)
            XCTAssertNil(folder.open(path), path)
        }
        XCTAssertEqual(text(folder, "Drawings/lathe.txt"), "lathe")
        XCTAssertEqual(text(folder, "draft.txt"), "lathe")
        XCTAssertEqual(folder.item(at: "draft.txt")?.isLink, true)
        XCTAssertEqual(folder.item(at: "").map { folder.describe($0).count }, 4)
    }

    func testAFolderNextToItWithTheSameBeginning() throws {
        try write("ToolsOfOthers/secret.txt", "secret")
        try link("Tools/others", to: "../ToolsOfOthers")
        XCTAssertNil(shared()?.item(at: "others"))
    }

    #if canImport(Darwin)
    func testMacAliases() throws {
        func alias(_ name: String, to target: String) throws {
            let data = try URL(fileURLWithPath: path(target)).bookmarkData(options: .suitableForBookmarkFile)
            try URL.writeBookmarkData(data, to: URL(fileURLWithPath: path(name)))
        }
        try alias("Tools/private", to: "Private")
        try alias("Tools/file", to: "Private/secret.txt")
        try alias("Tools/drawings", to: "Tools/Plans")
        let folder = shared()
        XCTAssertNil(folder?.item(at: "private"))
        XCTAssertNil(folder?.item(at: "private/secret.txt"))
        XCTAssertNil(folder?.open("file"))
        XCTAssertEqual(text(folder, "drawings/lathe.txt"), "lathe")
        XCTAssertFalse(list(folder).contains("private"))
    }
    #endif

    func testNeitherPipesNorSockets() throws {
        XCTAssertEqual(mkfifo(path("Tools/pipe"), 0o644), 0)
        let folder = shared()
        XCTAssertNil(folder?.item(at: "pipe"))
        // It would wait for ever.
        XCTAssertNil(folder?.open("pipe"))
        XCTAssertFalse(list(folder).contains("pipe"))
    }

    /// Someone puts a link in the place of a folder, or of a file, while it is being opened.
    func testLinksThatComeInBetween() throws {
        try write("Tools/Swap/a.txt", "good")
        try write("Other/a.txt", "secret")
        try write("Tools/b.txt", "good")
        let end = Date().addingTimeInterval(3)
        let folderPath = path("Tools/Swap"), filePath = path("Tools/b.txt"), aside = path("aside"), fileAside = path("aside.txt")
        let other = path("Other"), otherFile = path("Other/a.txt")
        let done = expectation(description: "over")
        Foundation.Thread.detachNewThread {
            while Date() < end {
                rename(folderPath, aside)
                symlink(other, folderPath)
                rename(filePath, fileAside)
                symlink(otherFile, filePath)
                unlink(folderPath)
                rename(aside, folderPath)
                unlink(filePath)
                rename(fileAside, filePath)
            }
            done.fulfill()
        }
        var read = 0
        let folder = shared()
        while Date() < end {
            for path in ["Swap/a.txt", "b.txt"] {
                guard let text = text(folder, path) else { continue }
                read += 1
                guard text == "good" else { return XCTFail("Read \(text) through \(path)") }
            }
        }
        wait(for: [done], timeout: 10)
        XCTAssertGreaterThan(read, 0)
    }

    // MARK: - Rights

    func testOnlyWhatEveryUserReads() throws {
        try manage("Tools/Drop", .dropbox, [.everyoneWrite])
        try write("Tools/Drop/secret.txt", "secret")
        try manage("Tools/Staff", .dropbox, [.groupRead, .groupWrite])
        try write("Tools/Staff/secret.txt", "secret")
        try manage("Tools/Synchronised", .sync, [.ownerRead, .ownerWrite])
        try write("Tools/Synchronised/secret.txt", "secret")
        try manage("Tools/Open", .dropbox, [.everyoneRead, .groupWrite])
        try write("Tools/Open/a.txt", "good")
        try link("Tools/way", to: "Staff/secret.txt")
        // Made without permissions: a drop box.
        try FileManager.default.createDirectory(atPath: path("Tools/New"), withIntermediateDirectories: true)
        XCTAssertTrue(File.FileType.set(type: .dropbox, path: path("Tools/New")))
        for folder in [shared(), shared(restricted: true)] {
            XCTAssertEqual(list(folder), ["Open", "Open/a.txt", "Plans", "Plans/lathe.txt", "notes.txt"])
            for path in ["Drop", "Drop/secret.txt", "Staff", "Staff/secret.txt", "Synchronised/secret.txt", "way", "New"] {
                XCTAssertNil(folder?.item(at: path), path)
                XCTAssertNil(folder?.open(path), path)
            }
            XCTAssertEqual(folder?.item(at: "").map { folder?.describe($0).count }, 3)
        }
    }

    /// Swift reads "/" followed by a combining accent as one character.
    func testNamesThatBeginWithAnAccent() throws {
        try manage("Tools/Staff", .dropbox, [.groupRead])
        try write("Tools/Staff/\u{301}a/secret.txt", "secret")
        try write("Tools/.\u{301}hidden/secret.txt", "secret")
        try write("Tools/\u{301}open/a.txt", "good")
        let folder = shared()
        XCTAssertNil(folder?.open("Staff/\u{301}a/secret.txt"))
        XCTAssertNil(folder?.open(".\u{301}hidden/secret.txt"))
        XCTAssertNil(shared("/Tools/Staff/\u{301}a"))
        XCTAssertEqual(text(folder, "\u{301}open/a.txt"), "good")
        XCTAssertEqual(list(folder).filter { $0.contains("secret") }, [])
        XCTAssertTrue(FolderShare(id: "1", path: "/Tools/\u{301}a", isRestricted: false).isIn("/Tools"))
        XCTAssertFalse(DiskPath.isInside("/a/e\u{301}/b", "/a/\u{e9}"))
    }

    func testRestrictedFolder() throws {
        try manage("Staff", .dropbox, [.groupRead, .groupWrite])
        try write("Staff/Plans/a.txt", "good")
        XCTAssertNil(shared("/Staff"))
        XCTAssertNil(shared("/Staff/Plans"))
        XCTAssertEqual(text(shared("/Staff", restricted: true), "Plans/a.txt"), "good")
        XCTAssertEqual(text(shared("/Staff/Plans", restricted: true), "a.txt"), "good")
        // Reached by another way, it is still restricted.
        try link("Way", to: "Staff/Plans")
        XCTAssertNil(shared("/Way"))
        XCTAssertEqual(files.readers(ofFolder: "/Way")?.readers, .restricted)
    }

    func testDropBoxIsNeverShared() throws {
        for mode: File.FilePermissions in [[.everyoneWrite], [.groupWrite, .ownerRead], [.everyoneWrite, .ownerRead, .groupRead]] {
            try manage("Drop", .dropbox, mode)
            XCTAssertNil(shared("/Drop", restricted: true))
            XCTAssertEqual(files.readers(ofFolder: "/Drop")?.readers, .dropBox)
        }
        try write("Drop/Inside/a.txt", "secret")
        XCTAssertNil(shared("/Drop/Inside", restricted: true))
    }

    func testFolderThatIsNotThere() throws {
        XCTAssertNil(shared("/Nothing"))
        XCTAssertNil(shared("/Tools/notes.txt"))
        XCTAssertNil(shared("/Tools/.hidden"))
        XCTAssertNil(shared("/../outside"))
        XCTAssertTrue(files.isDeleted("/Nothing"))
        XCTAssertFalse(files.isDeleted("/Tools"))
        // The folder above is not there: its disk may be away.
        XCTAssertFalse(files.isDeleted("/Nothing/Plans"))
        // A link to a disk that is away.
        try link("Disk", to: "/nowhere")
        XCTAssertFalse(files.isDeleted("/Disk"))
    }

    // MARK: - Names

    func testNamesOfTheSharedFolders() throws {
        try write("Archive/Plans/a.txt", "a")
        try write("Archive/tools/b.txt", "b")
        try manage("Tools/Staff", .dropbox, [.groupRead])
        func names(_ paths: [String], restricted: Set<String> = []) -> [String] {
            SharedFolders(paths.map { FolderShare(id: $0, path: $0, isRestricted: restricted.contains($0)) }, files: files).entries.map(\.name)
        }
        XCTAssertEqual(names(["/Tools", "/Archive/tools", "/Private"]), ["tools", "Private", "Tools (2)"])
        // One inside another that is shared is seen there.
        XCTAssertEqual(names(["/Tools", "/Tools/Plans", "/Archive/Plans"]), ["Plans", "Tools"])
        XCTAssertEqual(names(["/Tools", "/Tools/Staff"], restricted: ["/Tools/Staff"]), ["Tools", "Staff"])
        XCTAssertEqual(names(["/Tools", "/Gone"]), ["Tools"])
    }

    func testStoredPath() throws {
        try link("Way", to: "Tools")
        XCTAssertEqual(files.storedVirtualPath(of: "/Tools/Plans/"), "/Tools/Plans")
        XCTAssertEqual(files.storedVirtualPath(of: "/Way/Plans"), "/Way/Plans")
        XCTAssertNil(files.storedVirtualPath(of: "/Nothing"))
        #if canImport(Darwin)
        if FileManager.default.fileExists(atPath: path("tools")) { XCTAssertEqual(files.storedVirtualPath(of: "/tools/PLANS"), "/Tools/Plans") }
        #endif
    }

    func testLinksThatTurn() throws {
        try link("Tools/Plans/again", to: "../../Tools")
        try link("Tools/Plans/here", to: ".")
        XCTAssertEqual(list(shared()), ["Plans", "Plans/again", "Plans/here", "Plans/lathe.txt", "notes.txt"])
    }

    func testLongListsAreCut() throws {
        for index in 0..<30 { try write("Deep/" + String(repeating: "d/", count: index) + "a.txt", "a") }
        let folder = shared("/Deep")
        XCTAssertEqual(list(folder).filter { $0.hasSuffix("a.txt") }.count, LinkLimits.listedDepth + 1)
    }
}
