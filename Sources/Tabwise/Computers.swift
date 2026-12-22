import AppKit
import SwiftUI

/// Another Mac of yours, reached over SSH (through Tailscale, the local network, anything SSH gets to).
struct Computer: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var host: String
    var user: String
    var port: Int?
    /// The private key that gets in; nil leaves the choice to ssh.
    var key: String?
    /// Whether your Claude setup is kept the same there (nil: not asked yet).
    var setup: Bool?
    /// Test copies only: another app and socket folder on the other computer.
    var app: String?
    var liveDir: String?

    static let noTabwise: Int32 = 69, oldTabwise: Int32 = 70

    func ssh(tty: Bool = false, _ command: String) -> [String] { sshOptions(tty: tty) + ["--", host, command] }

    func sshOptions(tty: Bool) -> [String] {
        var a = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=3",
                 "-o", "StrictHostKeyChecking=accept-new", "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "LogLevel=ERROR"]
        if let key { a += ["-o", "IdentitiesOnly=yes", "-i", key] }
        if let port { a += ["-p", String(port)] }
        a.append(tty ? "-tt" : "-T")
        return a + ["-l", user]
    }

    /// Runs the other computer's Tabwise with `--live <verb>`. An older Tabwise doesn't know `--live` and would open a
    /// second window instead, so its Info.plist is asked first.
    func live(_ verb: String, _ request: Live.Request? = nil) -> String {
        let payload = request.flatMap { try? Live.encoder.encode($0) }?.base64EncodedString() ?? ""
        let apps = (app.map { [ResumeCommand.shellQuote($0)] } ?? []) + ["/Applications/Tabwise.app", "\"$HOME/Applications/Tabwise.app\""]
        let env = liveDir.map { "TABWISE_LIVE_DIR=\(ResumeCommand.shellQuote($0)) " } ?? ""
        let script = "for a in \(apps.joined(separator: " ")); do [ -x \"$a/Contents/MacOS/Tabwise\" ] || continue; "
            + "[ \"$(/usr/libexec/PlistBuddy -c 'Print :TabwiseLive' \"$a/Contents/Info.plist\" 2>/dev/null)\" = 1 ] || exit \(Self.oldTabwise); "
            + "\(env)exec \"$a/Contents/MacOS/Tabwise\" --live \(verb) \(payload); done; exit \(Self.noTabwise)"
        return "/bin/sh -c " + ResumeCommand.shellQuote(script)
    }

    /// What an ssh that ended with `status` means, in words.
    func explain(_ status: Int32, _ err: String) -> String {
        let text = err.trimmingCharacters(in: .whitespacesAndNewlines)
        switch status {
        case Self.noTabwise: return "Tabwise isn't installed on \(name) (in Applications)."
        case Self.oldTabwise: return "Tabwise on \(name) is too old for this. Update it there."
        case 255 where text.contains("Permission denied"): return "\(name) didn't accept this Mac's SSH key for the user “\(user)”."
        case 255 where text.contains("HOST IDENTIFICATION HAS CHANGED"): return "\(name)'s SSH identity has changed since the last time. If you didn't reinstall it, find out why before connecting."
        case 255: return "\(name) can't be reached" + (text.isEmpty ? "." : ": " + String(text.suffix(200)))
        default: return text.isEmpty ? "\(name) answered with an error (\(status))." : String(text.suffix(600))
        }
    }

    struct Result { var status: Int32; var out: Data; var err: String; var ok: Bool { status == 0 } }

    /// Runs a command over ssh, off the main thread. `feed` writes to its input, `drain` reads its output.
    func run(_ command: String, feed: ((FileHandle) -> String?)? = nil, drain: ((FileHandle) -> String?)? = nil) async -> Result {
        let args = ssh(command)
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                p.arguments = args
                let (input, out, err) = (Pipe(), Pipe(), Pipe())
                p.standardInput = feed == nil ? FileHandle.nullDevice : input
                p.standardOutput = out
                p.standardError = err
                guard (try? p.run()) != nil else { done.resume(returning: Result(status: -1, out: Data(), err: "ssh couldn't be started.")); return }
                var problem: String?
                if let feed {
                    problem = feed(input.fileHandleForWriting)
                    try? input.fileHandleForWriting.close()
                }
                var data = Data()
                if let drain { problem = drain(out.fileHandleForReading) } else { data = out.fileHandleForReading.readDataToEndOfFile() }
                let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                p.waitUntilExit()
                let status = p.terminationStatus
                // ssh's own reason first: "didn't arrive whole" is only what a broken connection looks like from here.
                done.resume(returning: Result(status: status == 0 && problem != nil ? 1 : status, out: data,
                                              err: status == 0 || text.isEmpty ? problem ?? text : text))
            }
        }
    }

    func call(_ request: Live.Request) async -> Live.Response {
        let r = await run(live("call", request))
        guard r.ok else { return Live.Response(error: explain(r.status, r.err)) }
        return (try? Live.decoder.decode(Live.Response.self, from: r.out)) ?? Live.Response(error: "\(name) sent an answer Tabwise doesn't understand.")
    }
}

/// Where a tab's session really runs, when that's another computer.
struct RemoteRef: Codable, Equatable {
    var computer: UUID
    var tab: UUID
    /// The folder it had on this Mac before it was sent, to bring it back to.
    var home: String?
}

