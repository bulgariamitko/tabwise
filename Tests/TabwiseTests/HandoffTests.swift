import AppKit
import XCTest
@testable import Tabwise

final class HandoffTests: XCTestCase {
    private func read(_ agent: Agent, _ lines: [String]) throws -> Handoff.Record {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jsonl")
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        return Handoff.read(agent, url: url)
    }

    func testClaude() throws {
        let r = try read(.claude, [
            #"{"type":"user","message":{"role":"user","content":"Build a parser"}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"old reply"}]}}"#,
            #"{"type":"user","isCompactSummary":true,"message":{"role":"user","content":"This session is being continued from a previous conversation: parser half done"}}"#,
            #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"x","content":"noise"}]}}"#,
            #"{"type":"user","isMeta":true,"message":{"role":"user","content":"meta"}}"#,
            #"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"text","text":"subagent"}]}}"#,
            #"{"type":"user","message":{"role":"user","content":"Now add\ntests"}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Edit","input":{"file_path":"/p/a.swift"}}]}}"#,
            #"{"type":"attachment","attachment":{"type":"queued_command","prompt":"and docs"}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"Done"}]}}"#,
        ])
        XCTAssertEqual(r.request, "Build a parser")
        XCTAssertTrue(r.summary?.hasSuffix("parser half done") == true)
        XCTAssertEqual(r.messages, [.init(user: true, text: "Now add\ntests"), .init(user: true, text: "and docs"), .init(user: false, text: "Done")])
        XCTAssertEqual(r.files, ["/p/a.swift"])
    }

    func testOtherAgents() throws {
        let codex = try read(.codex, [
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>x"}]}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"hi"}]}}"#,
            #"{"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","input":"*** Begin Patch\n*** Update File: b.py\n"}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"hello"}]}}"#,
        ])
        XCTAssertEqual(codex.messages, [.init(user: true, text: "hi"), .init(user: false, text: "hello")])
        XCTAssertEqual(codex.files, ["b.py"])
        let agy = try read(.antigravity, [
            #"{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>hi</USER_REQUEST>"}"#,
            #"{"type":"PLANNER_RESPONSE","content":"hello"}"#,
        ])
        XCTAssertEqual(agy.messages, codex.messages)
        let deepseek = try read(.deepseek, [
            #"{"type":"message","message":{"role":"user","content":"hi"}}"#,
            #"{"type":"message","message":{"role":"assistant","content":[{"type":"text","text":"hello"},{"type":"toolCall","name":"write","arguments":{"path":"c.ts"}}]}}"#,
        ])
        XCTAssertEqual(deepseek.messages, codex.messages)
        XCTAssertEqual(deepseek.files, ["c.ts"])
    }

    func testCopyStartsWithItsOriginal() {
        var parent = Handoff.Record(), copy = Handoff.Record()
        parent.add(user: true, "first"); parent.changed("a")
        copy.add(user: true, "second"); copy.changed("a"); copy.changed("b")
        copy.continues(parent)
        XCTAssertEqual(copy.request, "first")
        XCTAssertEqual(copy.messages.map(\.text), ["first", "second"])
        XCTAssertEqual(copy.files, ["a", "b"])
    }

    func testKeepsNewestWithinBudget() {
        var r = Handoff.Record()
        for i in 0..<500 { r.add(user: i % 2 == 0, "message \(i) " + String(repeating: "x", count: 400)) }
        let text = Handoff.markdown(r, title: "T", agent: .claude, cwd: "/p", transcript: "/t", budget: 20_000)
        XCTAssertLessThan(text.count, 21_500)
        XCTAssertTrue(text.contains("message 499 "))
        XCTAssertTrue(text.contains("message 0 ")) // the first request is always there
        XCTAssertFalse(text.contains("message 100 "))
        XCTAssertTrue(text.contains("older messages left out"))
    }

    @MainActor
    func testCopyIsRememberedUntilSaved() {
        _ = NSApplication.shared
        XCTAssertEqual(Agent.codex.startCommand(sessionId: nil, cwd: "/", continueLatest: false, forkFrom: "abc"), "codex fork abc")
        let tab = SessionTab(agent: .claude, sessionId: nil, cwd: "/")
        tab.forkedFrom = "abc"
        XCTAssertEqual(SessionTab(saved: tab.saved).forkedFrom, "abc")
    }
}
