import AppKit
import Darwin
import SwiftTerm

/// Sessions seen and used from another computer. A running Tabwise answers on a private socket in your home
/// folder; another computer reaches it over SSH, by running this same binary there with `--live …` (LiveCLI),
/// which passes the conversation between the two on. So nothing listens on the network, and whoever can log in
/// to your account over SSH (and nobody else) can see your sessions.
enum Live {
    /// `~/.tabwise`, readable by you alone. Short on purpose: a socket path is limited to 103 characters.
    static let dir: URL = {
        let dir = ProcessInfo.processInfo.environment["TABWISE_LIVE_DIR"].map { URL(fileURLWithPath: $0) } // test copies
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tabwise")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(dir.path, 0o700)
        return dir
    }()
    static var socketPath: String { dir.appendingPathComponent("live.sock").path }

    struct Request: Codable {
        var op: String
        var tab: UUID?
        var session: String?
        var agent: String?
        var cwd: String?
        var name: String?
        var args: [String]?
        var cols: Int?
        var rows: Int?
        var message: String?
        var commit: Bool?
        var repo: RepoSync.Source?
        /// Claude setup along with the memory.
        var full: Bool?
        /// Which project a folder without git is (ProjectFiles).
        var project: String?
        /// Which running Tabwise asks (`ComputerStore.viewer`), so sound is asked from the one you type in.
        var viewer: UUID?
    }

    struct Response: Codable {
        var error: String?
        var tab: UUID?
        var cwd: String?
        /// Something the person should know before going on (the folder there couldn't be updated).
        var note: String?
        var git: RepoSync.State?
        /// What was typed but not sent, to go along with the session.
        var draft: String?
        /// The home folder there, and whether the project's folder was recognized from an earlier move.
        var home: String?
        var known: Bool?
        var hasGit: Bool?
    }

    /// One session as another computer sees it.
    struct Session: Codable, Identifiable, Equatable {
        var id: UUID
        var name: String
        var agent: String?
        var status: String
        var cwd: String
        var sessionId: String?
        var lastActive: Date
        var preview: String?
        var args: [String]?
    }

    /// What `watch` reports, one JSON line each time something changes.
    struct Snapshot: Codable, Equatable {
        var running: Bool
        var computer: String
        var version: String
        var sessions: [Session]
        /// The session that wants to hear this viewer's microphone right now (voice mode, see Dictation).
        var listen: UUID?
    }

    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    static func line(_ value: some Encodable) -> Data { ((try? encoder.encode(value)) ?? Data("{}".utf8)) + Data([10]) }

    // Messages from a viewer, after its first line: a type byte, a 4-byte length, the bytes.
    static let inputFrame: UInt8 = 0, resizeFrame: UInt8 = 1
    /// Microphone sound, from a watcher.
    static let soundFrame: UInt8 = 2

    static func frame(_ type: UInt8, _ payload: Data) -> Data {
        let n = UInt32(payload.count)
        return Data([type, UInt8(n >> 24), UInt8(n >> 16 & 255), UInt8(n >> 8 & 255), UInt8(n & 255)]) + payload
    }

    /// Takes the complete frames off the front of `buffer`; nil when what's there can't be one.
    static func frames(_ buffer: inout Data) -> [(type: UInt8, payload: Data)]? {
        var out: [(UInt8, Data)] = []
        while buffer.count >= 5 {
            let h = [UInt8](buffer.prefix(5))
            let n = Int(h[1]) << 24 | Int(h[2]) << 16 | Int(h[3]) << 8 | Int(h[4])
            guard h[0] <= soundFrame, n <= 16 << 20 else { return nil }
            guard buffer.count >= 5 + n else { break }
            out.append((h[0], Data(buffer.dropFirst(5).prefix(n))))
            buffer = Data(buffer.dropFirst(5 + n))
        }
        return out
    }

    private static let answers = try! NSRegularExpression(pattern:
        "\\x1b\\[[?>=][0-9;]*[cRun]|\\x1b\\[[0-9;]*[Rc]|\\x1b\\[[0-9;]*[0-9]n|\\x1b\\[\\??[0-9;]*\\$y|\\x1b\\[[4689];[0-9;]*t"
        + "|\\x1b\\][0-9]+;[^\\x07\\x1b]*(?:\\x07|\\x1b\\\\)|\\x1bP[^\\x1b]*\\x1b\\\\")

