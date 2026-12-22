import AppKit
import SwiftUI
import Combine
import UserNotifications

@MainActor
final class DeckStore: ObservableObject {
    @Published private(set) var tabs: [SessionTab] = []
    @Published var selectedID: UUID? {
        didSet {
            // Selecting the tab that's in the other pane swaps the panes instead of collapsing the split.
            if splitID != nil, selectedID == splitID, oldValue != nil, oldValue != selectedID { splitID = oldValue }
            selectionChanged()
        }
    }
    /// Tab shown next to the selected one (split view), if any.
    @Published var splitID: UUID? {
        didSet {
            UserDefaults.standard.set(splitID?.uuidString, forKey: "splitTab")
            tabs.first { $0.id == splitID }?.startIfNeeded()
            ActiveSession.publish(self)
        }
    }
    @Published var splitVertical = UserDefaults.standard.object(forKey: "splitVertical") as? Bool ?? true {
        didSet { UserDefaults.standard.set(splitVertical, forKey: "splitVertical") }
    }

    /// ⌘D: split with the next tab in the sidebar; again to close.
    func toggleSplit() {
        if splitID != nil { splitID = nil; return }
        let list = ordered
        guard let i = list.firstIndex(where: { $0.id == selectedID }), list.count > 1 else { NSSound.beep(); return }
        splitID = list[(i + 1) % list.count].id
    }
    @Published var showImport = false
    @Published var showResume = false

    enum SidebarMode: String { case open, history }
    @Published var sidebarMode: SidebarMode = .open {
        didSet { if sidebarMode == .history { history.refresh() } }
    }
    @Published var selectedHistoryID: String?
    let history = HistoryStore()
    let prompts = PromptLibrary()
    let folderColors = FolderColors()
    let backup = BackupManager()
    /// Your other computers, and answering them.
    let computers = ComputerStore()
    private lazy var live = LiveServer(store: self)
    /// Sessions on their way here from another computer, and how far along.
    @Published var bringing: [UUID: String] = [:]
    private var backupWatch: Any?
    private var colorsWatch: Any?
    @Published var showSwitcher = false
    /// Set by ⌘E / ⇧⌘N; the sidebar opens its rename / note dialog for this tab.
    @Published var renameRequest: SessionTab?
    @Published var noteRequest: SessionTab?
    @Published var showBroadcast = false
    @Published var showWelcome = false
    /// Closed tabs, newest first, so an accidental ⌘W is never a lost session.
    @Published private(set) var recentlyClosed: [SavedTab] = []

    private let transcripts = TranscriptReader()
    private var pollTimer: Timer?
    private var sleepObserver: NSObjectProtocol?
    private var tick = 0
    private let keepAwake = KeepAwake()
    @Published private(set) var keepingAwake = false
    private var monitorsBusy = false
    /// Transcript reads run here, never on the main thread (some transcripts are 100+ MB).
    private let transcriptQueue = DispatchQueue(label: "tabwise.transcripts", qos: .utility)
    private var transcriptsBusy = false
    /// Called after every status poll (drives the menu bar icon).
    var onPolled: (() -> Void)?
    private var shuttingDown = false
    private var saveScheduled = false

    static let stateURL: URL = {
        // TABWISE_STATE_DIR lets a test copy run without touching your real tabs.
        let dir = ProcessInfo.processInfo.environment["TABWISE_STATE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Tabwise")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("tabs.json")
    }()
    static var backupURL: URL { stateURL.deletingLastPathComponent().appendingPathComponent("tabs.backup.json") }
    static var closedURL: URL { stateURL.deletingLastPathComponent().appendingPathComponent("closed.json") }
    private var lastWritten: Data?

    var selected: SessionTab? { tabs.first { $0.id == selectedID } }

    enum Layout: String { case recent, projects }

    /// Folder groups you've collapsed (Group by Folder layout).
    @Published private(set) var collapsedGroups = Set(UserDefaults.standard.stringArray(forKey: "collapsedGroups") ?? [])

    func groupExpanded(_ key: String) -> Binding<Bool> {
        Binding(get: { [weak self] in !(self?.collapsedGroups.contains(key) ?? false) },
                set: { [weak self] open in
                    guard let self else { return }
                    if open { self.collapsedGroups.remove(key) } else { self.collapsedGroups.insert(key) }
                    UserDefaults.standard.set(Array(self.collapsedGroups), forKey: "collapsedGroups")
                })
    }

    @Published var layout: Layout = Layout(rawValue: UserDefaults.standard.string(forKey: "sidebarLayout") ?? "") ?? .recent {
        didSet { UserDefaults.standard.set(layout.rawValue, forKey: "sidebarLayout") }
    }

    /// Sidebar keeps tabs where you dragged them instead of putting the one you last used on top.
    @Published var manualOrder = UserDefaults.standard.bool(forKey: "sidebarManualOrder") {
        didSet {
            UserDefaults.standard.set(manualOrder, forKey: "sidebarManualOrder")
            // Start from what you were looking at, so nothing jumps.
            if manualOrder && !oldValue { freezeOrder() }
        }
    }

    /// Sidebar shows only active sessions (green dot); hides asleep, exited and plain shell tabs.
    @Published var activeOnly = UserDefaults.standard.bool(forKey: "sidebarActiveOnly") {
        didSet { UserDefaults.standard.set(activeOnly, forKey: "sidebarActiveOnly") }
    }

    private func shown(_ tab: SessionTab) -> Bool { !activeOnly || tab.status.isActive || tab.id == selectedID }

    // MARK: Search (one box, the same in Open and All Sessions)

    @Published var search = "" {
        // Starting a search rescans past sessions, so ones started or closed since the last scan are found too.
        didSet { if oldValue.isEmpty && !search.isEmpty { history.refresh() } }
    }
    /// ⌘F: bumped to put the cursor in the sidebar's search box.
    @Published var searchFocusRequest = 0
    @Published var deepSearch = UserDefaults.standard.bool(forKey: "historyDeepSearch") {
        didSet { UserDefaults.standard.set(deepSearch, forKey: "historyDeepSearch") }
    }
    /// Session id → snippet, for conversations whose full text matches (when deepSearch is on).
    @Published private(set) var deepResults: [String: String] = [:]
    @Published private(set) var deepSearching = false

    var searchQuery: String { search.trimmingCharacters(in: .whitespaces).lowercased() }
    var isSearching: Bool { !searchQuery.isEmpty }

    /// The full-text snippet to show for a session, while a deep search is on.
    func searchHit(_ sessionId: String?) -> String? {
        guard isSearching, deepSearch, let sessionId else { return nil }
        return deepResults[sessionId]
    }

    /// Every word of the query must appear somewhere: in the name, the folder path, your messages, the note, the
    /// agent. "-", "_", "." and "/" count as spaces, so "claude code" finds …/claude-code and "tabwise" any session
    /// in a folder of that name.
    func matches(_ item: HistoryItem) -> Bool {
        guard isSearching else { return true }
        if item.id.hasPrefix(searchQuery) || searchHit(item.id) != nil { return true }
        return containsSearchWords(fields(of: item))
    }

    func matches(_ tab: SessionTab, items: [String: HistoryItem]) -> Bool {
        guard isSearching else { return true }
        var fields = [tab.displayName, tab.cwd, tab.group ?? "", tab.agent?.name ?? ""]
        if let id = tab.sessionId {
            if id.hasPrefix(searchQuery) || searchHit(id) != nil { return true }
            fields += items[id].map(self.fields) ?? [history.note(id) ?? ""]
        }
        return containsSearchWords(fields)
    }

    private func fields(of item: HistoryItem) -> [String] {
        [historyName(item), item.cwd ?? "", item.firstPrompt ?? "", item.lastPrompt ?? "", history.note(item.id) ?? "",
         item.userWords ?? ""]
    }

    private static func searchable(_ s: String) -> String {
        String(s.lowercased().map { "-_./".contains($0) ? " " : $0 })
    }

    private func containsSearchWords(_ fields: [String]) -> Bool {
        let hay = Self.searchable(fields.joined(separator: " "))
        return Self.searchable(searchQuery).split(separator: " ").allSatisfy { hay.contains($0) }
    }

    /// Full-text search over every conversation, debounced; cancelled when the query changes.
    func runDeepSearch() async {
        let q = searchQuery
        guard deepSearch, q.count >= 3 else { deepResults = [:]; deepSearching = false; return }
        try? await Task.sleep(for: .milliseconds(350))
        if Task.isCancelled { return }
        deepSearching = true
        let showEmpty = UserDefaults.standard.bool(forKey: "historyShowEmpty")
        let open = Set(tabs.compactMap(\.sessionId))
        let files = history.items
            .filter { showEmpty || !$0.isTrivial || history.isPinned($0.id) || open.contains($0.id) }
            .map { ($0.id, $0.path) }
        let found = await Task.detached(priority: .userInitiated) { FullTextSearch.search(q, in: files) }.value
        if Task.isCancelled { return }
        deepResults = found
        deepSearching = false
    }

    /// Pinned tabs, in the order you dragged them.
    var pinnedTabs: [SessionTab] { tabs.filter { $0.pinned && !$0.archived && shown($0) } }

    /// Everything else that isn't archived or asleep: the session you last used first, or your dragged order.
    var recentTabs: [SessionTab] { unpinned { $0.status != .notStarted } }

    /// Unpinned tabs that are asleep, kept apart in a compact section at the bottom.
    var asleepTabs: [SessionTab] { unpinned { $0.status == .notStarted } }

    private func unpinned(_ include: (SessionTab) -> Bool) -> [SessionTab] {
        let rest = tabs.filter { !$0.pinned && !$0.archived && shown($0) && include($0) && !isUnderComputer($0) }
        return manualOrder ? rest : rest.sorted { $0.lastActive > $1.lastActive }
    }