/// Your other computers and what's open on them, kept current over one SSH connection each.
@MainActor
final class ComputerStore: ObservableObject {
    enum Link: Equatable {
        case connecting
        case connected(Live.Snapshot)
        case failed(String)
    }

    static weak var current: ComputerStore?
    /// This running Tabwise, to the other computers.
    nonisolated static let viewer = UUID()

    @Published private(set) var computers: [Computer] = []
    @Published private(set) var links: [UUID: Link] = [:]
    private var watches: [UUID: Watch] = [:]
    private var stopped = false
    /// The tab here that shows a session there (set by DeckStore).
    var viewed: ((RemoteRef) -> SessionTab?)?
    private static var url: URL { DeckStore.stateURL.deletingLastPathComponent().appendingPathComponent("computers.json") }

    private final class Watch {
        var process: Process?
        var input: Pipe?
        var buffer = Data()
        var failures = 0
        /// The session there that's hearing this Mac's microphone.
        var listening: UUID?
        func stop() { process?.terminationHandler = nil; process?.terminate(); process = nil; input = nil }
    }

    func launch() {
        Self.current = self
        if let data = try? Data(contentsOf: Self.url), let saved = try? Live.decoder.decode([Computer].self, from: data) { computers = saved }
        computers.forEach { connect($0.id) }
    }

    func shutdown() { stopped = true; watches.values.forEach { $0.stop() } }

    func computer(_ id: UUID) -> Computer? { computers.first { $0.id == id } }

    func snapshot(_ id: UUID) -> Live.Snapshot? {
        if case .connected(let s) = links[id], s.running { return s }
        return nil
    }

    func session(_ ref: RemoteRef) -> Live.Session? { snapshot(ref.computer)?.sessions.first { $0.id == ref.tab } }

    func add(_ c: Computer) {
        computers.removeAll { $0.id == c.id }
        computers.append(c)
        save()
        connect(c.id)
    }

    func setSetup(_ id: UUID, _ on: Bool) {
        guard let i = computers.firstIndex(where: { $0.id == id }) else { return }
        computers[i].setup = on
        save()
    }

    func remove(_ id: UUID) {
        watches[id]?.stop()
        watches[id] = nil
        links[id] = nil
        computers.removeAll { $0.id == id }
        save()
    }

    private func save() {
        if let data = try? Live.encoder.encode(computers) { try? data.write(to: Self.url, options: .atomic) }
    }

    /// Reconnect now instead of waiting (Mac woke up, or you asked).
    func reconnect(_ id: UUID) { watches[id]?.failures = 0; connect(id) }

    private func connect(_ id: UUID) {
        guard !stopped, let c = computer(id) else { return }
        watches[id]?.stop()
        let watch = Watch()
        watch.failures = watches[id]?.failures ?? 0
        watches[id] = watch
        if links[id] == nil { links[id] = .connecting }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = c.ssh(c.live("watch", Live.Request(op: "watch", viewer: Self.viewer)))
        let (input, out, err) = (Pipe(), Pipe(), Pipe())
        p.standardInput = input // closes with us, which is how the other side knows we're gone
        p.standardOutput = out
        p.standardError = err
        out.fileHandleForReading.readabilityHandler = { [weak self, weak watch] h in
            let data = h.availableData
            guard !data.isEmpty else { h.readabilityHandler = nil; return }
            DispatchQueue.main.async { MainActor.assumeIsolated { if let watch { self?.received(data, id, watch) } } }
        }
        p.terminationHandler = { [weak self, weak watch] p in
            let text = String(decoding: err.fileHandleForReading.availableData, as: UTF8.self)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let watch, self.watches[id] === watch else { return }
                    watch.process = nil
                    watch.listening = nil
                    Dictation.shared.listen(nil, computer: id, output: nil)
                    watch.failures += 1
                    self.links[id] = .failed(c.explain(p.terminationStatus, text))
                    let wait = min(60, 3 * pow(1.7, Double(watch.failures - 1)))
                    DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self, weak watch] in
                        MainActor.assumeIsolated {
                            if let self, let watch, self.watches[id] === watch, watch.process == nil { self.connect(id) }
                        }
                    }
                }
            }
        }
        watch.process = p
        watch.input = input
        do { try p.run() } catch { watch.process = nil; links[id] = .failed("ssh couldn't be started.") }
    }

    private func received(_ data: Data, _ id: UUID, _ watch: Watch) {
        guard watches[id] === watch else { return }
        watch.buffer += data
        while let end = watch.buffer.firstIndex(of: 10) {
            let line = Data(watch.buffer[..<end])
            watch.buffer = Data(watch.buffer[(end + 1)...])
            guard var s = try? Live.decoder.decode(Live.Snapshot.self, from: line) else { continue }
            watch.failures = 0
            if s.listen != watch.listening {
                watch.listening = s.listen
                let tab = s.listen.flatMap { there in viewed?(RemoteRef(computer: id, tab: there)) }
                Dictation.shared.listen(tab, computer: id, output: watch.input?.fileHandleForWriting)
            }
            s.listen = nil
            if links[id] != .connected(s) { links[id] = .connected(s) }
        }
    }

    // MARK: Finding and adding a computer

    /// Macs in your Tailscale network, if you use it.
    nonisolated static func tailscale() -> [(name: String, host: String, online: Bool)] {
        let cli = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let cli else { return [] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = ["status", "--json"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8) { if p.isRunning { p.terminate() } }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        return peers(data)
    }

    nonisolated static func peers(_ json: Data) -> [(name: String, host: String, online: Bool)] {
        struct Status: Decodable {
            struct Peer: Decodable { var HostName: String?; var DNSName: String?; var OS: String?; var TailscaleIPs: [String]?; var Online: Bool? }
            var Peer: [String: Peer]?
        }
        return ((try? JSONDecoder().decode(Status.self, from: json))?.Peer ?? [:]).values.compactMap { p in
            guard p.OS == "macOS", let ip = p.TailscaleIPs?.first(where: { $0.contains(".") }) ?? p.TailscaleIPs?.first else { return nil }
            return (p.HostName ?? p.DNSName ?? ip, ip, p.Online ?? false)
        }
        .sorted { ($0.online ? 0 : 1, $0.name) < ($1.online ? 0 : 1, $1.name) }
    }

    /// Private keys in ~/.ssh that have their public half beside them, newest kind first.
    nonisolated static func keys() -> [String] {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasSuffix(".pub") }.map { String($0.dropLast(4)) }.filter { names.contains($0) }
            .sorted { ($0 == "id_ed25519" ? 0 : 1, $0) < ($1 == "id_ed25519" ? 0 : 1, $1) }.map { dir.appendingPathComponent($0).path }
    }

    /// Finds a key the computer accepts: one at a time, because offering them all at once can get you turned away.
    nonisolated static func probe(_ c: Computer) async -> (computer: Computer, error: String?, denied: Bool) {
        var last = ""
        for key in keys().map(Optional.some) + [nil] {
            var c = c
            c.key = key
            let r = await c.run("true")
            if r.ok { return (c, nil, false) }
            last = c.explain(r.status, r.err)
            guard r.err.contains("Permission denied") || r.err.contains("Too many authentication") else { return (c, last, false) }
        }
        return (c, last, true)
    }

    /// What to run on the other Mac so it lets this one in: adds this Mac's public key to your account there.
    nonisolated static func authorizeCommand() -> String? {
        guard let key = keys().first, let text = try? String(contentsOfFile: key + ".pub", encoding: .utf8) else { return nil }
        let words = text.split(separator: " ").prefix(2).map(String.init)
        guard words.count == 2, words.allSatisfy({ $0.allSatisfy { $0.isLetter || $0.isNumber || "+/=-@.".contains($0) } }) else { return nil }
        return "mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo '\(words[0]) \(words[1])' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys && whoami"
    }
}

