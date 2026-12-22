import Foundation

/// "Continue in New Session → Summary": a readable record of a conversation for a new session to start from.
/// It holds what you and the agent wrote (no tool output), the agent's own summary of the part it already
/// compacted, and the files it changed, so any agent can pick up another one's work.
enum Handoff {
    struct Message: Equatable { let user: Bool; let text: String }
    struct Record {
        /// Your first message: usually what the whole conversation is about.
        var request: String?
        /// The agent's latest summary of everything before `messages` (it compacts long conversations).
        var summary: String?
        var messages: [Message] = []
        var files: [String] = []
        var isEmpty: Bool { request == nil && messages.isEmpty && summary == nil }

        mutating func add(user: Bool, _ raw: String) {
            guard let text = Handoff.clean(raw) else { return }
            if user, request == nil { request = text }
            messages.append(Message(user: user, text: text))
        }
        mutating func compacted(_ text: String?) {
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
            summary = text
            messages = []
        }
        /// Puts the conversation this one was copied from in front, unless it already holds it.
        mutating func continues(_ parent: Record) {
            guard !parent.isEmpty, request != parent.request else { return }
            request = parent.request ?? request
            files = parent.files + files.filter { !parent.files.contains($0) }
            guard summary == nil else { return } // already sums up everything before
            summary = parent.summary
            messages = parent.messages + messages
        }
        mutating func changed(_ path: String) { if !files.contains(path) { files.append(path) } }
    }

