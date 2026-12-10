# Markdown viewer: review documents and send comments to Claude Code

Status: plan, not built yet.

## Why

Claude Code often writes plans and documents as markdown files. Reading them in the terminal is hard, and reviewing them in an editor breaks the loop: the comments have to be copied back into Claude Code by hand.

kaju already turns a terminal selection into a comment and sends it safely to the Claude Code session in that pane. This feature does the same for a markdown file: kaju shows the file rendered, you select text, comment on it, and the comments go to the Claude Code session the file belongs to, each with the file and the lines it points at.

## What the user sees

1. A markdown file opens in a kaju viewer window, in one of two ways:
   - **Select a path and press ⌃⌥O.** Select a file path in Claude Code's output (for example `docs/plan.md` or `docs/plan.md:42`) and press the open hotkey.
   - **Claude Code opens it.** Claude Code runs `kaju open docs/plan.md`, for example after writing a plan. The user asks for this in their `CLAUDE.md` or with a slash command; kaju does not change Claude Code's settings.
2. The viewer shows the document rendered: headings, lists, tables, code and task lists. Obsidian syntax: front matter is shown as a small box at the top, callouts (`> [!note] Title`) as coloured boxes with their title, and `[[note]]`, `[[note|text]]` and `[[note#heading]]` as links. Clicking a `[[link]]` opens that note in another viewer bound to the same pane. `![[embeds]]` show as plain text in v1.
3. Select text and press ⏎ or ⌃⌥K. The usual comment input opens at the selection, with tags and review mode.
4. Comments stay highlighted while the review is open. Clicking a highlight shows its card in the review panel.
5. Send the review as today. Claude Code receives, for each comment, the file, the lines, the quoted text and the comment.
6. When Claude Code edits the file, the viewer reloads and keeps the scroll position. Highlights follow their text and their line numbers are updated. A comment whose text is gone is marked "text changed" in the review panel and is sent with its original quote and "was lines 42-45".

The viewer is read only. It never writes to the file.

## Message format

A comment from the viewer adds one line above the quote:

```
docs/plan.md lines 42-45:
> the quoted text
> as selected

[fix] the comment
```

A single line is written `line 42`. The path is stored absolute and made relative only when sending, against the working directory of Claude Code in the pane the review is sent to; outside that directory it stays absolute. Terminal comments are unchanged.

## Design

### Which Claude Code session a document belongs to

A viewer is bound to one pane (a `Target`). Its comments join that pane's review: the same `PaneSession` and review file as terminal comments, so one Claude Code session has one review.

If kaju cannot tell the pane for sure, the viewer opens **unbound**: you can read it, but there is no comment or send, and its title says "not linked to a Claude Code session: open it with ⌃⌥O from that pane". kaju never guesses a pane.

- **⌃⌥O:** the pane is the front pane, found as today.
- **`kaju open`:** see the socket section. kaju finds the calling process itself and binds the viewer only if the tty maps to exactly one pane in iTerm2, Terminal.app or tmux.

### Mapping a tty to a pane

All parsers are in `KajuCore` with unit tests.