// MARK: Moving sessions

extension DeckStore {
    private static func offMain<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { done in DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: work()) } }
    }

    private func ask(_ title: String, _ text: String, _ buttons: [String], field: String? = nil) -> (button: Int, text: String) {
        if ProcessInfo.processInfo.environment["TABWISE_TEST_MOVE"] != nil { // test hook: take the first button, and say so
            FileHandle.standardError.write(Data("ASK \(title) | \(text) | \(buttons)\n".utf8))
            return (0, field ?? "")
        }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        buttons.forEach { alert.addButton(withTitle: $0) }
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        if let field { input.stringValue = field; alert.accessoryView = input; alert.window.initialFirstResponder = input }
        let n = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return (n, input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private enum Files { case cancel, go(RepoSync.Source?) }

    /// Before a session leaves a computer: its project's changes have to be on the git server to get to the other
    /// one, so anything not committed or not pushed is asked about, every time. A folder that isn't under git (or has
    /// no git server) is copied as a whole instead.
    private func settle(_ git: RepoSync.State, cwd: String, home: String, name: String, verb: String, push: (String?) async -> String?) async -> Files {
        guard let source = git.source else {
            guard ProjectFiles.tooBroad(cwd, home: home) else { return .go(nil) }
            return ask("\(verb) only the conversation?", "This session runs in \(cwd), which holds much more than one project, so its files stay where they are.",
                       ["\(verb) Only the Conversation", "Cancel"]).button == 0 ? .go(nil) : .cancel
        }
        let branch = source.branch
        if !git.changed.isEmpty {
            let shown = git.changed.prefix(12).map { $0.hasPrefix("??") ? "new  " + $0.dropFirst(3) : "changed  " + $0.dropFirst(3) }
            let more = git.changed.count > 12 ? "\n… and \(git.changed.count - 12) more" : ""
            let answer = ask("Commit and push before moving “\(name)”?",
                             "\(git.changed.count) uncommitted change\(git.changed.count == 1 ? "" : "s") in the project. Only what's pushed gets to the other computer. Committing takes everything below, to the branch \(branch):\n\n"
                                + shown.joined(separator: "\n") + more + "\n\nCommit message:",
                             ["Commit, Push and \(verb)", "\(verb) Without Them", "Cancel"], field: "Work in progress: \(name)")
            switch answer.button {
            case 0:
                if let error = await push(answer.text.isEmpty ? "Work in progress" : answer.text) { _ = ask("Not moved", error, ["OK"]); return .cancel }
            case 1: break
            default: return .cancel
            }
        } else if git.ahead != 0 {
            let what = git.ahead.map { "\($0) commit\($0 == 1 ? " isn't" : "s aren't") pushed yet" } ?? "The branch \(branch) isn't on the git server yet"
            switch ask("Push before moving “\(name)”?", what + ". Only what's pushed gets to the other computer.",
                       ["Push and \(verb)", "\(verb) Without Pushing", "Cancel"]).button {
            case 0: if let error = await push(nil) { _ = ask("Not moved", error, ["OK"]); return .cancel }
            case 1: break
            default: return .cancel
            }
        }
        return .go(source)
    }

    /// Asks before copying a lot.
    private func agrees(_ s: ProjectFiles.Scan, name: String, verb: String) -> Bool {
        guard s.bytes > 2_000_000_000 else { return true }
        return ask("\(verb) “\(name)” with all its files?", "The project's files \(s.whole ? "" : "that git leaves out ")are \(ByteCountFormatter.string(fromByteCount: s.bytes, countStyle: .file)) (\(s.count) files). Only what changed is copied the next time.",
                   ["Copy Them and \(verb)", "Cancel"]).button == 0
    }

    private static func copying(_ s: ProjectFiles.Scan) -> String {
        "Copying \(s.count) project files (\(ByteCountFormatter.string(fromByteCount: s.bytes, countStyle: .file)))…"
    }

    /// The project's root for a session in `cwd`.
    private static func root(_ cwd: String, _ source: RepoSync.Source?) -> String {
        guard let sub = source?.sub, !sub.isEmpty, cwd.hasSuffix("/" + sub) else { return cwd }
        return String(cwd.dropLast(sub.count + 1))
    }

    /// "/Users/me" of a path in someone's home folder.
    private static func homeOf(_ path: String) -> String {
        "/" + path.split(separator: "/").prefix(2).joined(separator: "/")
    }

    /// "/Users/me/x" as "~/x", so the same place is tried on the other computer.
    private static func homeRelative(_ path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        return parts.count > 2 && parts[0] == "Users" ? "~/" + parts.dropFirst(2).joined(separator: "/") : nil
    }

    /// Flags that only make sense on the computer they were written for stay behind.
    static func portable(_ args: [String]) -> [String] {
        SessionTab.dropping(["--add-dir", "--plugin-dir", "--settings", "--mcp-config"], from: args)
    }

    /// The first time a session moves to or from a computer: whether your Claude setup goes along. Nil: cancelled.
    private func wantsSetup(_ c: Computer, verb: String) -> Bool? {
        if let known = computers.computer(c.id)?.setup { return known }
        let answer = ask("Keep your Claude setup the same on \(c.name)?",
                         "Then a session that moves works as it does where it came from: CLAUDE.md, settings, permissions, hooks, skills, commands, agents, plugins and MCP servers go along, with the scripts they run.\n\nThis includes the passwords and API keys written in your settings and in the project's MCP servers. They're copied over SSH, straight to \(c.name).\n\nNothing you changed there yourself is overwritten. The project's memory always goes along. You can change this in Manage Computers.",
                         ["Copy Setup and \(verb)", "Only the Memory", "Cancel"]).button
        guard answer < 2 else { return nil }
        computers.setSetup(c.id, answer == 0)
        return answer == 0
    }

    /// What a moved setup still needs, said once for each computer until it changes.
    private func tell(_ r: ClaudeSetup.Report, at place: String, _ c: Computer) {
        var lines: [String] = []
        if !r.missing.isEmpty { lines.append("Not installed \(place), but your hooks or MCP servers use: " + r.missing.joined(separator: ", ") + ".") }
        if !r.logins.isEmpty { lines.append("MCP servers that may ask you to log in \(place) (type /mcp): " + r.logins.joined(separator: ", ") + ".") }
        if !r.kept.isEmpty { lines.append("Different \(place) and left as they are: " + r.kept.prefix(12).joined(separator: ", ") + (r.kept.count > 12 ? " and \(r.kept.count - 12) more." : ".")) }
        let text = lines.joined(separator: "\n\n"), key = "setupTold-\(c.id.uuidString)-\(place)"
        guard !text.isEmpty, UserDefaults.standard.string(forKey: key) != text else { return }
        UserDefaults.standard.set(text, forKey: key)
        _ = ask("The session moved. A few things differ", text, ["OK"])
    }

    /// Right-click → Send to Computer: the conversation and (through git) the project move there, the session goes on
    /// there, and this tab turns into a live view of it.
    func send(_ tab: SessionTab, to c: Computer) async {
        guard tab.remote == nil, tab.moving == nil, tab.agent == .claude, let session = tab.sessionId else { NSSound.beep(); return }
        let (cwd, name) = (tab.cwd, tab.displayName)
        guard await Self.offMain({ !ConversationFiles.find(session).isEmpty }) else {
            _ = ask("Nothing to send yet", "This session has no saved conversation. Send it a message first.", ["OK"]); return
        }
        if tab.status == .working || tab.status == .waiting {
            guard ask("Send “\(name)” now?", tab.status == .working ? "Claude is still working; its current reply will be interrupted."
                      : "Claude is asking you something; the question will be dropped.", ["Interrupt and Send", "Cancel"]).button == 0 else { return }
        }
        let left = tab.queued.count + tab.scheduled.count
        if left > 0 {
            guard ask("Send “\(name)” without its waiting messages?", "\(left) queued or scheduled message\(left == 1 ? "" : "s") won't go along and will be lost.",
                      ["Send Without Them", "Cancel"]).button == 0 else { return }
        }
        guard let full = wantsSetup(c, verb: "Send") else { return }
        tab.moving = "Checking the project…"
        defer { tab.moving = nil }
        func fail(_ text: String) { _ = ask("“\(name)” wasn't sent to \(c.name)", text, ["OK"]) }
        let git = await Self.offMain { RepoSync.inspect(cwd) }
        let files = await settle(git, cwd: cwd, home: NSHomeDirectory(), name: name, verb: "Send") { message in
            tab.moving = message == nil ? "Pushing…" : "Committing and pushing…"
            return await Self.offMain { RepoSync.push(cwd, commit: message) }
        }
        guard case .go(let source) = files else { return }
        let root = Self.root(cwd, source), broad = source == nil && ProjectFiles.tooBroad(cwd)
        tab.moving = "Looking at the project's files…"
        let extra = broad ? nil : await Self.offMain { ProjectFiles.scan(root, whole: source == nil) }
        if let extra, !agrees(extra.scan, name: name, verb: "Send") { return }
        tab.moving = "Preparing the project on \(c.name)…"
        let ready = await c.call(Live.Request(op: "prepare", cwd: Self.homeRelative(cwd), name: tab.folderName, repo: source, project: extra?.scan.project))
        guard let there = ready.cwd else { fail(ready.error ?? "No folder there."); return }
        guard ready.home != nil || (extra?.scan.count ?? 0) == 0 else {
            fail("Tabwise on \(c.name) is an older version that can't take the project's files. Update it there, or quit and reopen it if it was just updated."); return
        }
        if let note = ready.note {
            guard ask("Continue with the project as it is on \(c.name)?", note, ["Continue", "Cancel"]).button == 0 else { return }
        }
        // It may have been closed or restarted while you were answering.
        guard tabs.contains(where: { $0 === tab }), tab.sessionId == session else { return }
        let wasRunning = !tab.archived && tab.status != .notStarted
        let pids = [tab.shellPid, tab.claudePid ?? 0]
        let size = await Self.offMain {
            ConversationFiles.find(session).first.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.size] as? Int64 } ?? 0
        }
        let big = size > 50_000_000 ? " (\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)), this can take a few minutes)" : ""
        tab.moving = "Moving the conversation\(big)…"
        if wasRunning { sleep(tab) }
        let draft = tab.pendingDraft ?? tab.draft
        func back(_ text: String) { if wasRunning { wake(tab) }; fail(text) }
        guard await SessionTab.gone(pids) else { back("The session here didn't stop."); return }
        if let extra, extra.scan.count > 0, let home = ready.home {
            let moving = tab.moving
            tab.moving = Self.copying(extra.scan)
            let to = ProjectFiles.Remote(computer: c, dir: Self.root(there, source))
            // A git history that was already there isn't mixed with this one, unless it came from here.
            let skipGit = ready.known != true && ready.hasGit == true
            let error = await Self.offMain {
                ProjectFiles.copy(local: root, remote: to, toRemote: true, list: extra.scan.whole ? nil : extra.list,
                                  skipGit: skipGit, kept: ProjectFiles.keptFolder(home: home))
            }
            if let error, ask("Continue without some of the files?", "Not everything could be copied to \(c.name):\n" + error, ["Continue", "Cancel"]).button != 0 {
                if wasRunning { wake(tab) }
                return
            }
            tab.moving = moving
        }
        let moved = await c.run(c.live("import", Live.Request(op: "import", session: session, cwd: there)),
                                feed: { ConversationFiles.pack(session, to: $0) })
        guard moved.ok else { back(c.explain(moved.status, moved.err)); return }
        tab.moving = full ? "Moving the memory and Claude setup…" : "Moving the memory…"
        let setup = await c.run(c.live("setup-in", Live.Request(op: "setup-in", cwd: there)),
                                feed: { ClaudeSetup().pack(cwd: cwd, full: full, to: $0) })
        guard setup.ok else { back(c.explain(setup.status, setup.err)); return }
        let opened = await c.call(Live.Request(op: "open", session: session, agent: Agent.claude.rawValue, cwd: there,
                                               name: tab.customName ?? name, args: Self.portable(tab.extraArgs), message: draft))
        guard let id = opened.tab else { back(opened.error ?? "It couldn't be opened there."); return }
        let view = SessionTab(agent: .claude, sessionId: nil, cwd: there, customName: tab.customName ?? name, group: tab.group ?? tab.folderName)
        view.remote = RemoteRef(computer: c.id, tab: id, home: cwd)
        view.color = tab.color
        view.pinned = tab.pinned
        replace(tab, with: view)
        if let report = try? Live.decoder.decode(ClaudeSetup.Report.self, from: setup.out) { tell(report, at: "on \(c.name)", c) }
    }

    /// Opens a live view of a session that runs on another computer.
    func view(_ s: Live.Session, on c: Computer) {
        sidebarMode = .open
        if let open = tabs.first(where: { $0.remote?.computer == c.id && $0.remote?.tab == s.id }) { selectedID = open.id; return }
        let tab = SessionTab(agent: s.agent.flatMap(Agent.init(rawValue:)) ?? .claude, sessionId: nil, cwd: s.cwd, customName: nil, group: nil)
        tab.remote = RemoteRef(computer: c.id, tab: s.id)
        tab.registryName = s.name
        insert(tab)
    }

    /// Brings a session from another computer to this one: it stops there and goes on here.
    func bring(_ s: Live.Session, from c: Computer) async {
        guard bringing[s.id] == nil else { return }
        guard s.agent == Agent.claude.rawValue, let session = s.sessionId else {
            _ = ask("This session can't be moved", "Only Claude sessions with a saved conversation can move between computers. You can still use it live from here.", ["OK"]); return
        }
        if s.status == "working" || s.status == "waiting" {
            guard ask("Bring “\(s.name)” here now?", s.status == "working" ? "Claude is still working on \(c.name); its current reply will be interrupted."
                      : "Claude is asking you something; the question will be dropped.", ["Interrupt and Bring Here", "Cancel"]).button == 0 else { return }
        }
        guard let full = wantsSetup(c, verb: "Bring") else { return }
        let viewer = tabs.first { $0.remote?.computer == c.id && $0.remote?.tab == s.id }
        func step(_ text: String?) { bringing[s.id] = text; viewer?.moving = text }
        func fail(_ text: String) { _ = ask("“\(s.name)” wasn't brought here", text, ["OK"]) }
        step("Checking the project…")
        defer { step(nil) }
        let state = await c.call(Live.Request(op: "git", cwd: s.cwd))
        guard let git = state.git else { fail(state.error ?? "No answer about the project."); return }
        let files = await settle(git, cwd: s.cwd, home: Self.homeOf(s.cwd), name: s.name, verb: "Bring") { message in
            step(message == nil ? "Pushing…" : "Committing and pushing…")
            return await c.call(Live.Request(op: "push", cwd: s.cwd, message: message, commit: message != nil)).error
        }
        guard case .go(let source) = files else { return }
        let root = Self.root(s.cwd, source), broad = source == nil && ProjectFiles.tooBroad(s.cwd, home: Self.homeOf(s.cwd))
        var extra: (scan: ProjectFiles.Scan, list: Data)?
        if !broad {
            step("Looking at the project's files…")
            let r = await c.run(c.live("files", Live.Request(op: "files", cwd: root, full: source == nil)))
            guard r.ok, let end = r.out.firstIndex(of: 10), let scan = try? Live.decoder.decode(ProjectFiles.Scan.self, from: r.out[..<end]) else {
                fail(r.ok ? "\(c.name) didn't say which files the project has. Update Tabwise there." : c.explain(r.status, r.err)); return
            }
            guard agrees(scan, name: s.name, verb: "Bring") else { return }
            extra = (scan, Data(r.out[(end + 1)...]))
        }
        step("Preparing the project…")
        let hint = viewer?.remote?.home ?? Self.homeRelative(s.cwd)
        let folder = (s.cwd as NSString).lastPathComponent
        let here: String, known: Bool
        let project = extra?.scan.project
        switch await Self.offMain({ RepoSync.prepare(source, hint: hint, name: folder, project: project) }) {
        case .failure(let e): fail(e.text); return
        case .success(let p):
            if let note = p.note {
                guard ask("Continue with the project as it is here?", note, ["Continue", "Cancel"]).button == 0 else { return }
            }
            here = p.cwd
            known = p.known
        }
        step("Moving the conversation…")
        let stopped = await c.call(Live.Request(op: "stop", tab: s.id))
        func back(_ text: String) async {
            // Nothing arrived, so it goes on where it was.
            _ = await c.call(Live.Request(op: "open", session: session, agent: s.agent, cwd: s.cwd, name: s.name, args: s.args, message: stopped.draft))
            fail(text)
        }
        if let error = stopped.error { await back(error); return }
        if let extra, extra.scan.count > 0 {
            step(Self.copying(extra.scan))
            let from = ProjectFiles.Remote(computer: c, dir: root), to = Self.root(here, source)
            let skipGit = !known && FileManager.default.fileExists(atPath: to + "/.git")
            let error = await Self.offMain {
                ProjectFiles.copy(local: to, remote: from, toRemote: false, list: extra.scan.whole ? nil : extra.list,
                                  skipGit: skipGit, kept: ProjectFiles.keptFolder(home: NSHomeDirectory()))
            }
            if let error, ask("Continue without some of the files?", "Not everything could be copied here:\n" + error, ["Continue", "Cancel"]).button != 0 {
                await back("Cancelled. It goes on on \(c.name)."); return
            }
            step("Moving the conversation…")
        }
        let moved = await c.run(c.live("export", Live.Request(op: "export", session: session)),
                                drain: { ConversationFiles.unpack($0, session: session, cwd: here) })
        guard moved.ok else { await back(c.explain(moved.status, moved.err)); return }
        step(full ? "Moving the memory and Claude setup…" : "Moving the memory…")
        var report: ClaudeSetup.Report?
        let setup = await c.run(c.live("setup-out", Live.Request(op: "setup-out", cwd: s.cwd, full: full)), drain: {
            switch ClaudeSetup().unpack($0, cwd: here) {
            case .success(let r): report = r; return nil
            case .failure(let e): return e.text
            }
        })
        guard setup.ok else { await back(c.explain(setup.status, setup.err)); return }
        let tab = openMoved(.claude, session: session, cwd: here, name: viewer?.customName ?? s.name, args: s.args ?? [], draft: stopped.draft)
        if let viewer {
            tab.color = viewer.color
            tab.pinned = viewer.pinned
            discard(viewer)
        }
        sidebarMode = .open
        selectedID = tab.id
        if let report { tell(report, at: "on this Mac", c) }
    }

    /// Opens a conversation that has just arrived from another computer.
    @discardableResult
    func openMoved(_ agent: Agent, session: String, cwd: String, name: String?, args: [String], draft: String? = nil) -> SessionTab {
        if let tab = tabs.first(where: { $0.sessionId == session && $0.remote == nil }) {
            guard tab.archived || tab.status == .notStarted else { return tab }
            tab.cwd = cwd
            tab.archived = false
            tab.pendingDraft = draft
            tab.lastActive = Date()
            tab.restart()
            objectWillChange.send()
            scheduleSave()
            return tab
        }
        let tab = SessionTab(agent: agent, sessionId: session, cwd: cwd, customName: name)
        tab.extraArgs = args
        tab.pendingDraft = draft
        insert(tab, select: false)
        return tab
    }

    /// Puts a session on another computer to sleep there (or wakes it); true when it did.
    @discardableResult
    func rest(_ session: UUID, on c: Computer, wake: Bool = false) async -> Bool {
        let answer = await c.call(Live.Request(op: wake ? "wake" : "sleep", tab: session))
        guard let error = answer.error else { return true }
        let alert = NSAlert()
        alert.messageText = wake ? "The session couldn't be woken" : "The session couldn't be put to sleep"
        alert.informativeText = error
        alert.runModal()
        return false
    }

    /// Each second: a view's status is the one its own computer reports; a dropped connection is picked up again.
    func pollRemote(_ tab: SessionTab, _ ref: RemoteRef) {
        guard let c = computers.computer(ref.computer) else { tab.remoteNote = "This computer was removed"; tab.status = .exited; return }
        if tab.remoteName != c.name { tab.remoteName = c.name }
        guard tab.status != .notStarted, !tab.archived else { return }
        func note(_ text: String?) { if tab.remoteNote != text { tab.remoteNote = text } }
        guard let snapshot = computers.snapshot(ref.computer) else {
            switch computers.links[ref.computer] {
            case .failed(let why): note(why + " Reconnecting…")
            case .connected: note("Tabwise is closed on \(c.name)")
            default: note("Connecting…")
            }
            if tab.status != .starting { tab.status = .starting }
            return
        }
        guard let s = snapshot.sessions.first(where: { $0.id == ref.tab }) else {
            // Just opened there: it's in the next report.
            guard Date().timeIntervalSince(tab.startedAt) > 8 else { return }
            note("Closed on \(c.name)")
            if tab.status != .exited { tab.status = .exited }
            return
        }
        note(nil)
        // Put to sleep there (or by its own settings): the view sleeps too, instead of waking it by reconnecting.
        if s.status == "asleep", Date().timeIntervalSince(tab.startedAt) > 8 { tab.sleep(); objectWillChange.send(); return }
        if tab.registryName != s.name { tab.registryName = s.name }
        if tab.cwd != s.cwd { tab.cwd = s.cwd }
        if tab.transcript.preview != s.preview { tab.transcript.preview = s.preview }
        if s.lastActive > tab.lastActive { tab.lastActive = s.lastActive }
        if tab.shellPid == 0 {
            if Date().timeIntervalSince(tab.startedAt) > 4 { tab.start() } else { tab.status = .starting }
            return
        }
        let status = TabStatus(wire: s.status)
        let shown = status == .notStarted ? .starting : status // opening the view wakes it
        if tab.status != shown { tab.status = shown }
    }
}

