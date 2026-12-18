import Foundation
import SwiftTerm

/// Reads what you've typed (but not sent) in Claude Code's input box straight off the terminal screen,
/// so it can be saved and typed back after a restart or crash.
enum DraftReader {
    /// Screen rows as (text, per-character dim/placeholder flags).
    private static func rows(_ t: Terminal) -> [(text: [Character], faint: [Bool])] {
        (0..<t.rows).map { r in
            guard let line = t.getLine(row: r) else { return ([], []) }
            var chars: [Character] = [], faint: [Bool] = []
            for c in 0..<min(line.count, t.cols) {
                let cd = line[c]
                let ch = t.getCharacter(for: cd)
                chars.append(ch == "\u{0}" ? " " : ch) // empty cells
                faint.append(isFaint(cd.attribute))
            }
            return (chars, faint)
        }
    }

    /// Placeholder hints are drawn dim or in grey.
    private static func isFaint(_ a: Attribute) -> Bool {
        if a.style.contains(.dim) { return true }
        switch a.fg {
        case .ansi256(let code): return code == 8 || code == 242 || code == 244 || code == 245 || code == 246 || (232...250).contains(code)
        case .trueColor(let r, let g, let b):
            let spread = max(r, g, b) - min(r, g, b)
            return spread < 16 && Int(r) < 170 // grey, not white
        default: return false
        }
    }

    /// A horizontal border line. It may carry a label, e.g. a renamed session shows "──── my-name ─".
    private static func isRule(_ chars: [Character]) -> Bool {
        let isLine: (Character) -> Bool = { $0 == "─" || $0 == "━" || $0 == "╌" }
        let s = chars.filter { $0 != " " }
        guard let first = s.first, let last = s.last, isLine(first), isLine(last) else { return false }
        return s.filter(isLine).count > max(10, s.count * 2 / 3)
    }

    /// Input box: a rule line, then "❯ text…", continuation lines, then another rule line.
    private static func inputBox(_ screen: [(text: [Character], faint: [Bool])]) -> (top: Int, bottom: Int)? {
        guard let bottom = screen.indices.reversed().first(where: { i in
            isRule(screen[i].text) && i > 1 && screen[..<i].contains(where: { isRule($0.text) })
        }) else { return nil }
        guard let top = screen.indices[..<bottom].reversed().first(where: { isRule(screen[$0].text) }), bottom - top >= 2
        else { return nil }
        return (top, bottom)
    }

    /// Whether Claude's last turn stopped without finishing: its last "⏺" block above the input box is an
    /// "API Error: …" (e.g. "Your computer went to sleep mid-response"), or the turn shows "Interrupted".
    static func turnFailed(_ terminal: Terminal) -> Bool {
        let screen = rows(terminal)
        guard let box = inputBox(screen) else { return false }
        let lines = screen[..<box.top].map { String($0.text).trimmingCharacters(in: .whitespaces) }
        guard let last = lines.lastIndex(where: { $0.hasPrefix("⏺") }) else { return false }
        let compact = { (s: String) in s.replacingOccurrences(of: " ", with: "") }
        return compact(lines[last]).hasPrefix("⏺APIError")
            || lines[last...].contains { compact($0).hasPrefix("⎿Interrupted") }
    }

    /// How many screen lines the text in the box takes (Claude, Antigravity); nil when no box is on screen.
    static func lineCount(_ terminal: Terminal) -> Int? {
        inputBox(rows(terminal)).map { $0.bottom - $0.top - 1 }
    }

