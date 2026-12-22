import AppKit
import SwiftTerm

/// A terminal that accepts drops like Terminal.app: files paste as escaped paths (Claude Code turns image
/// paths into attached images), and raw image data is saved as a PNG first so it can be pasted the same way.
final class DropTerminalView: LocalProcessTerminalView {
    static let dropDir: URL = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Tabwise/drops")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private var highlight: NSView?
    /// Text pasted into this session, newest last. Claude shows a long paste only as "[Pasted text #3 +4 lines]",
    /// so to take a message out of its box (⌘↩ stacking) Tabwise puts the pasted text back in its place.
    private(set) var recentPastes: [String] = []

    private func remember(_ text: String) {
        let t = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard t.contains("\n") || t.count > 200 else { return }
        recentPastes.append(t)
        if recentPastes.count > 40 { recentPastes.removeFirst(recentPastes.count - 40) }
    }

    /// Image files that went into this session (pasted or dropped), newest last. Claude shows each as
    /// "[Image #2]"; to stack such a message Tabwise keeps the file and pastes its path again when it's sent.
    private(set) var recentImages: [String] = []

    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp"]

    private func rememberImages(_ paths: [String]) {
        recentImages += paths.filter { Self.imageExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
        if recentImages.count > 40 { recentImages.removeFirst(recentImages.count - 40) }
    }

    /// How a queued message holds an image: "[Image file: /escaped/path.png]".
    static let imageTokenPattern = #"\[Image file: ((?:\\.|[^\]\\])+)\]"#

    static func imageToken(_ path: String) -> String { "[Image file: \(escape(path))]" }

    /// `text` with each "[Pasted text #N +K lines]" replaced by what was pasted; nil if one can't be found.
    /// Placeholders are matched to pastes by line count, the newest paste going to the highest number.
    func expandPastes(_ text: String) -> String? {
        guard let text = expandImages(text), let text = expandCodexPastes(text) else { return nil }
        let re = try! NSRegularExpression(pattern: #"\[Pasted text #(\d+)(?: \+(\d+) lines?)?\]"#)
        let ns = text as NSString
        let found = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !found.isEmpty else { return text }
        var used = Set<Int>(), fill = [Int: String]() // match index -> pasted text
        let byNumber = found.indices.sorted {
            Int(ns.substring(with: found[$0].range(at: 1)))! > Int(ns.substring(with: found[$1].range(at: 1)))!
        }
        for i in byNumber {
            let r = found[i].range(at: 2)
            let lines = r.location == NSNotFound ? 0 : Int(ns.substring(with: r))!
            guard let j = recentPastes.indices.reversed().first(where: {
                !used.contains($0) && recentPastes[$0].filter { $0 == "\n" }.count == lines
            }) else { return nil }
            used.insert(j)
            fill[i] = recentPastes[j]
        }
        var out = text
        for i in found.indices.reversed() {
            out = (out as NSString).replacingCharacters(in: found[i].range, with: fill[i]!)
        }
        return out
    }
    /// Codex counts Unicode scalars and disambiguates repeated counts with " #2", " #3", …
    private func expandCodexPastes(_ text: String) -> String? {
        let ns = text as NSString
        let matches = PasteViewer.codexPattern.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var out = text
        var used = Set<Int>()
        for match in matches.reversed() {
            guard let count = Int(ns.substring(with: match.range(at: 1))),
                  let index = recentPastes.indices.reversed().first(where: {
                      !used.contains($0) && recentPastes[$0].unicodeScalars.count == count
                  }) else { return nil }
            used.insert(index)
            out = (out as NSString).replacingCharacters(in: match.range, with: recentPastes[index])
        }
        return out
    }

    /// `text` with each "[Image #N]" replaced by an image token for the file behind it (the newest image going
    /// to the highest number); nil if one can't be found (an image from before Tabwise started, or gone).
    private func expandImages(_ text: String) -> String? {
        let re = try! NSRegularExpression(pattern: #"\[Image #(\d+)\]"#)
        let ns = text as NSString
        let found = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !found.isEmpty else { return text }
        let byNumber = found.indices.sorted {
            Int(ns.substring(with: found[$0].range(at: 1)))! > Int(ns.substring(with: found[$1].range(at: 1)))!
        }
        var fill = [Int: String](), next = recentImages.count - 1
        for i in byNumber {
            while next >= 0, !FileManager.default.fileExists(atPath: recentImages[next]) { next -= 1 }
            guard next >= 0 else { return nil }
            fill[i] = Self.imageToken(recentImages[next])
            next -= 1
        }
        var out = text
        for i in found.indices.reversed() {
            out = (out as NSString).replacingCharacters(in: found[i].range, with: fill[i]!)
        }
        return out
    }

    /// Types a queued message back in: its text as pastes, and each image token as the image's path pasted
    /// alone (as a drop does), which Claude turns into an attached image. Calls `done` once all of it is in.
    func insertQueued(_ text: String, done: @escaping () -> Void = {}) {
        let re = try! NSRegularExpression(pattern: Self.imageTokenPattern)
        let ns = text as NSString
        var parts: [(isImage: Bool, text: String)] = [], at = 0
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            if m.range.location > at { parts.append((false, ns.substring(with: NSRange(location: at, length: m.range.location - at)))) }
            parts.append((true, ns.substring(with: m.range(at: 1)) + " "))
            at = m.range.location + m.range.length
        }
        if at < ns.length { parts.append((false, ns.substring(from: at))) }
        guard parts.contains(where: \.isImage) else { insert(text, submit: false); done(); return }
        func step(_ i: Int) {
            guard i < parts.count else { done(); return }
            var piece = parts[i].text
            // The path is already escaped; text right after an image loses the space the token stood in for.
            if !parts[i].isImage, i > 0, parts[i - 1].isImage, piece.hasPrefix(" ") { piece.removeFirst() }
            if !piece.isEmpty { pasteText(piece) }
            // Claude reads the image file before it shows it; give it time, so what comes next lands after it.
            DispatchQueue.main.asyncAfter(deadline: .now() + (parts[i].isImage ? 0.8 : 0.2)) { step(i + 1) }
        }
        step(0)
        if !isHidden { window?.makeFirstResponder(self) }
    }

    /// Set by the owning tab: true while Claude Code (not just a shell) is running in this terminal.
    var claudeActive: () -> Bool = { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL, .png, .tiff])
        // Links (and file paths) underline on hover and open with a plain click, not only ⌘-click.
        linkHighlightMode = .hover
        _ = Self.deleteWordMonitor
        _ = Self.returnMonitor
        _ = Self.ownerMonitor
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// ⌘⌫ and ⌥⌫ delete the previous word (repeating while held), like a Mac text field. Sent as ⌃W,
    /// which Claude Code's input box and the shell both treat as "delete word". SwiftTerm's keyDown
    /// can't be overridden, so a local key monitor catches them before the terminal does.
    private static let deleteWordMonitor: Any? = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard event.keyCode == 51, mods == .command || mods == .option, // Delete (backspace)
              let terminal = event.window?.firstResponder as? DropTerminalView else { return event }
        terminal.send(txt: "\u{17}")
        return nil
    }

