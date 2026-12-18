import AppKit
import XCTest
@testable import Tabwise

final class SuggestionClickTests: XCTestCase {
    @MainActor
    func testCodexCompletion() async {
        _ = NSApplication.shared
        let view = SessionTab(agent: .codex, sessionId: nil, cwd: NSTemporaryDirectory()).terminal
        func keys(_ screen: String, _ row: Int, _ col: Int = 3) -> String? {
            view.feed(text: "\u{1b}[2J\u{1b}[H" + screen)
            return SuggestionClick.keys(in: view.getTerminal(), agent: .codex, row: row, column: col)
        }
        let stop = "\u{1b}[7;1m› stop                     \u{1b}[0m\r\n\r\n› /voice sto"
        XCTAssertEqual(keys(stop, 0), "\t")
        let colored = "\u{1b}[48;2;99;168;248m› stop\u{1b}[0m\r\n\r\n› /voice \u{1b}[38;2;137;137;137msto"
        XCTAssertEqual(keys(colored, 0), "\t")
        XCTAssertEqual(InputBox.read(.codex, view.getTerminal()), "/voice sto")
        view.feed(text: "p\u{1b}[0m")
        XCTAssertEqual(InputBox.read(.codex, view.getTerminal()), "/voice stop")
        XCTAssertNil(keys(stop, 0, 20))
        XCTAssertNil(keys(stop, 2))
        XCTAssertNil(keys("earlier reply\r\n" + stop, 0))
        XCTAssertEqual(keys("\u{1b}[7m› /model  choose model\u{1b}[0m\r\n\r\n› /mo", 0), "\t")
        let choices = "  settings\r\n\u{1b}[7m› mute\u{1b}[0m\r\n  stop\r\n\r\n› /voice "
        XCTAssertEqual(keys(choices, 0), "\u{1b}[A\t")
        XCTAssertEqual(keys(choices, 2), "\u{1b}[B\t")
        XCTAssertNil(keys("› stop\r\n\r\n› /voice sto", 0))
        XCTAssertNil(keys("\u{1b}[7m› stop                     \u{1b}[0m\r\n\r\n› hello", 0))
    }

    @MainActor
    func testBoxedMenus() async {
        _ = NSApplication.shared
        for (agent, prompt) in [(Agent.claude, "❯ "), (.antigravity, "> "), (.deepseek, "")] {
            let view = SessionTab(agent: agent, sessionId: nil, cwd: NSTemporaryDirectory()).terminal
            view.feed(text: "────────────────\r\n" + prompt + "/mo\r\n────────────────\r\n  ❯ /model\r\n    /more\u{1b}[2;6H")
            XCTAssertEqual(SuggestionClick.keys(in: view.getTerminal(), agent: agent, row: 4, column: 6), "\u{1b}[B\t")
        }
    }
}
