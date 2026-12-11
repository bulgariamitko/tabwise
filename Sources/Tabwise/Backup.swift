import Foundation
import AppKit

/// Backs up Tabwise's own data and your real conversations to iCloud Drive (or a folder you choose),
/// and restores both on a new Mac.
///
/// Layout of the backup folder:
///   manifest.json                    who/when
///   app/                             tabs, closed tabs, names/pins/notes, prompts, preferences
///   conversations/<project>/…        transcripts (+ subagent runs and Claude's per-project memory), .xz-compressed
///                                    except small files
@MainActor
final class BackupManager: ObservableObject {
    struct Manifest: Codable {
        var machine: String
        var user: String
        var home: String
        var date: Date
        var tabs: Int
        var conversations: Int
        var bytes: Int64
    }

    @Published private(set) var lastBackup: Date? = UserDefaults.standard.object(forKey: "lastBackupDate") as? Date
    @Published private(set) var lastBytes: Int64 = Int64(UserDefaults.standard.integer(forKey: "lastBackupBytes"))
    /// What the backup folder's conversations take (compressed).
    @Published private(set) var lastStoredBytes: Int64 = Int64(UserDefaults.standard.integer(forKey: "lastBackupStoredBytes"))
    @Published private(set) var running = false
    @Published private(set) var status: String?
    @Published var restoreProgress: (done: Int, total: Int)?