    /// Shown under its computer in the sidebar (unless pinned, or that computer was removed).
    private func isUnderComputer(_ tab: SessionTab) -> Bool { tab.remote.map { computers.computer($0.computer) != nil } ?? false }

    /// The sessions of another computer that are open here.
    func views(of computer: UUID) -> [SessionTab] {
        tabs.filter { $0.remote?.computer == computer && !$0.pinned && !$0.archived }.sorted { $0.lastActive > $1.lastActive }
    }

    /// Recent tabs grouped by project; the group you worked in most recently (or placed highest) comes first.
    var projectGroups: [(key: String, tabs: [SessionTab])] { Self.grouped(recentTabs) }

    private static func grouped(_ list: [SessionTab]) -> [(key: String, tabs: [SessionTab])] {
        var order: [String] = []
        var byKey: [String: [SessionTab]] = [:]
        for tab in list {
            if byKey[tab.groupKey] == nil { order.append(tab.groupKey) }
            byKey[tab.groupKey, default: []].append(tab)
        }
        return order.map { ($0, byKey[$0]!) }
    }

    var archivedTabs: [SessionTab] { tabs.filter(\.archived).sorted { $0.lastActive > $1.lastActive } }

    /// Tabs whose terminals are alive.
    var liveTabs: [SessionTab] { tabs.filter { !$0.archived } }

    /// Sidebar order of everything that isn't archived (what ⌘1…⌘9 and next/previous follow).
    var ordered: [SessionTab] {
        pinnedTabs + computers.computers.flatMap { views(of: $0.id) } + (layout == .projects ? projectGroups.flatMap(\.tabs) : recentTabs) + asleepTabs
    }

    var knownGroups: [String] {
        var seen = Set<String>()
        return liveTabs.map(\.groupKey).filter { seen.insert($0).inserted }
    }

    // MARK: Launch

    /// The app's store, for views that only hold a tab (the queue badge opens the queue editor).
    static weak var current: DeckStore?

