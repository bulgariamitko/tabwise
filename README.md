# Tabwise

**All your coding-agent sessions in one window.** Tabwise is a native macOS terminal built for people who run
many [Claude Code](https://docs.claude.com/en/docs/claude-code/overview) sessions at once (and Codex and Antigravity
next to them): every session is a tab in a sidebar with live status, and nothing is lost when you quit, restart, or
move to a new Mac.

**[Download the latest version](https://github.com/bulgariamitko/tabwise/releases/latest)** · macOS 14 or later · Apple Silicon and Intel

![Tabwise: sessions in a sidebar with live status, folder colors, git branches and drafts](docs/screenshot.png)

## Features

**Sessions**
- Every session is a tab: **working**, **waiting for you**, or **idle**, with notifications and a Dock badge when one finishes or needs input. <kbd>⌘J</kbd> jumps to the one that has waited longest.
- **Claude Code, Codex and Antigravity** side by side: pick the agent when you start a session, or right-click a tab → New Session in This Folder. Codex and Antigravity tabs get the MCP servers Claude Code has for their folder (Settings → Share Claude's MCP servers).
- **Continue in a new session**: right-click a session → Continue in New Session. *Full Copy* starts a new session that knows the whole conversation (Claude, Codex, DeepSeek); *Summary* starts a nearly empty one that first reads a short record of it, in any agent, so you can move work from Claude to Codex and back. The original session stays as it is.
- **Your other Macs**: connect any number of them over SSH (Settings → Manage Computers…; works well with Tailscale) and see their sessions live in the sidebar. Right-click a Claude session → Send to Computer to continue it there, so it keeps running with this Mac closed, and Bring Back to This Mac when you want it here. Put to Sleep stops it there to free memory, and voice mode uses this Mac's microphone when the other one has none. Tabwise asks before committing or pushing anything; files git ignores, or a folder that isn't under git, are copied directly. The project's memory goes along, and so can your Claude setup: settings, hooks, skills, plugins and MCP servers (including the passwords in them; asked once per computer). SSH keys and logins don't. The other Mac needs Tabwise, git, Remote Login and someone logged in to its desktop.
- **Open Folder** (<kbd>⌘T</kbd>): pick a folder and Tabwise continues its last conversation, or untick the box to start a new one. Or right-click a folder in Finder → Quick Actions (or Services) → New / Continue Tabwise Session Here.
- **Import** the sessions you already have running in Terminal (offered the first time you open Tabwise, and any time from File → Import Sessions… <kbd>⇧⌘I</kbd>), or **resume** any session by pasting `claude --resume <id>` (File → Resume Session… <kbd>⌘R</kbd>; flags are kept).
- Sorted by the session you last used, **grouped by folder** in collapsible groups that still show what's working inside, or **dragged into your own order**. The ⚡ button shows only active sessions. Every folder gets its own color.
- Pin, rename, color-label, add notes, archive, or **put a tab to sleep** to free its memory (it moves to a compact Asleep section and resumes where it was when you open it). Closing a pinned tab asks first and offers sleep instead; optionally, idle sessions go to sleep by themselves after a few hours (off by default).
- **Split view**, <kbd>⌘K</kbd> quick switcher, menu bar icon with live counts, keyboard shortcuts for tab actions (shown in the right-click menu).

**Messages**
- **Queue messages while the agent works** (Claude Code, Codex, Antigravity, DeepSeek): type a message and press <kbd>⌘↩</kbd>, and it waits for the current turn to finish instead of cutting in. Press it again for each new message to stack as many as you like; they go out one by one, each after the previous reply. Tabwise restores unsent drafts across restarts. When it cannot reconstruct a paste or image, the message waits in the input box. Click "N queued" on the tab to edit, reorder or remove them before they're sent; hover it to see what the queue is waiting for.
- **Schedule a message**: right-click a session → Messages → Schedule Message… to send it at a set time (it waits for a turn in progress, and wakes a sleeping session).
- **See what you pasted**: click a `[Pasted text #1 +14 lines]` or `[Image #1]` in a session to open the full text or the picture in its own window, with a Copy button. Works for messages you sent long ago too.
- **Saved prompts** (<kbd>⌃⌘1</kbd>…<kbd>⌃⌘9</kbd>) and sending one prompt to several sessions.

**Models and permissions**
- **Model router** (off by default; Settings → Model Router): Tabwise reads the message you send and **puts the job on the model that fits it**: a light model for questions and chores, your everyday model for normal work, the strongest one for design, hard bugs and big changes. It works for Claude Code, Codex and Antigravity, and you choose the model and effort for each level. It switches **only when that pays off** (at a conversation's first message, up when the work clearly gets harder, down while the conversation is still short or after an hour's pause), because a switch makes the agent re-read the whole conversation at full price.
- **Each session can have its own model and effort**: right-click it → Session Settings → Model or Effort to set them by hand, and leave the others automatic. This works with the router off too. Or just write "use Fable" or "use a cheaper model" in a message.
- **Auto-allow what auto mode blocks** (Claude Code, on by default): when auto mode's safety check blocks a command, Claude goes ahead instead of asking "Auto mode blocked … Allow it?". Answering Yes to Claude Code's "Dangerous rm operation" questions is a separate switch, off by default. Turn auto-allow off for every session in Settings → Sessions, or for one session from its tab's right-click menu → Session Settings; Auto-Allowed Commands… in that menu lists what was let through.

**Mods** (Settings → Mods; each can be switched off)
- Claude Code plugins that ship with Tabwise and load into every session it starts.
- **speak** reads Claude's replies aloud (`/speak stop` and `/speak on`).
- **sudo-box**: Claude runs commands that need sudo itself. A macOS password box says what the command will do and shows it exactly; type your password and the output goes straight back to Claude. Nothing is stored.

**History**
- **All Sessions** lists every past conversation on your Mac with its title, folder and last message, with pins, grouping by folder, search through everything you typed (plus optional full-text search of whole conversations, Latin and Cyrillic), and one-click resume.
- **Click a session ID to resume it**: when a terminal shows a Claude Code, Codex or Antigravity session ID (say, in a `claude --resume <id>` line), click it to open that session in a tab, in its own folder, or to switch to its tab if it's already open.
- **What's New** (Tabwise menu or Help) shows what each version changed.

**Never lose work**
- Tabs and their order, names, pins, notes and colors are restored after quitting or restarting. Sessions that were running start again; the rest start only when you open them, so launch is fast.
- **Unsent prompts are saved**: text typed into the input box but not sent yet survives a crash or restart.
- Optional **iCloud Drive backup** (or any folder, e.g. Dropbox) of Tabwise's data and your conversations, compressed to about a quarter of their size; a new Mac restores everything on first launch.

**Terminal**
- Links and file paths underline on hover and open with a plain click.
- Drop files or images onto a session to attach them; <kbd>⌘V</kbd> pastes clipboard images into Claude. <kbd>⌘⌫</kbd> deletes the previous word.
- Claude Code's voice mode works (hold Space to talk; Settings → Sessions asks macOS for the microphone).
- Built-in [status line](https://github.com/bulgariamitko/claude-code-statusline): model, effort, rate limits, tokens, git and session time.
- Git branch and uncommitted changes, memory use per session, and keep-Mac-awake while sessions work (a coffee-cup icon shows when it's on).

## Install

1. Download `Tabwise-<version>.dmg` from [Releases](https://github.com/bulgariamitko/tabwise/releases/latest), open it and drag Tabwise to Applications.
2. Install Claude Code if you haven't: `curl -fsSL https://claude.ai/install.sh | bash`
3. Open Tabwise. It checks for Claude Code and offers to import the sessions you already have running. Codex and Antigravity are optional.

Tabwise updates itself (Tabwise → Check for Updates…).

## Build from source

Requires Xcode 16 or later.

```sh
git clone https://github.com/bulgariamitko/tabwise.git
cd tabwise
./build.sh install      # builds build.noindex/Tabwise.app and copies it to /Applications
```

`./release.sh` builds a signed, notarized universal `.dmg` plus the Sparkle `appcast.xml` (needs a Developer ID certificate and notarization credentials — see the top of the script).

## Privacy

Tabwise runs entirely on your Mac. It reads Claude Code's own files in `~/.claude` (and Codex's and Antigravity's, if you use them) to show session status and history, never sends your data anywhere, and has no analytics. The only network requests it makes are update checks against this repository's releases, and — only if you turn it on — the backup to your own iCloud Drive or folder.

## Credits

- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) by Miguel de Icaza (MIT) — terminal emulation
- [Sparkle](https://sparkle-project.org) (MIT) — updates
- [claude-code-statusline](https://github.com/bulgariamitko/claude-code-statusline) (MIT) — the built-in status line

## License

[MIT](LICENSE) © 2026 Dimitar Klaturov

Tabwise is an independent project and is not affiliated with or endorsed by Anthropic. Claude and Claude Code are trademarks of Anthropic, PBC.