    /// What a viewer sends, without its terminal's automatic answers ("which terminal are you?"): the agent's own
    /// terminal has already answered, and a second answer would end up as typed text.
    static func withoutAnswers(_ data: Data) -> Data {
        guard data.contains(0x1b), let text = String(data: data, encoding: .utf8) else { return data }
        // Pasted text is yours, whatever is in it.
        if text.contains("\u{1b}[200~") { return data }
        return Data(answers.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length),
                                                     withTemplate: "").utf8)
    }

    static func address(_ path: String) -> sockaddr_un? {
        var a = sockaddr_un()
        a.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: a.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: bytes) }
        return a
    }

    static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T? {
        guard var a = address(path) else { return nil }
        return withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    /// Connects to the running Tabwise; nil when there's none.
    static func connect() -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        guard withAddress(socketPath, { Darwin.connect(fd, $0, $1) }) == 0 else { close(fd); return nil }
        return fd
    }

    @discardableResult
    static func write(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var at = 0
            while at < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + at, raw.count - at)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return false }
                at += n
            }
            return true
        }
    }

    /// The next bytes; nil at the end.
    static func read(_ fd: Int32) -> Data? {
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            return n > 0 ? Data(buffer.prefix(n)) : nil
        }
    }

    /// The first line, and whatever came after it.
    static func readLine(_ fd: Int32, limit: Int = 4 << 20) -> (line: Data, rest: Data)? {
        var all = Data()
        while all.count < limit {
            if let end = all.firstIndex(of: 10) { return (all.prefix(upTo: end), Data(all.suffix(from: end + 1))) }
            guard let more = read(fd) else { return nil }
            all += more
        }
        return nil
    }
}

/// One connection to the socket. Reads on its own thread; writes on its own queue, so a slow viewer never holds
/// up the app (one that falls too far behind is dropped, and reconnects).
final class LiveConnection: @unchecked Sendable {
    let fd: Int32
    private let queue = DispatchQueue(label: "tabwise.live.write")
    private let lock = NSLock()
    private var pending = 0
    private var closed = false
    /// The viewer's window size (read and set on the main thread).
    var size: (cols: Int, rows: Int)?
    /// Which Tabwise is on the other end (main thread).
    var viewer: UUID?

    init(fd: Int32) { self.fd = fd }

    func send(_ data: Data) {
        lock.lock()
        let drop = closed || pending > 32 << 20
        if !drop { pending += data.count }
        lock.unlock()
        guard !drop else { shut(); return }
        queue.async { [self] in
            let ok = Live.write(fd, data)
            lock.lock(); pending -= data.count; lock.unlock()
            if !ok { shut() }
        }
    }

    /// Ends the connection once what's queued has gone out.
    func finish() { queue.async { [self] in shut() } }

    /// Wakes the reading thread, which then closes the descriptor.
    func shut() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        shutdown(fd, SHUT_RDWR)
    }

    func release() { shut(); queue.async { [self] in close(fd) } }
}

/// The app's side: answers other computers (through LiveCLI) while Tabwise runs.
@MainActor
final class LiveServer {
    private weak var store: DeckStore?
    private var watchers: [ObjectIdentifier: LiveConnection] = [:]
    private var lastSnapshot: Live.Snapshot?
    private var lastSent = Date.distantPast
    /// Claude's recording for voice mode here, and the watcher whose microphone it gets.
    private var mic: (recorder: LiveConnection, tab: UUID, from: LiveConnection)?

    init(store: DeckStore) { self.store = store }