    func launch() {
        Self.current = self
        SessionTab.onReturn = { [weak self] tab in self?.returnPressed(tab) ?? false }
        DropTerminalView.knowsSession = { [weak self] id in self?.sessionLink(id) != nil }
        DropTerminalView.openSession = { [weak self] id in self?.openSessionLink(id) }
        computers.viewed = { [weak self] ref in self?.tabs.first { $0.remote?.computer == ref.computer && $0.remote?.tab == ref.tab } }
        computers.launch()
        live.start()
        let restored = load()
        if let data = try? Data(contentsOf: Self.closedURL),
           let closed = try? Self.decoder.decode([SavedTab].self, from: data) {
            recentlyClosed = closed
        }
        if restored.isEmpty {
            // First launch: the import list if you have Claude sessions to bring in, else the welcome screen
            // (checks for Claude Code); later: import if any are running.
            if !UserDefaults.standard.bool(forKey: "welcomeShown") {
                UserDefaults.standard.set(true, forKey: "welcomeShown")
                if importCandidates().isEmpty && snapshotCandidates().isEmpty { showWelcome = true } else { showImport = true }
            } else if !importCandidates().isEmpty {
                showImport = true
            }
        } else {
            // Background tabs wait until you open them, so launch stays fast;
            // the selected (and split) tab start right away via selection.
            for saved in restored { add(SessionTab(saved: saved), select: false, start: false) }
            selectedID = UserDefaults.standard.string(forKey: "selectedTab").flatMap(UUID.init)
            if selected == nil || selected?.archived == true { selectedID = ordered.first?.id }
            let savedSplit = UserDefaults.standard.string(forKey: "splitTab").flatMap(UUID.init)
            if let savedSplit, liveTabs.contains(where: { $0.id == savedSplit }), savedSplit != selectedID { splitID = savedSplit }
            if DeckSettings.restartRunning {
                // Start the rest of what was running at quit, a few at a time so launch stays smooth.
                for (i, tab) in ordered.filter(\.wasRunning).enumerated() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1 + Double(i) * 0.7) { tab.startIfNeeded() }
                }
            }
        }
        if ProcessInfo.processInfo.environment["TABWISE_START_MODE"] == "history" { sidebarMode = .history }
        history.onRefreshed = { [weak self] items in
            self?.prompts.seedIfNeeded(from: items)
            self?.objectWillChange.send() // the Open list's search shows past sessions too
        }
        colorsWatch = folderColors.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        backupWatch = backup.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        history.refresh() // background; also keeps ⌘K and names current
        if ProcessInfo.processInfo.environment["TABWISE_TEST_SLEEP_WAKE"] != nil { // test hook
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in if let t = self?.selected { self?.sleep(t) } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 22) { [weak self] in if let t = self?.selected { self?.wake(t) } }
        }
        if ProcessInfo.processInfo.environment["TABWISE_TEST_BACKUP"] != nil { // test hook
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in self?.backupConversationsNow() }
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        // Closing the lid cuts Claude off mid-reply ("API Error: Your computer went to sleep mid-response") and it
        // goes idle without finishing: that's not the moment to send a message you queued with Send When Done.
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                for tab in self?.tabs ?? [] where tab.status != .idle {
                    if tab.sendWhenDone { tab.sendWhenDone = false }
                    if !tab.queued.isEmpty { tab.queuePaused = true; tab.queuePauseReason = "the Mac went to sleep during a turn" }
                }
            }
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        launched = true
        afterLaunch.forEach { $0() }
        afterLaunch = []
    }

    private var launched = false
    private var afterLaunch: [() -> Void] = []
    /// Runs `work` once the saved tabs are back, e.g. a Finder request that launched the app: a tab added before
    /// that would be overwritten by the restore.
    func whenLaunched(_ work: @escaping () -> Void) {
        if launched { work() } else { afterLaunch.append(work) }
    }

    // MARK: Tabs

    func newClaude(in cwd: String, resume sessionId: String? = nil, args: [String] = []) {
        let tab = SessionTab(agent: .claude, sessionId: sessionId, cwd: cwd, customName: nil, group: nil)
        tab.extraArgs = args
        // A new conversation starts on the everyday model; your first message can move it (see routeMessage).
        // A resumed one stays on the agent's own model until the router learns what it runs on.
        if sessionId == nil, Router.enabled { tab.tier = .everyday }
        if let id = sessionId { tab.customName = history.name(id) }
        add(tab, select: true)
    }

    /// New tab running `agent` in `cwd`; Codex and Antigravity can pick up the folder's latest conversation instead.
    func newAgent(_ agent: Agent, in cwd: String, continueLatest: Bool = false, args: [String] = []) {
        guard agent != .claude else {
            if continueLatest { continueLast(in: cwd, args: args) } else { newClaude(in: cwd, args: args) }
            return
        }
        sidebarMode = .open
        let tab = SessionTab(agent: agent, sessionId: nil, cwd: cwd)
        tab.continueLatest = continueLatest
        if !continueLatest, Router.enabled { tab.tier = .everyday }
        add(tab, select: true)
    }

    /// New session that knows `tab`'s conversation: a full copy of it, which goes its own way from here.
    func continueAsCopy(_ tab: SessionTab) {
        guard let agent = tab.agent, agent.canFork, let id = tab.sessionId, Bounded.exists(tab.cwd) else { NSSound.beep(); return }
        let cwd = tab.cwd
        guard Bounded.run(timeout: 1, fallback: true, { AgentSessions.exists(agent, sessionId: id, cwd: cwd) }) else { nothingToContinue(); return }
        let copy = SessionTab(agent: agent, sessionId: nil, cwd: cwd, customName: tab.displayName + " (copy)", group: tab.group)
        copy.forkedFrom = id
        copy.extraArgs = tab.extraArgs
        copy.modelPick = tab.modelPick
        copy.effortPick = tab.effortPick
        copy.tier = tab.tier
        sidebarMode = .open
        add(copy, select: true)
    }

    /// New session, with any agent, that starts by reading a short record of `tab`'s conversation and summing it up.
    func continueFromSummary(_ tab: SessionTab, with agent: Agent) {
        guard let from = tab.agent, let id = tab.sessionId, Bounded.exists(tab.cwd) else { NSSound.beep(); return }
        let (cwd, title, group) = (tab.cwd, tab.displayName, tab.group)
        let (args, model, effort) = (tab.extraArgs, tab.modelPick, tab.effortPick)
        let root = Self.stateURL.deletingLastPathComponent().appendingPathComponent("handoffs")
        // Reading a long conversation can take a moment: off the main thread.
        DispatchQueue.global(qos: .userInitiated).async {
            let file = Handoff.write(from, sessionId: id, cwd: cwd, title: title, in: root)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard let file else { self.nothingToContinue(); return }
                    let new = SessionTab(agent: agent, sessionId: nil, cwd: cwd, customName: title + " (continued)", group: group)
                    new.firstPrompt = Handoff.prompt(file: file.path, agent: from)
                    new.handoffDir = file.deletingLastPathComponent().path
                    if agent == from { new.extraArgs = args; new.modelPick = model; new.effortPick = effort }
                    if Router.enabled { new.tier = .everyday }
                    self.sidebarMode = .open
                    self.add(new, select: true)
                }
            }
        }
    }

    private func nothingToContinue() {
        let alert = NSAlert()
        alert.messageText = "Nothing to continue yet"
        alert.informativeText = "This session has no saved conversation. Send it a message first."
        alert.runModal()
    }

    /// Resume (or start) from a pasted `claude …` command or a bare session ID.
    /// If the session is already a tab, jump to it; if it runs in another window, optionally quit it there first.
    func resume(_ cmd: ResumeCommand, cwd: String, quitOriginal: Bool) {
        if let id = cmd.sessionId, let existing = tabs.first(where: { $0.sessionId == id }) {
            if existing.archived {
                existing.extraArgs = cmd.args
                unarchive(existing)
            } else {
                selectedID = existing.id
            }
            return
        }
        if let id = cmd.sessionId, quitOriginal, let other = Registry.running().first(where: { $0.sessionId == id }) {
            let tty = Registry.tty(of: other.pid)
            kill(other.pid, SIGTERM)
            waitForExit(other.pid, attempts: 30) { [weak self] in
                self?.newClaude(in: cwd, resume: id, args: cmd.args)
                if let tty { Self.closeTerminalWindow(tty: tty) }
            }
            return
        }
        newClaude(in: cwd, resume: cmd.sessionId, args: cmd.args)
    }

    func newShell(in cwd: String) {
        add(SessionTab(agent: nil, sessionId: nil, cwd: cwd), select: true)
    }

    private func add(_ tab: SessionTab, select: Bool, start: Bool = true) {
        tabs.append(tab)
        if !tab.archived {
            if start { tab.start() } else { tab.status = .notStarted }
        }
        if select { selectedID = tab.id }
        scheduleSave()
    }

    /// For ComputerStore's side of the store: a tab for a session that comes from, or runs on, another computer.
    func insert(_ tab: SessionTab, select: Bool = true) { add(tab, select: select) }

    /// `new` takes the place of `old`, which is already stopped and goes on elsewhere (so it isn't "recently closed").
    func replace(_ old: SessionTab, with new: SessionTab) {
        let selected = selectedID == old.id, split = splitID == old.id
        if let i = tabs.firstIndex(where: { $0.id == old.id }) { tabs[i] = new } else { tabs.append(new) }
        old.terminate()
        new.start()
        if split { splitID = new.id }
        if selected { selectedID = new.id }
        scheduleSave()
    }

    func discard(_ tab: SessionTab) {
        tab.terminate()
        tabs.removeAll { $0.id == tab.id }
        if splitID == tab.id { splitID = nil }
        if selectedID == tab.id { selectedID = ordered.first?.id }
        scheduleSave()
    }

    func close(_ tab: SessionTab) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        let next = neighbor(of: tab)
        tab.stashDraft() // so Reopen Closed Tab brings it back
        var record = tab.saved
        record.closedAt = Date()
        recentlyClosed.removeAll { $0.id == tab.id || ($0.sessionId != nil && $0.sessionId == tab.sessionId) }
        recentlyClosed.insert(record, at: 0)
        recentlyClosed = Array(recentlyClosed.prefix(30))
        saveClosed()
        tab.terminate()
        tabs.remove(at: index)
        if splitID == tab.id { splitID = nil }
        if selectedID == tab.id { selectedID = next?.id }
        scheduleSave()
        history.refresh() // so a search finds it among past sessions
    }

    /// The tab to select when `tab` leaves the list: the one below it, else the one above.
    private func neighbor(of tab: SessionTab) -> SessionTab? {
        let list = ordered
        guard let i = list.firstIndex(where: { $0.id == tab.id }) else { return list.first }
        return list.indices.contains(i + 1) ? list[i + 1] : (i > 0 ? list[i - 1] : nil)
    }

    // MARK: Pin, color, archive

    func togglePin(_ tab: SessionTab) {
        tab.pinned.toggle()
        if tab.pinned, let i = tabs.firstIndex(where: { $0.id == tab.id }) {
            // Newly pinned tabs go to the bottom of the pinned list.
            tabs.remove(at: i)
            tabs.append(tab)
        }
        objectWillChange.send()
        scheduleSave()
    }

    func setColor(_ tab: SessionTab, _ color: TabColor?) {
        tab.color = color
        objectWillChange.send()
        scheduleSave()
    }

    /// Stops the session to free memory and tucks it into the Archived section.
    /// Put a tab to sleep: its Claude process stops (freeing memory) but the tab and conversation stay.
    /// One that runs on another computer is put to sleep there; the view here follows once it is.
    func sleep(_ tab: SessionTab) {
        if let ref = tab.remote, let c = computers.computer(ref.computer), tab.status != .notStarted {
            Task { if await rest(ref.tab, on: c) { asleep(tab) } }
            return
        }
        asleep(tab)
    }

    private func asleep(_ tab: SessionTab) {
        tab.sleep()
        if splitID == tab.id { splitID = nil }
        updateBadge()
        objectWillChange.send()
    }

    /// Everything on this Mac except the tab you're on (and the one beside it in split view).
    func sleepOthers() {
        for tab in liveTabs where tab.id != selectedID && tab.id != splitID && tab.status != .notStarted && tab.remote == nil { tab.sleep() }
        updateBadge()
        objectWillChange.send()
    }

    func wake(_ tab: SessionTab) {
        if tab.status == .notStarted { markUsed(tab) }
        tab.startIfNeeded()
        objectWillChange.send()
    }

    /// Waking or reopening a session counts as using it: it goes to the top (unless you order tabs by hand).
    private func markUsed(_ tab: SessionTab) {
        tab.lastActive = Date()
        objectWillChange.send()
        scheduleSave()
    }

    func archive(_ tab: SessionTab) {
        guard !tab.archived else { return }
        let next = neighbor(of: tab)
        tab.stashDraft()
        tab.terminate()
        tab.archived = true
        tab.status = .archived
        tab.needsAttention = false
        if splitID == tab.id { splitID = nil }
        if selectedID == tab.id { selectedID = next?.id }
        objectWillChange.send()
        updateBadge()
        scheduleSave()
    }

    /// Brings it back and resumes the conversation.
    func unarchive(_ tab: SessionTab) {
        guard tab.archived else { return }
        tab.archived = false
        tab.restart()
        selectedID = tab.id
        objectWillChange.send()
        scheduleSave()
    }

    func reopenClosed(_ id: UUID? = nil) {
        guard let index = id.map({ id in recentlyClosed.firstIndex { $0.id == id } }) ?? (recentlyClosed.isEmpty ? nil : 0)
        else { return }
        let record = recentlyClosed.remove(at: index)
        saveClosed()
        if let running = tabs.first(where: { $0.sessionId != nil && $0.sessionId == record.sessionId }) {
            selectedID = running.id
            return
        }
        let tab = SessionTab(saved: record)
        tab.lastActive = Date()
        tab.archived = false
        tab.status = tab.isAgent ? .starting : .shell
        add(tab, select: true)
    }

    private func saveClosed() {
        if let data = try? Self.encoder.encode(recentlyClosed) { try? data.write(to: Self.closedURL, options: .atomic) }
    }

    /// Name for a past session: what you called it here (All Sessions, an open or closed tab), else /rename or
    /// Claude's title, else your first message.
    func historyName(_ item: HistoryItem) -> String {
        history.name(item.id)
            ?? tabs.first { $0.sessionId == item.id }?.customName
            ?? recentlyClosed.first { $0.sessionId == item.id }?.customName
            ?? item.title
            ?? item.firstPrompt
            ?? String(item.id.prefix(8))
    }

    /// Fresh session in `cwd` (Claude keeps flags like --permission-mode from the tab it came from).
    func newSession(inFolderOf cwd: String?, args: [String] = [], agent: Agent = .claude) {
        guard let cwd, Bounded.exists(cwd) else { NSSound.beep(); return }
        sidebarMode = .open
        if agent == .claude { newClaude(in: cwd, args: args) } else { newAgent(agent, in: cwd) }
    }

    /// Like `claude --continue`: reopen the most recent conversation in `cwd` (or jump to it if it's already a tab);
    /// starts a new session if that folder has none yet.
    func continueLast(in cwd: String, args: [String] = []) {
        guard Bounded.exists(cwd) else { NSSound.beep(); return }
        sidebarMode = .open
        guard let last = HistoryScanner.lastSession(in: cwd) else { newClaude(in: cwd, args: args); return }
        resume(ResumeCommand(sessionId: last.id, args: args), cwd: cwd, quitOriginal: true)
    }

    func openTab(for sessionId: String) -> SessionTab? { tabs.first { $0.sessionId == sessionId } }

    /// What a session ID shown in a terminal leads to: a tab that has it, a Claude Code transcript, or a Codex or
    /// Antigravity conversation and the folder it belongs to.
    enum SessionLink { case tab(SessionTab), transcript(URL), agent(Agent, cwd: String) }

    /// Sessions found by ID, and IDs with none (asked again after a while: the session may be one that is just
    /// starting). Looked up on every pointer move over an ID, so remembered.
    private var foundLinks: [String: SessionLink] = [:]
    private var linkMisses: [String: Date] = [:]

    func sessionLink(_ id: String) -> SessionLink? {
        if let tab = openTab(for: id) { return .tab(tab) }
        if let known = foundLinks[id] { return known }
        if let missed = linkMisses[id], Date().timeIntervalSince(missed) < 30 { return nil }
        var found: SessionLink?
        if let item = history.items.first(where: { $0.id == id }) {
            found = .transcript(URL(fileURLWithPath: item.path))
        } else {
            let dirs = (try? FileManager.default.contentsOfDirectory(at: Registry.projectsDir, includingPropertiesForKeys: nil)) ?? []
            if let url = dirs.lazy.map({ $0.appendingPathComponent(id + ".jsonl") })
                .first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                found = .transcript(url)
            } else if let (agent, cwd) = AgentSessions.locate(id) {
                found = .agent(agent, cwd: cwd)
            }
        }
        guard let found else { linkMisses[id] = Date(); return nil }
        foundLinks[id] = found
        return found
    }

    /// A session ID clicked in a terminal: switch to its tab, or resume it in its own folder.
    func openSessionLink(_ id: String) {
        switch sessionLink(id) {
        case .tab(let tab)?:
            sidebarMode = .open
            if tab.archived { unarchive(tab) } else { selectedID = tab.id }
        case .transcript(let url)?:
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            guard let item = HistoryScanner.read(url, mtime: attrs?[.modificationDate] as? Date ?? Date(),
                                                  size: (attrs?[.size] as? Int) ?? 0) else { NSSound.beep(); return }
            resumeHistory(item)
        case .agent(let agent, let cwd)?:
            guard Bounded.exists(cwd) else { NSSound.beep(); return }
            sidebarMode = .open
            let tab = SessionTab(agent: agent, sessionId: id, cwd: cwd)
            if let name = history.name(id) { tab.customName = name }
            add(tab, select: true)
        case nil:
            NSSound.beep()
        }
    }

    /// Resume a past session as a tab (or jump to it if it's already open) and switch back to Open.
    func resumeHistory(_ item: HistoryItem) {
        guard let cwd = item.cwd, Bounded.exists(cwd) else { NSSound.beep(); return }
        sidebarMode = .open
        resume(ResumeCommand(sessionId: item.id), cwd: cwd, quitOriginal: true)
    }

    func rename(_ tab: SessionTab, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        tab.customName = trimmed.isEmpty ? nil : trimmed
        // Remember the name by session, so it survives closing the tab and shows in All Sessions.
        if let id = tab.sessionId { history.setName(id, tab.customName) }
        scheduleSave()
    }

    func setGroup(_ tab: SessionTab, _ group: String?) {
        let trimmed = group?.trimmingCharacters(in: .whitespaces)
        tab.group = (trimmed?.isEmpty ?? true) ? nil : trimmed
        objectWillChange.send()
        scheduleSave()
    }

    /// Drag-reorder inside one sidebar section (Pinned, the list, or a folder group). The section's tabs swap
    /// places among the spots they already hold, so other sections and folder groups stay put. Dragging an
    /// unpinned tab turns on manual order.
    func move(_ section: [SessionTab], from offsets: IndexSet, to destination: Int) {
        if section.contains(where: { !$0.pinned }) { manualOrder = true }
        var moved = section
        moved.move(fromOffsets: offsets, toOffset: destination)
        let slots = section.compactMap { tab in tabs.firstIndex { $0.id == tab.id } }.sorted()
        guard slots.count == moved.count else { return }
        var list = tabs
        for (slot, tab) in zip(slots, moved) { list[slot] = tab }
        tabs = list
        scheduleSave()
    }

    /// Store the order the sidebar shows right now, so switching to manual order moves nothing.
    private func freezeOrder() {
        let live = tabs.filter { !$0.archived }
        let rest = live.filter { !$0.pinned }.sorted { $0.lastActive > $1.lastActive }
        tabs = live.filter(\.pinned) + (layout == .projects ? Self.grouped(rest).flatMap(\.tabs) : rest)
            + tabs.filter(\.archived)
        scheduleSave()
    }

    func selectIndex(_ i: Int) {
        let ordered = self.ordered
        guard ordered.indices.contains(i) else { return }
        selectedID = ordered[i].id
    }

    func selectRelative(_ delta: Int) {
        let ordered = self.ordered
        guard !ordered.isEmpty else { return }
        let current = ordered.firstIndex { $0.id == selectedID } ?? 0
        selectedID = ordered[(current + delta + ordered.count) % ordered.count].id
    }

    private func selectionChanged() {
        if let tab = selected, tab.status == .notStarted { markUsed(tab) }
        selected?.startIfNeeded()
        // Jumping to a tab (⌘1…9, ⌘J, ⌘K) inside a collapsed folder group opens that group.
        if layout == .projects, let key = selected?.groupKey, collapsedGroups.contains(key) {
            collapsedGroups.remove(key)
            UserDefaults.standard.set(Array(collapsedGroups), forKey: "collapsedGroups")
        }
        selected?.needsAttention = false
        updateBadge()
        UserDefaults.standard.set(selectedID?.uuidString, forKey: "selectedTab")
        ActiveSession.publish(self)
    }

    /// ⌘J: the session that's been waiting for you the longest.
    func jumpToNeedsYou() {
        let waiting = liveTabs.filter { $0.id != selectedID && ($0.needsAttention || $0.status == .waiting) }
            .sorted { ($0.attentionSince ?? $0.lastActive) < ($1.attentionSince ?? $1.lastActive) }
        guard let next = waiting.first else { NSSound.beep(); return }
        sidebarMode = .open
        selectedID = next.id
    }

    func appBecameActive() {
        selected?.needsAttention = false
        updateBadge()
    }

    // MARK: Import

    /// Claude sessions running elsewhere (Terminal, iTerm, …) that aren't in this app yet.
    func importCandidates() -> [RegistryEntry] {
        let ours = Set(tabs.compactMap(\.sessionId))
        let ourShells = tabs.map(\.shellPid).filter { $0 > 0 }
        let myPid = getpid()
        return Registry.running()
            .filter { entry in
                !ours.contains(entry.sessionId)
                    && !ourShells.contains { Registry.pid(entry.pid, descendsFrom: $0) }
                    && !Registry.pid(entry.pid, descendsFrom: myPid)
            }
            .sorted { ($0.startedAt ?? 0) < ($1.startedAt ?? 0) }
    }

    /// Sessions from the last claude-sessions snapshot that aren't running anywhere now.
    func snapshotCandidates() -> [SnapshotEntry] {
        let running = Set(Registry.running().map(\.sessionId))
        let ours = Set(tabs.compactMap(\.sessionId))
        return Registry.snapshot().filter { !running.contains($0.sessionId) && !ours.contains($0.sessionId) }
    }

    /// Reopen external sessions here with `claude --resume`. Optionally quit the originals first so the
    /// same conversation isn't driven from two places, and close their Terminal.app windows.
    func importSessions(_ entries: [RegistryEntry], snapshots: [SnapshotEntry], closeOriginals: Bool) {
        for s in snapshots { newClaude(in: s.cwd, resume: s.sessionId) }
        for entry in entries {
            guard closeOriginals else {
                newClaude(in: entry.cwd, resume: entry.sessionId)
                continue
            }
            let tty = Registry.tty(of: entry.pid)
            kill(entry.pid, SIGTERM)
            waitForExit(entry.pid, attempts: 30) { [weak self] in
                self?.newClaude(in: entry.cwd, resume: entry.sessionId)
                if let tty { Self.closeTerminalWindow(tty: tty) }
            }
        }
    }

    private func waitForExit(_ pid: Int32, attempts: Int, then: @escaping @MainActor () -> Void) {
        if !Registry.isAlive(pid) || attempts == 0 {
            if attempts == 0 { kill(pid, SIGKILL) }
            then()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            MainActor.assumeIsolated { self?.waitForExit(pid, attempts: attempts - 1, then: then) }
        }
    }

    private static func closeTerminalWindow(tty: String) {
        let script = """
        if application "Terminal" is running then
          tell application "Terminal"
            repeat with w in windows
              repeat with t in tabs of w
                if tty of t is "\(tty)" then
                  close w saving no
                  return
                end if
              end repeat
            end repeat
          end tell
        end if
        """
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            var error: NSDictionary?
            NSAppleScript(source: script)?.executeAndReturnError(&error)
        }
    }

    // MARK: Status polling

    private static var testLinked = false

    /// Test hook: TABWISE_TEST_QUEUE=a|b|c sends "a" in the selected Claude tab, then stacks "b" and "c" with ⌘↩
    /// while Claude works on it, and writes what happens to queue-test.txt in the state folder.
    private static var queueStep = 0
    private static var queueLog = ""
    private static var queueAt = Date()
    private func testQueue() {
        guard let spec = ProcessInfo.processInfo.environment["TABWISE_TEST_QUEUE"], let tab = selected, let agent = tab.agent else { return }
        let msgs = spec.components(separatedBy: "|")
        let box = InputBox.read(agent, tab.terminal.getTerminal()) ?? "nil"
        func log(_ s: String) {
            Self.queueLog += String(format: "%6.1f ", Date().timeIntervalSince(tab.startedAt)) + s + "\n"
            try? Self.queueLog.write(to: Self.stateURL.deletingLastPathComponent().appendingPathComponent("queue-test.txt"),
                                     atomically: true, encoding: .utf8)
        }
        let since = Date().timeIntervalSince(Self.queueAt)
        switch Self.queueStep {
        case 0:
            guard tab.status == .idle, tab.claudePid != nil, Date().timeIntervalSince(tab.startedAt) > 8, box == "",
                  // only into the message box, never into a startup question (update, trust, …)
                  agent == .claude || AgentScreen.atMessageBox(agent, tab.terminal.getTerminal()) else { return }
            tab.terminal.insert(msgs[0], submit: true)
            log("sent [\(msgs[0])]")
        case 1..<msgs.count:
            guard since > 2 else { return }
            // "⏎" is a line break; "§" ends a paste and what follows is typed, like pasting and then writing on.
            let parts = msgs[Self.queueStep].replacingOccurrences(of: "⏎", with: "\n").components(separatedBy: "§")
            tab.terminal.insert(parts[0], submit: false)
            if parts.count > 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { tab.terminal.send(txt: parts[1]) }
            }
            log("typed [\(msgs[Self.queueStep])] status \(tab.status)")
        default:
            log("status \(tab.status) queued \(tab.queued) paused \(tab.queuePaused) box [\(box)]")
            if tab.queued.isEmpty, tab.status == .idle, since > 25 {
                log("SCREEN\n" + DraftReader.dump(tab.terminal.getTerminal(), all: true))
                Self.queueStep = 999_999
            }
            if tab.status != .idle || !tab.queued.isEmpty { Self.queueAt = Date() }
            return
        }
        Self.queueAt = Date()
        let step = Self.queueStep
        Self.queueStep += 1
        if step >= 1 {
            let typed = msgs[step]
            func whenShown(_ n: Int, _ then: @escaping () -> Void) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    if n == 4 { log("NOT SHOWN YET\n" + DraftReader.dump(tab.terminal.getTerminal())) }
                    let box = InputBox.read(agent, tab.terminal.getTerminal()) ?? ""
                    let tail = typed.components(separatedBy: "§").last!.trimmingCharacters(in: .whitespaces)
                    if box == typed || (typed.contains("§") && box.hasSuffix(tail)) || n > 20 { then() } else { whenShown(n + 1, then) }
                }
            }
            whenShown(0) { [weak self] in
                log("box before ⌘↩ [\(InputBox.read(agent, tab.terminal.getTerminal()) ?? "nil")]")
                self?.toggleSendWhenDone(tab)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    log("after ⌘↩: queued \(tab.queued) box [\(InputBox.read(agent, tab.terminal.getTerminal()) ?? "nil")] status \(tab.status)")
                    // TABWISE_TEST_QUEUE_EDIT: after the last one, open the editor, change the first, drop the last.
                    if step == msgs.count - 1, ProcessInfo.processInfo.environment["TABWISE_TEST_QUEUE_EDIT"] != nil, let self {
                        self.editQueue(tab)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                            if !tab.queued.isEmpty { tab.queued[0] = "Reply with just the word EDITED." }
                            if tab.queued.count > 1 { tab.queued.removeLast() }
                            log("edited: queued \(tab.queued) editing \(tab.queueEditing) windows \(NSApp.windows.map(\.title))")
                            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                                log("still held after 8s: queued \(tab.queued) status \(tab.status)")
                                NSApp.windows.first { $0.title.hasPrefix("Queued Messages") }?.close()
                                log("closed editor: queued \(tab.queued) editing \(tab.queueEditing)")
                            }
                        }
                    }
                }
            }
        }
        if Self.queueStep >= msgs.count { Self.queueStep = 1_000 }
    }

    /// Test hook: TABWISE_TEST_LINK=<id> prints the ID into the selected tab's screen, double-clicks it (SwiftTerm
    /// selects the word it thinks is there, which checks the geometry), then clicks it once.
    private func testLink() {
        guard !Self.testLinked, let id = ProcessInfo.processInfo.environment["TABWISE_TEST_LINK"],
              let tab = selected, Date().timeIntervalSince(tab.startedAt) > 3, let window = tab.terminal.window else { return }
        Self.testLinked = true
        let view = tab.terminal
        view.feed(text: "\r\n  resume:  cd x && claude --resume \(id)\r\n")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            let t = view.getTerminal()
            var log = ""
            for row in 0..<t.rows {
                guard let text = t.getLine(row: row)?.translateToString(trimRight: true),
                      let r = text.range(of: id) else { continue }
                let col = text.distance(from: text.startIndex, to: r.lowerBound) + 10
                let cellH = view.getOptimalFrameSize().height / CGFloat(t.rows)
                let scale = window.backingScaleFactor
                let cellW = (view.font.advancement(forGlyph: view.font.glyph(withName: "W")).width * scale).rounded() / scale
                let local = NSPoint(x: (CGFloat(col) + 0.5) * cellW, y: view.frame.height - (CGFloat(row) + 0.5) * cellH)
                let inWindow = view.convert(local, to: nil)
                func event(_ type: NSEvent.EventType, _ clicks: Int) -> NSEvent {
                    NSEvent.mouseEvent(with: type, location: inWindow, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
                }
                view.mouseDown(with: event(.leftMouseDown, 2))
                log += "row \(row) col \(col) sessionId(at:) = \(view.sessionId(at: local) ?? "nil")\n"
                log += "double-click selected: [\(view.getSelection() ?? "nil")]\n"
                view.mouseUp(with: event(.leftMouseUp, 2))
                view.selectNone()
                // The single click: should resume the session in a new tab.
                view.mouseDown(with: event(.leftMouseDown, 1)); view.mouseUp(with: event(.leftMouseUp, 1))
                break
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                log += "tabs: " + (self?.tabs.map { "\($0.sessionId ?? "-")@\($0.cwd)" }.joined(separator: ", ") ?? "") + "\n"
                log += "selected: \(self?.selected?.sessionId ?? "-")\n"
                try? log.write(to: Self.stateURL.deletingLastPathComponent().appendingPathComponent("link-test.txt"),
                               atomically: true, encoding: .utf8)
            }
        }
    }

    private func poll() {
        testLink()
        testQueue()
        let entries = Registry.running()
        let appActive = NSApp.isActive
        var statusChanged = false
        refreshTranscripts()
        var processes: [AgentProcess.Proc]?
        for tab in tabs {
            sendScheduledIfDue(tab)
            let previous = tab.status
            if let remote = tab.remote {
                pollRemote(tab, remote)
                if tab.status != previous { statusChanged = true }
                let finished = previous == .working && (tab.status == .idle || tab.status == .waiting)
                if finished || (previous != .waiting && tab.status == .waiting) { attention(tab, appActive) }
                continue
            }
            if tab.status == .exited || tab.status == .notStarted || tab.archived {
                if tab.sendWhenDone { tab.sendWhenDone = false }
                if !tab.queued.isEmpty, !tab.queuePaused {
                    tab.queuePaused = true
                    tab.queuePauseReason = tab.status == .exited ? "the session ended" : "the session isn't running"
                }
                continue
            }
            if let agent = tab.agent, agent != .claude {
                if processes == nil { processes = AgentProcess.all() }
                pollAgent(tab, agent, processes: processes ?? [])
            } else {
                let match = tab.shellPid > 0
                    ? entries.first { Registry.pid($0.pid, descendsFrom: tab.shellPid) }
                    : nil
                tab.claudePid = match?.pid
                if let match {
                    if tab.sessionId != match.sessionId { tab.sessionId = match.sessionId; scheduleSave() }
                    tab.registryName = match.name
                    if match.cwd != tab.cwd { tab.cwd = match.cwd }
                    tab.status = Self.status(from: match.status)
                    continueAfterLimitIfDue(tab)
                } else if tab.status != .starting || Date().timeIntervalSince(tab.startedAt) > 20 {
                    tab.status = .shell
                }
            }


            if tab.status != previous { statusChanged = true }
            if tab.rerouteWhenIdle, tab.status == .idle {
                tab.reroute(to: tab.tier, sending: nil, note: tab.routeNote)
                continue
            }
            if tab.queueSentAt != nil, tab.status != .idle { tab.queueSentAt = nil } // Claude took the last one
            if tab.sendWhenDone { sendDraftIfDone(tab) } else if !tab.queued.isEmpty { sendQueuedIfDone(tab) }
            let finished = previous == .working && (tab.status == .idle || tab.status == .waiting)
            let nowWaiting = previous != .waiting && tab.status == .waiting
            if finished || nowWaiting { attention(tab, appActive) }
        }
        if statusChanged { objectWillChange.send() } // also refreshes group headers and counts
        let awake: Bool
        switch DeckSettings.keepAwake {
        case .working: awake = liveTabs.contains { $0.status == .working && $0.remote == nil }
        case .open: awake = liveTabs.contains { $0.claudePid != nil }
        case .never: awake = false
        }
        keepAwake.set(awake, reason: "Tabwise: Claude sessions are running")
        if keepingAwake != keepAwake.active { keepingAwake = keepAwake.active }
        if Demo.tabs != nil { Demo.apply(to: tabs); objectWillChange.send() } // README screenshots only
        tick += 1
        if tick % 5 == 1 { refreshMonitors(git: tick % 15 == 1) }
        if tick % 60 == 30 { autoArchiveIdle(); autoSleepIdle() }
        if tick % 2 == 0 { scanDrafts() }
        if tick % 60 == 45 { backup.backupAppData(tabCount: tabs.count) }
        if tick % 3600 == 120 { backupConversationsNow() } // hourly (first run 2 min after launch)
        live.poll()
        onPolled?()
        ActiveSession.publish(self) // picks up new session ids (resume, /clear) and closed tabs
        // Cheap: only touches the disk when something actually changed.
        save()
    }

    /// It finished or needs you, and you're not looking at it.
    private func attention(_ tab: SessionTab, _ appActive: Bool) {
        guard !(appActive && tab.id == selectedID) else { return }
        if !tab.needsAttention { tab.attentionSince = Date() }
        tab.needsAttention = true
        notify(tab, waiting: tab.status == .waiting)
        updateBadge()
    }

    /// Codex / Antigravity: running while their process is in the tab; working or needs-you from the screen; the
    /// conversation the tab is in from their session files (a new one appears once you send the first message).
    private func pollAgent(_ tab: SessionTab, _ agent: Agent, processes: [AgentProcess.Proc]) {
        let pid = tab.shellPid > 0 ? AgentProcess.find(agent, under: tab.shellPid, in: processes) : nil
        tab.claudePid = pid
        guard pid != nil else {
            if tab.status != .starting || Date().timeIntervalSince(tab.startedAt) > 20 { tab.status = .shell }
            return
        }
        tab.status = AgentScreen.status(agent, terminal: tab.terminal.getTerminal(), title: tab.rawTitle)
        if let prompts = ProcessInfo.processInfo.environment["TABWISE_TEST_AGENT_PROMPT"]?.components(separatedBy: "|"), // test hook
           tab.status == .idle, tab.draftRestoreTries < prompts.count, Date().timeIntervalSince(tab.lastDraftRestore) > 8,
           // only into the message box, never into a startup question (update, trust, …)
           AgentScreen.atMessageBox(agent, tab.terminal.getTerminal()) {
            tab.lastDraftRestore = Date()
            tab.terminal.insert(prompts[tab.draftRestoreTries], submit: true)
            tab.draftRestoreTries += 1
        }
        if let typed = ProcessInfo.processInfo.environment["TABWISE_TEST_AGENT_TYPE"], // test hook: type, don't send
           tab.status == .idle, tab.draftRestoreTries == 0, Date().timeIntervalSince(tab.startedAt) > 8,
           AgentScreen.atMessageBox(agent, tab.terminal.getTerminal()) {
            tab.draftRestoreTries = 1
            tab.terminal.insert(typed.replacingOccurrences(of: "\\n", with: "\n"), submit: false)
            testReturn(tab)
        }
        if Self.debugDrafts {
            let line = "\(Date()) \(agent.name) pid=\(pid ?? 0) \(tab.status.label) session=\(tab.sessionId ?? "-") title=\(tab.rawTitle ?? "-")\n"
            let url = Self.stateURL.deletingLastPathComponent().appendingPathComponent("agent-debug.txt")
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
            else { try? line.write(to: url, atomically: true, encoding: .utf8) }
            let screen = AgentScreen.lines(tab.terminal.getTerminal()).joined(separator: "\n")
            try? screen.write(to: url.deletingLastPathComponent().appendingPathComponent("agent-screen-\(agent.rawValue).txt"),
                              atomically: true, encoding: .utf8)
            let t = tab.terminal.getTerminal()
            let cursor = t.getCursorLocation()
            let box = DraftReader.dump(t, all: true) + "\ncursor=\(cursor.x),\(cursor.y) rows=\(t.rows) cols=\(t.cols)\n=== parsed: [\(InputBox.read(agent, t) ?? "nil")]\n"
            try? box.write(to: url.deletingLastPathComponent().appendingPathComponent("agent-box-\(agent.rawValue).txt"),
                           atomically: true, encoding: .utf8)
        }
        // exp-code says which session it has open, so a DeepSeek tab follows /new and /resume exactly.
        if agent == .deepseek, let pid, tick % 3 == 0,
           let id = Bounded.run(timeout: 0.3, fallback: nil, { AgentSessions.expOpenSession(pid: pid) }),
           id != tab.sessionId, !tabs.contains(where: { $0 !== tab && $0.sessionId == id }) {
            tab.sessionId = id
            tab.continueLatest = false
            tab.conversationResetAt = nil
            scheduleSave()
        }
        if tab.sessionId == nil, tick % 3 == 0 {
            let taken = Set(tabs.compactMap(\.sessionId))
            let since = tab.conversationResetAt ?? tab.startedAt.addingTimeInterval(-2)
            let cwd = tab.cwd
            if let id = Bounded.run(timeout: 0.3, fallback: nil, {
                AgentSessions.discover(agent, cwd: cwd, since: since, excluding: taken)
            }) {
                tab.sessionId = id
                tab.continueLatest = false
                tab.conversationResetAt = nil
                scheduleSave()
            }
        }
    }

    /// Titles, previews and last-message times from each tab's transcript, read off the main thread.
    private func refreshTranscripts() {
        guard !transcriptsBusy else { return }
        let jobs = tabs.compactMap { tab in tab.sessionId.map { (tab: tab.id, session: $0, cwd: tab.cwd, agent: tab.agent ?? .claude) } }
        guard !jobs.isEmpty else { return }
        transcriptsBusy = true
        let reader = transcripts
        transcriptQueue.async {
            let results = jobs.compactMap { job in
                reader.read(sessionId: job.session, cwd: job.cwd, agent: job.agent).map { (tab: job.tab, session: job.session, info: $0) }
            }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.transcriptsBusy = false
                    var resort = false
                    for result in results {
                        // A copied conversation is now saved under its own ID: from here on it's resumed, not copied.
                        if let copy = self.tabs.first(where: { $0.id == result.tab }), copy.forkedFrom != nil,
                           copy.sessionId == result.session, result.info.preview != nil {
                            copy.forkedFrom = nil
                            self.scheduleSave()
                        }
                        guard let tab = self.tabs.first(where: { $0.id == result.tab }),
                              tab.sessionId == result.session, result.info != tab.transcript else { continue }
                        tab.transcript = result.info
                        self.learnTier(tab, from: result.info)
                        if let at = result.info.lastUserAt, at > tab.lastActive {
                            tab.lastActive = at
                            resort = true
                        }
                    }
                    // The sidebar sorts on the store, so tell it when a tab's last-message time moved.
                    if resort { self.objectWillChange.send() }
                }
            }
        }
    }

    /// Memory per session (every 5 s) and git state per folder (every 15 s), measured off the main thread.
    private func refreshMonitors(git: Bool) {
        guard !monitorsBusy, Demo.tabs == nil else { return }
        monitorsBusy = true
        let live = liveTabs.filter { $0.remote == nil }
        let pids = live.map { ($0.id, $0.claudePid ?? $0.shellPid) }
        let folders = git ? Array(Set(live.map(\.cwd))) : []
        DispatchQueue.global(qos: .utility).async {
            let memory = Dictionary(pids.map { ($0.0, $0.1 > 0 ? ProcessMemory.footprint(ofTree: $0.1) : 0) },
                                    uniquingKeysWith: { a, _ in a })
            var gitInfo: [String: GitInfo?] = [:]
            for folder in folders { gitInfo[folder] = GitInfo.read(folder) }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.monitorsBusy = false
                    var changed = false
                    for tab in self.tabs {
                        if let m = memory[tab.id], m != tab.memory { tab.memory = m; changed = true }
                        if let g = gitInfo[tab.cwd], g != tab.git { tab.git = g }
                    }
                    if changed { self.objectWillChange.send() } // footer total
                }
            }
        }
    }

    private static let debugDrafts = ProcessInfo.processInfo.environment["TABWISE_DEBUG_DRAFTS"] != nil
    private static var testTyped = false

    /// Save what's typed in each agent input box; after a restart, type the saved draft back in.
    private func scanDrafts() {
        for tab in liveTabs where tab.claudePid != nil && (tab.status == .idle || tab.status == .working) {
            guard let agent = tab.agent, tab.terminal.atBottom else { continue }
            let t = tab.terminal.getTerminal()
            guard let text = InputBox.read(agent, t) else { continue }
            if Self.debugDrafts {
                let dump = DraftReader.dump(t) + "\n=== parsed: [\(text)]\n"
                try? dump.write(to: Self.stateURL.deletingLastPathComponent().appendingPathComponent("draft-debug.txt"),
                                atomically: true, encoding: .utf8)
                if !Self.testTyped, let typed = ProcessInfo.processInfo.environment["TABWISE_TEST_TYPE"],
                   tab.status == .idle, Date().timeIntervalSince(tab.startedAt) > 6 {
                    Self.testTyped = true
                    tab.terminal.insert(typed.replacingOccurrences(of: "\\n", with: "\n"), submit: false)
                    testReturn(tab)
                }
            }
            if let pending = tab.pendingDraft {
                // Wait until Claude has settled, then type it into the empty box. A big conversation can still be
                // loading and drop the text, so keep it (and the Draft badge) until it actually shows up, retrying.
                guard tab.status == .idle, Date().timeIntervalSince(tab.startedAt) > 4 else { continue }
                if !text.isEmpty || tab.draftRestoreTries >= 10 {
                    tab.pendingDraft = nil // it's in the box (or you typed something else there)
                } else {
                    if Date().timeIntervalSince(tab.lastDraftRestore) > 4 {
                        tab.draftRestoreTries += 1
                        tab.lastDraftRestore = Date()
                        tab.terminal.insertQueued(pending.replacingOccurrences(of: "\u{0}", with: " "))
                    }
                    continue
                }
            }
            let draft = text.isEmpty ? nil : tab.terminal.expandPastes(text) ?? text
            if draft != tab.draft { tab.draft = draft }
        }
    }

    /// Send When Done (⌘↩): you've finished writing a message; Tabwise sends it once Claude finishes what it's
    /// doing, instead of it cutting into the running turn. Right away if Claude is already idle.
    ///
    /// Pressed again while Claude works, it stacks messages: each ⌘↩ takes what's in the input box into a queue
    /// and empties the box for the next one; they go out one per turn, oldest first. ⌘↩ on an empty box takes
    /// the last queued message back to edit (or resumes a paused queue). A message the box only shows as a
    /// placeholder Tabwise can't fill in ("[Image #1]", a paste from before Tabwise started) can't be typed
    /// again, so it stays in the box and goes first, the way a single Send When Done always worked.
    func toggleSendWhenDone(_ tab: SessionTab) {
        if tab.sendWhenDone { tab.sendWhenDone = false; return }
        guard let agent = tab.agent, tab.claudePid != nil, tab.terminal.atBottom, let text = InputBox.read(agent, tab.terminal.getTerminal())
        else { NSSound.beep(); return }
        if text.isEmpty {
            if tab.queuePaused {
                tab.queuePaused = false
                sendQueuedIfDone(tab)
            } else if let last = tab.queued.popLast() {
                tab.terminal.insertQueued(last)
                tab.draft = last
                scheduleSave()
            } else {
                NSSound.beep()
            }
            return
        }
        // Nothing to wait for: send it now.
        let busy = agent != .claude && AgentScreen.status(agent, terminal: tab.terminal.getTerminal(), title: tab.rawTitle) != .idle
        if tab.queued.isEmpty, tab.status == .idle, !busy, !tab.awaitingTurn, tab.pendingDraft == nil {
            tab.draft = text
            tab.sendWhenDone = true
            sendDraftIfDone(tab)
            return
        }
        // Long pastes show as "[Pasted text #1 +4 lines]" and images as "[Image #2]": put back what was pasted
        // (an image as its file), so it can be typed again later.
        guard InputBox.showsAll(agent, tab.terminal.getTerminal()),
              let full = tab.terminal.expandPastes(text), Self.queueable(full) else {
            // Can't be typed back (an image or a paste from before Tabwise started): it waits in the box
            // instead, ahead of the queue.
            tab.draft = text
            tab.sendWhenDone = true
            return
        }
        tab.queued.append(full)
        clearInputBox(tab, text)
        tab.draft = nil
        scheduleSave()
    }

    func editQueue(_ tab: SessionTab) { QueueEditor.shared.show(tab, store: self) }

    /// The queue window closed: drop emptied messages, save, and let the queue go on.
    func finishQueueEdit(_ tab: SessionTab) {
        tab.queueEditing = false
        tab.queued = tab.queued.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if tab.queued.isEmpty { tab.queuePaused = false }
        scheduleSave()
    }

    func clearQueue(_ tab: SessionTab) {
        tab.queued = []
        tab.queuePaused = false
        scheduleSave()
    }

    /// Whether a message can leave the input box and be typed in again later, as it was.
    private static func queueable(_ text: String) -> Bool {
        let rest = text.replacingOccurrences(of: DropTerminalView.imageTokenPattern, with: "", options: .regularExpression)
        return rest.range(of: #"\[(Pasted text|Image|Pasted [Cc]ontent|Attachment)[^\]]*\]"#, options: .regularExpression) == nil
    }

    /// A message as the input box shows it, for comparing: images (Claude's "[Image #3]", or Tabwise's image
    /// token for the file) count the same, and whitespace doesn't count.
    private static func comparable(_ s: String) -> String {
        s.replacingOccurrences(of: DropTerminalView.imageTokenPattern, with: "<image>", options: .regularExpression)
            .replacingOccurrences(of: #"\[Image #\d+\]"#, with: "<image>", options: .regularExpression)
            .filter { !$0.isWhitespace }
    }

    /// Empties the agent's input box: one Backspace per character (and line break), plus a few spare; extras do
    /// nothing in an empty box. Not Esc or Ctrl-C, which would stop the turn Claude is working on.
    private func clearInputBox(_ tab: SessionTab, _ text: String) {
        tab.terminal.send(txt: "\u{5}") // Ctrl-E: the cursor to the end of the line, in case it was moved
        tab.terminal.send(txt: String(repeating: "\u{7f}", count: text.count + 8))
    }

    /// The next queued message, once Claude is done with the last one: idle, nothing typed in the box, and not
    /// asking you anything.
    private func sendQueuedIfDone(_ tab: SessionTab) {
        guard let wait = queueWaitReason(tab) else {
            if tab.queueWait != nil { tab.queueWait = nil }
            return
        }
        // Shown on the tab's "N queued" (hover), so a queue that doesn't move says why.
        if wait != "" {
            if tab.queueWait != wait { tab.queueWait = wait }
            return
        }
        if tab.queueWait != nil { tab.queueWait = nil }
        guard let agent = tab.agent else { return }
        // The turn stopped without finishing (an API error, the Mac slept, you pressed Esc): wait for you.
        if agent == .claude, DraftReader.turnFailed(tab.terminal.getTerminal()) {
            tab.queuePaused = true
            tab.queuePauseReason = "the last turn didn't finish (an error, Esc, or the Mac slept)"
            NSSound.beep()
            return
        }
        let next = tab.queued.removeFirst()
        tab.queueSentAt = Date()
        tab.lastActive = Date()
        scheduleSave()
        tab.terminal.insertQueued(next) { [weak self] in self?.submitQueued(tab, agent, next, tries: 0) }
    }

    /// Return on a queued message once the box shows it. Agents can show a paste a moment late, and something
    /// else may sit in the box unseen; Return then would send both as one message, so the queue pauses instead.
    private func submitQueued(_ tab: SessionTab, _ agent: Agent, _ message: String, tries: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, !tab.archived, tab.claudePid != nil else { return }
            let t = tab.terminal.getTerminal()
            let box = InputBox.read(agent, t) ?? ""
            let shown = Self.comparable(tab.terminal.expandPastes(box) ?? box), sent = Self.comparable(message)
            let matches = shown == sent
                || box.range(of: #"^\[(Pasted text|Pasted content)[^\]]*\]$"#, options: .regularExpression) != nil // a long paste
                || (!InputBox.showsAll(agent, t) && shown.count >= 30 && sent.hasPrefix(String(shown.prefix(30))))
            if matches {
                // Return, the way the key does: the model router gets to look at the message first.
                if !self.returnPressed(tab) { tab.terminal.send(txt: "\r") }
            } else if shown.isEmpty, tries < 12 {
                self.submitQueued(tab, agent, message, tries: tries + 1) // not on screen yet
            } else {
                tab.queuePaused = true
                tab.queuePauseReason = "the input box showed something other than the message about to go out, so it wasn't sent"
                NSSound.beep()
            }
        }
    }

    /// Why the next queued message can't go out yet: nil when there's nothing to send (or it's paused, which the
    /// tab shows on its own), "" when it can go now, else the reason in a few words.
    private func queueWaitReason(_ tab: SessionTab) -> String? {
        guard !tab.queued.isEmpty, !tab.queuePaused, let agent = tab.agent else { return nil }
        if tab.queueEditing { return "the Queued Messages window is open" }
        if tab.pendingDraft != nil { return "a saved draft is being typed back in" }
        switch tab.status {
        case .working: return "\(agent.name) is working on the current turn"
        case .waiting: return "\(agent.name) is asking you something"
        case .idle: break
        default: return "the session isn't ready yet"
        }
        // Just sent one and Claude hasn't picked it up yet (a reply can start a second or two later).
        if tab.awaitingTurn { return "waiting for \(agent.name) to pick up the last one" }
        guard tab.terminal.atBottom, let box = InputBox.read(agent, tab.terminal.getTerminal()) else {
            return "the input box isn't on screen (a menu or dialog is open, or the tab is scrolled up)"
        }
        if !box.isEmpty { return "something is typed in the input box; send or clear it" }
        return ""
    }

    // MARK: Usage limit

    /// The session stopped on the 5-hour limit: a minute and a half after it resets (Claude Code's own
    /// "continue automatically" goes first if it fires), type "continue", once, if nothing was sent since and
    /// the input box is empty. Not for a limit hit more than 12 hours ago (an old tab opened again).
    private func continueAfterLimitIfDue(_ tab: SessionTab) {
        guard DeckSettings.continueAfterLimit, let reset = tab.transcript.limitResetAt,
              let id = tab.transcript.limitId, tab.limitContinued != id else { return }
        let since = Date().timeIntervalSince(reset)
        guard since >= 90, since < 12 * 3600, tab.status == .idle, tab.pendingDraft == nil, !tab.archived,
              let box = InputBox.read(.claude, tab.terminal.getTerminal()), box.isEmpty else { return }
        tab.limitContinued = id
        tab.terminal.send(txt: "continue")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak tab] in
            guard let tab, tab.claudePid != nil,
                  InputBox.read(.claude, tab.terminal.getTerminal())?.trimmingCharacters(in: .whitespaces) == "continue"
            else { return }
            tab.terminal.send(txt: "\r")
            tab.lastActive = Date()
        }
    }

    // MARK: Scheduled messages

    func schedule(_ tab: SessionTab, _ text: String, at: Date) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        tab.scheduled.append(ScheduledMessage(at: at, text: text))
        tab.scheduled.sort { $0.at < $1.at }
        scheduleSave()
    }

    func unschedule(_ tab: SessionTab, _ id: UUID) {
        tab.scheduled.removeAll { $0.id == id }
        scheduleSave()
    }

    /// A scheduled message that's due joins the queue (first in line) and goes out once the session is free;
    /// a sleeping session is woken for it.
    private func sendScheduledIfDue(_ tab: SessionTab) {
        guard !tab.scheduled.isEmpty, !tab.archived, tab.agent != nil else { return }
        let now = Date()
        let due = tab.scheduled.filter { $0.at <= now }
        guard !due.isEmpty else { return }
        tab.scheduled.removeAll { $0.at <= now }
        tab.queued.insert(contentsOf: due.map(\.text), at: 0)
        tab.queuePaused = false
        if tab.status == .notStarted { wake(tab) } else if tab.status == .exited { tab.restart() }
        objectWillChange.send()
        scheduleSave()
    }

    private func sendDraftIfDone(_ tab: SessionTab) {
        // Only when the turn is over: not while it works, and never while Claude asks you something
        // (Return there would answer the question).
        guard tab.status == .idle, tab.pendingDraft == nil, let agent = tab.agent else { return }
        // No input box on screen (a dialog, a menu): try again on the next poll.
        guard tab.terminal.atBottom, let text = InputBox.read(agent, tab.terminal.getTerminal()) else { return }
        tab.sendWhenDone = false
        guard !text.isEmpty else { return } // you sent or cleared it yourself
        // The turn stopped without finishing (an API error, the Mac slept, you pressed Esc): keep the draft unsent.
        guard agent != .claude || !DraftReader.turnFailed(tab.terminal.getTerminal()) else { NSSound.beep(); return }
        if returnPressed(tab) { return } // the router restarted the session on another model with the draft
        tab.terminal.send(txt: "\r")
        tab.draft = nil
        tab.lastActive = Date()
        tab.queueSentAt = Date() // queued messages wait for this one's turn
    }

    // MARK: Model router

    /// Return was pressed in `tab`'s terminal. True when the model router took the message over.
    func returnPressed(_ tab: SessionTab) -> Bool {
        // Codex and Antigravity keep running under a new conversation after "/new" or "/clear", and only their
        // files say which. Forget the old one now, or a restart would resume it and send your next message there.
        if let agent = tab.agent, agent != .claude, tab.status == .idle, tab.sessionId != nil, tab.terminal.atBottom,
           let typed = InputBox.read(agent, tab.terminal.getTerminal())?.lowercased(), typed == "/new" || typed == "/clear" {
            tab.sessionId = nil
            tab.conversationResetAt = Date()
            scheduleSave()
        }
        return routeMessage(tab)
    }

    /// Test hook (TABWISE_TEST_RETURN): press Return on what a test just typed, the way the key does ("key": as
    /// a key event through the window, so the terminal's own key handling is part of the test).
    private func testReturn(_ tab: SessionTab) {
        guard let mode = ProcessInfo.processInfo.environment["TABWISE_TEST_RETURN"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, tab.status == .idle else { return }
            if mode == "key", let window = tab.terminal.window {
                window.makeFirstResponder(tab.terminal)
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, characters: "\r",
                                             charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)
                self.routerLog("test return: key event posted=\(event != nil)")
                if let event { NSApp.postEvent(event, atStart: false) }
                return
            }
            let routed = self.routeMessage(tab)
            self.routerLog("test return: routed=\(routed)")
            if !routed { tab.terminal.send(txt: "\r") }
        }
    }

    private func routerLog(_ text: String) {
        guard Self.debugDrafts else { return }
        let url = Self.stateURL.deletingLastPathComponent().appendingPathComponent("router-debug.txt")
        let line = "\(Date()) \(text)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }

    /// Return was pressed in `tab`'s message box (or Send When Done is about to press it). The router reads
    /// the message off the screen and judges the job. When another model should take it, the agent is
    /// restarted on that model, resuming the conversation, with the message handed over as it starts; then
    /// this returns true and the Return must not reach the agent. False: send it as usual.
    func routeMessage(_ tab: SessionTab) -> Bool {
        guard Router.routes(model: tab.modelPick, effort: tab.effortPick), !tab.archived, let agent = tab.agent,
              tab.status == .idle, tab.claudePid != nil, tab.pendingDraft == nil, tab.firstPrompt == nil,
              tab.forkedFrom == nil, // a copy not saved yet: stays on its original's model for now
              tab.terminal.atBottom, // scrolled back, the screen may show an earlier message box
              let text = InputBox.read(agent, tab.terminal.getTerminal()), !text.isEmpty,
              InputBox.resendable(text), InputBox.showsAll(agent, tab.terminal.getTerminal()) else { return false }
        // Whether there's a conversation to carry over. Unknown (the disk is slow, or a Codex / Antigravity tab
        // that picked up the folder's latest conversation and hasn't shown which): leave the tab alone.
        let fresh: Bool
        if agent == .claude, let id = tab.sessionId {
            guard let exists = Bounded.run(timeout: 0.3, fallback: Bool?.none, { Registry.transcriptExists(id) }) else { return false }
            fresh = !exists
        } else if agent == .claude {
            fresh = true
        } else {
            guard tab.sessionId != nil || (!tab.continueLatest && tab.conversationResetAt == nil) else { return false }
            fresh = tab.sessionId == nil
        }
        let verdict = Router.classify(text, agent: agent)
        routerLog("\(agent.name) [\(text.prefix(80))] verdict=\(verdict.tier.rawValue) followUp=\(verdict.followUp) explicit=\(verdict.explicit) (\(verdict.reason)) fresh=\(fresh) current=\(tab.tier?.rawValue ?? "-") tokens=\(tab.transcript.contextTokens ?? -1)")
        let info = tab.transcript
        // With the model set by you, a tier changes only the effort, and any conversation fits.
        let modelMoves = tab.modelPick == .auto && Router.routeModel
        let situation = Router.Situation(current: tab.tier, fresh: fresh, lastActivity: fresh ? nil : info.lastReplyAt,
                                         contextTokens: fresh ? nil : info.contextTokens,
                                         roomy: Set(Tier.allCases.filter { !modelMoves || Router.holdsAnything(agent, $0) }))
        guard let target = Router.decide(verdict, situation) else { return false }
        let note = "\(target.name) job: \(verdict.reason)"
        // Nothing to restart for when both tiers run on the same model and effort.
        guard Router.flags(agent, tier: target, model: tab.modelPick, effort: tab.effortPick)
                != Router.flags(agent, tier: tab.tier, model: tab.modelPick, effort: tab.effortPick) else {
            tab.tier = target
            tab.routeNote = note
            scheduleSave()
            return false
        }
        tab.reroute(to: target, sending: text, note: note)
        scheduleSave()
        return true
    }

    /// Your choice for one session (tab menu → Model / Effort): automatic, the agent's own setting, or a model
    /// or effort you name. A running agent restarts on it, resuming the conversation, once it isn't in the
    /// middle of a turn.
    func setPicks(_ tab: SessionTab, model: Pick? = nil, effort: Pick? = nil) {
        guard let agent = tab.agent else { return }
        let before = Router.flags(agent, tier: tab.tier, model: tab.modelPick, effort: tab.effortPick)
        if let model { tab.modelPick = model }
        if let effort { tab.effortPick = effort }
        // Back on automatic with no tier yet: start from the everyday one, as a new session does.
        if tab.tier == nil, Router.routes(model: tab.modelPick, effort: tab.effortPick) { tab.tier = .everyday }
        tab.routeNote = nil
        scheduleSave()
        objectWillChange.send()
        let after = Router.flags(agent, tier: tab.tier, model: tab.modelPick, effort: tab.effortPick)
        guard before != after, !tab.archived, tab.claudePid != nil else { return }
        if tab.status == .idle { tab.reroute(to: tab.tier, sending: nil, note: nil) } else { tab.rerouteWhenIdle = true }
    }

    /// The router was turned on or off, or its tiers changed (Settings, or "Automatic" in a session's menu):
    /// learn what the open sessions run on, so the next message is judged against it.
    func routerChanged() {
        for tab in liveTabs { learnTier(tab, from: tab.transcript) }
        objectWillChange.send()
    }

    /// The tier a tab is really on, from the model its last reply was written with: tabs the router didn't
    /// start, and ones where you changed the model inside the agent yourself.
    private func learnTier(_ tab: SessionTab, from info: TranscriptInfo) {
        guard Router.routes(model: tab.modelPick, effort: tab.effortPick), let agent = tab.agent, let model = info.model,
              let at = info.lastReplyAt, at > tab.startedAt, // a reply from before this start says nothing about now
              let actual = Router.tier(agent, model: model, effort: info.effort,
                                       byModel: Router.routeModel && tab.modelPick == .auto,
                                       byEffort: Router.routeEffort && tab.effortPick == .auto),
              actual != tab.tier else { return }
        tab.tier = actual
        scheduleSave()
    }

    var totalMemory: UInt64 { liveTabs.reduce(0) { $0 + $1.memory } }

    /// Settings → Auto-archive: stop idle, unpinned sessions you haven't messaged in N days.
    private func autoArchiveIdle() {
        let days = DeckSettings.autoArchiveDays
        guard days > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
        for tab in liveTabs where tab.isAgent && tab.remote == nil && !tab.pinned && tab.id != selectedID
            && tab.status == .idle && tab.lastActive > .distantPast && tab.lastActive < cutoff {
            archive(tab)
        }
    }

    /// Settings → Put idle sessions to sleep (off by default): stop sessions you haven't used in N hours, to free
    /// memory. Not pinned ones, the one you're on, or ones with something left to send.
    private func autoSleepIdle() {
        let hours = DeckSettings.autoSleepHours
        guard hours > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(hours) * 3600)
        for tab in liveTabs where tab.isAgent && !tab.pinned && tab.id != selectedID && tab.id != splitID
            && tab.status == .idle && tab.claudePid != nil && tab.queued.isEmpty && tab.scheduled.isEmpty
            && !tab.sendWhenDone && !tab.needsAttention // a reply you haven't seen yet
            && tab.lastActive > .distantPast && tab.lastActive < cutoff {
            sleep(tab)
        }
    }

    private static func status(from raw: String?) -> TabStatus {
        switch raw {
        case "busy": .working
        case let s? where s.hasPrefix("waiting"): .waiting
        default: .idle
        }
    }

    private func notify(_ tab: SessionTab, waiting: Bool) {
        let content = UNMutableNotificationContent()
        content.title = tab.displayName
        content.subtitle = waiting ? "Needs your input" : "Finished"
        content.body = tab.transcript.preview ?? tab.shortPath
        content.sound = .default
        content.userInfo = ["tab": tab.id.uuidString]
        let request = UNNotificationRequest(identifier: tab.id.uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func updateBadge() {
        let count = tabs.filter(\.needsAttention).count
        NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
    }

    // MARK: Persistence

    func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated {
                self?.saveScheduled = false
                self?.save()
            }
        }
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    func save() {
        guard !shuttingDown else { return } // keep the "was running" flags written at quit
        let records = tabs.map { tab -> SavedTab in var r = tab.saved; r.title = nil; return r }
        guard let data = try? Self.encoder.encode(records), data != lastWritten else { return }
        let fm = FileManager.default
        // Keep the previous non-empty state around in case the main file is ever damaged.
        if let previous = try? Data(contentsOf: Self.stateURL),
           let old = try? Self.decoder.decode([SavedTab].self, from: previous), !old.isEmpty {
            try? fm.removeItem(at: Self.backupURL)
            try? previous.write(to: Self.backupURL, options: .atomic)
        }
        if (try? data.write(to: Self.stateURL, options: .atomic)) != nil { lastWritten = data }
    }

    private func load() -> [SavedTab] {
        for url in [Self.stateURL, Self.backupURL] {
            if let data = try? Data(contentsOf: url), let saved = try? Self.decoder.decode([SavedTab].self, from: data) {
                if url == Self.stateURL { lastWritten = data }
                return saved
            }
        }
        return []
    }

    func applyFont() {
        for tab in tabs { Theme.apply(to: tab.terminal) }
        UserDefaults.standard.set(Theme.fontSize, forKey: "fontSize")
    }

    /// Your real conversations (not one-message automated runs), plus anything pinned or open.
    func backupConversationsNow() {
        let open = Set(tabs.compactMap(\.sessionId))
        let ids = Set(history.items.filter { !$0.isTrivial || history.isPinned($0.id) || open.contains($0.id) }.map(\.id))
        backup.backupAppData(tabCount: tabs.count)
        backup.backupConversations(sessionIds: ids, items: history.items, tabCount: tabs.count)
    }

    func shutdown() {
        ActiveSession.publish(self, quitting: true)
        save()
        shuttingDown = true
        backup.backupAppData(tabCount: tabs.count)
        for tab in tabs { tab.terminate() }
        computers.shutdown()
    }
}