// MARK: Views

/// A computer's sessions in the sidebar, live: the ones you've opened here as ordinary tabs, then the rest.
struct ComputerSection<Row: View>: View {
    @ObservedObject var store: DeckStore
    @ObservedObject var computers: ComputerStore
    let computer: Computer
    let row: (SessionTab) -> Row
    @AppStorage private var expanded: Bool

    init(store: DeckStore, computer: Computer, @ViewBuilder row: @escaping (SessionTab) -> Row) {
        self.store = store
        self.row = row
        computers = store.computers
        self.computer = computer
        _expanded = AppStorage(wrappedValue: true, "computerExpanded-\(computer.id.uuidString)")
    }

    var body: some View {
        let link = computers.links[computer.id]
        let open = Set(store.tabs.filter { $0.remote?.computer == computer.id }.compactMap { $0.remote?.tab })
        let sessions = (computers.snapshot(computer.id)?.sessions ?? []).filter { !open.contains($0.id) }
            .filter { store.search.isEmpty || ($0.name + " " + $0.cwd).localizedCaseInsensitiveContains(store.search) }
            .sorted { ($0.status == "asleep" ? 1 : 0, $1.lastActive) < ($1.status == "asleep" ? 1 : 0, $0.lastActive) }
        let views = store.views(of: computer.id).filter {
            store.search.isEmpty || ($0.displayName + " " + $0.cwd).localizedCaseInsensitiveContains(store.search)
        }
        Section(isExpanded: $expanded) {
            ForEach(views) { row($0) }
            switch link {
            case .connected(let s) where !s.running: line("Tabwise is closed there. Sending a session opens it.")
            case .connected: if sessions.isEmpty, open.isEmpty { line("No open sessions") }
            case .failed(let why): line(why)
            default: line("Connecting…")
            }
            ForEach(sessions) { s in
                RemoteRow(session: s, note: store.bringing[s.id])
                    .contentShape(Rectangle())
                    .onTapGesture { store.view(s, on: computer) }
                    .contextMenu {
                        Button("Open Here, Live") { store.view(s, on: computer) }
                        Button(s.status == "asleep" ? "Wake Up" : "Put to Sleep (free memory)") {
                            AppActions.toggleSleep(s, on: computer, store: store)
                        }
                        if s.agent == Agent.claude.rawValue, s.sessionId != nil {
                            Button("Bring to This Mac") { Task { await store.bring(s, from: computer) } }
                        }
                    }
                    .selectionDisabled()
            }
        } header: {
            SectionHeader(title: "\(computer.name) (\(sessions.count + open.count))", icon: "desktopcomputer", expanded: $expanded)
                .contextMenu {
                    Button("Reconnect") { computers.reconnect(computer.id) }
                    Button("Manage Computers…") { TabWindows.computers(store) }
                }
        }
    }