    func start() {
        let path = Live.socketPath
        // Another copy of Tabwise is already answering: leave its socket alone.
        if let fd = Live.connect() { close(fd); return }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, Live.withAddress(path, { bind(fd, $0, $1) }) == 0 else { return }
        chmod(path, 0o600)
        guard listen(fd, 16) == 0 else { close(fd); return }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { if errno == EINTR || errno == ECONNABORTED { continue }; usleep(200_000); continue }
                _ = fcntl(client, F_SETFD, FD_CLOEXEC)
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                let connection = LiveConnection(fd: client)
                Thread.detachNewThread { [weak self] in Self.serve(connection, self) }
            }
        }
    }

    private nonisolated static func serve(_ c: LiveConnection, _ server: LiveServer?) {
        defer { c.release() }
        guard let first = Live.readLine(c.fd), let request = try? Live.decoder.decode(Live.Request.self, from: first.line) else { return }
        switch request.op {
        case "watch":
            DispatchQueue.main.async { MainActor.assumeIsolated { server?.addWatcher(c, request.viewer) } }
            var buffer = first.rest
            while let frames = Live.frames(&buffer) {
                for f in frames where f.type == Live.soundFrame {
                    DispatchQueue.main.async { MainActor.assumeIsolated { server?.heard(f.payload, from: c) } }
                }
                guard let more = Live.read(c.fd) else { break }
                buffer += more
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { server?.removeWatcher(c) } }
        case "mic":
            DispatchQueue.main.async { MainActor.assumeIsolated { server?.startMic(c, request.tab) } }
            while Live.read(c.fd) != nil {} // Claude stops recording by ending `rec`
            DispatchQueue.main.async { MainActor.assumeIsolated { server?.endMic(c) } }
        case "sleep", "wake":
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { MainActor.assumeIsolated { c.send(Live.line(server?.rest(request) ?? Live.Response())); done.signal() } }
            done.wait()
            flush(c)
        case "attach":
            DispatchQueue.main.async { MainActor.assumeIsolated { server?.attach(c, request) } }
            var buffer = first.rest
            while true {
                guard let frames = Live.frames(&buffer) else { break }
                for f in frames {
                    DispatchQueue.main.async { MainActor.assumeIsolated { server?.received(f.type, f.payload, from: c, tab: request.tab) } }
                }
                guard let more = Live.read(c.fd) else { break }
                buffer += more
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { server?.tab(request.tab)?.terminal.removeViewer(c) } }
        case "open", "stop":
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let server else { done.signal(); return }
                    if request.op == "open" { c.send(Live.line(server.open(request))); done.signal() } else {
                        server.stop(request) { c.send(Live.line($0)); done.signal() }
                    }
                }
            }
            done.wait()
            flush(c)
        case "git":
            c.send(Live.line(Live.Response(git: RepoSync.inspect(request.cwd ?? ""))))
            flush(c)
        case "push":
            let error = RepoSync.push(request.cwd ?? "", commit: request.commit == true ? request.message ?? "Work in progress" : nil)
            c.send(Live.line(Live.Response(error: error)))
            flush(c)
        case "prepare":
            switch RepoSync.prepare(request.repo, hint: request.cwd, name: request.name ?? "session", project: request.project) {
            case .success(let p): c.send(Live.line(Live.Response(cwd: p.cwd, note: p.note, home: NSHomeDirectory(), known: p.known,
                                                                           hasGit: FileManager.default.fileExists(atPath: p.cwd + "/.git"))))
            case .failure(let e): c.send(Live.line(Live.Response(error: e.text)))
            }
            flush(c)
        default:
            c.send(Live.line(Live.Response(error: "This Tabwise doesn't know “\(request.op)”. Update it.")))
            flush(c)
        }
    }

    /// Lets the answer go out before the connection closes.
    private nonisolated static func flush(_ c: LiveConnection) { c.finish(); while Live.read(c.fd) != nil {} }

    private func tab(_ id: UUID?) -> SessionTab? { store?.tabs.first { $0.id == id && $0.remote == nil } }

    // MARK: Watching

    private func snapshot() -> Live.Snapshot {
        let sessions = (store?.liveTabs ?? []).filter { $0.remote == nil && $0.isAgent }.map { t in
            Live.Session(id: t.id, name: t.displayName, agent: t.agent?.rawValue, status: t.status.wire, cwd: t.cwd,
                         sessionId: t.sessionId, lastActive: t.lastActive, preview: t.transcript.preview.map { String($0.prefix(200)) },
                         args: t.extraArgs.isEmpty ? nil : t.extraArgs)
        }
        return Live.Snapshot(running: true, computer: Host.current().localizedName ?? "Mac", version: Self.version, sessions: sessions)
    }

    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?" }

    private func addWatcher(_ c: LiveConnection, _ viewer: UUID?) {
        c.viewer = viewer
        watchers[ObjectIdentifier(c)] = c
        c.send(Live.line(snapshot()))
    }

    /// Every second, from the store's poll: tell the watchers what changed (and now and then that we're here).
    func poll() {
        guard !watchers.isEmpty else { lastSnapshot = nil; return }
        let now = snapshot()
        guard now != lastSnapshot || Date().timeIntervalSince(lastSent) > 15 else { return }
        lastSnapshot = now
        lastSent = Date()
        let line = Live.line(now)
        watchers.values.forEach { if let mic, mic.from === $0 { tell($0, listen: mic.tab) } else { $0.send(line) } }
    }

    private func removeWatcher(_ c: LiveConnection) {
        watchers[ObjectIdentifier(c)] = nil
        if let mic, mic.from === c { mic.recorder.finish(); self.mic = nil }
    }

    // MARK: Voice mode with the viewer's microphone (see Dictation)

    private func startMic(_ c: LiveConnection, _ id: UUID?) {
        guard let tab = tab(id), let viewer = tab.terminal.typingViewer,
              let from = watchers.values.first(where: { $0.viewer == viewer }) else {
            c.send(Live.line(Live.Response(error: "Nobody is using this session from another computer.")))
            c.finish()
            return
        }
        if let old = mic { old.recorder.finish(); tell(old.from, listen: nil) }
        mic = (c, tab.id, from)
        c.send(Live.line(Live.Response()))
        tell(from, listen: tab.id)
    }

    private func endMic(_ c: LiveConnection) {
        guard let mic, mic.recorder === c else { return }
        self.mic = nil
        tell(mic.from, listen: nil)
    }

    private func heard(_ sound: Data, from c: LiveConnection) {
        if let mic, mic.from === c { mic.recorder.send(sound) }
    }

    private func tell(_ c: LiveConnection, listen: UUID?) {
        var s = snapshot()
        s.listen = listen
        c.send(Live.line(s))
    }

    // MARK: A viewer's terminal

    private func attach(_ c: LiveConnection, _ request: Live.Request) {
        guard let tab = tab(request.tab), !tab.archived else {
            c.send(Live.line(Live.Response(error: "That session isn't open there any more.")))
            c.finish()
            return
        }
        tab.startIfNeeded()
        c.send(Live.line(Live.Response()))
        c.viewer = request.viewer
        c.size = (request.cols ?? 80, request.rows ?? 24)
        tab.terminal.addViewer(c)
    }

    private func received(_ type: UInt8, _ payload: Data, from c: LiveConnection, tab id: UUID?) {
        guard let terminal = tab(id)?.terminal else { return }
        if type == Live.resizeFrame {
            let b = [UInt8](payload)
            guard b.count == 4 else { return }
            c.size = (Int(b[0]) << 8 | Int(b[1]), Int(b[2]) << 8 | Int(b[3]))
            terminal.fit(c)
        } else {
            let typed = Live.withoutAnswers(payload)
            guard !typed.isEmpty else { return }
            terminal.typingViewer = c.viewer
            terminal.fit(c) // the screen follows whoever is typing
            terminal.process.send(data: [UInt8](typed)[...])
        }
    }

    // MARK: Opening and stopping sessions

    private func open(_ r: Live.Request) -> Live.Response {
        guard let store, let cwd = r.cwd, let agent = r.agent.flatMap(Agent.init(rawValue:)), let session = r.session else {
            return Live.Response(error: "Nothing to open.")
        }
        guard FileManager.default.fileExists(atPath: cwd) else { return Live.Response(error: "The folder \(cwd) doesn't exist there.") }
        return Live.Response(tab: store.openMoved(agent, session: session, cwd: cwd, name: r.name, args: r.args ?? [], draft: r.message).id)
    }

    /// Puts a session to sleep, or wakes it, for another computer.
    private func rest(_ r: Live.Request) -> Live.Response {
        guard let store, let tab = tab(r.tab), !tab.archived else { return Live.Response(error: "That session isn't open there any more.") }
        if r.op == "wake" { store.wake(tab) } else { tab.terminal.dropViewers(); store.sleep(tab) }
        return Live.Response()
    }

    /// Stops a session that's moving to another computer: archived here, its conversation kept.
    private func stop(_ r: Live.Request, done: @escaping (Live.Response) -> Void) {
        guard let store, let tab = tab(r.tab) else { done(Live.Response()); return } // already gone
        tab.terminal.dropViewers()
        let pids = [tab.shellPid, tab.claudePid ?? 0]
        store.archive(tab)
        let draft = tab.pendingDraft
        Task {
            let gone = await SessionTab.gone(pids)
            done(Live.Response(error: gone ? nil : "The session there didn't stop.", draft: draft))
        }
    }
}

