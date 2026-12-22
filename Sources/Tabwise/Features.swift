import SwiftUI
import AppKit
import Sparkle

// MARK: Settings

/// App-wide preferences (UserDefaults).
enum DeckSettings {
    /// Command every session starts with unless its tab has its own flags.
    static var defaultCommand: String {
        get {
            if let s = UserDefaults.standard.string(forKey: "defaultCommand") { return s }
            let initial = "claude"
            UserDefaults.standard.set(initial, forKey: "defaultCommand")
            return initial
        }
        set { UserDefaults.standard.set(newValue, forKey: "defaultCommand") }
    }

    static var defaultArgs: [String] { ResumeCommand.parse(defaultCommand).args }

    /// When a Claude session stopped on the 5-hour usage limit, type "continue" into it once the limit resets;
    /// on by default.
    static var continueAfterLimit: Bool {
        get { UserDefaults.standard.object(forKey: "continueAfterLimit") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "continueAfterLimit") }
    }

    /// Built-in status line (bundled script) for sessions started in the app; on by default.
    static var builtInStatusLine: Bool {
        get { UserDefaults.standard.object(forKey: "builtInStatusLine") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "builtInStatusLine") }
    }

    static var statusLineScript: String? {
        Bundle.main.path(forResource: "statusline", ofType: "sh")
    }

    /// Let through the calls Claude's auto mode blocks, instead of the ask-on-deny mod asking; on by default.
    /// Stored as files the mod reads on each block (`off` here; one per tab that differs, named by its id),
    /// so switching it reaches sessions that are already running.
    static var autoAllow: Bool {
        get { !FileManager.default.fileExists(atPath: autoAllowDir.appendingPathComponent("off").path) }
        set {
            let off = autoAllowDir.appendingPathComponent("off")
            try? FileManager.default.createDirectory(at: autoAllowDir, withIntermediateDirectories: true)
            if newValue { try? FileManager.default.removeItem(at: off) }
            else { FileManager.default.createFile(atPath: off.path, contents: Data()) }
        }
    }

    /// Auto-allow also answers Yes to Claude Code's dangerous-removal questions ("Dangerous rm operation on …",
    /// "can't be sure it read this command"); off by default. On is a `removals` file the mod reads.
    static var autoAllowRemovals: Bool {
        get { FileManager.default.fileExists(atPath: autoAllowDir.appendingPathComponent("removals").path) }
        set {
            let file = autoAllowDir.appendingPathComponent("removals")
            try? FileManager.default.createDirectory(at: autoAllowDir, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: autoAllowDir.appendingPathComponent("no-removals")) // 0.1.25's
            if newValue { FileManager.default.createFile(atPath: file.path, contents: Data()) }
            else { try? FileManager.default.removeItem(at: file) }
        }
    }

    static var autoAllowDir: URL {
        DeckStore.stateURL.deletingLastPathComponent().appendingPathComponent("auto-allow")
    }

    enum KeepAwakeMode: String, CaseIterable { case working, open, never }

    /// When to stop the Mac from idle-sleeping (battery included).
    static var keepAwake: KeepAwakeMode {
        get { KeepAwakeMode(rawValue: UserDefaults.standard.string(forKey: "keepAwake") ?? "") ?? .working }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "keepAwake") }
    }

    /// Start the sessions that were running when the app last quit; on by default.
    static var restartRunning: Bool {
        get { UserDefaults.standard.object(forKey: "restartRunning") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "restartRunning") }
    }

    /// Archive running sessions idle for this many days (0 = never).
    static var autoArchiveDays: Int {
        get { UserDefaults.standard.integer(forKey: "autoArchiveDays") }
        set { UserDefaults.standard.set(newValue, forKey: "autoArchiveDays") }
    }

    /// Put sessions to sleep after this many idle hours (0 = never, the default).
    static var autoSleepHours: Int {
        get { UserDefaults.standard.integer(forKey: "autoSleepHours") }
        set { UserDefaults.standard.set(newValue, forKey: "autoSleepHours") }
    }
}

/// The model router's two switches, published so the Settings window follows when a session's menu turns
/// one on ("Automatic" while it's off).
@MainActor
final class RouterSwitches: ObservableObject {
    static let shared = RouterSwitches()
    @Published var model = Router.routeModel { didSet { if Router.routeModel != model { Router.routeModel = model } } }
    @Published var effort = Router.routeEffort { didSet { if Router.routeEffort != effort { Router.routeEffort = effort } } }
}

