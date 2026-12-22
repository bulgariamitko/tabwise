import XCTest
@testable import Tabwise

final class ProjectFilesTests: XCTestCase {
    private var t: String!
    override func setUpWithError() throws {
        t = FileManager.default.temporaryDirectory.appendingPathComponent("tw-" + UUID().uuidString).resolvingSymlinksInPath().path
        for d in ["a b", "b", "sa", "sb"] { try FileManager.default.createDirectory(atPath: t + "/" + d, withIntermediateDirectories: true) }
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: t) }
    private func write(_ p: String, _ s: String, age: TimeInterval = 0) throws {
        let f = t + "/" + p
        try FileManager.default.createDirectory(atPath: (f as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try s.write(toFile: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: f)
    }
    private func text(_ p: String) -> String? { try? String(contentsOfFile: t + "/" + p, encoding: .utf8) }

    func testOnlyWhatGitLeavesOut() throws {
        XCTAssertTrue(RepoSync.run(["init", t + "/a b"]).ok)
        try write("a b/.gitignore", ".env\ndata/\n")
        try write("a b/.env", "K=1"); try write("a b/data/снимка 1.txt", "x"); try write("a b/new.txt", "asked about"); try write("a b/data/__pycache__/x", "no")
        let found = ProjectFiles.scan(t + "/a b", whole: false)
        XCTAssertEqual(found.scan, .init(bytes: 4, count: 2, whole: false))
        XCTAssertNil(ProjectFiles.copy(local: t + "/a b", remote: nil, toRemote: true, localTwin: t + "/b", list: found.list, skipGit: false, kept: t + "/kept"))
        XCTAssertEqual(text("b/.env"), "K=1"); XCTAssertEqual(text("b/data/снимка 1.txt"), "x"); XCTAssertNil(text("b/new.txt"))
    }

    func testWholeFolderNewerWinsAndNothingIsLost() throws {
        try write("a b/same", "new"); try write("b/same", "old", age: 900)
        try write("a b/theirs", "old", age: 900); try write("b/theirs", "new")
        try write("b/only there", "stays"); try write("a b/.git/HEAD", "h"); try write("a b/sub/x", "1")
        XCTAssertNil(ProjectFiles.copy(local: t + "/a b", remote: nil, toRemote: true, localTwin: t + "/b", list: nil, skipGit: true, kept: t + "/kept"))
        XCTAssertEqual(text("b/same"), "new"); XCTAssertEqual(text("kept/same"), "old"); XCTAssertEqual(text("b/theirs"), "new")
        XCTAssertEqual(text("b/only there"), "stays"); XCTAssertEqual(text("b/sub/x"), "1"); XCTAssertNil(text("b/.git/HEAD"))
    }

    func testTheSameFolderIsFoundAgain() throws {
        let (sa, sb) = (URL(fileURLWithPath: t + "/sa"), URL(fileURLWithPath: t + "/sb"))
        let id = ProjectFiles.scan(t + "/a b", whole: true, state: sa).scan.project!
        XCTAssertEqual(ProjectFiles.scan(t + "/a b", whole: true, state: sa).scan.project, id)
        let first = try RepoSync.prepare(nil, hint: t + "/b", name: "x", project: id, state: sb).get()
        XCTAssertEqual(first.cwd, t + "/b"); XCTAssertFalse(first.known)
        let again = try RepoSync.prepare(nil, hint: nil, name: "other", project: id, state: sb).get()
        XCTAssertEqual(again.cwd, t + "/b"); XCTAssertTrue(again.known)
        XCTAssertTrue(ProjectFiles.tooBroad("/Users/me", home: "/Users/me")); XCTAssertTrue(ProjectFiles.tooBroad("/Users", home: "/Users/me"))
        XCTAssertTrue(ProjectFiles.tooBroad("/Users/me/Documents", home: "/Users/me")); XCTAssertFalse(ProjectFiles.tooBroad("/Users/me/Documents/x", home: "/Users/me"))
    }
}