    static let iCloudDrive = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "backupEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "backupEnabled") }
    }
    static var includeConversations: Bool {
        get { UserDefaults.standard.object(forKey: "backupConversations") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "backupConversations") }
    }
    /// A custom destination (e.g. a Dropbox folder); nil means iCloud Drive.
    static var customFolder: String? {
        get { UserDefaults.standard.string(forKey: "backupFolder") }
        set { UserDefaults.standard.set(newValue, forKey: "backupFolder") }
    }

    static var iCloudAvailable: Bool { Bounded.exists(iCloudDrive.path) }

    /// Where backups go, or nil if iCloud Drive is off and no other folder was chosen.
    static var root: URL? {
        if let override = ProcessInfo.processInfo.environment["TABWISE_BACKUP_DIR"] { return URL(fileURLWithPath: override) }
        if let custom = customFolder { return URL(fileURLWithPath: custom).appendingPathComponent("Tabwise Backup") }
        return iCloudAvailable ? iCloudDrive.appendingPathComponent("Tabwise Backup") : nil
    }

    /// "Last backup 5 minutes ago · 4.5 GB of conversations, 1.2 GB compressed"
    static func summary(last: Date, bytes: Int64, stored: Int64) -> String {
        let f = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let when = "Last backup \(last.formatted(.relative(presentation: .named)))"
        return stored > 0 ? "\(when) · \(f(bytes)) of conversations, \(f(stored)) compressed" : "\(when) · \(f(bytes))"
    }

    static var destinationName: String {
        if let custom = customFolder { return (custom as NSString).abbreviatingWithTildeInPath }
        return "iCloud Drive"
    }

    private static let appFiles = ["tabs.json", "closed.json", "history.json", "prompts.json"]
    /// Preferences worth carrying to another Mac.
    private static let prefKeys = ["defaultCommand", "autoArchiveDays", "autoSleepHours", "builtInStatusLine", "continueAfterLimit", "keepAwake", "folderColors",
                                   "folderColorSlots", "sidebarLayout", "fontSize", "historyShowEmpty", "historyDeepSearch",
                                   "splitVertical", "splitFraction", "selectedTab"]
    private var stateDir: URL { DeckStore.stateURL.deletingLastPathComponent() }

    // MARK: Backup

    /// Small and cheap: copies Tabwise's own files when they changed. Written in place (not atomically):
    /// replacing files would fill iCloud's Recently Deleted.
    func backupAppData(tabCount: Int) {
        guard Self.enabled, let root = Self.root else { return }
        let fm = FileManager.default
        let app = root.appendingPathComponent("app")
        try? fm.createDirectory(at: app, withIntermediateDirectories: true)
        for name in Self.appFiles {
            let src = stateDir.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: src) else { continue }
            let dst = app.appendingPathComponent(name)
            if (try? Data(contentsOf: dst)) != data { try? data.write(to: dst) }
        }
        var prefs: [String: Any] = [:]
        for key in Self.prefKeys { if let v = UserDefaults.standard.object(forKey: key) { prefs[key] = v } }
        if let data = try? PropertyListSerialization.data(fromPropertyList: prefs, format: .xml, options: 0) {
            let dst = app.appendingPathComponent("preferences.plist")
            if (try? Data(contentsOf: dst)) != data { try? data.write(to: dst) }
        }
        writeManifest(root: root, tabs: tabCount, conversations: nil, bytes: nil)
    }

    /// Backs up new or grown transcripts (append-only, so bigger = newer), their subagent runs, and
    /// Claude's per-project memory, compressed (.xz) so they take about a quarter of the space. Also converts
    /// what an older Tabwise stored uncompressed. Runs in the background.
    func backupConversations(sessionIds: Set<String>, items: [HistoryItem], tabCount: Int) {
        guard Self.enabled, Self.includeConversations, !running, let root = Self.root else { return }
        running = true
        status = "Backing up conversations…"
        let paths = items.filter { sessionIds.contains($0.id) }.map { URL(fileURLWithPath: $0.path) }
        let index = XZIndex(url: stateDir.appendingPathComponent("backup-index.json"))
        Task.detached(priority: .background) {
            let dest = root.appendingPathComponent("conversations")
            let total = Counter()
            let projects = Set(paths.map { $0.deletingLastPathComponent() })
            Self.forEach(paths, workers: 3) { src in
                let target = dest.appendingPathComponent(src.deletingLastPathComponent().lastPathComponent)
                total.add(Self.backUp(src, to: target.appendingPathComponent(src.lastPathComponent), index: index))
                // Subagent runs live in <project>/<session>/…
                let sessionDir = src.deletingPathExtension()
                total.add(Self.backUpTree(sessionDir, to: target.appendingPathComponent(sessionDir.lastPathComponent), index: index))
                index.saveNow(every: 25)
            }
            for project in projects {
                total.add(Self.backUpTree(project.appendingPathComponent("memory"),
                                          to: dest.appendingPathComponent(project.lastPathComponent).appendingPathComponent("memory"),
                                          index: index))
            }
            Self.compressLeftovers(in: dest, index: index)
            index.saveNow()
            let bytes = total.value
            let stored = Self.folderSize(dest)
            let count = paths.count
            await MainActor.run {
                self.running = false
                self.status = nil
                self.lastBackup = Date()
                self.lastBytes = bytes
                self.lastStoredBytes = stored
                UserDefaults.standard.set(Date(), forKey: "lastBackupDate")
                UserDefaults.standard.set(Int(bytes), forKey: "lastBackupBytes")
                UserDefaults.standard.set(Int(stored), forKey: "lastBackupStoredBytes")
                self.writeManifest(root: root, tabs: tabCount, conversations: count, bytes: bytes)
            }
        }
    }

    /// Files worth compressing: transcripts, and anything else that isn't tiny.
    nonisolated static func shouldCompress(_ url: URL, size: Int64) -> Bool {
        url.pathExtension != "xz" && (url.pathExtension == "jsonl" || size >= 16 * 1024)
    }

    nonisolated private static func fileSize(_ url: URL) -> Int64? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value
    }

    /// Backs `src` up as `dst` (small files) or `dst.xz`. A transcript that grew gets only its new part compressed
    /// and appended; the .xz is written in place, never replaced, so iCloud's Recently Deleted doesn't fill up.
    /// Once the .xz holds everything, an uncompressed `dst` left by an older Tabwise is removed.
    /// Returns the size of `src` that's backed up.
    nonisolated static func backUp(_ src: URL, to dst: URL, index: XZIndex) -> Int64 {
        guard let size = fileSize(src) else { return 0 }
        guard shouldCompress(src, size: size) else { return mirror(src, to: dst) }
        let fm = FileManager.default
        let xz = dst.appendingPathExtension("xz")
        let known = index.info(for: xz)
        let sameStart = known.map { $0.length <= size && XZ.fingerprint(of: src, upTo: $0.length) == $0.tail } ?? false
        if let known, sameStart, known.length == size {
            if src != dst, fm.fileExists(atPath: dst.path) { try? fm.removeItem(at: dst) }
            return size
        }
        guard let reader = try? FileHandle(forReadingFrom: src) else { return 0 }
        defer { try? reader.close() }
        try? fm.createDirectory(at: xz.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: xz.path) { fm.createFile(atPath: xz.path, contents: nil) }
        guard let writer = try? FileHandle(forWritingTo: xz) else { return 0 }
        defer { try? writer.close() }
        var from: Int64 = 0
        do {
            if let known, sameStart {
                from = known.length
                try writer.seekToEnd()
            } else {
                // New, or changed some other way: rewrite the same file in place.
                try writer.truncate(atOffset: 0)
            }
            let length = from + (try XZ.compress(reader, from: UInt64(from), to: writer))
            try writer.synchronize()
            guard let tail = XZ.fingerprint(of: src, upTo: length) else { throw CocoaError(.fileReadUnknown) }
            index.set(xz, XZ.Info(length: length, tail: tail, stored: Int64(try writer.offset())))
            if let date = (try? fm.attributesOfItem(atPath: src.path))?[.modificationDate] as? Date {
                try? fm.setAttributes([.modificationDate: date], ofItemAtPath: xz.path)
            }
            // The uncompressed copy (or, when converting, the file itself) is no longer needed.
            if fm.fileExists(atPath: dst.path) { try? fm.removeItem(at: dst) }
            return length
        } catch {
            index.set(xz, nil) // worked out again (or rewritten) next time
            return 0
        }
    }

    nonisolated private static func backUpTree(_ src: URL, to dst: URL, index: XZIndex) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: src.path, isDirectory: &isDir), isDir.boolValue,
              let walker = fm.enumerator(at: src, includingPropertiesForKeys: [.isRegularFileKey]) else { return 0 }
        var bytes: Int64 = 0
        for case let file as URL in walker where (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            && !file.lastPathComponent.hasPrefix(".") { // skip lock and temp files
            let rel = file.path.dropFirst(src.path.count + 1)
            bytes += backUp(file, to: dst.appendingPathComponent(String(rel)), index: index)
        }
        return bytes
    }

    /// Uncompressed files in the backup (from an older Tabwise, or conversations this Mac no longer has):
    /// compress each into its .xz and remove it. Kept whole when its .xz already holds as much.
    nonisolated private static func compressLeftovers(in folder: URL, index: XZIndex) {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return }
        var plain: [URL] = []
        for case let f as URL in walker where !f.lastPathComponent.hasPrefix(".") {
            let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if v?.isRegularFile == true, shouldCompress(f, size: Int64(v?.fileSize ?? 0)) { plain.append(f) }
        }
        forEach(plain, workers: 3) { f in
            guard let size = fileSize(f) else { return }
            if let known = index.info(for: f.appendingPathExtension("xz")), known.length >= size {
                try? fm.removeItem(at: f)
            } else {
                _ = backUp(f, to: f, index: index)
            }
            index.saveNow(every: 25)
        }
    }

    nonisolated private static func folderSize(_ folder: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in walker { total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        return total
    }

    /// Runs `body` on `items` with a few threads (compressing is CPU-bound, one file per thread).
    nonisolated private static func forEach<T>(_ items: [T], workers: Int, _ body: (T) -> Void) {
        let next = Counter()
        DispatchQueue.concurrentPerform(iterations: min(workers, max(items.count, 1))) { _ in
            while true {
                let i = Int(next.add(1)) - 1
                guard i < items.count else { return }
                body(items[i])
            }
        }
    }

    /// Bring `dst` up to date with `src`. Returns the file's size.
    /// Never replaces the copy: in iCloud a replaced file lands in Recently Deleted and keeps
    /// using storage for 30 days. Transcripts only ever grow, so usually just the new tail is appended.
    nonisolated private static func mirror(_ src: URL, to dst: URL) -> Int64 {
        let fm = FileManager.default
        guard let a = try? fm.attributesOfItem(atPath: src.path), let size = (a[.size] as? NSNumber)?.int64Value else { return 0 }
        let srcDate = a[.modificationDate] as? Date ?? .distantPast
        let dstSize = ((try? fm.attributesOfItem(atPath: dst.path))?[.size] as? NSNumber)?.int64Value
        if let dstSize, dstSize == size,
           ((try? fm.attributesOfItem(atPath: dst.path))?[.modificationDate] as? Date ?? .distantPast) >= srcDate {
            return size
        }
        try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let dstSize, dstSize > 0, dstSize < size, sameStart(src, dst, length: dstSize),
           let reader = try? FileHandle(forReadingFrom: src), let writer = try? FileHandle(forWritingTo: dst) {
            // Append only what's new.
            defer { try? reader.close(); try? writer.close() }
            try? reader.seek(toOffset: UInt64(dstSize))
            try? writer.seekToEnd()
            while let chunk = try? reader.read(upToCount: 4 << 20), !chunk.isEmpty { try? writer.write(contentsOf: chunk) }
        } else if dstSize != nil {
            // Changed some other way: rewrite the same file in place (not atomically, so it isn't replaced).
            guard let data = try? Data(contentsOf: src), let writer = try? FileHandle(forWritingTo: dst) else { return 0 }
            try? writer.truncate(atOffset: 0)
            try? writer.write(contentsOf: data)
            try? writer.close()
        } else {
            guard (try? fm.copyItem(at: src, to: dst)) != nil else { return 0 }
        }
        try? fm.setAttributes([.modificationDate: srcDate], ofItemAtPath: dst.path)
        return size
    }

    /// Decompresses a backed-up .xz next to `dst` and puts it in place if it holds more than `local` bytes.
    nonisolated static func restoreCompressed(_ xz: URL, to dst: URL, ifBiggerThan local: Int64) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = dst.deletingLastPathComponent().appendingPathComponent(".\(dst.lastPathComponent).restoring")
        fm.createFile(atPath: tmp.path, contents: nil)
        defer { try? fm.removeItem(at: tmp) }
        guard let out = try? FileHandle(forWritingTo: tmp) else { return }
        var length: Int64 = 0
        let ok = XZ.decompress(xz) { piece in
            try out.write(contentsOf: piece)
            length += Int64(piece.count)
        }
        try? out.close()
        guard ok, length > local else { return }
        if let date = (try? fm.attributesOfItem(atPath: xz.path))?[.modificationDate] as? Date {
            try? fm.setAttributes([.modificationDate: date], ofItemAtPath: tmp.path)
        }
        if fm.fileExists(atPath: dst.path) {
            _ = try? fm.replaceItemAt(dst, withItemAt: tmp)
        } else {
            try? fm.moveItem(at: tmp, to: dst)
        }
    }

    /// Whether the last 64 KB before `length` match, i.e. `dst` is an older, shorter copy of `src`.
    nonisolated private static func sameStart(_ src: URL, _ dst: URL, length: Int64) -> Bool {
        func tail(_ url: URL) -> Data? {
            guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? h.close() }
            let n = min(length, 64 * 1024)
            try? h.seek(toOffset: UInt64(length - n))
            return try? h.read(upToCount: Int(n))
        }
        guard let a = tail(src), let b = tail(dst) else { return false }
        return a == b
    }

    private func writeManifest(root: URL, tabs: Int, conversations: Int?, bytes: Int64?) {
        let url = root.appendingPathComponent("manifest.json")
        let old = Self.readManifest(root)
        let m = Manifest(machine: Host.current().localizedName ?? "Mac", user: NSUserName(),
                         home: NSHomeDirectory(), date: Date(), tabs: tabs,
                         conversations: conversations ?? old?.conversations ?? 0, bytes: bytes ?? old?.bytes ?? 0)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted]
        if let data = try? enc.encode(m) { try? data.write(to: url) }
    }

    static func readManifest() -> Manifest? { readManifest(root) }

    static func readManifest(_ root: URL?) -> Manifest? {
        // The backup lives in iCloud Drive or a folder like Dropbox, whose reads can stall: wait at most 2 s.
        guard let root, let data = Bounded.run(timeout: 2, fallback: nil, {
            try? Data(contentsOf: root.appendingPathComponent("manifest.json"))
        }) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(Manifest.self, from: data)
    }

    // MARK: Restore

    /// Restores Tabwise's data and copies conversations back into ~/.claude/projects.
    /// Paths from a Mac with a different user name are rewritten to this one.
    /// Conversations of the restored tabs come first so they can resume right away; `ready` runs after those.
    func restore(ready: @escaping @MainActor () -> Void) {
        guard let root = Self.root, let manifest = Self.readManifest(root) else { ready(); return }
        let fm = FileManager.default
        let oldHome = manifest.home, newHome = NSHomeDirectory()
        func remap(_ s: String) -> String { oldHome == newHome ? s : s.replacingOccurrences(of: oldHome, with: newHome) }
        func encode(_ s: String) -> String { String(s.map { $0.isLetter || $0.isNumber ? $0 : "-" }) }
        let encOld = encode(oldHome), encNew = encode(newHome)

        // 1. App data (only fills in what this Mac doesn't have yet).
        try? fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let app = root.appendingPathComponent("app")
        for name in Self.appFiles {
            let dst = stateDir.appendingPathComponent(name)
            let existing = (try? Data(contentsOf: dst)).flatMap { String(data: $0, encoding: .utf8) }
            guard existing == nil || existing == "[]" || existing == "{}",
                  let data = try? Data(contentsOf: app.appendingPathComponent(name)),
                  let text = String(data: data, encoding: .utf8) else { continue }
            try? remap(text).write(to: dst, atomically: true, encoding: .utf8)
        }
        if let data = try? Data(contentsOf: app.appendingPathComponent("preferences.plist")),
           let prefs = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            for (k, v) in prefs where UserDefaults.standard.object(forKey: k) == nil || k == "selectedTab" {
                if k == "folderColors" || k == "folderColorSlots", let dict = v as? [String: Any] {
                    UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: dict.map { (remap($0.key), $0.value) }), forKey: k)
                } else {
                    UserDefaults.standard.set(v, forKey: k)
                }
            }
        }

        // 2. Conversations: every file under conversations/, open tabs' sessions first.
        let convRoot = root.appendingPathComponent("conversations")
        let prioritySessions = Set(((try? JSONDecoder().decode([SavedTab].self,
                                                                from: Data(contentsOf: stateDir.appendingPathComponent("tabs.json")))) ?? [])
            .compactMap(\.sessionId))
        var files: [URL] = []
        if let walker = fm.enumerator(at: convRoot, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let f as URL in walker where (try? f.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                && !f.lastPathComponent.hasPrefix(".") {
                files.append(f)
            }
        }
        func isPriority(_ f: URL) -> Bool { prioritySessions.contains { f.path.contains($0) } }
        let priority = files.filter(isPriority), rest = files.filter { !isPriority($0) }
        let total = files.count
        restoreProgress = (0, total)
        let base = convRoot.path
        Task.detached(priority: .userInitiated) {
            var done = 0
            func copy(_ list: [URL]) async {
                for f in list {
                    var rel = String(f.path.dropFirst(base.count + 1))
                    if encOld != encNew, rel.hasPrefix(encOld) { rel = encNew + rel.dropFirst(encOld.count) }
                    let target = ProcessInfo.processInfo.environment["TABWISE_TEST_PROJECTS_DIR"].map { URL(fileURLWithPath: $0) }
                        ?? Registry.projectsDir // test hook: restore somewhere harmless
                    let compressed = f.pathExtension == "xz"
                    let dst = target.appendingPathComponent(compressed ? String(rel.dropLast(3)) : rel)
                    // Never shrink a local transcript: only copy when missing or the backup is bigger.
                    let local = ((try? FileManager.default.attributesOfItem(atPath: dst.path))?[.size] as? NSNumber)?.int64Value ?? -1
                    if compressed {
                        Self.restoreCompressed(f, to: dst, ifBiggerThan: local)
                    } else {
                        let remote = ((try? FileManager.default.attributesOfItem(atPath: f.path))?[.size] as? NSNumber)?.int64Value ?? 0
                        if remote > local { _ = Self.mirror(f, to: dst) }
                    }
                    done += 1
                    let d = done
                    if d % 10 == 0 || d == total { await MainActor.run { self.restoreProgress = (d, total) } }
                }
            }
            await copy(priority)
            await MainActor.run { ready() }
            await copy(rest)
            await MainActor.run { self.restoreProgress = nil }
        }
    }
}