- **iTerm2:** a new helper call `session_for_tty` that returns the one session whose `tty` variable matches.
- **Terminal.app:** the one tab whose `tty` matches (AppleScript, like the current target script).
- **tmux** (the tty is a tmux pane's): find the pane with `list-panes -a` (fields separated by tabs, like `Tmux.paneFormat`, since session names can contain spaces) on the server named by the caller's `$TMUX`. Only the first comma-separated field of `$TMUX` is used, and only if it is a socket owned by the caller's uid; otherwise kaju uses the configured or default socket. Then `list-clients -t <session>`:
  - no client attached: unbound, as tmux is only used while a client is attached;
  - one client: its tty is mapped to an iTerm2 session or Terminal.app tab as above;
  - several clients: unbound, since kaju would have to guess which terminal tab is in front.
  The target is that specific pane, through a new `TmuxAdapter.wrap(pane:)`; today's `wrap` picks the active pane of the client, which may not be Claude Code's.
- Anything else (Ghostty, Warp, VS Code's terminal, ...): unbound.

### Rendering and keeping it offline

- A `WKWebView` showing one bundled HTML page with [markdown-it](https://github.com/markdown-it/markdown-it) and a small kaju script. markdown-it is vendored as its single-file browser build, a pinned version, with its source URL and SHA-256 recorded in `Resources/viewer/VENDORED.md`. Its licence (MIT) goes into `NOTICE`.
- The markdown is passed with `callAsyncJavaScript(_:arguments:)`, never by building a script string.
- markdown-it options: `html: false` (no raw HTML), `linkify: false`. Every custom renderer (front matter box, callouts, `[[links]]`) escapes its text.
- Callouts: a small markdown-it rule turns a blockquote whose first line is `[!type]` (optionally `+` or `-` and a title) into a box styled by type (note, tip, warning, and so on; unknown types look like note). The type must match `[A-Za-z-]{1,20}`; anything else stays a plain blockquote. Folding (`+`/`-`) is shown open. The callout keeps its blockquote's `data-line` range.
- `[[links]]`: an inline rule renders `[[target#heading|text]]` as a link that shows `text` (or `target`).
  - **Note index.** The vault root is the nearest folder above the file that contains `.obsidian`, or the file's own folder if there is none. kaju lists the `.md` files under it off the main thread, skipping hidden folders, `node_modules` and `.build`, and stops after 20,000 entries or 1 second; a cut-off index is used as it is. The index is cached per vault and rebuilt when a viewer of that vault reloads.
  - **Matching** (in `KajuCore`, with tests): case-insensitive; a trailing `.md` is removed; a target containing `/` is matched against the path relative to the vault root; a target that is absolute or contains `..` is rejected before lookup. A name match prefers the file next to the current one, then the shortest path, then the first alphabetically. The result must be a regular `.md` file whose real path (symlinks resolved) is inside the vault root.
  - **Rendering.** With each render, Swift passes the page the set of targets on the page that resolve, so links that do not resolve are shown struck through and do nothing. Clicking a link sends kaju the target name, never a path; kaju resolves it again before opening.
  - **`#heading`** scrolls to the first heading whose text matches, case-insensitive; if there is none, the note opens at the top.
- Network is closed in four ways:
  - the page is loaded with `loadFileURL(_:allowingReadAccessTo:)` limited to the bundled `Resources/viewer/` folder, and a `WKContentRuleList` blocks every load outside that folder; the rule list is compiled before the first load;
  - a Content-Security-Policy in the page: `default-src 'none'; script-src 'self'; style-src 'self'; img-src 'none'`;
  - `WKWebsiteDataStore.nonPersistent()` and `isFraudulentWebsiteWarningEnabled = false` (Safe Browsing makes network requests);
  - images are not loaded in v1; they show their alt text.
- Links: clicking an `http` or `https` link opens it in the default browser. `[[links]]` open as described above. Every other link does nothing; no other scheme is ever handed to `NSWorkspace`.
- The page can send kaju exactly four messages, through one `WKScriptMessageHandler`: `selection` (text, line range, rectangle), `link` (an http(s) URL), `note` (a `[[link]]` target name) and `highlight` (an annotation id). None of them can send anything to a terminal; sending stays in the review panel and the comment input.

### Source lines

- markdown-it's `map` is `[start, end)` counting from 0. A block's lines are `start + 1` to `end`, 1-based and inclusive, plus the number of front matter lines, because front matter is cut before parsing.
- Each block element gets `data-line` and `data-line-end`. For a selection, the page uses the innermost block at the start and at the end of the selection.
- Inside a fenced code block, the first content line is the fence's line + 1, and lines are counted from there.
- Table rows: checked against the pinned markdown-it version in phase 2. If rows have no `map`, the whole table's range is used.
- A test document, `Tests/fixtures/viewer.md`, lists the expected range for every kind of block, for the manual check.

### Comments, ids and highlights

- `Annotation` gets `id` (UUID), `file` (absolute path), `lines` (first, last), `before` and `after` (up to 20 characters of text around the quote, to tell repeated quotes apart). All are decoded tolerantly: old review files load and get a new id.
- The review panel and the send path use ids instead of positions where comments are edited or removed.
- A viewer highlights the annotations of its pane's review that have its file. The script looks for the quote, whitespace-insensitive, first in the blocks of the stored range, then in the whole document, using `before` and `after` to choose between equal matches. A quote over several blocks gets one `<mark>` per block.
- After a reload, a found highlight writes its new `lines` back to the review. Not found: the card shows "text changed" and the message says "was lines N-M".
- Each annotation also stores the file's modification time when its lines were last confirmed. At send time, if the file has changed since and no viewer has found the comment again (for example the viewer was closed while Claude Code edited the file), the message says "was lines N-M" too.
- Editing, removing, sending or discarding a comment in the review panel updates the highlights in open viewers.

### Sessions and reviews

- `PaneSession` gets `viewers`. `isEmpty` counts them, so a session with an open viewer is not dropped after a send.
- Restoring reviews after a restart is unchanged. A restored review can move to another pane; that is why paths are made relative only when sending.

### ⌃⌥O

- `HotkeyManager` today holds one hotkey with a fixed id. It becomes a small table of hotkeys, each with its own id and action. The new key is `openHotkey` in `config.json`, default `ctrl+opt+o`.
- The selection is read and checked exactly as for comments (on screen, not stale).
- In `KajuCore`, with tests:
  1. Trim it, and strip surrounding backticks, quotes, brackets and trailing punctuation.
  2. Strip a trailing `:N` or `:N-M`, used as the line to scroll to.
  3. Expand `~`.
  4. A relative path is resolved against the working directory of the foreground process on the pane's tty (Claude Code, or a shell if that is in front), read with `lsof -a -d cwd -p <pid> -Fn`, then against the git root above it.
  5. It must exist and end in `.md` or `.markdown`. Otherwise kaju says why in a short alert.
- Terminals in the basic tier have no tty, so only absolute and `~` paths work there. The alert says so.

### `kaju open` and the socket

- The `kaju` executable doubles as the command. With the arguments `open <file> [--line N]` it does not start the app: it makes the path absolute, sends `{"op":"open","path":…,"line":…,"tmux":$TMUX}` to the socket, and waits up to 30 seconds for a one-line reply (the first open from a terminal can wait on a macOS Automation prompt): `ok`, `unbound`, or an error. It prints the reply and exits with status 0 for `ok` and `unbound`, 1 otherwise. If kaju is not running, it says so and exits with status 1.
- kaju trusts nothing else from the client. On each connection it reads the caller's pid with `getsockopt(LOCAL_PEERPID)` and its uid with `getpeereid`, rejects other uids, and walks up the parent processes itself to the first one with a controlling tty, all before it replies, so the caller is still alive during the walk. That tty is mapped as above. The tmux client and server used for the mapping must belong to the caller's uid too.
- The socket is `~/Library/Application Support/kaju/kaju.sock`: the folder is set to 0700, `umask(077)` is set before `bind`, and a leftover socket is removed at start only after a test connection fails, so a second copy of kaju cannot take over a running one's socket.
- Requests: one JSON line, at most 4 KB, only `op: "open"`, only existing `.md` or `.markdown` files. It opens a viewer and nothing else.
- Claude Code: its sandboxed Bash blocks Unix sockets unless allowed, and asks before each `kaju open` unless the command is allow-listed. The README shows both settings, a `CLAUDE.md` line ("When you write or change a document I should review, run `kaju open <path>`.") and an example slash command.
- Homebrew already installs `bin/kaju`. The README says how to add a link for `make install` users.

### Window and keys

- An ordinary window, one per file and pane, reused when opened again. Title: file name · pane label.
- While any viewer is open, kaju switches to a regular app (Dock icon, ⌘-Tab), and back to a menu-bar-only app when the last one closes, so a viewer behind the terminal can be found again.
- Keys: ⏎ or ⌃⌥K comments on the selection (`trigger()` returns early when kaju is in front today, so it gets a branch for a viewer window); ⌘C, ⌘A, ⌘W and ⌘R (reload) come from the Edit menu added in pull request #3, extended with Close and Reload.
- If the selection's rectangle cannot be converted to screen coordinates, the comment input opens at the mouse pointer.

### Reload

A `DispatchSource` watches the file's folder, because editors and Claude Code replace the file on save, which ends a watch on the file itself. On a change kaju compares the file's modification time and size, then reloads, debounced by 300 ms. If the file is deleted, the viewer says so and keeps the last version.

### Safety

Delivery is unchanged: comments from the viewer go through the same liveness check and delivery as terminal comments, and only to a bound pane. The viewer adds no way to type into a terminal. `SECURITY.md` gets: kaju reads the markdown files you open in it, renders them with network access blocked, and listens on a local socket that only your user can use.

## Out of scope for v1

Editing the file; other file types; images and `![[embeds]]`; `==highlights==` beyond plain text; opening files from ordinary markdown links; find in page; window placement next to the terminal; a Comment button beside the selection; binding a viewer to a pane in terminals other than iTerm2, Terminal.app and tmux.

## Phases

Each phase is one commit, checked before the next. Nothing is pushed until the owner has tested the whole feature locally.

1. **Core, tests first.** `Annotation` fields with tolerant decoding; message format with `line N`, ranges, "was lines" and relative paths; path cleaning and resolving; `[[link]]` resolving (vault root, shortest match, stays inside the vault); tty-to-pane parsers for iTerm2, Terminal.app, `list-panes` and `list-clients`; socket request checking. Check: `swift test`.
2. **Viewer and ⌃⌥O.** Hotkey table and ⌃⌥O; window and `WKWebView`; vendored markdown-it; line mapping; front matter, callouts and `[[links]]`; network closed; reload; Dock switching. Check by hand with `Tests/fixtures/viewer.md`: every block's range matches the list; a remote image, an `<img>` and a `<script>` in the source load nothing (checked with Little Snitch or `nettop`); `vscode://` and `file://` links do nothing; `[[links]]` open the right note, show struck through when missing, and never open a file outside the vault (checked with `[[../../etc/hosts]]` and a symlink pointing out of the vault); a vault the size of a home folder does not freeze kaju; `[[Note#Heading]]` scrolls to the heading; a callout with a type like `[!x"y]` shows as a plain blockquote.
3. **Comments and highlights.** Selection to comment input, ids in the review panel, highlights, line updates after a reload, "text changed". Check by hand: one comment; a review of three comments across two files and the terminal; edit and remove in the review panel; file edited by Claude Code with comments waiting; a pane running a shell gets nothing typed.
4. **`kaju open`.** Command, socket, peer pid and walk, binding for iTerm2, Terminal.app and tmux, unbound viewer otherwise. Check: two Claude Code sessions open, each `kaju open` binds to its own; from Ghostty the viewer is unbound; another user cannot connect; a second kaju does not take the socket.

Pull requests: phases 1 to 3 together, then phase 4. Each pull request carries its own README, `SECURITY.md`, `NOTICE`, `CHANGELOG.md` and Makefile changes (the `app` target copies `Resources/viewer/`).

## Risks

- **Selection rectangle to screen position:** fallback to the mouse pointer.
- **Bundle size:** markdown-it is about 100 KB.
- **Claude Code writing the file many times in a row:** debounced reloads.
- **Depends on pull request #3** (the Edit menu). Phase 1 can start now; phase 2 starts only after #3 is merged, or on a branch rebased onto it, because ⌘W, ⌘R and the switch to a regular app with a menu bar rely on it.
