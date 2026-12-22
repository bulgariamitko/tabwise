import CryptoKit
import Foundation

/// What makes a Claude session the same on another Mac besides its conversation: the project's memory (always goes
/// along), and, if you agreed for that computer, your Claude setup: CLAUDE.md, settings, hooks, skills, commands,
/// agents, plugins, MCP servers and the scripts they run.
///
/// Both sides remember what they last agreed on (~/.tabwise/setup.json). So a file or setting that's missing is
/// added, one that hasn't been touched since is brought up to date, and one that was changed over there stays.
/// Logins (SSH keys, the Keychain), folder trust and "don't warn me again" answers never travel.
struct ClaudeSetup {
    var home = FileManager.default.homeDirectoryForCurrentUser.path
    var state = Live.dir

    struct Manifest: Codable { var home: String; var cwd: String; var root: String; var full: Bool }

    struct Report: Codable, Equatable {
        var added = 0
        var updated = 0
        /// Differs there and was left alone.
        var kept: [String] = []
        /// Programs hooks or MCP servers run that aren't installed there.
        var missing: [String] = []
        /// MCP servers that ask for a login on each computer.
        var logins: [String] = []
    }

    private static let folders = ["skills", "commands", "agents", "hooks", "rules", "output-styles"]
    private static let projectFiles = [".claude/settings.local.json", ".mcp.json", "CLAUDE.local.md"]
    private static let projectKeys = ["mcpServers", "enabledMcpServers", "disabledMcpServers", "enabledMcpjsonServers", "disabledMcpjsonServers", "allowedTools"]
    /// Answers to safety questions: each computer asks its own.
    private static let personal = ["skipDangerousModePermissionPrompt", "skipAutoPermissionPrompt"]
    private static let skipped: Set<String> = [".git", "node_modules", ".venv", "venv", "__pycache__", ".DS_Store", "synced"]
    private static let scripts: Set<String> = ["sh", "bash", "zsh", "py", "js", "mjs", "cjs", "ts", "rb", "php", "pl"]
    private static let programs = ["node", "npx", "bun", "bunx", "deno", "uv", "uvx", "python", "python3", "jq", "php", "ruby", "docker", "ffmpeg"]

    private var fm: FileManager { .default }
    private var claude: String { home + "/.claude" }

    // MARK: What was last agreed on

