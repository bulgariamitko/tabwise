import Foundation

/// A project's files travel only through git: the sending side commits and pushes (asking first), the other side
/// clones or pulls. Never forces, resets or deletes anything.
enum RepoSync {
    struct Failure: LocalizedError { let text: String; var errorDescription: String? { text } }

    /// What the other computer needs to get the same project.
    struct Source: Codable, Equatable {
        var url: String
        var branch: String
        /// The session's folder inside the repository ("" for its root).
        var sub: String
    }

    struct State: Codable, Equatable {
        var gitMissing = false
        var isRepo = false
        var url: String?
        var branch: String?
        var sub = ""
        /// `git status` lines, e.g. " M file.swift", "?? new.txt".
        var changed: [String] = []
        /// Commits not on the remote yet (nil: the branch isn't there at all).
        var ahead: Int?

        var source: Source? { url.flatMap { u in branch.map { Source(url: u, branch: $0, sub: sub) } } }
    }

    /// git without going through /usr/bin/git, which on a Mac without the developer tools only opens an installer.
    static let git: String? = ["/Library/Developer/CommandLineTools/usr/bin/git",
                               "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
                               "/opt/homebrew/bin/git", "/usr/local/bin/git"].first { FileManager.default.isExecutableFile(atPath: $0) }

    static let missing = "git isn't installed on that Mac. Install it there (in Terminal: xcode-select --install) and try again."