    // Use the focused terminal, including the second pane of a split.
    var queueReturn: () -> Bool = { false }

    /// Set by the owning tab: Return was pressed here. True when the model router took the message over (it
    /// restarts the agent on another model and sends the message itself), so the key must not reach the agent.
    var routeReturn: () -> Bool = { false }

    /// Plain Return goes past the model router first. Not while an input method is composing: there Return
    /// only confirms the word.
    private static let returnMonitor: Any? = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard event.keyCode == 36 || event.keyCode == 76,
              let terminal = event.window?.firstResponder as? DropTerminalView, !terminal.hasMarkedText() else { return event }
        if mods == .command {
            if event.isARepeat { return nil }
            return terminal.queueReturn() ? nil : event
        }
        guard mods.isEmpty, !event.isARepeat else { return event }
        return terminal.routeReturn() ? nil : event
    }

    // MARK: Session IDs as links

    /// Set by the store: whether a session ID belongs to a session Tabwise can open, and opening it.
    static var knowsSession: (String) -> Bool = { _ in false }
    static var openSession: (String) -> Void = { _ in }

    private static let sessionIdPattern = try! NSRegularExpression(
        pattern: "(?<![0-9A-Fa-f-])[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(?![0-9A-Fa-f-])")

    /// The width and height of one character cell. SwiftTerm keeps its own private; the optimal frame is
    /// exactly that cell size times the grid (plus the scroller on the width, so the width comes from the font).
    private var cellSize: CGSize? {
        let t = getTerminal()
        guard t.rows > 0, t.cols > 0 else { return nil }
        let height = getOptimalFrameSize().height / CGFloat(t.rows)
        // As SwiftTerm measures it: the advance of "W", snapped to the pixel grid.
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let width = (font.advancement(forGlyph: font.glyph(withName: "W")).width * scale).rounded() / scale
        return height > 0 && width > 0 ? CGSize(width: width, height: height) : nil
    }

    /// The known session ID under a point in the view, if there is one.
    func sessionId(at point: NSPoint) -> String? {
        guard let cell = cellSize else { return nil }
        let t = getTerminal()
        let row = Int((frame.height - point.y) / cell.height)
        let col = Int(point.x / cell.width)
        guard row >= 0, row < t.rows, let line = t.getLine(row: row) else { return nil }
        let text = line.translateToString(trimRight: true)
        let ns = text as NSString
        for match in Self.sessionIdPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            // Columns before the ID: count characters, so wide ones before it would only shift it a little.
            let start = (ns.substring(to: match.range.location) as String).count
            guard col >= start - 1, col <= start + match.range.length else { continue }
            let id = ns.substring(with: match.range)
            return Self.knowsSession(id) ? id : nil
        }
        return nil
    }

    /// Set by the owning tab: the Claude session ID, to find what was pasted in it.
    var sessionIdForPastes: () -> String? = { nil }

    /// The "[Pasted text #N +K lines]" or "[Image #N]" under a point in the view, if there is one. Forgiving, so it
    /// doesn't take a pixel-exact click: two columns either side count, and so does the nearer row above or below.
    func pastePlaceholder(at point: NSPoint) -> PasteViewer.Placeholder? {
        guard let cell = cellSize else { return nil }
        let y = (frame.height - point.y) / cell.height
        let row = Int(y), col = Int(point.x / cell.width)
        let neighbour = y - CGFloat(row) < 0.5 ? row - 1 : row + 1
        return placeholder(row: row, col: col, slack: 2) ?? placeholder(row: neighbour, col: col, slack: 2)
    }

    private func placeholder(row: Int, col: Int, slack: Int) -> PasteViewer.Placeholder? {
        let t = getTerminal()
        guard row >= 0, row < t.rows, let line = t.getLine(row: row) else { return nil }
        // Claude Code often skips over a gap instead of printing a space, which leaves an empty cell ("\0"):
        // "[Image\0#2]". Read those as spaces (one for one, so columns still line up).
        let text = line.translateToString(trimRight: true).replacingOccurrences(of: "\0", with: " ")
        let ns = text as NSString
        let all = PasteViewer.pattern.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for m in PasteViewer.codexPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let start = ns.substring(to: m.range.location).count
            if (start - slack..<start + m.range.length + slack).contains(col),
               let count = Int(ns.substring(with: m.range(at: 1))) {
                return .init(kind: .text, number: 0, lines: nil, label: ns.substring(with: m.range),
                             characterCount: count, context: "")
            }
        }
        // Columns: one character per cell, so the column is the character count before the placeholder.
        let spans = all.map { m -> (NSTextCheckingResult, Int, Int) in
            let start = (ns.substring(to: m.range.location) as String).count
            return (m, start, start + m.range.length)
        }
        // The one the click is in, else the nearest within the slack.
        func distance(_ s: (NSTextCheckingResult, Int, Int)) -> Int { col < s.1 ? s.1 - col : col >= s.2 ? col - s.2 + 1 : 0 }
        guard let hit = spans.filter({ distance($0) <= slack }).min(by: { distance($0) < distance($1) }) else { return nil }
        let match = hit.0
        let lines = match.range(at: 3).location == NSNotFound ? nil : Int(ns.substring(with: match.range(at: 3)))
        // The rest of the row (without the placeholders and the prompt mark) tells two "#1"s apart.
        var context = text
        for m in all.reversed() { context = (context as NSString).replacingCharacters(in: m.range, with: " ") }
        context = context.trimmingCharacters(in: CharacterSet(charactersIn: " >❯│⎿").union(.whitespaces))
        return PasteViewer.Placeholder(kind: ns.substring(with: match.range(at: 1)) == "Image" ? .image : .text,
                                       number: Int(ns.substring(with: match.range(at: 2)))!, lines: lines,
                                       label: ns.substring(with: match.range), context: context)
    }

    var suggestionAgent: Agent?

    private func suggestionKeys(at point: NSPoint) -> String? {
        guard let agent = suggestionAgent, claudeActive(), atBottom, !hasMarkedText(),
              !allowMouseReporting || getTerminal().mouseMode == .off, let cell = cellSize else { return nil }
        return SuggestionClick.keys(in: getTerminal(), agent: agent,
                                    row: Int((frame.height - point.y) / cell.height), column: Int(point.x / cell.width))
    }

    private var clickStart: NSPoint?
    private var linkTracking: NSTrackingArea?
    private var pointing = false

    override func mouseDown(with event: NSEvent) {
        takeBack()
        let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        clickStart = plain && event.clickCount == 1 ? convert(event.locationInWindow, from: nil) : nil
        super.mouseDown(with: event)
    }

    /// A plain click (not a drag or a double-click) on a session ID resumes that session in a tab, or switches
    /// to its tab when it's already open; on a pasted-text or image placeholder it shows what was pasted.
    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        let point = convert(event.locationInWindow, from: nil)
        defer { clickStart = nil }
        guard let start = clickStart else { return }
        let moved = hypot(point.x - start.x, point.y - start.y)
        guard moved < 4, !selectionActive else {
            // A hand that shifts a little while clicking still means a click on a placeholder (it isn't text
            // you'd select a few pixels of); a real drag selects as usual.
            if moved < 8, let p = pastePlaceholder(at: start) {
                selectNone()
                PasteViewer.show(p, sessionId: sessionIdForPastes(), recentPastes: recentPastes, recentImages: recentImages, over: window)
            }
            return
        }
        if let keys = suggestionKeys(at: point) {
            send(txt: keys)
            return
        }
        if let id = sessionId(at: point) { Self.openSession(id); return }
        if let p = pastePlaceholder(at: point) {
            PasteViewer.show(p, sessionId: sessionIdForPastes(), recentPastes: recentPastes, recentImages: recentImages, over: window)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let linkTracking { removeTrackingArea(linkTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: hoverOwner, userInfo: nil)
        addTrackingArea(area)
        linkTracking = area
    }

    /// The pointing hand over a session ID or a paste placeholder. SwiftTerm's own mouseMoved can't be overridden, so a separate
    /// tracking area reports the pointer here.
    private lazy var hoverOwner = HoverOwner { [weak self] event, inside in
        guard let self else { return }
        let point = self.convert(event.locationInWindow, from: nil)
        let over = inside && (self.sessionId(at: point) != nil || self.pastePlaceholder(at: point) != nil || self.suggestionKeys(at: point) != nil)
        if over { NSCursor.pointingHand.set() } else if self.pointing { NSCursor.iBeam.set() }
        self.pointing = over
    }

    final class HoverOwner: NSResponder {
        let moved: (NSEvent, Bool) -> Void
        init(_ moved: @escaping (NSEvent, Bool) -> Void) { self.moved = moved; super.init() }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
        override func mouseMoved(with event: NSEvent) { moved(event, true) }
        override func mouseExited(with event: NSEvent) { moved(event, false) }
    }

    /// The view shows the live bottom of the terminal, not an earlier part you scrolled back to.
    var atBottom: Bool { !canScroll || scrollPosition >= 1 }

    private var repaintScheduled = false

    /// SwiftTerm only repaints the rows it thinks changed, and Claude Code's in-place redraws (the
    /// slash-command list above the input box) can leave rows showing stale text. Once output settles,
    /// repaint the whole visible screen, which is cheap at most once per burst.
    override func dataReceived(slice: ArraySlice<UInt8>) {
        super.dataReceived(slice: slice)
        record(slice)
        guard !repaintScheduled, !isHidden else { return }
        repaintScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            self.repaintScheduled = false
            self.needsDisplay = true
        }
    }

    override var isHidden: Bool {
        didSet { if !isHidden, oldValue { needsDisplay = true } } // switching back to a tab
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard canAccept(sender.draggingPasteboard) else { return [] }
        showHighlight(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        canAccept(sender.draggingPasteboard) ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { showHighlight(false) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        showHighlight(false)
        let paths = Self.paths(from: sender.draggingPasteboard)
        guard !paths.isEmpty else { return false }
        pastePaths(paths)
        window?.makeFirstResponder(self)
        return true
    }

    /// ⌘V: text pastes as usual; copied Finder files paste as paths; a clipboard image goes to Claude via
    /// Ctrl+V (Claude Code's own image paste), or is saved as a PNG and pasted as a path in a plain shell.
    override func paste(_ sender: Any) {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            pastePaths(urls.map(\.path))
            return
        }
        let hasImage = pb.availableType(from: [.png, .tiff]) != nil
        if hasImage && pb.string(forType: .string) == nil {
            if upload != nil {
                pastePaths(Self.paths(from: pb)) // the clipboard there doesn't have it
            } else if claudeActive() {
                rememberImages(Self.paths(from: pb)) // a copy, to paste again if the message is stacked
                send(txt: "\u{16}") // Ctrl+V
            } else {
                let paths = Self.paths(from: pb)
                if !paths.isEmpty { pasteText(paths.map(Self.escape).joined(separator: " ") + " ") }
            }
            return
        }
        if let text = pb.string(forType: .string) { remember(text) }
        super.paste(sender)
    }

    // MARK: Viewers on other computers (see Live)

    private var viewers: [LiveConnection] = []
    /// The latest output, so a viewer that joins gets the screen and some history.
    private var replay = Data()
    private var replayTrimmed = false
    /// The grid follows a viewer's window, not this one's, until you click or type here.
    private var fitted = false

    private func record(_ slice: ArraySlice<UInt8>) {
        replay.append(contentsOf: slice)
        if replay.count > 1 << 20 {
            var tail = Data(replay.suffix(512 << 10))
            if let line = tail.firstIndex(of: 10) { tail = Data(tail[line...]) } // not from the middle of a sequence
            replay = tail
            replayTrimmed = true
        }
        if !viewers.isEmpty { let data = Data(slice); viewers.forEach { $0.send(data) } }
    }

    /// The tab starts over: earlier output no longer says anything about the screen.
    func forgetOutput() {
        replay = Data()
        replayTrimmed = false
        viewers.forEach { $0.send(Data("\u{1b}c".utf8)) }
    }

    func addViewer(_ c: LiveConnection) {
        let t = getTerminal()
        var start = "\u{1b}c", end = ""
        if replayTrimmed { // modes set long ago, before what's kept
            if t.isCurrentBufferAlternate { start += "\u{1b}[?1049h" }
            if t.bracketedPasteMode { end += "\u{1b}[?2004h" }
            if t.applicationCursor { end += "\u{1b}[?1h" }
            switch t.mouseMode {
            case .off: break
            case .anyEvent: end += "\u{1b}[?1003h\u{1b}[?1006h"
            case .buttonEventTracking: end += "\u{1b}[?1002h\u{1b}[?1006h"
            default: end += "\u{1b}[?1000h\u{1b}[?1006h"
            }
        }
        c.send(Data(start.utf8) + replay + Data(end.utf8))
        viewers.append(c)
        // The agent redraws when the size changes: make sure it does, even for a window of the same size.
        if let size = c.size, (size.cols, size.rows) == (t.cols, t.rows) { setGrid(size.cols, max(5, size.rows - 1)) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self, weak c] in if let c { self?.fit(c) } }
    }

    func removeViewer(_ c: LiveConnection) {
        viewers.removeAll { $0 === c }
        if viewers.isEmpty { takeBack() }
    }

    func dropViewers() { viewers.forEach { $0.finish() }; viewers = []; takeBack() }

    func fit(_ c: LiveConnection) {
        guard let size = c.size, viewers.contains(where: { $0 === c }) else { return }
        setGrid(min(max(size.cols, 20), 1000), min(max(size.rows, 5), 500))
    }

    private func setGrid(_ cols: Int, _ rows: Int) {
        let t = getTerminal()
        fitted = true
        guard t.cols != cols || t.rows != rows else { return }
        t.resize(cols: cols, rows: rows)
        sizeChanged(source: self, newCols: cols, newRows: rows)
        needsDisplay = true
    }

    func takeBack() {
        guard fitted else { return }
        fitted = false
        super.setFrameSize(frame.size)
    }

    override func setFrameSize(_ newSize: NSSize) {
        if fitted, newSize == frame.size { return }
        fitted = false
        super.setFrameSize(newSize)
    }

    /// Which other computer's Tabwise typed here last; nil once you type on this one.
    var typingViewer: UUID?
    /// When you last pressed a key here.
    private(set) var lastKey = Date.distantPast

    private static let ownerMonitor: Any? = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        if let terminal = event.window?.firstResponder as? DropTerminalView {
            terminal.takeBack()
            terminal.typingViewer = nil
            terminal.lastKey = Date()
        }
        return event
    }

    // MARK: Files for a session on another computer

    /// Set while the session runs on another computer: copies files there and answers with their paths there.
    var upload: (([String], @escaping ([String]) -> Void) -> Void)?

    private func pastePaths(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        guard let upload else {
            rememberImages(paths)
            pasteText(paths.map(Self.escape).joined(separator: " ") + " ")
            return
        }
        upload(paths) { [weak self] there in
            if there.isEmpty { NSSound.beep() } else { self?.pasteText(there.map(Self.escape).joined(separator: " ") + " ") }
        }
    }

    private func canAccept(_ pb: NSPasteboard) -> Bool {
        pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            || pb.availableType(from: [.png, .tiff]) != nil
    }

    static func paths(from pb: NSPasteboard) -> [String] {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return urls.map(\.path)
        }
        // Image with no file behind it (e.g. dragged from a browser): save it so Claude can read it.
        guard let image = NSImage(pasteboard: pb),
              let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return [] }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = dropDir.appendingPathComponent("image-\(stamp)-\(UUID().uuidString.prefix(4)).png")
        guard (try? png.write(to: url)) != nil else { return [] }
        return [url.path]
    }

    /// Backslash-escape like Terminal.app does, so spaces and quotes in paths survive.
    static func escape(_ path: String) -> String {
        var out = ""
        for ch in path {
            if ch.isLetter || ch.isNumber || "/._-+,@%:~".contains(ch) { out.append(ch) } else { out += "\\\(ch)" }
        }
        return out
    }

    /// Types `text` into the session as a paste; with `submit`, presses Return afterwards
    /// (slightly later, so the TUI sees it as a keypress rather than part of the paste).
    func insert(_ text: String, submit: Bool) {
        pasteText(text)
        if submit {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.send(txt: "\r") }
        }
        if !isHidden { window?.makeFirstResponder(self) }
    }

    private func pasteText(_ text: String) {
        remember(text)
        let bracketed = getTerminal().bracketedPasteMode
        let payload = bracketed ? "\u{1b}[200~" + text + "\u{1b}[201~" : text
        send(txt: payload)
    }

    private func showHighlight(_ on: Bool) {
        if on, highlight == nil {
            let v = NSView(frame: bounds)
            v.autoresizingMask = [.width, .height]
            v.wantsLayer = true
            v.layer?.borderWidth = 2
            v.layer?.borderColor = NSColor.controlAccentColor.cgColor
            v.layer?.cornerRadius = 6
            v.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.06).cgColor
            addSubview(v)
            highlight = v
        } else if !on {
            highlight?.removeFromSuperview()
            highlight = nil
        }
    }
}