    private func line(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).selectionDisabled().help(text)
    }
}

struct RemoteRow: View {
    let session: Live.Session
    let note: String?

    var body: some View {
        let status = TabStatus(wire: session.status)
        HStack(alignment: .top, spacing: 8) {
            StatusIndicator(status: status, attention: false).frame(width: 14, height: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.name).lineLimit(1)
                HStack(spacing: 4) {
                    if let agent = session.agent.flatMap(Agent.init(rawValue:)), agent != .claude { AgentBadge(agent: agent) }
                    Text((session.cwd as NSString).lastPathComponent)
                    Spacer(minLength: 4)
                    Text(TabRow.relative(session.lastActive))
                }
                .font(.caption).foregroundStyle(.secondary)
                if let note { Text(note).font(.caption).foregroundStyle(.orange) }
                else if let preview = session.preview { Text(preview).font(.caption).foregroundStyle(.tertiary).lineLimit(1) }
            }
        }
        .padding(.vertical, 2)
        .opacity(status == .notStarted ? 0.6 : 1)
        .help("\(session.name)\n\(status.label) · \(session.cwd)\nClick to open it here, live. Right-click to bring it to this Mac.")
    }
}

/// Settings → Computers, and the menu's Add Computer…: your computers, and connecting a new one.
struct ComputersView: View {
    let store: DeckStore
    @ObservedObject var computers: ComputerStore
    @State private var found: [(name: String, host: String, online: Bool)] = []
    @State private var name = ""
    @State private var host = ""
    @State private var user = ""
    @State private var busy = false
    @State private var message: String?
    @State private var command: String?