    static func run(_ args: [String], in cwd: String? = nil, timeout: TimeInterval = 120, errors: Bool = true) -> (ok: Bool, out: String) {
        guard let git else { return (false, missing) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: git)
        p.arguments = (cwd.map { ["-C", $0] } ?? []) + args
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0" // nobody is there to type a password
        env["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new"
        env["PATH"] = (env["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = errors ? pipe : FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return (false, "git couldn't be started.") }
        let killer = DispatchWorkItem { p.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return (p.terminationStatus == 0, String(decoding: data, as: UTF8.self))
    }

    private static func value(_ args: [String], in cwd: String) -> String? {
        let r = run(args, in: cwd)
        let text = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return r.ok && !text.isEmpty ? text : nil
    }

    static func inspect(_ cwd: String) -> State {
        var s = State()
        guard git != nil else { s.gitMissing = true; return s }
        guard value(["rev-parse", "--is-inside-work-tree"], in: cwd) == "true" else { return s }
        s.isRepo = true
        s.url = value(["remote", "get-url", "origin"], in: cwd).map(withoutLogin)
        s.branch = value(["symbolic-ref", "--short", "-q", "HEAD"], in: cwd)
        s.sub = value(["rev-parse", "--show-prefix"], in: cwd).map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 } ?? ""
        // The whole repository, not just this folder: that's what a commit takes along.
        if let root = value(["rev-parse", "--show-toplevel"], in: cwd) {
            s.changed = run(["status", "--porcelain=v1", "--untracked-files=normal"], in: root).out.split(separator: "\n").map(String.init)
        }
        if let branch = s.branch, value(["rev-parse", "-q", "--verify", "refs/remotes/origin/\(branch)"], in: cwd) != nil {
            s.ahead = value(["rev-list", "--count", "refs/remotes/origin/\(branch)..HEAD"], in: cwd).flatMap(Int.init)
        }
        return s
    }

    /// A password or token written into an https address stays on this computer.
    static func withoutLogin(_ url: String) -> String {
        guard url.hasPrefix("http"), var c = URLComponents(string: url) else { return url }
        c.user = nil; c.password = nil
        return c.string ?? url
    }

    /// The same repository whichever way it's written: "git@github.com:me/x.git" and "https://github.com/me/x".
    static func identity(_ url: String) -> String {
        var s = withoutLogin(url).lowercased()
        for scheme in ["https://", "http://", "ssh://", "git://"] where s.hasPrefix(scheme) { s = String(s.dropFirst(scheme.count)) }
        if let at = s.firstIndex(of: "@"), !s[..<at].contains("/") { s = String(s[s.index(after: at)...]) }
        s = s.replacingOccurrences(of: ":", with: "/")
        while s.hasSuffix("/") { s.removeLast() }
        return s.hasSuffix(".git") ? String(s.dropLast(4)) : s
    }

    /// Commits everything (with `commit` as the message) and pushes the branch. Returns what went wrong.
    static func push(_ cwd: String, commit: String?) -> String? {
        guard git != nil else { return missing }
        guard let root = value(["rev-parse", "--show-toplevel"], in: cwd) else { return "\(cwd) isn't a git project." }
        if let commit {
            let add = run(["add", "-A"], in: root)
            guard add.ok else { return "git add failed:\n" + tail(add.out) }
            let done = run(["commit", "-m", commit], in: root)
            guard done.ok else { return "git commit failed:\n" + tail(done.out) }
        }
        let pushed = run(["push", "-u", "origin", "HEAD"], in: root, timeout: 600)
        return pushed.ok ? nil : "git push failed" + (commit == nil ? ":\n" : " (the commit was made, but only on that computer):\n") + tail(pushed.out)
    }

    private static func tail(_ s: String) -> String { String(s.trimmingCharacters(in: .whitespacesAndNewlines).suffix(600)) }

    /// The project's folder on this computer: the one that's already here, brought up to date, or a new clone in
    /// ~/Tabwise. Without a repository, an existing folder or an empty new one.
    /// `project` names a folder that isn't under git, so the same one is found again next time; `known` says it was.
    static func prepare(_ source: Source?, hint: String?, name: String, project: String? = nil, state: URL = Live.dir)
        -> Result<(cwd: String, note: String?, known: Bool), Failure> {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let projects = home + "/Tabwise"
        let hint = hint.map { $0.hasPrefix("~") ? home + $0.dropFirst() : $0 }
        func isFolder(_ p: String) -> Bool { var d: ObjCBool = false; return fm.fileExists(atPath: p, isDirectory: &d) && d.boolValue }
        func folderName(_ s: String) -> String {
            let n = s.map { $0.isLetter || $0.isNumber || "-_. ".contains($0) ? $0 : "-" }
            let t = String(n).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            return t.isEmpty ? "project" : t
        }
        guard let source else {
            let recorded = ProjectFiles.projects(state)
            if let project, let dir = recorded.first(where: { $0.value == project && isFolder($0.key) })?.key { return .success((dir, nil, true)) }
            func taken(_ dir: String) -> Bool { project != nil && recorded[dir] != nil } // another project with the same name
            if let hint, isFolder(hint), !taken(hint), !ProjectFiles.tooBroad(hint) {
                if let project { ProjectFiles.remember(hint, project, state: state) }
                return .success((hint, nil, false))
            }
            var dir = projects + "/" + folderName(name), n = 2
            while taken(dir) { dir = projects + "/\(folderName(name))-\(n)"; n += 1 }
            do { try fm.createDirectory(atPath: dir, withIntermediateDirectories: true) } catch { return .failure(Failure(text: error.localizedDescription)) }
            if let project { ProjectFiles.remember(dir, project, state: state) }
            return .success((dir, nil, false))
        }
        guard git != nil else { return .failure(Failure(text: missing)) }
        let wanted = identity(source.url)
        func root(_ dir: String) -> String? {
            guard isFolder(dir), let url = value(["remote", "get-url", "origin"], in: dir), identity(url) == wanted else { return nil }
            return value(["rev-parse", "--show-toplevel"], in: dir)
        }
        func inside(_ root: String) -> String {
            let dir = source.sub.isEmpty ? root : root + "/" + source.sub
            return isFolder(dir) ? dir : root
        }
        let base = folderName((wanted as NSString).lastPathComponent)
        for dir in [hint, projects + "/" + base].compactMap({ $0 }) {
            if let found = root(dir) { let note = update(found, source.branch); return .success((inside(found), note, true)) } // the folder may only come with the update
        }
        var dest = projects + "/" + base, n = 2
        while fm.fileExists(atPath: dest) { dest = projects + "/\(base)-\(n)"; n += 1 }
        try? fm.createDirectory(atPath: projects, withIntermediateDirectories: true)
        // As it's written there; if that login doesn't work on this computer, the other way (SSH or https).
        var last = ""
        for url in [source.url] + otherForm(source.url) {
            let r = run(["clone", "--", url, dest], timeout: 1200)
            if r.ok { let note = update(dest, source.branch); return .success((inside(dest), note, true)) }
            last = r.out
        }
        return .failure(Failure(text: "git clone failed. Check that this computer can get to \(source.url) (is it logged in to GitHub?):\n" + tail(last)))
    }

    static func otherForm(_ url: String) -> [String] {
        let id = withoutLogin(url)
        for host in ["github.com", "gitlab.com", "bitbucket.org"] {
            if id.hasPrefix("git@\(host):") { return ["https://\(host)/" + id.dropFirst("git@\(host):".count)] }
            if id.hasPrefix("https://\(host)/") { return ["git@\(host):" + id.dropFirst("https://\(host)/".count)] }
        }
        return []
    }

    /// Fetches and moves the branch forward. Returns why the folder was left as it is, if it was.
    private static func update(_ root: String, _ branch: String) -> String? {
        let fetched = run(["fetch", "origin"], in: root, timeout: 600)
        guard fetched.ok else { return "The project in \(root) couldn't be updated:\n" + tail(fetched.out) }
        let dirty = !run(["status", "--porcelain=v1", "--untracked-files=no"], in: root).out.isEmpty
        if value(["symbolic-ref", "--short", "-q", "HEAD"], in: root) != branch {
            if dirty { return "The project in \(root) has uncommitted changes and is on another branch, so it was left as it is." }
            let r = run(["checkout", branch, "--"], in: root)
            guard r.ok else { return "The branch \(branch) couldn't be opened in \(root):\n" + tail(r.out) }
        }
        guard value(["rev-parse", "-q", "--verify", "refs/remotes/origin/\(branch)"], in: root) != nil else {
            return "The branch \(branch) isn't on the git server, so \(root) may be behind."
        }
        let r = run(["merge", "--ff-only", "refs/remotes/origin/\(branch)"], in: root)
        return r.ok ? nil : "The project in \(root) has changes of its own and couldn't be updated:\n" + tail(r.out)
    }
}

/// A Claude conversation's files (`<id>.jsonl` and the folder `<id>` beside it), moved as a tar stream.
enum ConversationFiles {
    static func valid(_ session: String) -> Bool { UUID(uuidString: session) != nil }

    /// The folder name Claude Code keeps a project's conversations in.
    static func encoded(_ cwd: String) -> String {
        String(cwd.utf16.map { u in
            (48...57).contains(u) || (65...90).contains(u) || (97...122).contains(u) ? Character(UnicodeScalar(u)!) : "-"
        })
    }

    static func find(_ session: String, in projects: URL = Registry.projectsDir) -> [URL] {
        guard valid(session) else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? [])
            .map { $0.appendingPathComponent(session + ".jsonl") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .sorted { modified($0) > modified($1) }
    }

    private static func modified(_ u: URL) -> Date {
        (try? FileManager.default.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date ?? .distantPast
    }

    static func tar(_ args: [String], input: FileHandle? = nil, output: FileHandle? = nil) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = args
        p.environment = ["COPYFILE_DISABLE": "1", "PATH": "/usr/bin:/bin"]
        p.standardInput = input ?? FileHandle.nullDevice
        p.standardOutput = output ?? FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// Writes the conversation to `out`. Returns what went wrong.
    static func pack(_ session: String, to out: FileHandle, projects: URL = Registry.projectsDir) -> String? {
        guard let file = find(session, in: projects).first else { return "The conversation's file wasn't found." }
        let dir = file.deletingLastPathComponent()
        var names = [session + ".jsonl"]
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent(session).path) { names.append(session) }
        return tar(["--no-xattrs", "-C", dir.path, "-czf", "-", "--"] + names, output: out) ? nil : "The conversation couldn't be read."
    }

    /// Puts a conversation from `input` where Claude looks for it when it runs in `cwd`. An earlier copy on this
    /// computer is kept, in ~/.tabwise/replaced. Returns what went wrong.
    static func unpack(_ input: FileHandle, session: String, cwd: String, projects: URL = Registry.projectsDir) -> String? {
        let fm = FileManager.default
        guard valid(session) else { return "That isn't a session ID." }
        let temp = Live.dir.appendingPathComponent("incoming/" + UUID().uuidString)
        defer { try? fm.removeItem(at: temp) }
        do {
            try fm.createDirectory(at: temp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard tar(["--no-same-owner", "-C", temp.path, "-xzf", "-"], input: input) else { return "The conversation didn't arrive whole." }
            let file = temp.appendingPathComponent(session + ".jsonl"), folder = temp.appendingPathComponent(session)
            func type(_ u: URL) -> FileAttributeType? { (try? fm.attributesOfItem(atPath: u.path))?[.type] as? FileAttributeType }
            guard type(file) == .typeRegular else { return "The conversation didn't arrive whole." }
            let dir = projects.appendingPathComponent(encoded(cwd))
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            for old in find(session, in: projects) {
                let kept = Live.dir.appendingPathComponent("replaced/\(stamp)-\(UUID().uuidString.prefix(4))")
                try fm.createDirectory(at: kept, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try fm.moveItem(at: old, to: kept.appendingPathComponent(old.lastPathComponent))
                let beside = old.deletingPathExtension()
                if fm.fileExists(atPath: beside.path) { try fm.moveItem(at: beside, to: kept.appendingPathComponent(session)) }
            }
            if type(folder) == .typeDirectory { try fm.moveItem(at: folder, to: dir.appendingPathComponent(session)) }
            try fm.moveItem(at: file, to: dir.appendingPathComponent(session + ".jsonl"))
            return nil
        } catch { return error.localizedDescription }
    }
}
