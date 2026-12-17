import AppKit
import XCTest
@testable import Tabwise

final class QueueTests: XCTestCase {
    @MainActor
    func testStackAndRecoverDraftForEveryAgent() async {
        _ = NSApplication.shared
        let store = DeckStore()
        DeckStore.current = store
        defer { DeckStore.current = nil }
        for agent in Agent.allCases {
            let tab = SessionTab(agent: agent, sessionId: nil, cwd: NSTemporaryDirectory())
            tab.status = .working
            tab.claudePid = 1
            let window = NSWindow(contentRect: tab.terminal.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = tab.terminal
            XCTAssertTrue(window.makeFirstResponder(tab.terminal))
            func show(_ text: String) {
                let rule = String(repeating: "─", count: 40)
                let screen: String
                switch agent {
                case .codex: screen = "› " + text
                case .deepseek: screen = rule + "\r\n" + text + "\r\n" + rule + "\u{1b}[2;2H"
                case .claude, .antigravity:
                    screen = rule + "\r\n" + (agent == .claude ? "❯ " : "> ") + text + "\r\n" + rule
                }
                tab.terminal.feed(text: "\u{1b}[2J\u{1b}[H" + screen)
            }
            for message in ["first", "second"] {
                show(message)
                let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                          context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                          isARepeat: false, keyCode: 36)!
                NSApp.sendEvent(key)
            }
            XCTAssertEqual(tab.queued, ["first", "second"], agent.name)
            show("unfinished")
            tab.stashDraft()
            XCTAssertEqual(tab.pendingDraft, "unfinished", agent.name)
            let restored = SessionTab(saved: tab.saved)
            XCTAssertEqual(restored.pendingDraft, "unfinished", agent.name)
            XCTAssertEqual(restored.queued, ["first", "second"], agent.name)
            XCTAssertTrue(restored.queuePaused)
            show("")
            store.toggleSendWhenDone(tab)
            XCTAssertEqual(tab.queued, ["first"])
            XCTAssertEqual(tab.draft, "second")
        }
    }

    @MainActor
    func testCodexMenuAndMissingPaste() async {
        _ = NSApplication.shared
        let store = DeckStore()
        let tab = SessionTab(agent: .codex, sessionId: nil, cwd: NSTemporaryDirectory())
        tab.status = .working
        tab.claudePid = 1
        tab.terminal.feed(text: "› 1. Update now\r\nPress Enter to confirm")
        XCTAssertNil(InputBox.read(.codex, tab.terminal.getTerminal()))
        tab.terminal.feed(text: "\u{1b}[2J\u{1b}[H› [Pasted Content 2000 chars]")
        store.toggleSendWhenDone(tab)
        XCTAssertTrue(tab.sendWhenDone)
        XCTAssertTrue(tab.queued.isEmpty)
        XCTAssertEqual(tab.draft, "[Pasted Content 2000 chars]")
    }

    @MainActor
    func testCodexBusyBeforePollAndPastedText() async {
        _ = NSApplication.shared
        let store = DeckStore()
        let tab = SessionTab(agent: .codex, sessionId: nil, cwd: NSTemporaryDirectory())
        tab.status = .idle
        tab.claudePid = 1
        let paste = String(repeating: "a", count: 1200)
        tab.terminal.insert(paste, submit: false)
        tab.terminal.feed(text: "› first\r\n\r\n  [Pasted Content 1200 chars]\r\n\r\n  tab to queue message\u{1b}[3;30H")
        store.toggleSendWhenDone(tab)
        XCTAssertEqual(tab.queued, ["first\n\n" + paste])
        XCTAssertNil(tab.terminal.expandPastes("[Pasted Content 2000 chars]"))
        tab.terminal.feed(text: "\u{1b}[2J\u{1b}[H› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\u{1b}[1;3H")
        XCTAssertEqual(InputBox.read(.codex, tab.terminal.getTerminal()), "")
    }
}