extension TabStatus {
    /// The status as sent to another computer.
    var wire: String {
        switch self {
        case .starting: "starting"
        case .working: "working"
        case .waiting: "waiting"
        case .idle: "idle"
        case .shell: "shell"
        case .exited: "exited"
        case .archived: "archived"
        case .notStarted: "asleep"
        }
    }

    init(wire: String) {
        switch wire {
        case "working": self = .working
        case "waiting": self = .waiting
        case "idle": self = .idle
        case "shell": self = .shell
        case "exited": self = .exited
        case "archived": self = .archived
        case "asleep": self = .notStarted
        default: self = .starting
        }
    }
}

/// `Tabwise --live …`: what another computer runs here over SSH. No window; passes everything on to the running app.
enum LiveCLI {
    static func run(_ args: [String]) -> Never {
        signal(SIGPIPE, SIG_IGN)
        let request = args.dropFirst().first.flatMap { Data(base64Encoded: $0) }
            .flatMap { try? Live.decoder.decode(Live.Request.self, from: $0) }
        switch (args.first, request) {
        case ("watch", let r): watch(r ?? Live.Request(op: "watch"))
        case ("mic", _): VoiceRecorder.run(Array(args.dropFirst()))
        case ("call", let r?): call(r)
        case ("attach", let r?): attach(r)
        case ("import", let r?):
            guard let session = r.session, let cwd = r.cwd else { break }
            if let error = ConversationFiles.unpack(.standardInput, session: session, cwd: cwd) { fail(error) }
            exit(0)
        case ("export", let r?):
            guard let session = r.session else { break }
            if let error = ConversationFiles.pack(session, to: .standardOutput) { fail(error) }
            exit(0)
        case ("files", let r?): // one line about them, then the list
            guard let cwd = r.cwd else { break }
            let found = ProjectFiles.scan(cwd, whole: r.full == true)
            Live.write(1, Live.line(found.scan) + found.list)
            exit(0)
        case ("setup-in", let r?):
            guard let cwd = r.cwd else { break }
            switch ClaudeSetup().unpack(.standardInput, cwd: cwd) {
            case .success(let report): Live.write(1, Live.line(report)); exit(0)
            case .failure(let e): fail(e.text)
            }
        case ("setup-out", let r?):
            guard let cwd = r.cwd else { break }
            if let error = ClaudeSetup().pack(cwd: cwd, full: r.full == true, to: .standardOutput) { fail(error) }
            exit(0)
        case ("put", let r?):
            guard let name = r.name, let path = Uploads.receive(name) else { fail("Couldn't save the file.") }
            print(path)
            exit(0)
        default: break
        }
        fail("Usage: Tabwise --live watch|call|attach|import|export|files|setup-in|setup-out|put")
    }

