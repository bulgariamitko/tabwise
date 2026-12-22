import Foundation

/// The project's files that git doesn't carry to the other computer: the ones it ignores (.env, local settings, data),
/// or the whole folder when it isn't a git project. Copied with rsync, so moving back and forth sends only what
/// changed. The newer version of a file wins and the one it replaces is kept in ~/.tabwise/replaced; nothing is deleted.
enum ProjectFiles {
    struct Scan: Codable, Equatable {
        var bytes: Int64
        var count: Int
        /// The whole folder, rather than what git ignores.
        var whole: Bool
        /// Tells which folders on two computers are the same project (only for whole folders).
        var project: String?
    }

    private static let junk: Set<String> = [".DS_Store", "__pycache__"]

    /// Folders that hold much more than a project: a session there moves without its files.
    static func tooBroad(_ dir: String, home: String = NSHomeDirectory()) -> Bool {
        let d = (dir as NSString).standardizingPath
        return home == d || home.hasPrefix(d == "/" ? "/" : d + "/")
            || ["Desktop", "Documents", "Downloads", "Library", "Library/CloudStorage", "Library/CloudStorage/Dropbox", "Tabwise"].contains { home + "/" + $0 == d }
    }

    /// What has to be copied from `root`, and its list of files (NUL between them) unless it's the whole folder.
    static func scan(_ root: String, whole: Bool, state: URL = Live.dir) -> (scan: Scan, list: Data) {
        let fm = FileManager.default
        func size(_ p: String) -> Int64 { ((try? fm.attributesOfItem(atPath: p))?[.size] as? NSNumber)?.int64Value ?? 0 }
        var s = Scan(bytes: 0, count: 0, whole: whole)
        if whole {
            var all = projects(state)
            let id = all[root] ?? UUID().uuidString
            if all[root] == nil { all[root] = id; save(all, state) }
            s.project = id
            let e = fm.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
            while let u = e?.nextObject() as? URL {
                if junk.contains(u.lastPathComponent) { e?.skipDescendants(); continue }
                guard let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true else { continue }
                s.bytes += Int64(v.fileSize ?? 0); s.count += 1
            }
            return (s, Data())
        }
        let out = RepoSync.run(["-c", "core.quotepath=off", "ls-files", "-o", "-i", "-z", "--exclude-standard"], in: root, errors: false)
        guard out.ok else { return (s, Data()) }
        let names = out.out.split(separator: "\0").map(String.init).filter { n in !n.split(separator: "/").contains { junk.contains(String($0)) } }
        for n in names { s.bytes += size(root + "/" + n) }
        s.count = names.count
        return (s, Data(names.joined(separator: "\0").utf8))
    }

    // MARK: Which folder is which project

    static func projects(_ state: URL = Live.dir) -> [String: String] {
        (try? Data(contentsOf: state.appendingPathComponent("projects.json"))).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }
    private static func save(_ p: [String: String], _ state: URL) {
        if let d = try? JSONEncoder().encode(p) { try? d.write(to: state.appendingPathComponent("projects.json"), options: .atomic) }
    }
    static func remember(_ dir: String, _ project: String, state: URL = Live.dir) {
        var all = projects(state)
        all[dir] = project
        save(all, state)
    }

    // MARK: Copying

    /// A folder on another computer, as rsync reaches it.
    struct Remote { var computer: Computer; var dir: String }

    /// Copies from here to `remote`, or from `remote` here. Returns what went wrong.
    static func copy(local: String, remote: Remote?, toRemote: Bool, localTwin: String? = nil, list: Data?, skipGit: Bool, kept: String) -> String? {
        let fm = FileManager.default
        let temp = Live.dir.appendingPathComponent("outgoing/" + UUID().uuidString)
        defer { try? fm.removeItem(at: temp) }
        do {
            try fm.createDirectory(at: temp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var args = ["-a", "--update", "--backup", "--backup-dir=" + kept]
            if let list {
                if list.isEmpty { return nil }
                try list.write(to: temp.appendingPathComponent("list"))
                args += ["--from0", "--files-from=" + temp.appendingPathComponent("list").path]
            } else {
                args += junk.sorted().map { "--exclude=" + $0 } + (skipGit ? ["--exclude=/.git"] : [])
            }
            let other: String
            if let remote {
                // rsync splits its -e value at spaces, so the ssh command goes in a script; "x" stands for the host.
                let ssh = temp.appendingPathComponent("ssh")
                try ("#!/bin/sh\nshift\nexec /usr/bin/ssh " + remote.computer.sshOptions(tty: false).map(ResumeCommand.shellQuote).joined(separator: " ")
                     + " -- " + ResumeCommand.shellQuote(remote.computer.host) + " \"$@\"\n").write(to: ssh, atomically: true, encoding: .utf8)
                chmod(ssh.path, 0o700)
                args += ["-e", ssh.path]
                other = "x:" + escaped(remote.dir) + "/"
            } else { other = (localTwin ?? local) + "/" }
            args += toRemote ? ["./", other] : [other, "./"]
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/rsync")
            p.arguments = args
            p.currentDirectoryURL = URL(fileURLWithPath: local)
            let err = Pipe()
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = err
            try p.run()
            let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            if p.terminationStatus == 0 || p.terminationStatus == 24 { return nil } // 24: a file went away meanwhile
            return text.isEmpty ? "rsync ended with \(p.terminationStatus)." : String(text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(600))
        } catch { return error.localizedDescription }
    }

    /// The other side's shell reads the path.
    private static func escaped(_ path: String) -> String {
        path.map { $0.isLetter || $0.isNumber || "/._-+,@%".contains($0) ? String($0) : "\\\($0)" }.joined()
    }

    static func keptFolder(home: String) -> String {
        home + "/.tabwise/replaced/files-" + ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    }
}
