import XCTest
@testable import Tabwise

final class SetupTests: XCTestCase {
    private var base: URL!
    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("tw-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: base) }

    private func path(_ s: String) -> String { base.path + "/" + s }
    private func write(_ p: String, _ s: String) throws {
        try FileManager.default.createDirectory(atPath: (path(p) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try s.write(toFile: path(p), atomically: true, encoding: .utf8)
    }
    private func text(_ p: String) -> String? { try? String(contentsOfFile: path(p), encoding: .utf8) }
    private func json(_ p: String) -> [String: Any] { (try? JSONSerialization.jsonObject(with: Data((text(p) ?? "{}").utf8))) as? [String: Any] ?? [:] }
    private func side(_ n: String) throws -> ClaudeSetup {
        try FileManager.default.createDirectory(atPath: path(n + "-state"), withIntermediateDirectories: true)
        return ClaudeSetup(home: path(n), state: URL(fileURLWithPath: path(n + "-state")))
    }
    private func move(_ a: ClaudeSetup, _ from: String, _ b: ClaudeSetup, _ to: String, full: Bool = true) throws -> ClaudeSetup.Report {
        let file = base.appendingPathComponent(UUID().uuidString)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let out = try FileHandle(forWritingTo: file)
        XCTAssertNil(a.pack(cwd: path(from), full: full, to: out))
        try out.close()
        return try b.unpack(FileHandle(forReadingFrom: file), cwd: path(to)).get()
    }
    private func memory(_ home: String, _ cwd: String) -> String { "\(home)/.claude/projects/" + ConversationFiles.encoded(path(cwd)) + "/memory/" }

    private func fill() throws {
        try write("a/work/app/x", "")
        try write("b/Tabwise/app/x", "")
        try write("a/.claude/CLAUDE.md", "rules in \(path("a"))/notes")
        try write("a/.claude/skills/s/SKILL.md", "skill")
        try write("a/.claude/skills/synced/z/SKILL.md", "from the account")
        try write("a/tools/db.sh", "#!/bin/sh\ncd \(path("a/work/app"))")
        try write("a/.ssh/id_x.sh", "secret")
        try write("a/.claude/settings.json", """
        {"model":"opus","skipDangerousModePermissionPrompt":true,"permissions":{"allow":["A"]},
         "hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh \(path("a"))/.claude/stop.sh \(path("a"))/.ssh/id_x.sh"}]}]}}
        """)
        try write("a/.claude/stop.sh", "echo")
        try write("a/.claude.json", """
        {"anonymousId":"a","projects":{"\(path("a/work/app"))":{"hasTrustDialogAccepted":true,"mcpServers":{"db":{"command":"\(path("a"))/tools/db.sh","env":{"PASS":"p"}},"web":{"url":"https://x"}}}}}
        """)
        try write(memory("a", "a/work/app") + "MEMORY.md", "- one\n")
        try write(memory("a", "a/work/app") + "one.md", "fact")
    }

    func testEverythingArrives() throws {
        try fill()
        try write("b/.claude.json", #"{"anonymousId":"b"}"#)
        let r = try move(side("a"), "a/work/app", side("b"), "b/Tabwise/app")
        XCTAssertEqual(text("b/.claude/CLAUDE.md"), "rules in \(path("b"))/notes")
        XCTAssertEqual(text("b/.claude/skills/s/SKILL.md"), "skill")
        XCTAssertNil(text("b/.claude/skills/synced/z/SKILL.md"))
        XCTAssertNil(text("b/.ssh/id_x.sh"), "keys stay where they are")
        XCTAssertEqual(text("b/tools/db.sh"), "#!/bin/sh\ncd \(path("b/Tabwise/app"))")
        XCTAssertNotNil(text("b/.claude/stop.sh"))
        let settings = json("b/.claude/settings.json")
        XCTAssertEqual(settings["model"] as? String, "opus")
        XCTAssertNil(settings["skipDangerousModePermissionPrompt"])
        let all = json("b/.claude.json")
        XCTAssertEqual(all["anonymousId"] as? String, "b")
        let project = (all["projects"] as? [String: Any])?[path("b/Tabwise/app")] as? [String: Any]
        XCTAssertNil(project?["hasTrustDialogAccepted"])
        let db = (project?["mcpServers"] as? [String: Any])?["db"] as? [String: Any]
        XCTAssertEqual(db?["command"] as? String, path("b/tools/db.sh"))
        XCTAssertEqual(db?["env"] as? [String: String], ["PASS": "p"])
        XCTAssertEqual(text(memory("b", "b/Tabwise/app") + "one.md"), "fact")
        XCTAssertEqual(r.logins, ["web"])
        XCTAssertEqual(r.kept, [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: path("a-state/outgoing")), [], "no secrets left lying around")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: path("b-state/incoming")), [])
    }

    func testOwnChangesStayAndUntouchedOnesFollow() throws {
        try fill()
        let (a, b) = (try side("a"), try side("b"))
        try write("b/.claude/settings.json", #"{"model":"haiku","permissions":{"allow":["B"]}}"#)
        XCTAssertEqual(try move(a, "a/work/app", b, "b/Tabwise/app").kept, ["model"])
        XCTAssertEqual(json("b/.claude/settings.json")["model"] as? String, "haiku")
        XCTAssertEqual((json("b/.claude/settings.json")["permissions"] as? [String: [String]])?["allow"], ["B", "A"])
        try write("a/.claude/CLAUDE.md", "new rules")
        try write("a/.claude/skills/s/SKILL.md", "skill 2")
        try write("b/.claude/skills/s/SKILL.md", "mine")
        let r = try move(a, "a/work/app", b, "b/Tabwise/app")
        XCTAssertEqual(text("b/.claude/CLAUDE.md"), "new rules")
        XCTAssertEqual(text("b/.claude/skills/s/SKILL.md"), "mine")
        XCTAssertTrue(r.kept.contains { $0.hasSuffix("skills/s/SKILL.md") })
    }

    func testMemoryGoesAndComesBack() throws {
        try fill()
        let (a, b) = (try side("a"), try side("b"))
        _ = try move(a, "a/work/app", b, "b/Tabwise/app", full: false)
        XCTAssertNil(text("b/.claude/CLAUDE.md"))
        XCTAssertNil(text("b/.claude.json"))
        let (here, there) = (memory("a", "a/work/app"), memory("b", "b/Tabwise/app"))
        try write(there + "one.md", "fact, corrected")
        try write(there + "two.md", "learned there")
        try write(there + "MEMORY.md", "- one\n- two\n")
        try write(here + "MEMORY.md", "- one\n- three\n")
        _ = try move(b, "b/Tabwise/app", a, "a/work/app", full: false)
        XCTAssertEqual(text(here + "one.md"), "fact, corrected")
        XCTAssertEqual(text(here + "two.md"), "learned there")
        XCTAssertEqual(text(here + "MEMORY.md"), "- one\n- three\n- two\n")
    }
}