/// A thread-safe running total.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n: Int64 = 0
    var value: Int64 { lock.withLock { n } }
    @discardableResult func add(_ x: Int64) -> Int64 { lock.withLock { n += x; return n } }
}

/// What each .xz in the backup holds (length and a fingerprint of its end), so an hourly backup can append
/// without decompressing anything. Kept on this Mac only; anything missing or stale (the file changed size,
/// say another Mac wrote it) is worked out from the file itself.
final class XZIndex: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var map: [String: XZ.Info]
    private var changes = 0

    init(url: URL) {
        self.url = url
        map = (try? JSONDecoder().decode([String: XZ.Info].self, from: Data(contentsOf: url))) ?? [:]
    }

    /// Nil when there's no such file or it's damaged.
    func info(for xz: URL) -> XZ.Info? {
        guard let stored = ((try? FileManager.default.attributesOfItem(atPath: xz.path))?[.size] as? NSNumber)?.int64Value else {
            if lock.withLock({ map[xz.path] }) != nil { set(xz, nil) }
            return nil
        }
        if let known = lock.withLock({ map[xz.path] }), known.stored == stored { return known }
        let fresh = XZ.info(xz)
        set(xz, fresh)
        return fresh
    }

    func set(_ xz: URL, _ info: XZ.Info?) {
        lock.withLock { map[xz.path] = info; changes += 1 }
    }

    /// Writes the index (after at least `every` changes).
    func saveNow(every: Int = 1) {
        let data: Data? = lock.withLock {
            guard changes >= every else { return nil }
            changes = 0
            return try? JSONEncoder().encode(map)
        }
        if let data { try? data.write(to: url, options: .atomic) }
    }
}