    private var recordURL: URL { state.appendingPathComponent("setup.json") }
    private func loadRecord() -> [String: String] {
        (try? Data(contentsOf: recordURL)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }
    private func saveRecord(_ r: [String: String]) {
        guard let d = try? JSONEncoder().encode(r) else { return }
        try? d.write(to: recordURL, options: .atomic)
        chmod(recordURL.path, 0o600)
    }
    private static func hash(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
    private static func hash(_ v: Any) -> String {
        hash((try? JSONSerialization.data(withJSONObject: ["v": v], options: [.sortedKeys])) ?? Data())
    }

    private static func json(_ path: String) -> [String: Any]? {
        (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    private func root(_ cwd: String) -> String {
        let sub = RepoSync.inspect(cwd).sub
        return !sub.isEmpty && cwd.hasSuffix("/" + sub) ? String(cwd.dropLast(sub.count + 1)) : cwd
    }

    // MARK: Sending

    private func files(in dir: String) -> [String] {
        var out: [String] = []
        func walk(_ rel: String, _ depth: Int) {
            guard depth < 12 else { return }
            for name in (try? fm.contentsOfDirectory(atPath: dir + "/" + rel)) ?? [] where !Self.skipped.contains(name) {
                let r = rel.isEmpty ? name : rel + "/" + name
                if depth == 0, name.hasPrefix(".") { continue }
                var isDir: ObjCBool = false // follows links: the other computer doesn't have what they point to
                guard fm.fileExists(atPath: dir + "/" + r, isDirectory: &isDir) else { continue }
                if isDir.boolValue { walk(r, depth + 1) } else { out.append(r) }
            }
        }
        walk("", 0)
        return out
    }

    private func copy(_ from: String, _ to: String) throws {
        let real = URL(fileURLWithPath: from).resolvingSymlinksInPath().path
        let a = try fm.attributesOfItem(atPath: real)
        guard a[.type] as? FileAttributeType == .typeRegular, (a[.size] as? Int ?? 0) < 20 << 20 else { return }
        try fm.createDirectory(atPath: (to as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try fm.copyItem(atPath: real, toPath: to)
    }

    private static func strings(_ v: Any) -> [String] {
        if let s = v as? String { return [s] }
        if let a = v as? [Any] { return a.flatMap(strings) }
        if let d = v as? [String: Any] { return d.filter { $0.key != "env" && $0.key != "headers" }.values.flatMap(strings) }
        return []
    }

    /// Scripts in your home folder that hooks, the status line or MCP servers run.
    private func scripts(in v: Any) -> [String] {
        var out: Set<String> = []
        for s in Self.strings(v) {
            for piece in [s] + s.components(separatedBy: CharacterSet(charactersIn: "\"' ;|&()=:")) {
                let p = piece.hasPrefix("~/") ? home + piece.dropFirst() : piece
                guard p.hasPrefix(home + "/"), !p.contains("/.ssh/"), !p.contains("/../"), fm.fileExists(atPath: p),
                      Self.scripts.contains((p as NSString).pathExtension.lowercased()) else { continue }
                out.insert(String(p.dropFirst(home.count + 1)))
            }
        }
        return out.sorted()
    }

    /// Writes what belongs to a session in `cwd` to `out`. Returns what went wrong.
    func pack(cwd: String, full: Bool, to out: FileHandle) -> String? {
        let stage = state.appendingPathComponent("outgoing/" + UUID().uuidString)
        defer { try? fm.removeItem(at: stage) }
        do {
            try fm.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try collect(cwd: cwd, full: full, into: stage.path)
        } catch { return "The Claude setup couldn't be read: " + error.localizedDescription }
        return Self.tar(["--no-xattrs", "-C", stage.path, "-czf", "-", "."], output: out) ? nil : "The Claude setup couldn't be sent."
    }

    private func collect(cwd: String, full: Bool, into stage: String) throws {
        let root = root(cwd)
        var record = loadRecord()
        try JSONEncoder().encode(Manifest(home: home, cwd: cwd, root: root, full: full)).write(to: URL(fileURLWithPath: stage + "/manifest.json"))
        func take(_ path: String, _ to: String) throws {
            try copy(path, stage + "/" + to)
            if let d = try? Data(contentsOf: URL(fileURLWithPath: path)) { record[path] = Self.hash(d) }
        }
        // Claude keeps a project's memory under the project's root.
        for (dir, name) in [(root, "memory"), (cwd, "memory-cwd")] where name == "memory" || cwd != root {
            let m = claude + "/projects/" + ConversationFiles.encoded(dir) + "/memory"
            for f in files(in: m) { try take(m + "/" + f, name + "/" + f) }
        }
        if full {
            var settings = Self.json(claude + "/settings.json") ?? [:]
            Self.personal.forEach { settings[$0] = nil }
            let all = Self.json(home + "/.claude.json") ?? [:]
            func project(_ dir: String) -> [String: Any] {
                ((all["projects"] as? [String: Any])?[dir] as? [String: Any] ?? [:]).filter { Self.projectKeys.contains($0.key) }
            }
            let parts: [String: Any] = ["settings": settings, "user": ["mcpServers": all["mcpServers"] ?? [String: Any]()],
                                        "root": project(root), "cwd": cwd == root ? [String: Any]() : project(cwd)]
            try JSONSerialization.data(withJSONObject: parts).write(to: URL(fileURLWithPath: stage + "/config.json"))
            mark(settings, ["settings"], &record)
            mark(parts["user"]!, ["claude"], &record)
            mark(parts["root"]!, ["claude", "projects", root], &record)
            mark(parts["cwd"]!, ["claude", "projects", cwd], &record)
            var rel = ["CLAUDE.md", "keybindings.json"].map { ".claude/" + $0 }
            rel += ((try? fm.contentsOfDirectory(atPath: claude)) ?? []).filter { $0.hasSuffix(".sh") }.map { ".claude/" + $0 }
            for f in Self.folders { rel += files(in: claude + "/" + f).map { ".claude/\(f)/" + $0 } }
            rel += scripts(in: [settings["hooks"] ?? "", settings["statusLine"] ?? "", parts["user"]!, parts["root"]!, parts["cwd"]!])
            for r in Set(rel) where fm.fileExists(atPath: home + "/" + r) { try take(home + "/" + r, "home/" + r) }
            // Plugins go as a whole, and only to a computer that has none.
            for p in ["installed_plugins.json", "known_marketplaces.json"] where fm.fileExists(atPath: claude + "/plugins/" + p) {
                try copy(claude + "/plugins/" + p, stage + "/plugins/" + p)
            }
            for p in ["cache", "marketplaces"] {
                for f in files(in: claude + "/plugins/" + p) { try copy(claude + "/plugins/\(p)/" + f, stage + "/plugins/\(p)/" + f) }
            }
            // The project's own files that git doesn't carry.
            for f in Self.projectFiles where fm.fileExists(atPath: root + "/" + f) {
                if RepoSync.run(["ls-files", "--error-unmatch", "--", f], in: root).ok { continue }
                try take(root + "/" + f, "project/" + f)
            }
        }
        saveRecord(record)
    }

    private func mark(_ v: Any, _ path: [String], _ record: inout [String: String]) {
        if let d = v as? [String: Any] { for (k, x) in d { mark(x, path + [k], &record) } } else { record[Self.key(path)] = Self.hash(v) }
    }
    private static func key(_ path: [String]) -> String { "#" + path.joined(separator: "\u{1f}") }

    // MARK: Receiving

    /// Puts what `pack` wrote in place for a session that will run in `cwd` here.
    func unpack(_ input: FileHandle, cwd: String) -> Result<Report, RepoSync.Failure> {
        let stage = state.appendingPathComponent("incoming/" + UUID().uuidString)
        defer { try? fm.removeItem(at: stage) }
        do {
            try fm.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard Self.tar(["--no-same-owner", "-C", stage.path, "-xzf", "-"], input: input),
                  let m = try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: stage.appendingPathComponent("manifest.json")))
            else { return .failure(.init(text: "The Claude setup didn't arrive whole.")) }
            return .success(try apply(m, from: stage.path, cwd: cwd))
        } catch { return .failure(.init(text: "The Claude setup couldn't be put in place: " + error.localizedDescription)) }
    }

    private func apply(_ m: Manifest, from stage: String, cwd: String) throws -> Report {
        let root = root(cwd)
        var record = loadRecord(), report = Report()
        let aside = state.appendingPathComponent("replaced/setup-" + ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
                                                  + "-" + UUID().uuidString.prefix(4)).path

        /// The sender's paths as they are here.
        func here(_ s: String) -> String {
            // In two steps, so a folder already translated isn't translated again.
            let (a, b, c) = ("\u{1}TWcwd\u{1}", "\u{1}TWroot\u{1}", "\u{1}TWhome\u{1}")
            func swap(_ s: String, _ path: String, _ mark: String) -> String {
                guard path.count > 1 else { return s }
                let re = try! NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: path) + "(?![A-Za-z0-9_-])")
                return re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: mark)
            }
            var t = swap(s, m.cwd, a); t = swap(t, m.root, b); t = swap(t, m.home, c)
            return t.replacingOccurrences(of: a, with: cwd).replacingOccurrences(of: b, with: root).replacingOccurrences(of: c, with: home)
        }
        func translated(_ v: Any) -> Any {
            if let s = v as? String { return here(s) }
            if let a = v as? [Any] { return a.map(translated) }
            if let d = v as? [String: Any] { return d.mapValues(translated) }
            return v
        }
        func content(_ path: String) throws -> Data {
            let d = try Data(contentsOf: URL(fileURLWithPath: path))
            guard d.count < 2 << 20, let s = String(data: d, encoding: .utf8) else { return d }
            return Data(here(s).utf8)
        }
        func setAside(_ path: String) throws {
            let to = aside + path
            try fm.createDirectory(atPath: (to as NSString).deletingLastPathComponent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.copyItem(atPath: path, toPath: to)
        }
        func put(_ source: String, _ dest: String, memory: Bool = false) throws {
            var new = try content(source)
            let attributes = try fm.attributesOfItem(atPath: source)
            if let old = try? Data(contentsOf: URL(fileURLWithPath: dest)) {
                if old == new { record[dest] = Self.hash(old); return }
                if record[dest] != Self.hash(old) { // changed here as well
                    guard memory else { report.kept.append((dest as NSString).abbreviatingWithTildeInPath); return }
                    if dest.hasSuffix("/MEMORY.md") {
                        let mine = String(decoding: old, as: UTF8.self), lines = Set(mine.components(separatedBy: "\n"))
                        let more = String(decoding: new, as: UTF8.self).components(separatedBy: "\n").filter { !lines.contains($0) }
                        if more.isEmpty { return }
                        new = Data((mine.hasSuffix("\n") || mine.isEmpty ? mine : mine + "\n").utf8) + Data((more.joined(separator: "\n") + "\n").utf8)
                    } else {
                        let mine = (try? fm.attributesOfItem(atPath: dest))?[.modificationDate] as? Date ?? .distantPast
                        if mine >= attributes[.modificationDate] as? Date ?? .distantPast { return } // the newer one stays
                    }
                }
                try setAside(dest)
                report.updated += 1
            } else { report.added += 1 }
            let target = URL(fileURLWithPath: dest).resolvingSymlinksInPath()
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try new.write(to: target, options: .atomic)
            try fm.setAttributes([.posixPermissions: attributes[.posixPermissions] ?? 0o600,
                                  .modificationDate: attributes[.modificationDate] ?? Date()], ofItemAtPath: target.path)
            record[dest] = Self.hash(new)
        }

        for (dir, name) in [(root, "memory"), (cwd, "memory-cwd")] {
            for f in files(in: stage + "/" + name) {
                try put(stage + "/\(name)/" + f, claude + "/projects/" + ConversationFiles.encoded(dir) + "/memory/" + f, memory: true)
            }
        }
        guard m.full else { saveRecord(record); return report }

        func stagedFiles(_ dir: String) -> [String] { // hidden folders too: ".claude/…"
            (fm.enumerator(atPath: stage + "/" + dir)?.allObjects as? [String] ?? []).filter {
                (try? fm.attributesOfItem(atPath: stage + "/\(dir)/" + $0))?[.type] as? FileAttributeType == .typeRegular
            }
        }
        for f in stagedFiles("home") where f.hasPrefix(".claude/") || Self.scripts.contains((f as NSString).pathExtension.lowercased()) {
            let from = m.home + "/" + f
            try put(stage + "/home/" + f, f.hasPrefix(".claude/") ? home + "/" + f : here(from))
        }
        for f in stagedFiles("project") where Self.projectFiles.contains(f) { try put(stage + "/project/" + f, root + "/" + f) }
        if !fm.fileExists(atPath: claude + "/plugins/installed_plugins.json") {
            for f in stagedFiles("plugins") where !fm.fileExists(atPath: claude + "/plugins/" + f) {
                try put(stage + "/plugins/" + f, claude + "/plugins/" + f)
            }
        }

        guard let parts = Self.json(stage + "/config.json").map({ translated($0) as! [String: Any] }) else { saveRecord(record); return report }
        func merge(_ mine: Any?, _ theirs: Any, _ path: [String]) -> Any {
            if let t = theirs as? [String: Any], mine == nil || mine is [String: Any] {
                var out = mine as? [String: Any] ?? [:]
                for (k, v) in t { out[k] = merge(out[k], v, path + [k]) }
                return out
            }
            let key = Self.key(path), new = Self.hash(theirs)
            guard let mine else { report.added += 1; record[key] = new; return theirs }
            if Self.hash(mine) == new { record[key] = new; return mine }
            if record[key] == Self.hash(mine) { report.updated += 1; record[key] = new; return theirs }
            if let a = mine as? [Any], let b = theirs as? [Any], path.contains("permissions") || path.contains("hooks") {
                let have = Set(a.map { Self.hash($0) }), more = b.filter { !have.contains(Self.hash($0)) }
                if !more.isEmpty { report.updated += 1 }
                return a + more
            }
            report.kept.append(path.dropFirst().joined(separator: " → "))
            return mine
        }
        func edit(_ path: String, _ change: ([String: Any]) -> [String: Any]) throws {
            let exists = fm.fileExists(atPath: path)
            let old = Self.json(path)
            guard old != nil || !exists else { throw RepoSync.Failure(text: "\(path) isn't readable JSON.") }
            let new = change(old ?? [:])
            if let old, NSDictionary(dictionary: old).isEqual(to: new) { return }
            if exists { try setAside(path) }
            let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: new, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]).write(to: target, options: .atomic)
            chmod(target.path, 0o600)
        }
        try edit(claude + "/settings.json") { merge($0, parts["settings"] ?? [:], ["settings"]) as! [String: Any] }
        // Claude Code takes this lock when it writes the file itself.
        let lock = home + "/.claude.json.lock"
        var locked = false
        for _ in 0..<50 { if mkdir(lock, 0o700) == 0 { locked = true; break }; usleep(100_000) }
        guard locked else { throw RepoSync.Failure(text: "Claude is busy writing its settings there. Try again.") }
        defer { rmdir(lock) }
        try edit(home + "/.claude.json") { all in
            var all = merge(all, parts["user"] ?? [:], ["claude"]) as! [String: Any]
            var projects = all["projects"] as? [String: Any] ?? [:]
            for (dir, name) in [(root, "root"), (cwd, "cwd")] {
                guard let p = parts[name] as? [String: Any], !p.isEmpty else { continue }
                projects[dir] = merge(projects[dir], p, ["claude", "projects", dir])
            }
            if !projects.isEmpty { all["projects"] = projects }
            return all
        }
        saveRecord(record)

        let servers = ["user", "root", "cwd"].compactMap { (parts[$0] as? [String: Any])?["mcpServers"] as? [String: Any] }
        report.logins = Set(servers.flatMap { s in s.filter { ($0.value as? [String: Any])?["url"] != nil && ($0.value as? [String: Any])?["headers"] == nil }.keys }).sorted()
        var run = Set<String>()
        for s in servers.flatMap(\.values) { if let c = (s as? [String: Any])?["command"] as? String { run.insert((c as NSString).lastPathComponent) } }
        for s in Self.strings((parts["settings"] as? [String: Any])?["hooks"] ?? "") {
            run.formUnion(s.components(separatedBy: CharacterSet(charactersIn: " ;|&()\"'")).map { ($0 as NSString).lastPathComponent })
        }
        report.missing = Self.notInstalled(Self.programs.filter(run.contains))
        report.kept = Array(Set(report.kept)).sorted()
        return report
    }

    /// Which of these the login shell can't find.
    private static func notInstalled(_ names: [String]) -> [String] {
        guard !names.isEmpty else { return [] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
        p.arguments = ["-l", "-i", "-c", names.map { "command -v \($0) >/dev/null 2>&1 || echo tw-missing:\($0)" }.joined(separator: "; ")]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { if p.isRunning { p.terminate() } }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return names.filter { text.contains("tw-missing:\($0)\n") }
    }

    private static func tar(_ args: [String], input: FileHandle? = nil, output: FileHandle? = nil) -> Bool {
        ConversationFiles.tar(args, input: input, output: output)
    }
}