    private static func fail(_ text: String) -> Never {
        FileHandle.standardError.write(Data((text + "\n").utf8))
        exit(1)
    }

    /// The app's socket; starts Tabwise when it isn't running.
    private static func connectStarting() -> Int32? {
        if let fd = Live.connect() { return fd }
        let app = Process()
        app.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        app.arguments = ["-g", Bundle.main.bundlePath]
        app.standardError = FileHandle.nullDevice
        try? app.run()
        app.waitUntilExit()
        for _ in 0..<60 {
            usleep(500_000)
            if let fd = Live.connect() { return fd }
        }
        return nil
    }

    private static func call(_ r: Live.Request) -> Never {
        guard let fd = connectStarting() else {
            fail("Tabwise couldn't be opened there. Someone has to be logged in to that Mac's desktop.")
        }
        Live.write(fd, Live.line(r))
        guard let answer = Live.readLine(fd) else { fail("Tabwise there closed the connection.") }
        Live.write(1, answer.line + Data([10]))
        exit(0)
    }

    /// Reports the sessions until the connection goes; while Tabwise isn't running, says so and keeps looking.
    private static func watch(_ request: Live.Request) -> Never {
        var saidClosed = Date.distantPast
        let app = AppSocket()
        Thread.detachNewThread { // microphone sound, for voice mode; the end means the other computer hung up
            var buffer = Data()
            while let data = Live.read(0) {
                buffer += data
                guard let frames = Live.frames(&buffer) else { break }
                frames.forEach { app.write(Live.frame($0.type, $0.payload)) } // whole ones: Tabwise may restart in between
            }
            exit(0)
        }
        while true {
            if let fd = Live.connect() {
                Live.write(fd, Live.line(request))
                app.set(fd)
                while let data = Live.read(fd) { if !Live.write(1, data) { exit(0) } }
                app.set(nil)
                close(fd)
                saidClosed = .distantPast
            }
            if Date().timeIntervalSince(saidClosed) > 15 {
                saidClosed = Date()
                let closed = Live.Snapshot(running: false, computer: Host.current().localizedName ?? "Mac", version: "", sessions: [])
                if !Live.write(1, Live.line(closed)) { exit(0) }
            }
            sleep(2)
        }
    }