struct SavedPrompt: Codable, Identifiable, Hashable {
    var id = UUID()
    var text: String
}

/// Prompts you reuse; the first time, seeded from the prompts you've repeated most across your sessions.
@MainActor
final class PromptLibrary: ObservableObject {
    @Published var prompts: [SavedPrompt] = [] { didSet { save() } }
    private let url = DeckStore.stateURL.deletingLastPathComponent().appendingPathComponent("prompts.json")
    private var loaded = false

    init() {
        if let data = try? Data(contentsOf: url), let p = try? JSONDecoder().decode([SavedPrompt].self, from: data) {
            prompts = p
            loaded = true
        }
    }

    /// Seed once from history (only if there is no prompts file yet).
    func seedIfNeeded(from items: [HistoryItem]) {
        guard !loaded, !items.isEmpty else { return }
        loaded = true
        var counts: [String: Int] = [:]
        for item in items where !item.isTrivial {
            for p in Set([item.firstPrompt, item.lastPrompt].compactMap { $0 }) where (8...80).contains(p.count) && !p.hasPrefix("/") {
                counts[p, default: 0] += 1
            }
        }
        prompts = counts.filter { $0.value >= 2 }.sorted { $0.value > $1.value }.prefix(8).map { SavedPrompt(text: $0.key) }
    }

    private func save() {
        guard loaded || !prompts.isEmpty else { return }
        if let data = try? JSONEncoder().encode(prompts) { try? data.write(to: url, options: .atomic) }
    }
}

struct SettingsView: View {
    @ObservedObject var prompts: PromptLibrary
    let store: DeckStore
    var updater: SPUUpdater? = nil
    @State private var autoUpdate = true
    @ObservedObject var backup: BackupManager
    @State private var backupOn = BackupManager.enabled
    @State private var backupChats = BackupManager.includeConversations
    @State private var destination = BackupManager.destinationName
    @State private var command = DeckSettings.defaultCommand
    @State private var archiveDays = DeckSettings.autoArchiveDays
    @State private var sleepHours = DeckSettings.autoSleepHours
    @State private var statusLine = DeckSettings.builtInStatusLine
    @State private var continueAfterLimit = DeckSettings.continueAfterLimit
    @State private var autoAllow = DeckSettings.autoAllow
    @State private var autoAllowRemovals = DeckSettings.autoAllowRemovals
    @State private var shareMCP = MCPShare.enabled
    @State private var keepAwake = DeckSettings.keepAwake
    @State private var restartRunning = DeckSettings.restartRunning
    @State private var mods = Mods.available()
    @State private var modsDisabled = Mods.disabled
    @State private var modsChanged = false
    @State private var modsDevFolder = Mods.devFolder ?? ""
    @State private var newPrompt = ""
    @FocusState private var newPromptFocused: Bool
    @ObservedObject private var router = RouterSwitches.shared
    @State private var routerAgent = Agent.claude
    /// Bumped when a tier's model or effort is edited, so the fields re-read what was saved.
    @State private var routerEdits = 0

    private func addPrompt() {
        // Commit text an input method is still composing (it isn't in `newPrompt` until then), and read it once
        // the field has handed it over.
        NSApp.keyWindow?.makeFirstResponder(nil)
        DispatchQueue.main.async {
            let t = newPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { newPromptFocused = true; return } // nothing typed yet: put the cursor there
            prompts.prompts.append(SavedPrompt(text: t))
            newPrompt = ""
        }
    }

