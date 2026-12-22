import XCTest
@testable import Tabwise

final class LiveTests: XCTestCase {
    func testFrames() {
        var b = Live.frame(0, Data("hi".utf8)) + Live.frame(1, Data([0, 80, 0, 24])) + Live.frame(0, Data("cut".utf8)).dropLast()
        let f = Live.frames(&b)!
        XCTAssertEqual(f.map(\.type), [0, 1])
        XCTAssertEqual(f[0].payload, Data("hi".utf8))
        XCTAssertEqual(b.count, 7)
        b += Data("t".utf8)
        XCTAssertEqual(Live.frames(&b)?.first?.payload, Data("cut".utf8))
        var bad = Data([9, 0, 0, 0, 1, 1])
        XCTAssertNil(Live.frames(&bad))
    }

    func testAnswersAreDropped() {
        func left(_ s: String) -> String { String(decoding: Live.withoutAnswers(Data(s.utf8)), as: UTF8.self) }
        XCTAssertEqual(left("\u{1b}[?65;4;1;2c\u{1b}[12;40R\u{1b}[?1u\u{1b}]11;rgb:1a/1b/20\u{1b}\\"), "")
        for typed in ["здравей", "\r", "\u{1b}", "\u{1b}[A", "\u{1b}[1;5C", "\u{1b}[13;2u", "\u{1b}[<0;10;5M", "\u{1b}[3~", "\u{1b}b",
                      "\u{1b}[200~\u{1b}[12;40R\u{1b}[201~"] { XCTAssertEqual(left(typed), typed) }
    }

    func testRepositoryIdentity() {
        XCTAssertEqual(RepoSync.identity("git@github.com:Me/x.git"), RepoSync.identity("https://tok@github.com/me/x"))
        XCTAssertEqual(RepoSync.identity("ssh://git@github.com/me/x/"), "github.com/me/x")
        XCTAssertEqual(RepoSync.withoutLogin("https://me:secret@github.com/me/x.git"), "https://github.com/me/x.git")
        XCTAssertEqual(RepoSync.otherForm("git@github.com:me/x.git"), ["https://github.com/me/x.git"])
    }

    private func temp() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("tw-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: u) }
        return u
    }

    /// Commit and push on one side, update on the other; a folder with its own changes is left alone.
    func testProjectTravelsThroughGit() throws {
        let t = try temp()
        func git(_ a: [String], _ d: String? = nil) { let r = RepoSync.run(a, in: d); XCTAssertTrue(r.ok, r.out) }
        let (server, a, b) = (t.path + "/server.git", t.path + "/a", t.path + "/b")
        git(["init", "--bare", "-b", "main", server])
        for d in [a, b] {
            git(["clone", server, d])
            git(["config", "user.email", "t@example.com"], d); git(["config", "user.name", "t"], d); git(["checkout", "-B", "main"], d)
        }
        try FileManager.default.createDirectory(atPath: a + "/sub", withIntermediateDirectories: true)
        try "1".write(toFile: a + "/sub/f.txt", atomically: true, encoding: .utf8)
        var s = RepoSync.inspect(a + "/sub")
        XCTAssertEqual(s.sub, "sub"); XCTAssertEqual(s.changed, ["?? sub/"]); XCTAssertNil(s.ahead)
        XCTAssertNil(RepoSync.push(a + "/sub", commit: "first"))
        s = RepoSync.inspect(a + "/sub")
        XCTAssertEqual(s.changed, []); XCTAssertEqual(s.ahead, 0)
        let got = try RepoSync.prepare(s.source, hint: b, name: "x").get()
        XCTAssertNil(got.note); XCTAssertTrue(got.cwd.hasSuffix(b + "/sub"), got.cwd)
        XCTAssertEqual(try String(contentsOfFile: b + "/sub/f.txt", encoding: .utf8), "1")
        try "2".write(toFile: a + "/sub/f.txt", atomically: true, encoding: .utf8)
        XCTAssertNil(RepoSync.push(a, commit: "second"))
        try "mine".write(toFile: b + "/sub/f.txt", atomically: true, encoding: .utf8)
        XCTAssertNotNil(try RepoSync.prepare(s.source, hint: b, name: "x").get().note)
        XCTAssertEqual(try String(contentsOfFile: b + "/sub/f.txt", encoding: .utf8), "mine")
    }

    func testConversationTravels() throws {
        let t = try temp(), id = UUID().uuidString.lowercased(), fm = FileManager.default
        let (from, to) = (t.appendingPathComponent("from"), t.appendingPathComponent("to"))
        try fm.createDirectory(at: from.appendingPathComponent("-p/\(id)/tool-results"), withIntermediateDirectories: true)
        try "new".write(to: from.appendingPathComponent("-p/\(id).jsonl"), atomically: true, encoding: .utf8)
        try "r".write(to: from.appendingPathComponent("-p/\(id)/tool-results/1"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: to.appendingPathComponent("-old"), withIntermediateDirectories: true)
        try "earlier".write(to: to.appendingPathComponent("-old/\(id).jsonl"), atomically: true, encoding: .utf8)
        let pipe = Pipe()
        XCTAssertNil(ConversationFiles.pack(id, to: pipe.fileHandleForWriting, projects: from))
        try pipe.fileHandleForWriting.close()
        XCTAssertNil(ConversationFiles.unpack(pipe.fileHandleForReading, session: id, cwd: "/Users/x/my app", projects: to))
        XCTAssertEqual(try String(contentsOf: to.appendingPathComponent("-Users-x-my-app/\(id).jsonl"), encoding: .utf8), "new")
        XCTAssertTrue(fm.fileExists(atPath: to.appendingPathComponent("-Users-x-my-app/\(id)/tool-results/1").path))
        XCTAssertEqual(ConversationFiles.find(id, in: to).count, 1, "the earlier copy is set aside")
        XCTAssertNotNil(ConversationFiles.pack("../x", to: pipe.fileHandleForReading, projects: from))
    }
}