    /// The connection to the app, which comes and goes with it.
    private final class AppSocket: @unchecked Sendable {
        private let lock = NSLock()
        private var fd: Int32?
        func set(_ fd: Int32?) { lock.lock(); self.fd = fd; lock.unlock() }
        func write(_ data: Data) { lock.lock(); defer { lock.unlock() }; if let fd { Live.write(fd, data) } }
    }

    private static var resizeSource: DispatchSourceSignal?

    private static func windowSize() -> (cols: Int, rows: Int) {
        var w = winsize()
        guard ioctl(0, TIOCGWINSZ, &w) == 0, w.ws_col > 0 else { return (80, 24) }
        return (Int(w.ws_col), Int(w.ws_row))
    }

    private static func attach(_ r: Live.Request) -> Never {
        guard let fd = connectStarting() else { fail("Tabwise isn't running there.") }
        var r = r
        (r.cols, r.rows) = windowSize()
        Live.write(fd, Live.line(r))
        guard let first = Live.readLine(fd), let answer = try? Live.decoder.decode(Live.Response.self, from: first.line) else {
            fail("Tabwise there closed the connection.")
        }
        if let error = answer.error { fail(error) }
        var mode = termios()
        if tcgetattr(0, &mode) == 0 { cfmakeraw(&mode); tcsetattr(0, TCSANOW, &mode) }
        Live.write(1, first.rest)
        let out = DispatchQueue(label: "tabwise.live.attach") // frames go out whole
        signal(SIGWINCH, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: out)
        source.setEventHandler {
            let s = windowSize()
            Live.write(fd, Live.frame(Live.resizeFrame, Data([UInt8(s.cols >> 8 & 255), UInt8(s.cols & 255), UInt8(s.rows >> 8 & 255), UInt8(s.rows & 255)])))
        }
        source.resume()
        resizeSource = source
        Thread.detachNewThread {
            while let typed = Live.read(0) { out.sync { _ = Live.write(fd, Live.frame(Live.inputFrame, typed)) } }
            exit(0)
        }
        while let data = Live.read(fd) { if !Live.write(1, data) { break } }
        exit(0)
    }
}

/// Files dropped or pasted into a session that runs on another computer: copied there, so its agent can read them.
enum Uploads {
    static func receive(_ name: String) -> String? {
        let dir = Live.dir.appendingPathComponent("drops/" + UUID().uuidString)
        let safe = (name as NSString).lastPathComponent
        guard !safe.isEmpty, safe != "..", safe != ".", safe != "/",
              (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { return nil }
        let path = dir.appendingPathComponent(safe).path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        while let data = Live.read(0) { if !Live.write(fd, data) { return nil } }
        return path
    }
}
