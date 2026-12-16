# Docked viewer and document tray

Status: approved with conditions (round 3), conditions written in below. Builds on [markdown-viewer.md](markdown-viewer.md), which is implemented on `feat/markdown-viewer` (not yet released).

## Why

Testing the first version showed two problems:

1. Selecting a path and pressing ⌃⌥O is slow. Claude Code mentions and writes documents all the time; kaju should already know about them.
2. The viewer is a separate window with a Dock icon. The user wants to stay in the terminal.

## What changes, in plain terms

- **Today:** a viewer is a normal window anywhere on screen, and kaju shows a Dock icon while one is open.
  **Now:** a viewer opened for a pane sits on top of that pane (Claude Code's own split, in iTerm2), covering its right half by default, and moves with it. It shows and hides with the pane, like the review panel. No Dock icon. Opening it never takes the keyboard from the terminal.
  **So:** the right half of Claude Code's output, including the right part of its prompt box, is hidden while a document is open. Typing still reaches Claude Code. In tmux and Terminal.app kaju cannot see pane edges, so the viewer covers the right half of the terminal window, which may be a different tmux pane than Claude Code's. Esc or × closes it.
- **Today:** you find documents by selecting their path.
  **Now:** a tray at the top right lists the documents of that Claude Code session. One click opens one. ⌃⌥O and `kaju open` stay.
- **Today:** each opened file gets its own window.
  **Now:** one docked viewer per pane. Opening another document (from the tray, a `[[link]]`, ⌃⌥O or `kaju open`) replaces the one shown. Highlights then show for the new document only; comments on the old one stay in the review with their file and lines.
- Unbound viewers (opened by `kaju open` from somewhere kaju cannot map to a pane) have no terminal to sit on, so they stay normal windows, as today, and still give kaju a Dock icon while open.

## Document tray

One tray per pane: a small panel at the top right of the pane's content area. It lists documents, at most 20, each with its file name, its folder relative to Claude Code's working directory, and a mark: **edited** (reported by the hook) or **mentioned** (seen on screen).

- Order: by the time the document was first added or last **edited**. A new mention of a document already listed does not move it, so screen reads never reshuffle the list.
- Shown when the pane has at least one document and no docked viewer is open, with the review panel's visibility rules (its terminal app or kaju in front, its tab selected). While a docked viewer is open, the tray is hidden and the same list is in a **Docs** menu in the viewer's header, so nothing stacks at the top right.
- Drag by its header to move it. The offset from the content area's top-right corner is saved in `UserDefaults` under `docTrayOffset` (the review panel already uses `trayTopRight`), shared by all trays. A **−** button collapses it to an "N docs" chip; saved as `docTrayCollapsed`.
- Click a document to open it docked. × on a row removes it and adds its real path to the pane's **dismissed** set; a dismissed document comes back only when it is next **edited**, never from a mention.
- The panel class is `DocTrayPanel` (not `TrayPanel`, which is the review panel's).

### Session lifetime

Tray documents keep their `PaneSession` alive (`isEmpty` also checks the document list). The list, the dismissed set and the caches are cleared, and the session can go away, when Claude Code has not been the pane's foreground process for 30 seconds or the pane's tty no longer exists. The 1 s visibility tick runs this check for every session with documents, whether its terminal is in front or not, using liveness cached for 10 seconds per session, on the `work` queue. A docked viewer open at that time stays open until closed.

Both sources must produce the same `Target.key` as ⌃⌥K for the pane: `iterm2:<session>`, `terminal:<tty>:<window>`, `tmux:<address>`. Phase 3 tests this in all three.

### Finding documents

Both sources feed `DocList` and keep only paths that resolve with the existing `DocPath.resolve` rules (cwd, then git root; real path must be a regular `.md`/`.markdown` file).

#### 1. Claude Code hook (edited)

Checked against the Claude Code docs (hooks, tools reference, sandboxing; December 2026). The README shows this snippet and says to add the entry to an existing `PostToolUse` list rather than replace it; hook entries from different settings files are merged by Claude Code.

```json
{ "hooks": { "PostToolUse": [ { "matcher": "Write|Edit",
  "hooks": [ { "type": "command", "command": "kaju track", "timeout": 5 } ] } ] } }
```

- Tools: `Write` and `Edit` are the current file tools (`MultiEdit` is not in the tools reference; `NotebookEdit` is for notebooks and ignored). Files written through Bash (`cat >`, `sed -i`) do not reach this hook; screen watching may still catch them.
- Sandbox: command hooks run outside Claude Code's sandbox, so `kaju track` needs no sandbox setting. Only `kaju open`, run by Claude Code's Bash tool, needs `sandbox.network.allowUnixSockets`.
- Input: stdin is the hook JSON, which for `Write` includes the whole file in `tool_input.content`. `kaju track` reads stdin to EOF, up to 16 MB and within its time budget, so Claude Code's write never fails on a closed pipe. A pure `HookInput.filePath(_ data:) -> String?` in KajuCore returns `tool_input.file_path` when `tool_name` is `Write` or `Edit` and the value is a non-empty string; everything else in the payload (`session_id`, `cwd`, `transcript_path`, `tool_response`) is ignored.
- `kaju track` is handled in `main.swift` before `NSApplication` starts, like `kaju open`.
- Behaviour: never prints to stdout or stderr, always exits 0, total budget 1 second (read, connect, send, short reply wait). Non-markdown paths exit before connecting. If kaju is not running it exits 0 silently.
- Request: `{"op":"track","path":…,"tmux":$TMUX}`. `OpenRequest.parse` accepts `op` `open` or `track`; `line` is ignored for `track`.

#### 2. Screen watching (mentioned)

While iTerm2, Terminal.app or a tmux host is the front app, kaju reads the visible text of the front pane: iTerm2 and tmux every 2 seconds, Terminal.app every 3 seconds (it costs an `osascript`).

- Only panes where Claude Code is the foreground process (liveness, cached 10 seconds per pane). Other terminals are not watched.
- Never prompts: the Terminal.app automation check uses `askUserIfNeeded: false` and skips when not already allowed; iTerm2 is skipped while its helper is not available; tmux needs no permission.
- Terminal.app: one combined AppleScript per read returns the front tab's tty and window id, and returns its contents only when that tty equals one passed in (a validated `/dev/ttysN`) that kaju already knows has Claude Code in front. A tab not yet known costs one read without contents, then a liveness check, and its text is read on the next tick only if Claude Code runs there. No text is ever read from a tab without Claude Code.
- `DocMentions.find(in:)` (pure, KajuCore): splits on whitespace and on Claude Code's frame characters (`│ ┃ ⎿ ● ⏺ ✻ ╭ ╮ ╰ ╯ ─`), extracts the target of markdown links `[text](path.md)`, strips what `DocPath.clean` strips, and keeps tokens ending in `.md` or `.markdown`, with an optional `:N` or `:N-M`. At most 50 per read. Paths with spaces and paths wrapped across two lines are not found (accepted).
- Resolution needs the pane's cwd (`WorkingDirectory.of(tty:)`), cached 30 seconds per pane. Resolved candidates are cached per pane (at most 500, oldest dropped). Candidates that fail to resolve are cached for 10 seconds only, since Claude Code often names a file before writing it.
- Nothing read from the screen is logged or stored; only resolved paths, in memory.
- Menu-bar item **Watch terminal for documents**, saved as `"watchScreen": true` in config. On by default; the README and CHANGELOG say so in the first lines about the feature. Off means no screen reads at all.

## Docked viewer

### Classes

The page logic moves out of `ViewerWindow` into `ViewerController`: the web view, content rules, file watch, rendering, page messages, highlights and selection. Two window classes host it, and a viewer never changes class after it opens:

- `ViewerWindow` (titled `NSWindow`, as today) for unbound viewers.
- `DockedViewerPanel` (`NSPanel`, created with `[.borderless, .nonactivatingPanel]`, `canBecomeKey` true, `canBecomeMain` false, `hidesOnDeactivate` false, collection behaviour `[.fullScreenAuxiliary, .ignoresCycle]`, not `.canJoinAllSpaces`) for bound viewers. Its header holds the file name, a **Docs** menu, ⟳ reload, ⤢ full width and ×, and its left edge can be dragged.

### Window levels

Viewer < tray < review panel < comment input: `.floating`, `.floating + 1`, `.floating + 2`, `.floating + 3`. Default positions: the viewer fills the right part of the content area; the review panel keeps its current default (top right, so it sits over the viewer's content below the header, and can be moved); the tray is hidden while a viewer is open.

### Where it goes

- **Content area (as built):** iTerm2: the window frame when the tab has one session, else the session's frame, less any thin iTerm2 tab-bar window over its top. Terminal.app: the fallback below only (window less 28 points, less 25 more with several tabs); the Accessibility path is deferred, so "always show tab bar" with one tab and full screen may be a little off. The follower runs for as long as the viewer exists, hidden or not (one CoreGraphics call per tick), and the 1 s tick re-checks the area every 5 seconds.
- **Content area (planned):** iTerm2: the session's own frame, which the helper already computes for the `screen` op (new `area` op), so tabs, title bar and other splits are excluded. Terminal.app: the Accessibility frame of the window's scroll area (kaju already needs Accessibility for Terminal.app); if not available, the window frame minus 28 points, plus 25 if the window shows a tab bar. tmux: the host's area. Full screen is covered by the same rules.
- **Frame:** the right `fraction` of the content area, at least 320 points wide (or the whole area if narrower), kept on screen; fraction default 0.5, range 0.3 to 1.0, set by dragging the left edge or ⤢ (toggles between 1.0 and the last fraction); saved as `dockFraction`.
- **Resizing:** when the 0.25 s read sees the window's size change, the content area is fetched at once rather than on the next 1 s tick. With several iTerm2 windows containing the session area, the front-most one in CoreGraphics order is used.
- **Following the terminal:** kaju resolves the terminal window's `CGWindowID` once when the viewer opens (Terminal.app: the AppleScript window id; iTerm2: the iTerm2 window whose CoreGraphics bounds contain the session area). While a docked viewer is visible, a timer on its own queue (`kaju.dock`, not the `work` queue) reads that window's bounds every 0.25 s with `System.frame(ofWindow:)`, in process, and moves the viewer by the same offset when the window moves. The content area itself (which changes on resize, splits or tabs) is fetched again on the 1 s visibility tick. The viewer is hidden when the window is missing, minimised or not on screen (`kCGWindowIsOnscreen`), e.g. on another Space.

### Focus and keys

- Opening a docked viewer orders it front without activating kaju (`orderFrontRegardless`, no `NSApp.activate`). The keyboard stays with the terminal.
- Clicking in the viewer makes it the key window while the terminal stays the active app. Clicking the terminal gives the keyboard back to the terminal; the viewer stays.
- Because kaju is not the active app, its menu does not handle keys for the panel. `DockedViewerPanel.performKeyEquivalent` handles ⌘C, ⌘A (passed to the web view), ⌘R (reload) and ⌘W (close); `cancelOperation` handles Esc (close and return the keyboard to the pane).
- ⌃⌥K: `trigger()` first checks whether a docked viewer is the key window and, if so, asks it for its selection, before the terminal path.
- After a comment from a docked viewer, `returnFocus` makes the viewer key again without activating kaju.
- Visibility while kaju itself is in front (comment input or review panel key): the docked viewer, tray, input and panel of the pane being commented on stay shown, using the same `lastViewer` rule as today.

## Request handling for `open` and `track`

The socket server changes so `track` never waits behind `open`, and a fast-exiting `kaju track` is still mapped to the right pane:

- Right after `accept`, on the accept thread, only: read the peer uid (`getpeereid`), the peer pid (`LOCAL_PEERPID`), and walk the caller's process tree to its tty and to the terminal app that owns it (iTerm2, iTermServer, Terminal.app or unknown). This is in-process `sysctl` work, done before the caller can exit. Later lookups use the tty and terminal kind, never the pid.
- The connection then goes to a concurrent reader queue, at most 8 connections being read at once (a semaphore; extra connections are closed). The reader reads the request (2 s overall deadline) and dispatches: `open` to the existing serial open queue; `track` to a separate track queue. A slow client never delays the accept thread or other connections.
- `track` replies `ok` at once, after the read, before any pane lookup. Every tracked path is kept: pending paths are grouped per tty (deduplicated, at most 20 per tty), and only the pane lookup is coalesced, so one lookup adds all pending paths of that tty. The pane lookup result for a tty is cached for 30 seconds, so a burst of writes in Terminal.app costs one AppleScript.
- `OpenServer.handle` becomes two handlers, one per op.

## Security and privacy

- Screen watching reads text kaju already reads for the clipboard check, but continuously. It is limited to panes running Claude Code, keeps only resolved local paths in memory, logs nothing from the screen, never prompts for permissions, and can be turned off. README Privacy and SECURITY.md say so.
- `track` cannot open windows, run anything or send text to a terminal. The worst a same-user process can do is add a real markdown file to a tray. It trusts nothing from the hook but the path, and checks that path like `open` does.
- `kaju track` never blocks Claude Code: it drains stdin, has a 1 second budget, and exits 0 silently on every error.

## Phases, tests and acceptance

1. **KajuCore (unit tests).**
   - `HookInput.filePath`: a 300 KB `Write` payload, an `Edit` payload, missing `file_path`, a non-string `file_path`, a `NotebookEdit` payload, broken JSON.
   - `DocMentions.find`: plain paths, `path:12` and `path:3-9`, backticks and quotes, `[x](docs/a.md)`, Claude Code frame characters, `.markdown`, non-markdown, the 50 cap, a path with spaces (not found).
   - `DocList`: dedupe by real path, edited moves to top, mention of a listed document does not move it, cap 20, dismissed until next edit, clear.
   - `TrackQueue` (pure): two paths for one tty in one burst both come out with a single lookup; dedupe; cap 20 per tty.
   - `OpenRequest.parse` with `track`; `ProcessWalk` reporting the terminal kind.
   - `DockLayout.frame(area:fraction:)` with clamping (fraction limits, small areas, screen edges); `ResolveCache` (size cap 500, 10 s negative expiry).
2. **Docked viewer.** `ViewerController` split, `DockedViewerPanel`, levels, follow timer, focus rules, keys. Manual tests in iTerm2 (tabs shown, two splits, full screen) and Terminal.app (tabs): opening does not move the keyboard; drag the terminal; resize it (the viewer resizes within 0.25 s); switch tabs, apps and Spaces; minimise; ⌘C, ⌘A, ⌘W, ⌘R and Esc in the viewer while the terminal is the active app; typing reaches Claude Code right after clicking the terminal; ⌃⌥K from the viewer.
   - Acceptance: the viewer trails a dragged terminal window by at most 250 ms.
3. **Tray and sources.** `DocTrayPanel`, Docs menu, `kaju track`, socket changes, screen watcher, menu toggle and config key, README (hook snippet, merge note, privacy, on by default), SECURITY.md, CHANGELOG. Manual tests in iTerm2, Terminal.app and tmux: a hook-reported file and a printed path land in the same tray.
   - Acceptance:
     - `time kaju track < Tests/fixtures/hook-write-300k.json` under 100 ms, exit 0, no output, both with kaju running and not running.
     - A hook-reported file appears in the tray within 1 s; a printed path within 3 s.
     - kaju plus its child processes average under 3% CPU over 60 s with a docked viewer open and watching on, measured with `top -l`, separately with iTerm2, Terminal.app and tmux in front. Measured also with watching off and no viewer, as the baseline. If Terminal.app misses the target because of the existing 1 s tab check, that is reported with both numbers, not hidden by changing the measurement.
     - With watching off, no screen reads: a debug counter of `visibleText` calls stays at 0 over 60 s.
     - After a session, `kaju.log` contains no screen text and no unresolved candidates (grep for a known token printed on screen).

Each phase gets a code review before its local commit. Nothing is pushed until the user has tested.

## Out of scope

- Text-mode viewer in a split pane (`kaju view`): possible later phase.
- Watching terminals other than iTerm2, Terminal.app and tmux.
- Persisting the tray across restarts.
- A first-run notice for screen watching (README and CHANGELOG only, for now).