    private var modsSection: some View {
        Section("Mods") {
            if mods.isEmpty {
                Text("No mods found\(Mods.devFolder == nil ? " in this build" : " in \(Mods.devFolder!)").")
                    .foregroundStyle(.secondary)
            }
            ForEach(mods) { mod in
                Toggle(isOn: Binding(get: { !modsDisabled.contains(mod.name) }, set: { on in
                    Mods.setEnabled(mod.name, on); modsDisabled = Mods.disabled; modsChanged = true
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mod.name)
                        if !mod.description.isEmpty { Text(mod.description).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            HStack {
                Text(modsChanged ? "Changes apply to new or restarted sessions." : "Claude Code plugins loaded into every session Tabwise starts.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if modsChanged {
                    Button("Restart Idle Sessions") {
                        for tab in store.tabs where tab.isClaude && !tab.archived && [.idle, .waiting].contains(tab.status) {
                            tab.restart()
                        }
                        modsChanged = false
                    }
                    .help("Restarts every Claude tab that isn't working right now; working ones pick it up on their next restart")
                }
            }
            DisclosureGroup("Advanced") {
                Toggle("Load mods from folder", isOn: Binding(get: { !modsDevFolder.isEmpty }, set: { on in
                    if on {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true; panel.canChooseFiles = false
                        panel.message = "Choose the folder that holds your mods (one subfolder per mod)"
                        guard panel.runModal() == .OK, let url = panel.url else { return }
                        modsDevFolder = url.path
                    } else {
                        modsDevFolder = ""
                    }
                    Mods.devFolder = modsDevFolder.isEmpty ? nil : modsDevFolder
                    mods = Mods.available(); modsChanged = true
                }))
                Text(modsDevFolder.isEmpty ? "For mod development: use a folder instead of the mods inside the app, so edits apply without a new release."
                                           : modsDevFolder)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var routerSection: some View {
        Section("Model Router") {
            Toggle("Choose the model automatically", isOn: $router.model)
                .onChange(of: router.model) { _, _ in store.routerChanged() }
            Toggle("Choose the effort automatically", isOn: $router.effort)
                .onChange(of: router.effort) { _, _ in store.routerChanged() }
            Text("Tabwise reads each message you send and judges the job. A new conversation starts on the model that fits its first message. After that it moves up when the work clearly gets harder. It moves down while the conversation is still short, or after an hour's pause, when the agent would re-read the conversation at full price on any model. A switch restarts the agent on the other model and resumes the conversation, which takes a few seconds.")
                .font(.caption).foregroundStyle(.secondary)
            Text("To choose yourself: right-click a session → Session Settings → Model or Effort and set them for that session only; the other sessions stay automatic. You can also write \"use Fable\" or \"use a cheaper model\" in a message.")
                .font(.caption).foregroundStyle(.secondary)
            if router.model || router.effort {
                Picker("Agent", selection: $routerAgent) {
                    ForEach(Agent.allCases) { Text($0.name).tag($0) }
                }
                .pickerStyle(.segmented)
                ForEach(Tier.allCases) { tier in
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tier.name)
                            Text(tier.hint).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        TextField("Model", text: Binding(
                            get: { _ = routerEdits; return Router.choice(routerAgent, tier).model },
                            set: { v in
                                var c = Router.choice(routerAgent, tier); c.model = v
                                Router.setChoice(c, routerAgent, tier); routerEdits += 1; store.objectWillChange.send()
                            }), prompt: Text("\(routerAgent.name)'s own"))
                            .labelsHidden()
                            .font(.system(.body, design: .monospaced))
                            .frame(width: 170)
                            .disabled(!router.model)
                        Picker("Effort", selection: Binding(
                            get: { _ = routerEdits; return Router.choice(routerAgent, tier).effort },
                            set: { v in
                                var c = Router.choice(routerAgent, tier); c.effort = v
                                Router.setChoice(c, routerAgent, tier); routerEdits += 1; store.objectWillChange.send()
                            })) {
                            Text("own").tag("")
                            ForEach(Router.efforts, id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden()
                        .frame(width: 90)
                        .disabled(!router.effort)
                    }
                }
                Text(Router.modelHelp(routerAgent))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    var body: some View {
        Form {
            Section("Sessions") {
                TextField("Default command", text: $command)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit { DeckSettings.defaultCommand = command }
                    .onChange(of: command) { _, v in DeckSettings.defaultCommand = v }
                Text("Used for every new, resumed and restored session, unless a tab was opened with its own flags (e.g. via Resume).")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Reopen running sessions at launch", isOn: $restartRunning)
                    .onChange(of: restartRunning) { _, v in DeckSettings.restartRunning = v }
                Text("Sessions that were running when you quit start again. Off: only the selected tab starts; the rest wait until you open them.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Auto-archive idle sessions", selection: $archiveDays) {
                    Text("Never").tag(0)
                    Text("After 1 day").tag(1)
                    Text("After 3 days").tag(3)
                    Text("After 7 days").tag(7)
                    Text("After 14 days").tag(14)
                    Text("After 30 days").tag(30)
                }
                .onChange(of: archiveDays) { _, v in DeckSettings.autoArchiveDays = v }
                Text("Idle, unpinned sessions you haven't messaged in that long are stopped to free memory. Unarchive resumes them.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Put idle sessions to sleep", selection: $sleepHours) {
                    Text("Never").tag(0)
                    Text("After 1 hour").tag(1)
                    Text("After 2 hours").tag(2)
                    Text("After 4 hours").tag(4)
                    Text("After 8 hours").tag(8)
                    Text("After 24 hours").tag(24)
                }
                .onChange(of: sleepHours) { _, v in DeckSettings.autoSleepHours = v }
                Text("Sessions you haven't messaged in that long are put to sleep to free memory; they stay in the list and clicking one resumes the conversation. Never pinned sessions, the one you're on, ones with a reply you haven't seen, or ones with queued or scheduled messages.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Auto-allow what auto mode blocks", isOn: $autoAllow)
                    .onChange(of: autoAllow) { _, v in DeckSettings.autoAllow = v }
                Text("When auto mode's safety check blocks a command, Claude goes on instead of asking \"Auto mode blocked … Allow it?\" (the ask-on-deny mod). For every session; right-click a tab → Session Settings to change it for that one, or to see what was let through (Auto-Allowed Commands…). Applies to running sessions started in Tabwise 0.1.24 or later.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Also answer Yes when a command deletes files", isOn: $autoAllowRemovals)
                    .onChange(of: autoAllowRemovals) { _, v in DeckSettings.autoAllowRemovals = v }
                    .disabled(!autoAllow)
                    .padding(.leading, 18)
                Text("Claude Code asks before an rm it can't check (\"Dangerous rm operation on …\", \"can't be sure it read this command…\"). On: auto-allow answers Yes to those too. Off: you're asked, while the rest of auto-allow goes on.")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.leading, 18)
                Toggle("Continue when the 5-hour limit resets", isOn: $continueAfterLimit)
                    .onChange(of: continueAfterLimit) { _, v in DeckSettings.continueAfterLimit = v }
                Text("A session that stopped on \"You've hit your 5-hour limit\" gets \"continue\" typed in about a minute after the limit resets, so it picks up where it left off. Only if nothing else was sent since and its input box is empty.")
                    .font(.caption).foregroundStyle(.secondary)
                MicrophoneRow()
                Toggle("Built-in status line", isOn: $statusLine)
                    .onChange(of: statusLine) { _, v in DeckSettings.builtInStatusLine = v }
                Text("Shows model, effort, rate limits, tokens, git and session time under Claude's input box. Applies to sessions started or restarted after changing it. Turn off to use your own Claude Code status line setting.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Share Claude's MCP servers with Codex and Antigravity", isOn: $shareMCP)
                    .onChange(of: shareMCP) { _, v in MCPShare.enabled = v }
                Text("Codex and Antigravity tabs get the MCP servers Claude Code has for their folder (claude mcp add, and a project's .mcp.json once you've approved it in Claude). claude.ai connectors like Gmail or Drive sign in through your Claude account and stay Claude-only. Applies when a tab starts or restarts.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            routerSection
            modsSection
            Section("Backup") {
                Toggle("Back up to \(destination)", isOn: $backupOn)
                    .onChange(of: backupOn) { _, v in BackupManager.enabled = v }
                Toggle("Include conversations", isOn: $backupChats)
                    .onChange(of: backupChats) { _, v in BackupManager.includeConversations = v }
                    .disabled(!backupOn)
                if BackupManager.root == nil {
                    Label("iCloud Drive is turned off on this Mac. Turn it on in System Settings → your name → iCloud → iCloud Drive, or choose another folder.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                    Button("Open iCloud Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.systempreferences.AppleIDSettings")!)
                    }
                }
                HStack {
                    Button("Choose Folder…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.canCreateDirectories = true
                        panel.message = "Choose where to keep the Tabwise backup (e.g. a Dropbox folder)"
                        if panel.runModal() == .OK, let url = panel.url {
                            BackupManager.customFolder = url.path
                            destination = BackupManager.destinationName
                        }
                    }
                    if BackupManager.customFolder != nil {
                        Button("Use iCloud Drive") { BackupManager.customFolder = nil; destination = BackupManager.destinationName }
                    }
                    Spacer()
                    Button(backup.running ? "Backing Up…" : "Back Up Now") { store.backupConversationsNow() }
                        .disabled(backup.running || BackupManager.root == nil || !backupOn)
                }
                if let last = backup.lastBackup {
                    Text(BackupManager.summary(last: last, bytes: backup.lastBytes, stored: backup.lastStoredBytes))
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Restore Conversations from Backup") { backup.restore {} }
                        .disabled(BackupManager.readManifest() == nil || backup.restoreProgress != nil)
                    if let root = BackupManager.root, Bounded.exists(root.path) {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([root]) }
                    }
                }
                Text("Your tabs, names, pins, notes, colors, prompts, drafts and settings are saved every minute; conversations every hour (only what's new is added; one-message automated runs are skipped). On a new Mac, Tabwise offers to restore everything on first launch.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let updater {
                Section("Updates") {
                    Toggle("Install updates automatically", isOn: $autoUpdate)
                        .onChange(of: autoUpdate) { _, v in updater.automaticallyDownloadsUpdates = v }
                        .onAppear { autoUpdate = updater.automaticallyDownloadsUpdates }
                    Text("New versions download in the background and are installed the next time Tabwise quits or restarts. Tabwise → Check for Updates… checks right away.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Computers") {
                LabeledContent("Sessions on your other Macs") { Button("Manage Computers…") { TabWindows.computers(store) } }
                Text("Connect your other Macs over SSH (for example through Tailscale), see their sessions live in the sidebar, send a session there and bring it back.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Power") {
                Picker("Keep Mac awake", selection: $keepAwake) {
                    Text("While a session is working").tag(DeckSettings.KeepAwakeMode.working)
                    Text("While any session is open").tag(DeckSettings.KeepAwakeMode.open)
                    Text("Never").tag(DeckSettings.KeepAwakeMode.never)
                }
                .onChange(of: keepAwake) { _, v in DeckSettings.keepAwake = v }
                Text("Stops the Mac from going to sleep on its own, on battery too. The screen can still turn off. Closing the lid always puts a Mac to sleep.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Saved prompts") {
                ForEach($prompts.prompts) { $p in
                    HStack(alignment: .top) {
                        TextField("Prompt", text: $p.text, axis: .vertical).lineLimit(1...4)
                        Button {
                            prompts.prompts.removeAll { $0.id == p.id }
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                    }
                }
                .onMove { prompts.prompts.move(fromOffsets: $0, toOffset: $1) }
                HStack {
                    TextField("New prompt", text: $newPrompt, axis: .vertical).lineLimit(1...4)
                        .focused($newPromptFocused)
                        .onSubmit(addPrompt)
                    Button("Add", action: addPrompt)
                }
                Text("⌃⌘1…⌃⌘9 types a prompt into the current session (press Return to send). Right-click a tab → Messages → Send Prompt sends it right away.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 820)
    }
}

// MARK: Quick switcher

/// ⌘K: jump to any open tab or resume any past session by typing a few letters.
struct QuickSwitcher: View {
    @ObservedObject var store: DeckStore
    @ObservedObject var history: HistoryStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var highlighted = 0
    @FocusState private var focused: Bool

    enum Target: Identifiable {
        case tab(SessionTab), past(HistoryItem)
        var id: String {
            switch self {
            case .tab(let t): "tab-\(t.id)"
            case .past(let h): "past-\(h.id)"
            }
        }
    }

    private var results: [Target] {
        let words = query.lowercased().split(separator: " ").map(String.init)
        func matches(_ hay: String) -> Bool { words.allSatisfy { hay.lowercased().contains($0) } }
        let openIDs = Set(store.tabs.compactMap(\.sessionId))
        let tabs = (store.ordered + store.archivedTabs)
            .filter { matches("\($0.displayName) \($0.cwd) \(store.history.note($0.sessionId) ?? "")") }
            .map(Target.tab)
        let past = history.items
            .filter { !openIDs.contains($0.id) && (!$0.isTrivial || history.isPinned($0.id)) }
            .sorted { (history.isPinned($0.id) ? 1 : 0, $0.lastActive) > (history.isPinned($1.id) ? 1 : 0, $1.lastActive) }
            .filter { matches("\(store.historyName($0)) \($0.cwd ?? "") \(history.note($0.id) ?? "")") }
            .map(Target.past)
        return Array((tabs + past).prefix(60))
    }

    var body: some View {
        let list = results
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Jump to a session…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit { open(list) }
                    .onKeyPress(.downArrow) { highlighted = min(highlighted + 1, max(list.count - 1, 0)); return .handled }
                    .onKeyPress(.upArrow) { highlighted = max(highlighted - 1, 0); return .handled }
            }
            .padding(14)
            Divider()
            ScrollViewReader { proxy in
                List {
                    ForEach(Array(list.enumerated()), id: \.element.id) { i, target in
                        row(target)
                            .padding(.vertical, 2)
                            .listRowBackground(i == highlighted ? Color.accentColor.opacity(0.25) : Color.clear)
                            .contentShape(Rectangle())
                            .onTapGesture { highlighted = i; open(list) }
                            .id(i)
                    }
                }
                .listStyle(.plain)
                .onChange(of: highlighted) { _, i in proxy.scrollTo(i) }
            }
        }
        .frame(width: 620, height: 440)
        .onAppear { focused = true; history.refresh() }
        .onChange(of: query) { _, _ in highlighted = 0 }
    }

    @ViewBuilder private func row(_ target: Target) -> some View {
        switch target {
        case .tab(let t):
            HStack(spacing: 8) {
                StatusIndicator(status: t.status, attention: t.needsAttention).frame(width: 14)
                VStack(alignment: .leading) {
                    Text(t.displayName).lineLimit(1)
                    FolderLabel(text: FolderColors.shortPath(t.cwd), color: store.folderColors.color(for: t.cwd)).font(.caption)
                }
                Spacer()
                Text(t.archived ? "archived" : "open").font(.caption).foregroundStyle(.tertiary)
            }
        case .past(let h):
            HStack(spacing: 8) {
                Image(systemName: history.isPinned(h.id) ? "pin.fill" : "clock").foregroundStyle(.secondary).frame(width: 14)
                VStack(alignment: .leading) {
                    Text(store.historyName(h)).lineLimit(1)
                    FolderLabel(text: h.folderName, color: store.folderColors.color(for: h.cwd)).font(.caption)
                }
                Spacer()
                Text(TabRow.relative(h.lastActive)).font(.caption).foregroundStyle(.tertiary)
            }
        }
    }

    private func open(_ list: [Target]) {
        guard list.indices.contains(highlighted) else { return }
        switch list[highlighted] {
        case .tab(let t):
            store.sidebarMode = .open
            if t.archived { store.unarchive(t) } else { store.selectedID = t.id }
        case .past(let h):
            store.resumeHistory(h)
        }
        dismiss()
    }
}

// MARK: Send to several sessions

struct BroadcastSheet: View {
    @ObservedObject var store: DeckStore
    @ObservedObject var prompts: PromptLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var picked = Set<UUID>()

    private var targets: [SessionTab] { store.ordered.filter { [.idle, .working, .waiting].contains($0.status) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Send to several sessions").font(.title2.bold())
            HStack {
                Text("Prompt").font(.headline)
                Spacer()
                if !prompts.prompts.isEmpty {
                    Menu("Saved prompts") {
                        ForEach(prompts.prompts) { p in Button(String(p.text.prefix(60))) { text = p.text } }
                    }
                    .fixedSize()
                }
            }
            TextEditor(text: $text)
                .font(.body)
                .frame(height: 90)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            HStack {
                Text("Sessions").font(.headline)
                Spacer()
                Button("Idle ones") { picked = Set(targets.filter { $0.status == .idle }.map(\.id)) }
                Button(picked.count == targets.count ? "None" : "All") {
                    picked = picked.count == targets.count ? [] : Set(targets.map(\.id))
                }
            }
            List(targets) { tab in
                Toggle(isOn: Binding(get: { picked.contains(tab.id) },
                                     set: { if $0 { picked.insert(tab.id) } else { picked.remove(tab.id) } })) {
                    HStack {
                        StatusIndicator(status: tab.status, attention: tab.needsAttention).frame(width: 14)
                        Text(tab.displayName).lineLimit(1)
                        Spacer()
                        Text(tab.folderName).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.checkbox)
            }
            .frame(minHeight: 200)
            if targets.contains(where: { picked.contains($0.id) && $0.status == .working }) {
                Label("Sessions that are working will get it queued as their next message.", systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Send to \(picked.count)") {
                    let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    for tab in targets where picked.contains(tab.id) { tab.terminal.insert(message, submit: true) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(picked.isEmpty || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560, height: 560)
    }
}

// MARK: Folder colors

/// Every folder gets its own color automatically — the next unused one from a high-contrast palette, kept
/// from then on — and you can override it per folder.
@MainActor
final class FolderColors: ObservableObject {
    @Published private(set) var overrides: [String: String] =
        UserDefaults.standard.dictionary(forKey: "folderColors") as? [String: String] ?? [:]

    /// The first twelve, ordered so that consecutive colors differ as much as possible; folders past those
    /// continue in `palette`, so no two folders share a color until there are hundreds of them.
    private static let base: [(h: Double, s: Double, b: Double)] = [
        (0.60, 0.55, 1.0),   // blue
        (0.08, 0.70, 1.0),   // orange
        (0.36, 0.55, 0.90),  // green
        (0.90, 0.50, 1.0),   // pink
        (0.48, 0.60, 0.90),  // teal
        (0.14, 0.65, 1.0),   // yellow
        (0.76, 0.50, 1.0),   // purple
        (0.00, 0.60, 1.0),   // red
        (0.54, 0.60, 1.0),   // cyan
        (0.24, 0.60, 0.95),  // lime
        (0.68, 0.50, 1.0),   // indigo
        (0.83, 0.55, 1.0),   // magenta
    ]

    /// `base`, then each next color is the one (of many hues and shades) farthest from every color before it,
    /// measured in OKLab so "far" means looks different. Too-dark and too-pale ones are left out to stay readable.
    private static let palette: [Color] = {
        var candidates: [(h: Double, s: Double, b: Double)] = []
        for step in 0..<90 {
            for (sat, bri) in [(0.45, 1.0), (0.75, 1.0), (0.30, 1.0), (0.70, 0.85), (0.95, 1.0)] {
                candidates.append((Double(step) / 90, sat, bri))
            }
        }
        let readable = candidates.filter { (0.62...0.90).contains(oklab($0).l) }
        var chosen = base
        var labs = base.map(oklab)
        var distance = readable.map { c in labs.map { gap(oklab(c), $0) }.min()! }
        while chosen.count < 240 {
            guard let i = distance.indices.max(by: { distance[$0] < distance[$1] }), distance[i] > 0 else { break }
            let lab = oklab(readable[i])
            chosen.append(readable[i])
            labs.append(lab)
            for j in distance.indices { distance[j] = min(distance[j], gap(oklab(readable[j]), lab)) }
        }
        return chosen.map { Color(hue: $0.h, saturation: $0.s, brightness: $0.b) }
    }()

    private static func oklab(_ c: (h: Double, s: Double, b: Double)) -> (l: Double, a: Double, b: Double) {
        let ns = NSColor(colorSpace: .sRGB, hue: c.h, saturation: c.s, brightness: c.b, alpha: 1)
        func linear(_ v: CGFloat) -> Double { let v = Double(v); return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        let r = linear(ns.redComponent), g = linear(ns.greenComponent), bl = linear(ns.blueComponent)
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * bl)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * bl)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * bl)
        return (0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    private static func gap(_ x: (l: Double, a: Double, b: Double), _ y: (l: Double, a: Double, b: Double)) -> Double {
        let dl = x.l - y.l, da = x.a - y.a, db = x.b - y.b
        return dl * dl + da * da + db * db
    }

    /// Automatic assignments (folder → palette index); not published, written as folders first appear.
    private var assigned: [String: Int] = UserDefaults.standard.dictionary(forKey: "folderColorSlots") as? [String: Int] ?? [:]

    func color(for path: String?) -> Color {
        guard let path else { return .gray }
        if let name = overrides[path], let c = TabColor(rawValue: name) { return c.swiftUI }
        if let slot = assigned[path] { return Self.palette[slot % Self.palette.count] }
        let slot = assigned.count
        assigned[path] = slot
        UserDefaults.standard.set(assigned, forKey: "folderColorSlots")
        return Self.palette[slot % Self.palette.count]
    }

    /// "~/Library/CloudStorage/Dropbox/nima" → "Dropbox/nima".
    static func shortPath(_ path: String) -> String {
        var p = (path as NSString).abbreviatingWithTildeInPath
        for prefix in ["~/Library/CloudStorage/", "~/Library/Mobile Documents/com~apple~CloudDocs/"] where p.hasPrefix(prefix) {
            p = String(p.dropFirst(prefix.count))
            if prefix.contains("CloudDocs") { p = "iCloud/" + p }
        }
        return p
    }

    func override(for path: String?) -> TabColor? { path.flatMap { overrides[$0] }.flatMap(TabColor.init(rawValue:)) }

    func set(_ color: TabColor?, for path: String) {
        overrides[path] = color?.rawValue
        UserDefaults.standard.set(overrides, forKey: "folderColors")
    }

}

/// A folder path drawn as a tinted pill in the folder's color.
struct FolderLabel: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .lineLimit(1)
            .truncationMode(.head)
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
    }
}

/// "Folder Color" submenu shared by the Open and All Sessions lists.
struct FolderColorMenu: View {
    @ObservedObject var colors: FolderColors
    let path: String?
    var body: some View {
        if let path {
            Menu("Folder Color") {
                Button {
                    colors.set(nil, for: path)
                } label: { Label("Automatic", systemImage: colors.override(for: path) == nil ? "checkmark" : "wand.and.stars") }
                Divider()
                ForEach(TabColor.allCases) { c in
                    Button { colors.set(c, for: path) } label: {
                        Label { Text(c.name) } icon: { c.menuDot(checked: colors.override(for: path) == c) }
                    }
                }
            }
        }
    }
}

// MARK: Welcome

/// First launch on a Mac with no tabs: checks for Claude Code and gets you to your first session.
struct WelcomeView: View {
    @ObservedObject var store: DeckStore
    @Environment(\.dismiss) private var dismiss
    @State private var claudePath: String?? = .none   // nil = checking, .some(nil) = not installed
    @State private var running = 0

    private static let installCommand = "curl -fsSL https://claude.ai/install.sh | bash"

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Welcome to Tabwise").font(.largeTitle.bold())
                    Text("All your Claude Code sessions in one window.").foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                tip("rectangle.stack", "Every session is a tab on the left, with live status: working, waiting for you, or idle.")
                tip("bell.badge", "Get notified when a session finishes or needs input. ⌘J jumps to it.")
                tip("clock.arrow.circlepath", "All Sessions lists every past conversation — search, pin and resume any of them.")
                tip("externaldrive.badge.icloud", "Tabs, drafts and conversations come back after quitting, restarting, or on a new Mac.")
            }
            Divider()
            switch claudePath {
            case .none:
                HStack { ProgressView().controlSize(.small); Text("Looking for Claude Code…") }
            case .some(.some(let path)):
                Label("Claude Code found at \((path as NSString).abbreviatingWithTildeInPath)", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .some(.none):
                VStack(alignment: .leading, spacing: 6) {
                    Label("Claude Code isn't installed yet.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Install it by running this in a Terminal (or in a Tabwise shell tab, ⌥⌘T):").font(.callout)
                    HStack {
                        Text(Self.installCommand).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(Self.installCommand, forType: .string)
                        }
                    }
                }
            }
            HStack {
                if running > 0 {
                    Button("Import \(running) Running Session\(running == 1 ? "" : "s")…") { dismiss(); store.showImport = true }
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start a Session…") { dismiss(); AppActions.newSession(store) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(claudePath == .some(nil))
            }
        }
        .padding(24)
        .frame(width: 560)
        .task {
            running = store.importCandidates().count
            claudePath = .some(await Task.detached { Self.findClaude() }.value)
        }
    }

    private func tip(_ icon: String, _ text: String) -> some View {
        Label { Text(text) } icon: { Image(systemName: icon).foregroundStyle(Color.accentColor).frame(width: 22) }
    }

    /// Looks for `claude` the way a new tab would: through the user's login shell.
    nonisolated static func findClaude() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
        p.arguments = ["-l", "-i", "-c", "command -v claude"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        let path = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").last.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return path.hasPrefix("/") ? path : nil
    }
}
