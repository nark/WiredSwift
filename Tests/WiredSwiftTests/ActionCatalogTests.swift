import XCTest

/// Fixtures/actions.json lists the actions of the clients, their menus and default shortcuts:
/// every client reads it. These tests keep it sound for all of them.
final class ActionCatalogTests: XCTestCase {
    private struct Catalog: Decodable {
        struct Titles: Decodable { let en, fr, de: String }
        struct Menu: Decodable { let id: String; let title: Titles; let platforms: [String]? }
        struct Action: Decodable {
            let id, menu, scope: String
            let group: Int
            let title: Titles
            let mac, windows: String?
            let platforms: [String]?
        }
        let version: Int
        let reserved: [String: [String]]
        let menus: [Menu]
        let actions: [Action]
    }

    private static let systems = ["mac", "windows"]
    private static let modifiers: Set<String> = ["ctrl", "alt", "shift", "cmd"]
    private static let namedKeys = Set([
        "Up", "Down", "Left", "Right", "Return", "Enter", "Space", "Tab", "Escape", "Delete", "Backspace",
    ] + (1...12).map { "F\($0)" })

    private func catalog() throws -> Catalog {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/actions.json")
        return try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url))
    }

    private func shortcut(_ action: Catalog.Action, on system: String) -> String? {
        system == "mac" ? action.mac : action.windows
    }

    private func isOn(_ platforms: [String]?, _ system: String) -> Bool {
        platforms?.contains(system) ?? true
    }

    func testEveryActionHasAUniqueIdAKnownMenuAndThreeTitles() throws {
        let catalog = try catalog()
        let menus = Set(catalog.menus.map(\.id))
        XCTAssertEqual(menus.count, catalog.menus.count, "two menus share an id")
        var seen = Set<String>()
        for action in catalog.actions {
            XCTAssertTrue(seen.insert(action.id).inserted, "\(action.id) twice")
            XCTAssertTrue(menus.contains(action.menu), "\(action.id): no menu \(action.menu)")
            for title in [action.title.en, action.title.fr, action.title.de] {
                XCTAssertFalse(title.trimmingCharacters(in: .whitespaces).isEmpty, action.id)
            }
            for system in action.platforms ?? [] {
                XCTAssertTrue(Self.systems.contains(system), "\(action.id): \(system)")
            }
        }
    }

    func testEveryShortcutIsWrittenTheSameWay() throws {
        let catalog = try catalog()
        let all = catalog.actions.flatMap { [$0.mac, $0.windows].compactMap { $0 } } + catalog.reserved.values.joined()
        for key in all {
            let parts = key.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
            // "cmd+," and "shift+cmd+/" end with a punctuation key, never empty.
            let last = try XCTUnwrap(parts.last, key)
            XCTAssertFalse(last.isEmpty, key)
            XCTAssertTrue(last.count == 1 || Self.namedKeys.contains(last), "\(key): unknown key \(last)")
            XCTAssertTrue(parts.dropLast().allSatisfy(Self.modifiers.contains), "\(key): unknown modifier")
            XCTAssertEqual(Set(parts.dropLast()).count, parts.count - 1, "\(key): a modifier twice")
            XCTAssertFalse(key.contains("cmd") && catalog.reserved["windows"]?.contains(key) == true, key)
        }
        for action in catalog.actions {
            XCTAssertFalse(action.windows?.contains("cmd") ?? false, "\(action.id): no ⌘ on Windows")
            let parts = Set(action.windows?.split(separator: "+").map(String.init) ?? [])
            XCTAssertFalse(parts.isSuperset(of: ["ctrl", "alt"]), "\(action.id): Ctrl+Alt is AltGr on Windows")
        }
    }

    /// Two actions may share a shortcut only when they live in two different sections.
    func testNoTwoActionsOfOneScopeShareADefaultShortcut() throws {
        let catalog = try catalog()
        for system in Self.systems {
            let actions = catalog.actions.filter { isOn($0.platforms, system) }
            var byKey: [String: [Catalog.Action]] = [:]
            for action in actions {
                guard let key = shortcut(action, on: system) else { continue }
                byKey[key, default: []].append(action)
            }
            for (key, sharing) in byKey where sharing.count > 1 {
                let scopes = sharing.map(\.scope)
                XCTAssertFalse(scopes.contains("global"), "\(system) \(key): \(sharing.map(\.id))")
                XCTAssertEqual(Set(scopes).count, scopes.count, "\(system) \(key): \(sharing.map(\.id))")
            }
        }
    }

    /// On the two systems an action has the same shortcut, ⌘ becoming Ctrl, unless the system
    /// has its own habit for it: those exceptions are listed here, on purpose.
    func testTheTwoSystemsAgreeSaveTheirOwnHabits() throws {
        let habits: Set<String> = [
            "connection.next_server", "connection.previous_server", "view.toggle_sections", "view.full_screen",
            "messages.delete_conversation", "boards.delete", "files.rename", "files.get_info", "files.delete",
            "files.back", "files.forward", "files.parent", "files.reload", "help.help",
        ]
        for action in try catalog().actions {
            guard let mac = action.mac, let windows = action.windows, !habits.contains(action.id) else { continue }
            // ⌘ becomes Ctrl; ⌥ becomes Shift, since Ctrl+Alt is AltGr on Windows.
            let translated = mac.split(separator: "+").map { $0 == "cmd" ? "ctrl" : $0 == "alt" ? "shift" : String($0) }
            let mods = Set(translated.dropLast()), key = translated.last
            let theirs = windows.split(separator: "+").map(String.init)
            XCTAssertEqual(mods, Set(theirs.dropLast()), action.id)
            XCTAssertEqual(key, theirs.last, action.id)
        }
    }
}