    /// The unsent text in the input box, "" when it's empty, nil when no input box is on screen.
    static func read(_ terminal: Terminal) -> String? {
        let screen = rows(terminal)
        guard let (top, bottom) = inputBox(screen) else { return nil }
        var lines: [String] = []
        var widths: [Int] = []
        for i in (top + 1)..<bottom {
            let (chars, faint) = screen[i]
            var start = 0
            if i == top + 1 {
                guard let p = chars.firstIndex(where: { $0 != " " }), chars[p] == "❯" || chars[p] == ">" else { return nil }
                start = p + 1
            } else {
                start = min(2, chars.count)
            }
            var text = ""
            for j in start..<chars.count where !faint[j] { text.append(chars[j]) }
            lines.append(text)
            widths.append(chars.count)
        }
        // Rejoin Claude's visual wrapping: a nearly full line continues on the next one.
        var out = ""
        for (k, raw) in lines.enumerated() {
            let line = k == 0 ? raw.trimmingCharacters(in: .whitespaces) : raw.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
            if k == 0 { out = line; continue }
            let prev = lines[k - 1].replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
            let soft = prev.count >= widths[k - 1] - 14
            out += soft ? " " + line.trimmingCharacters(in: .whitespaces) : "\n" + line
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Codex's message box has no frame: "› text" at the left edge, further lines indented under it, then an
    /// empty line. Its menus mark the chosen row with the same "›" ("› 1. Update now"), so the box only counts
    /// when the cursor is in it. "" when it's empty (the hint in it is dim), nil when it isn't on screen.
    static func readCodex(_ terminal: Terminal) -> String? {
        let screen = rows(terminal)
        let cursor = terminal.getCursorLocation()
        guard let box = codexBox(screen, cursorRow: cursor.y) else { return nil }
        let top = box.lowerBound
        var out = ""
        for i in box {
            let (chars, faint) = screen[i]
            var line = ""
            // Codex colors slash arguments grey, just like placeholder text.
            // Characters already behind the cursor in a command are real input.
            let command = i == top && i == cursor.y && chars.count > 2 && chars[2] == "/"
            for j in min(2, chars.count)..<chars.count where !faint[j] || (command && j < cursor.x) {
                line.append(chars[j])
            }
            line = line.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
            if i == top { out = line; continue }
            // A line broken by the box's width continues the sentence; one you broke yourself starts a new line.
            let previous = out.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? ""
            let word = line.split(separator: " ").first.map(String.init) ?? ""
            let wrapped = previous.count + 1 + word.count > terminal.cols - 4
            out += (wrapped ? " " : "\n") + line
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// DeepSeek (exp-code, built on pi): a rule line, the text at the left edge with no prompt sign, another rule
    /// line, with the cursor inside. While it works the top rule carries "⠋ Working (escape to interrupt)".
    static func readPi(_ terminal: Terminal) -> String? {
        let screen = rows(terminal)
        guard let box = piBox(screen, cursorRow: terminal.getCursorLocation().y) else { return nil }
        var out = ""
        for i in box {
            let (chars, faint) = screen[i]
            var line = ""
            for j in 0..<chars.count where !faint[j] { line.append(chars[j]) }
            line = line.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
            if i == box.lowerBound { out = line; continue }
            let previous = out.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? ""
            let word = line.split(separator: " ").first.map(String.init) ?? ""
            let wrapped = previous.count + 1 + word.count > terminal.cols - 2
            out += (wrapped ? " " : "\n") + line
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func piBox(_ screen: [(text: [Character], faint: [Bool])], cursorRow: Int) -> ClosedRange<Int>? {
        guard let (top, bottom) = inputBox(screen), (top + 1..<bottom).contains(cursorRow) else { return nil }
        return (top + 1)...(bottom - 1)
    }

    static func piLineCount(_ terminal: Terminal) -> Int? {
        piBox(rows(terminal), cursorRow: terminal.getCursorLocation().y)?.count
    }

    private static func codexBox(_ screen: [(text: [Character], faint: [Bool])], cursorRow: Int) -> ClosedRange<Int>? {
        let isBlank: (Int) -> Bool = { screen[$0].text.allSatisfy { $0 == " " } }
        guard let top = screen.indices.last(where: { i in
            let t = screen[i].text
            return t.first == "›" && (t.count < 2 || t[1] == " ")
        }) else { return nil }
        var bottom = top
        // A blank line before the cursor belongs to the draft. Below it, a blank separates the footer.
        while bottom + 1 < screen.count, bottom < cursorRow || !isBlank(bottom + 1),
              screen[bottom + 1].text.prefix(2).allSatisfy({ $0 == " " }) {
            bottom += 1
        }
        return (top...bottom).contains(cursorRow) ? top...bottom : nil
    }

    /// How many screen lines the text in Codex's box takes; nil when the box isn't on screen.
    static func codexLineCount(_ terminal: Terminal) -> Int? {
        codexBox(rows(terminal), cursorRow: terminal.getCursorLocation().y)?.count
    }

    /// Debug aid: the screen with faint characters marked, written when TABWISE_DEBUG_DRAFTS is set (`all`: every
    /// row down to the last one with text; else the bottom rows, where Claude's box is).
    static func dump(_ terminal: Terminal, all: Bool = false) -> String {
        var screen = rows(terminal)
        if all { while let last = screen.last, last.text.allSatisfy({ $0 == " " }) { screen.removeLast() } }
        return (all ? screen[...] : screen.suffix(14)).map { row in
            String(row.text) + "\n" + String(row.faint.map { $0 ? "·" : " " })
        }.joined(separator: "\n")
    }
}

/// What's typed in an agent's message box, read off the screen: "" when the box is empty, nil when it isn't
/// on screen (a menu, a question, a startup screen).
enum InputBox {
    static func read(_ agent: Agent, _ terminal: Terminal) -> String? {
        switch agent {
        // Antigravity frames its box the way Claude does: a line, "> text", a line.
        case .claude, .antigravity: return DraftReader.read(terminal)
        case .codex: return DraftReader.readCodex(terminal)
        case .deepseek: return DraftReader.readPi(terminal)
        }
    }

    /// Whether the box surely shows all of the message. One that fills much of the screen may be showing only
    /// part of a longer text.
    static func showsAll(_ agent: Agent, _ terminal: Terminal) -> Bool {
        let lines: Int?
        switch agent {
        case .codex: lines = DraftReader.codexLineCount(terminal)
        case .deepseek: lines = DraftReader.piLineCount(terminal)
        case .claude, .antigravity: lines = DraftReader.lineCount(terminal)
        }
        return lines.map { $0 <= max(3, terminal.rows / 2) } ?? false
    }

    /// Whether the message can be sent again from what the screen shows. Pasted blocks and images appear only
    /// as placeholders ("[Pasted text #1 +20 lines]", "[Image #1]"), and a command for the agent itself ("/…",
    /// "!…", "$…") or a name still being completed ("@src/…") must reach the agent as typed.
    static func resendable(_ text: String) -> Bool {
        guard let first = text.first, !"/!#$".contains(first) else { return false }
        if text.range(of: #"\[(Pasted text|Image|Pasted [Cc]ontent|Attachment)[^\]]*\]"#, options: .regularExpression) != nil { return false }
        if let last = text.split(whereSeparator: \.isWhitespace).last, last.hasPrefix("@") || last.hasPrefix("/") { return false }
        return true
    }
}
