import AppKit

/// Click "[Pasted text #3 +14 lines]" or "[Image #2]" in a session to see what was pasted.
///
/// Claude Code keeps both on disk: a sent paste in ~/.claude/history.jsonl (the prompt as shown, with its pasted
/// blocks by number, long ones in ~/.claude/paste-cache/<hash>.txt), and a sent image in the session's transcript
/// (the message's `imagePasteIds` with its image blocks in the same order). One not sent yet is only in the input
/// box, so Tabwise falls back to what it saw pasted into the tab itself.
enum PasteViewer {
    struct Placeholder {
        enum Kind { case text, image }
        let kind: Kind
        let number: Int
        let lines: Int?
        let label: String   // the placeholder as shown
        var characterCount: Int? = nil
        let context: String // the rest of the row, to tell apart two pastes with the same number
    }

    static let codexPattern = try! NSRegularExpression(pattern: #"\[Pasted [Cc]ontent (\d+) chars?\](?: #\d+)?"#)
    static let pattern = try! NSRegularExpression(pattern: #"\[(Pasted text|Image) #(\d+)(?: \+(\d+) lines?)?\]"#)

    enum Found {
        case text(String)
        case image(Data)
        case imageFile(String)
    }

    /// Looks the paste up off the main thread and opens a window with it.
    static func show(_ p: Placeholder, sessionId: String?, recentPastes: [String], recentImages: [String], over window: NSWindow?) {
        DispatchQueue.global(qos: .userInitiated).async {
            let found = lookup(p, sessionId: sessionId, recentPastes: recentPastes, recentImages: recentImages)
            DispatchQueue.main.async {
                if let found { open(found, p) } else { notFound(p, over: window) }
            }
        }
    }

    static func lookup(_ p: Placeholder, sessionId: String?, recentPastes: [String], recentImages: [String]) -> Found? {
        switch p.kind {
        case .text:
            if let count = p.characterCount {
                return recentPastes.last { $0.unicodeScalars.count == count }.map { .text($0) }
            }
            let mine = p.lines.map { lines in recentPastes.filter { $0.filter { $0 == "\n" }.count == lines } } ?? []
            if let sessionId, let t = sentText(p, sessionId: sessionId, pastedHere: mine) { return .text(t) }
            // Not sent yet (or from a session Claude didn't record): what Tabwise saw pasted, matched by line count.
            return mine.last.map { .text($0) }
        case .image:
            if let sessionId, let d = sentImage(p, sessionId: sessionId) { return .image(d) }
            if let f = recentImages.last(where: { FileManager.default.fileExists(atPath: $0) }) { return .imageFile(f) }
            return nil
        }
    }

    // MARK: Sent pastes

    /// Whitespace collapsed, for comparing what the screen shows (wrapped, indented) with what was sent.
    static func squeeze(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// The rest of the clicked row, squeezed, if it says enough to pick a message by ("----" alone doesn't).
    static func telling(_ context: String) -> String? {
        let ctx = squeeze(context)
        return ctx.filter { $0.isLetter || $0.isNumber }.count >= 6 ? ctx : nil
    }

    /// Of several candidates (oldest first), the one whose message holds the rest of the clicked row, else the newest.
    /// Claude numbers pastes afresh each time a session is opened again, so one session can hold several
    /// different "#2"s: a candidate with another line count is never the one, and `preferred` (the pastes made
    /// in this tab) wins over an older same-numbered one when the row itself doesn't tell them apart.
    private static func pick<T>(_ all: [(message: String, value: T, lines: Int?)], _ p: Placeholder,
                                preferred: (T) -> Bool = { _ in false }) -> T? {
        let candidates = p.lines.map { lines in all.filter { $0.lines == lines } } ?? all
        if let ctx = telling(p.context), let c = candidates.last(where: { squeeze($0.message).contains(ctx) }) { return c.value }
        if let c = candidates.last(where: { preferred($0.value) }) { return c.value }
        return candidates.last?.value
    }

    /// The lines of a JSONL file that contain every one of `needles`, searched as bytes (the files run to
    /// tens of megabytes, and Swift string searching over them takes seconds).
    static func lines(of url: URL, containing needles: [String]) -> [Data] {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), let first = needles.first else { return [] }
        let firstNeedle = Data(first.utf8), rest = needles.dropFirst().map { Data($0.utf8) }
        var out: [Data] = []
        var from = data.startIndex
        while let hit = data.range(of: firstNeedle, in: from..<data.endIndex) {
            let start = data[..<hit.lowerBound].lastIndex(of: 0x0A).map { $0 + 1 } ?? data.startIndex
            let end = data[hit.upperBound...].firstIndex(of: 0x0A) ?? data.endIndex
            let line = data[start..<end]
            if rest.allSatisfy({ line.range(of: $0) != nil }) { out.append(Data(line)) }
            from = end
        }
        return out
    }

    /// `pastedHere`: what Tabwise saw pasted into this tab with the placeholder's line count, oldest first.
    private static func sentText(_ p: Placeholder, sessionId: String, pastedHere: [String]) -> String? {
        let url = Registry.claudeDir.appendingPathComponent("history.jsonl")
        let key = String(p.number)
        var candidates: [(message: String, value: String, lines: Int?)] = []
        for line in lines(of: url, containing: ["\"sessionId\":\"\(sessionId)\"", "pastedContents"]) {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let pasted = obj["pastedContents"] as? [String: Any],
                  let item = pasted[key] as? [String: Any], (item["type"] as? String ?? "text") == "text" else { continue }
            var content = item["content"] as? String
            if content == nil, let hash = item["contentHash"] as? String, hash.allSatisfy({ $0.isHexDigit }) {
                let file = Registry.claudeDir.appendingPathComponent("paste-cache/\(hash).txt")
                content = try? String(contentsOf: file, encoding: .utf8)
            }
            guard let content else { continue }
            let normalized = content.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            candidates.append((obj["display"] as? String ?? "", normalized, normalized.filter { $0 == "\n" }.count))
        }
        let here = Set(pastedHere.map(squeeze))
        let sent = pick(candidates, p, preferred: { here.contains(squeeze($0)) })
        // A paste made in this tab that none of the sent ones is: still in the input box, so it's that one,
        // unless the row says it's an older sent message.
        if let newest = pastedHere.last, !candidates.contains(where: { squeeze($0.value) == squeeze(newest) }),
           !(telling(p.context).map { ctx in candidates.contains { squeeze($0.message).contains(ctx) } } ?? false) {
            return newest
        }
        return sent
    }

    private static func sentImage(_ p: Placeholder, sessionId: String) -> Data? {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: Registry.projectsDir, includingPropertiesForKeys: nil)) ?? []
        guard let url = dirs.lazy.map({ $0.appendingPathComponent("\(sessionId).jsonl") }).first(where: { fm.fileExists(atPath: $0.path) })
        else { return nil }
        var candidates: [(message: String, value: Data, lines: Int?)] = []
        for line in lines(of: url, containing: ["\"imagePasteIds\""]) {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let ids = obj["imagePasteIds"] as? [Int], let index = ids.firstIndex(of: p.number),
                  let message = obj["message"] as? [String: Any],
                  let blocks = message["content"] as? [[String: Any]] else { continue }
            let images = blocks.filter { $0["type"] as? String == "image" }
            guard index < images.count, let source = images[index]["source"] as? [String: Any],
                  let b64 = source["data"] as? String, let image = Data(base64Encoded: b64) else { continue }
            let text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: " ")
            candidates.append((text, image, nil))
        }
        return pick(candidates, p)
    }

    // MARK: Windows

    private static var windows: [(window: NSWindow, copy: CopyAction)] = []
    private static var closeObservers: [ObjectIdentifier: Any] = [:]

    private static func open(_ found: Found, _ p: Placeholder) {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = p.label.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let screen = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)

        let content: NSView
        let size: NSSize
        var pixels = ""
        switch found {
        case .text(let text):
            let scroll = NSTextView.scrollableTextView()
            let tv = scroll.documentView as! NSTextView
            tv.isEditable = false
            tv.isSelectable = true
            tv.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            tv.textContainerInset = NSSize(width: 10, height: 10)
            tv.string = text
            content = scroll
            size = NSSize(width: min(760, screen.width * 0.8), height: min(560, screen.height * 0.8))
        case .image, .imageFile:
            let image: NSImage? = {
                if case .image(let d) = found { return NSImage(data: d) }
                if case .imageFile(let f) = found { return NSImage(contentsOfFile: f) }
                return nil
            }()
            guard let image else { notFound(p, over: NSApp.keyWindow); return }
            let view = NSImageView()
            view.image = image
            view.imageScaling = .scaleProportionallyUpOrDown
            view.isEditable = false
            view.allowsCutCopyPaste = true
            content = view
            let px = image.representations.first.map { NSSize(width: $0.pixelsWide, height: $0.pixelsHigh) } ?? image.size
            // Show it at its point size on a Retina screen (pixels / scale), never bigger than most of the screen.
            let scale = NSScreen.main?.backingScaleFactor ?? 2
            var s = NSSize(width: max(px.width / scale, 200), height: max(px.height / scale, 120))
            let fit = min(1, screen.width * 0.85 / s.width, screen.height * 0.85 / s.height)
            s = NSSize(width: s.width * fit, height: s.height * fit)
            size = s
            pixels = "\(Int(px.width)) × \(Int(px.height)) pixels"
        }

        // A bar with Copy, so the text or picture can be taken out again.
        let copy = NSButton(title: "Copy", target: nil, action: nil)
        copy.bezelStyle = .rounded
        let action = CopyAction(found)
        copy.target = action
        copy.action = #selector(CopyAction.copyToClipboard)
        let note = NSTextField(labelWithString: {
            switch found {
            case .text(let t): return "\(t.filter { $0 == "\n" }.count + 1) lines · \(t.count) characters"
            default: return pixels
            }
        }())
        note.textColor = .secondaryLabelColor
        note.font = .systemFont(ofSize: 11)

        let root = NSView()
        for v in [content, copy, note] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(v) }
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: root.topAnchor),
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: copy.topAnchor, constant: -8),
            copy.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            copy.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
            note.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            note.centerYAnchor.constraint(equalTo: copy.centerYAnchor),
        ])
        window.contentView = root
        window.setContentSize(NSSize(width: size.width, height: size.height + 44))
        window.contentMinSize = NSSize(width: 260, height: 160)
        window.center()
        window.makeKeyAndOrderFront(nil)

        windows.append((window, action))
        let id = ObjectIdentifier(window)
        closeObservers[id] = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            windows.removeAll { $0.window === window }
            if let o = closeObservers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(o) }
        }
    }

    private final class CopyAction: NSObject {
        let found: Found
        init(_ found: Found) { self.found = found }
        @objc func copyToClipboard() {
            let pb = NSPasteboard.general
            pb.clearContents()
            switch found {
            case .text(let t): pb.setString(t, forType: .string)
            case .image(let d): if let i = NSImage(data: d) { pb.writeObjects([i]) }
            case .imageFile(let f): if let i = NSImage(contentsOfFile: f) { pb.writeObjects([i]) }
            }
        }
    }

    private static func notFound(_ p: Placeholder, over window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = "Can't find \(p.label)"
        alert.informativeText = p.kind == .text
            ? "Tabwise could not match this paste to text saved for this tab."
            : "Tabwise could not find this image in the session or on disk."
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }
}