    init(store: DeckStore) { self.store = store; computers = store.computers }

    var body: some View {
        Form {
            Section("Your computers") {
                if computers.computers.isEmpty { Text("None yet.").foregroundStyle(.secondary) }
                ForEach(computers.computers) { c in
                    HStack(alignment: .top) {
                        Image(systemName: "desktopcomputer")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.name)
                            Text("\(c.user)@\(c.host)").font(.caption).foregroundStyle(.secondary)
                            Text(state(c)).font(.caption).foregroundStyle(.secondary)
                            Toggle("Keep my Claude setup the same there", isOn: Binding(get: { c.setup ?? false }, set: { computers.setSetup(c.id, $0) }))
                                .font(.caption)
                                .help("When a session moves: CLAUDE.md, settings, hooks, skills, commands, agents, plugins and MCP servers, with the passwords and keys in them. The project's memory always goes along.")
                        }
                        Spacer()
                        Button("Reconnect") { computers.reconnect(c.id) }
                        Button("Remove") { computers.remove(c.id) }
                    }
                }
            }
            Section("Add a computer") {
                if !found.isEmpty {
                    Menu("Choose from Tailscale") {
                        ForEach(found, id: \.host) { f in
                            Button(f.name + (f.online ? "" : " (offline)")) { name = f.name; host = f.host }
                        }
                    }
                }
                TextField("Address", text: $host, prompt: Text("100.x.y.z or my-mac.local"))
                TextField("User name there", text: $user, prompt: Text("what whoami prints on that Mac"))
                TextField("Name", text: $name, prompt: Text("how to show it here"))
                HStack {
                    Button("Connect", action: add).disabled(busy || host.isEmpty || user.isEmpty)
                    if busy { ProgressView().controlSize(.small) }
                }
                if let message { Text(message).fixedSize(horizontal: false, vertical: true) }
                if let command {
                    Text("To let this Mac in, run this in Terminal on the other Mac (it adds this Mac's public key to your account there), then press Connect again:")
                        .font(.callout)
                    Text(command).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    Button("Copy Command") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                }
            }
            Text("The other Mac needs Tabwise in Applications, git, and System Settings → General → Sharing → Remote Login turned on, with someone logged in to its desktop. Sessions run in the Tabwise there, so they keep going when this Mac is closed. Keep that Mac from sleeping.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .task {
            found = await withCheckedContinuation { done in
                DispatchQueue.global().async { done.resume(returning: ComputerStore.tailscale()) }
            }
        }
    }

    private func state(_ c: Computer) -> String {
        switch computers.links[c.id] {
        case .connected(let s): s.running ? "Connected · \(s.sessions.count) session\(s.sessions.count == 1 ? "" : "s") · Tabwise \(s.version)" : "Connected · Tabwise is closed there"
        case .failed(let why): why
        default: "Connecting…"
        }
    }

    private func add() {
        let clean = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines) }
        let c = Computer(name: clean(name).isEmpty ? clean(host) : clean(name), host: clean(host), user: clean(user))
        guard !c.host.hasPrefix("-"), !c.user.hasPrefix("-") else { message = "That isn't an address."; return }
        (busy, message, command) = (true, nil, nil)
        Task {
            let r = await ComputerStore.probe(c)
            busy = false
            if let error = r.error {
                message = error
                if r.denied { command = ComputerStore.authorizeCommand() }
                return
            }
            computers.add(r.computer)
            message = "\(c.name) is connected."
            (name, host, user) = ("", "", "")
        }
    }
}