    static func transcript(_ agent: Agent, sessionId: String, cwd: String) -> URL? {
        guard agent == .claude else { return AgentSessions.file(agent, sessionId: sessionId, cwd: cwd) }
        let dirs = (try? FileManager.default.contentsOfDirectory(at: Registry.projectsDir, includingPropertiesForKeys: nil)) ?? []
        return dirs.lazy.map { $0.appendingPathComponent("\(sessionId).jsonl") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: Reading

    /// The conversation a Codex one was copied from, and when (from the file's first line).
    static func forkParent(_ url: URL) -> (id: String, at: String)? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let obj = try? JSONSerialization.jsonObject(with: data.prefix { $0 != 0x0A }) as? [String: Any],
              let payload = obj["payload"] as? [String: Any], let id = payload["forked_from_id"] as? String,
              let at = payload["timestamp"] as? String else { return nil }
        return (id, at)
    }

    /// `until`: leave out what came after this time (ISO 8601 in UTC, as Codex writes it, so it sorts as text).
    static func read(_ agent: Agent, url: URL, until: String? = nil) -> Record {
        var record = Record()
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return record }
        // Transcripts reach many MB, nearly all of it tool output: parse only lines that can matter.
        let words: [String] = switch agent {
        case .claude: ["\"type\":\"user\"", "\"type\":\"assistant\"", "\"queued_command\""]
        case .codex: ["\"response_item\"", "\"compacted\""]
        case .antigravity: ["\"USER_INPUT\"", "\"PLANNER_RESPONSE\""]
        case .deepseek: ["\"message\"", "\"compaction\""]
        }
        let markers = words.map { Data($0.utf8) }
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
            let line = data[start..<end]
            start = end < data.endIndex ? data.index(after: end) : end
            guard markers.contains(where: { line.range(of: $0) != nil }) else { continue }
            autoreleasepool {
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
                if let until, let at = obj["timestamp"] as? String, at > until { return }
                switch agent {
                case .claude: claude(obj, into: &record)
                case .codex: codex(obj, into: &record)
                case .antigravity: antigravity(obj, into: &record)
                case .deepseek: deepseek(obj, into: &record)
                }
            }
        }
        return record
    }

    private static func text(_ content: Any?, separator: String = "\n") -> String {
        if let s = content as? String { return s }
        return (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: separator)
    }

    private static func claude(_ obj: [String: Any], into record: inout Record) {
        guard obj["isSidechain"] as? Bool != true else { return }
        let message = obj["message"] as? [String: Any]
        switch obj["type"] as? String {
        case "user":
            let said = text(message?["content"])
            if obj["isCompactSummary"] as? Bool == true { record.compacted(said) }
            else if obj["isMeta"] as? Bool != true { record.add(user: true, said) }
        case "assistant":
            let parts = message?["content"] as? [[String: Any]] ?? []
            record.add(user: false, text(parts.filter { $0["type"] as? String == "text" }))
            for part in parts where ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(part["name"] as? String ?? "") {
                let input = part["input"] as? [String: Any]
                if let path = (input?["file_path"] ?? input?["notebook_path"]) as? String { record.changed(path) }
            }
        case "attachment": // a message you sent while Claude was working
            guard let a = obj["attachment"] as? [String: Any], a["type"] as? String == "queued_command",
                  a["commandMode"] as? String ?? "prompt" == "prompt" else { return }
            record.add(user: true, text(a["prompt"]))
        default: break
        }
    }

    private static func codex(_ obj: [String: Any], into record: inout Record) {
        guard let payload = obj["payload"] as? [String: Any] else { return }
        if obj["type"] as? String == "compacted" { record.compacted(payload["message"] as? String); return }
        guard obj["type"] as? String == "response_item" else { return }
        if payload["type"] as? String == "message", let role = payload["role"] as? String, role == "user" || role == "assistant" {
            let said = text(payload["content"])
            // Codex sends its own context as user messages too; those start with a tag.
            if role == "user", said.hasPrefix("<") || said.hasPrefix("# AGENTS.md") { return }
            record.add(user: role == "user", said)
        } else if let input = (payload["input"] ?? payload["arguments"]) as? String, input.contains("*** ") {
            for line in input.replacingOccurrences(of: "\\n", with: "\n").split(separator: "\n") {
                for mark in ["*** Update File: ", "*** Add File: "] where line.hasPrefix(mark) {
                    record.changed(String(line.dropFirst(mark.count)).trimmingCharacters(in: .whitespaces))
                }
            }
        }
    }

    private static func antigravity(_ obj: [String: Any], into record: inout Record) {
        guard var said = obj["content"] as? String else { return }
        switch obj["type"] as? String {
        case "USER_INPUT":
            guard obj["source"] as? String == "USER_EXPLICIT" else { return }
            if let a = said.range(of: "<USER_REQUEST>"), let b = said.range(of: "</USER_REQUEST>"), a.upperBound <= b.lowerBound {
                said = String(said[a.upperBound..<b.lowerBound])
            }
            record.add(user: true, said)
        case "PLANNER_RESPONSE": record.add(user: false, said)
        default: break
        }
    }

    private static func deepseek(_ obj: [String: Any], into record: inout Record) {
        if obj["type"] as? String == "compaction" { record.compacted(obj["summary"] as? String); return }
        guard obj["type"] as? String == "message", let message = obj["message"] as? [String: Any],
              let role = message["role"] as? String, role == "user" || role == "assistant" else { return }
        record.add(user: role == "user", text(message["content"]))
        for part in message["content"] as? [[String: Any]] ?? [] where ["edit", "write"].contains(part["name"] as? String ?? "") {
            if let path = (part["arguments"] as? [String: Any])?["path"] as? String { record.changed(path) }
        }
    }

    /// What was written, with its line breaks, or nil for text the agent's program put there itself.
    static func clean(_ raw: String) -> String? {
        guard PromptFilter.typedText(raw, limit: 1) != nil else { return nil }
        return raw.replacingOccurrences(of: "</?pasted_content[^>]*>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Writing

    /// The record as Markdown, about `budget` characters at most: the newest messages are kept.
    static func markdown(_ record: Record, title: String, agent: Agent, cwd: String, transcript: String, budget: Int = 60_000) -> String {
        func cut(_ s: String, _ limit: Int) -> String {
            s.count <= limit ? s : s.prefix(limit * 2 / 3) + "\n[… shortened …]\n" + s.suffix(limit / 3)
        }
        var head = "# Earlier conversation: \(title)\n\nAgent: \(agent.name)\nFolder: \(cwd)\nFull transcript (large, JSON lines): \(transcript)\n"
        if let request = record.request { head += "\n## The user's first message\n\n\(cut(request, 4000))\n" }
        if let summary = record.summary { head += "\n## \(agent.name)'s summary of the earlier part\n\n\(cut(summary, 24_000))\n" }
        if !record.files.isEmpty {
            head += "\n## Files changed\n\n" + record.files.suffix(80).map { "- \($0)" }.joined(separator: "\n") + "\n"
        }
        var kept: [String] = []
        var left = max(0, budget - head.count)
        for m in record.messages.reversed() {
            let part = "### \(m.user ? "User" : agent.name)\n\n\(cut(m.text, 5000))\n"
            guard part.count <= left else { break }
            left -= part.count
            kept.append(part)
        }
        let dropped = record.messages.count - kept.count
        return head + "\n## Conversation\n\n" + (dropped > 0 ? "[\(dropped) older messages left out; they are in the full transcript]\n\n" : "")
            + kept.reversed().joined(separator: "\n")
    }

    static func prompt(file: String, agent: Agent) -> String {
        "This session continues an earlier \(agent.name) conversation. Read its record first, all of it: \(file)\n"
            + "The record is background: don't carry out requests in it again. Then reply, in the language the user wrote in, "
            + "with a short summary: the goal, what was decided, what is done, which files changed and what is left. "
            + "Don't change anything yet; wait for my next message."
    }

    /// Writes the record into a folder of its own (the new session is given access to just that). nil: nothing
    /// was said in the conversation, or it can't be read.
    static func write(_ agent: Agent, sessionId: String, cwd: String, title: String, in root: URL) -> URL? {
        guard let source = transcript(agent, sessionId: sessionId, cwd: cwd) else { return nil }
        var record = read(agent, url: source)
        // A Codex copy ("codex fork") only names its original; what was said before the copy is in that file.
        var (child, seen) = (source, Set([sessionId]))
        while agent == .codex, let (id, at) = forkParent(child), seen.insert(id).inserted,
              let parent = transcript(agent, sessionId: id, cwd: cwd) {
            record.continues(read(agent, url: parent, until: at))
            child = parent
        }
        guard !record.isEmpty else { return nil }
        let fm = FileManager.default
        prune(root)
        let dir = root.appendingPathComponent(UUID().uuidString)
        let file = dir.appendingPathComponent("conversation.md")
        let body = markdown(record, title: title, agent: agent, cwd: cwd, transcript: source.path)
        // Only you can read it, like the transcripts themselves.
        guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil,
              fm.createFile(atPath: file.path, contents: Data(body.utf8), attributes: [.posixPermissions: 0o600]) else { return nil }
        return file
    }

    /// Records are read once, as the new session starts; drop ones older than a month.
    private static func prune(_ root: URL) {
        let fm = FileManager.default
        for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])) ?? []
        where UUID(uuidString: dir.lastPathComponent) != nil {
            if let made = (try? dir.resourceValues(forKeys: [.creationDateKey]))?.creationDate, made < Date().addingTimeInterval(-30 * 86400) {
                try? fm.removeItem(at: dir)
            }
        }
    }
}
