import Foundation
import SwiftTerm

/// Terminal menus without mouse support still accept arrow keys and Tab. Let the
/// agent complete the token so its own input buffer and cursor stay in sync.
enum SuggestionClick {
    static func keys(in terminal: Terminal, agent: Agent, row: Int, column: Int) -> String? {
        let cursor = terminal.getCursorLocation()
        guard row != cursor.y, abs(row - cursor.y) <= 16, column >= 0,
              let prompt = terminal.getLine(row: cursor.y) else { return nil }
        func text(_ line: BufferLine) -> String {
            line.translateToString(trimRight: true).replacingOccurrences(of: "\u{0}", with: " ")
        }
        let input = text(prompt).trimmingCharacters(in: .whitespaces)
        let prefix: String
        switch agent {
        case .codex: prefix = "› "
        case .claude: prefix = "❯ "
        case .antigravity: prefix = "> "
        case .deepseek: prefix = ""
        }
        guard input.hasPrefix(prefix + "/") else { return nil }
        let direction = row < cursor.y ? -1 : 1
        var entries: [(row: Int, start: Int, end: Int)] = []
        var selected: Int?
        var labelColumn: Int?
        for distance in 1...16 {
            let index = cursor.y + distance * direction
            guard index >= 0, index < terminal.rows, let line = terminal.getLine(row: index) else { break }
            let chars = Array(text(line))
            guard let first = chars.firstIndex(where: { !$0.isWhitespace }),
                  !"─━╌".contains(chars[first]) else {
                if entries.isEmpty && distance <= 2 { continue }
                break
            }
            let marked = "›❯>→".contains(chars[first]) && chars.indices.contains(first + 1) && chars[first + 1].isWhitespace
            guard let start = chars.indices.first(where: { $0 >= first + (marked ? 1 : 0) && !chars[$0].isWhitespace }),
                  start <= 6 else { continue } // wrapped description
            // Only aligned labels belong to one menu. In particular, don't count
            // surrounding conversation text as extra arrow presses.
            if let labelColumn, start != labelColumn { break }
            labelColumn = start
            if marked {
                // Codex uses the same glyph for old prompts and the highlighted menu item.
                if agent == .codex {
                    let style = line[first].attribute
                    let highlighted = style.style.contains(.inverse) ||
                        (style.bg != .defaultColor && style.bg != prompt[0].attribute.bg)
                    guard chars[first] == "›", highlighted else { break }
                }
                if selected != nil { break }
                selected = entries.count
            }
            let end = (chars.lastIndex(where: { !$0.isWhitespace }) ?? start) + 1
            entries.append((index, marked ? first : start, end))
        }
        guard let selected, let target = entries.firstIndex(where: { $0.row == row }),
              (entries[target].start..<entries[target].end).contains(column) else { return nil }
        let steps = (target - selected) * direction
        return String(repeating: steps < 0 ? "\u{1b}[A" : "\u{1b}[B", count: abs(steps)) + "\t"
    }
}
