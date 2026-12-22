<p align="center">
  <img src="docs/icon.png" alt="kaju icon: a content ginger cat with a speech bubble" width="128">
</p>

<h1 align="center">kaju</h1>

<p align="center"><b>Annotate, comment and collaborate with Claude Code.</b></p>

![kaju in action: three comments on Claude Code's plan, collected in a review and sent back together](docs/demo.gif)

Select some of Claude Code's output in your terminal, press a hotkey, type a comment. kaju sends the quoted text and your comment straight back to Claude Code, which answers right away. For longer reviews of a plan, a document or an explainer, collect comments in a side panel and send them all at once.

kaju is named after a ginger cat who appears to run on a single brain cell but is exceptionally good at one thing: eating. kaju the tool is similar. It does not do much, but it is very good at one thing: comments.

## How it works

1. Select text in Claude Code's output. Claude Code copies your selection to the clipboard.
2. Press **⌃⌥K** (or, in iTerm2, right-click › **Comment with kaju**).
3. A small input opens next to the selection, showing the quote it captured. Type your comment.
   ![The comment input next to a selection, showing the captured quote](docs/screenshot-input.png)

4. Press **⏎**. kaju checks that Claude Code is running in that pane, then delivers:

   ```
   > the text you selected

   your comment
   ```

### Reviews

Press **⇥** in the input to start a review. Comments then collect in a panel docked on the side of the terminal window, one panel per pane. Send them all as one numbered message with **Send N to Claude Code** in the panel, or with **⌘⏎** in the input. Reviews are saved to disk on every change and come back after a restart.

![A review in progress: two comments in the side panel, one tagged as a question, and a third being written](docs/screenshot-review.png)

### Keys

| Key | In the comment input |
|---|---|
| ⏎ | Send the comment, or add it to the review |
| ⇧⏎ | New line |
| ⇥ | Start or cancel a review |
| ⇧⇥ | Tag: fix · question · nit |
| ⌘⏎ | Add this comment and send the whole review |
| Esc | Close and clear the comment |
| ⌘/ | Show all keys |
| Drag | Move the input by its top line |

In the review panel: click a card to show it in full, **✎** or double-click to edit, **×** to remove, drag the header to move the panel, **Discard** needs two clicks.

The input stays open until you finish or clear it. Clicking back into the terminal leaves it in place. It shows only on its own tab (where the terminal allows it) and hides while another app is in front.

### Markdown files

kaju can show a markdown file Claude Code wrote, so you can read it rendered and comment on parts of it.

- **Pick it from the tray.** kaju watches the front Claude Code pane for markdown paths and lists the documents of that session in a small tray at the top right of the pane. Click one to open it. This is on by default: it reads the visible text of panes where Claude Code is in front, every 2 seconds in iTerm2 and tmux and every 3 seconds in Terminal.app. Turn it off with **Watch terminal for documents** in kaju's menu. Files Claude Code writes or edits can also be added by a hook, see [Adding edited files to the tray](#adding-edited-files-to-the-tray).
- **Select a path and press ⌃⌥O.** Select a `.md` path in Claude Code's output and press ⌃⌥O. Relative paths are found from Claude Code's folder, then from its git repository. A `:12` after the path scrolls to line 12.
- **Ask Claude Code to open it.** Claude Code can run `kaju open <file.md> [--line N]` itself. See [Letting Claude Code open files](#letting-claude-code-open-files).

The viewer renders headings, lists, tables, code, task lists, Obsidian callouts (`> [!note]`) and `[[links]]` to other notes in the same vault. Images show as their alt text. The file reloads when it changes.

Select text in the viewer and press ⌃⌥K to comment on it. The comment names the file and lines, for example `docs/plan.md lines 12-14`. Comments in a review are highlighted in the viewer; click a highlight to find its card. If the file changes and kaju can no longer find the quoted text, the card says so and the message tells Claude Code the lines may have moved.

The viewer opens over the right half of its pane, below the tab bar, and moves with the window. Typing still goes to Claude Code. Drag its left edge to change the width, ⤢ for full width, **Docs** to switch to another document of the pane, and Esc or × to close it. Opening another document replaces the one shown.

The tray lists up to 20 documents, newest first, marked **edited** (from the hook) or **mentioned** (seen on screen). Drag it by its title to move it; − collapses it. × on a row removes a document until Claude Code next edits it. The list is cleared 30 seconds after Claude Code leaves the pane.

A viewer is linked to the pane it was opened from. If kaju cannot tell which pane that is (for example, `kaju open` run outside a terminal kaju supports, or tmux with several clients attached), the viewer opens for reading only.

### Letting Claude Code open files

Homebrew puts `kaju` on your `PATH`. With `make install`, add a link in a folder on your `PATH`, for example:

```sh
sudo ln -s ~/Applications/kaju.app/Contents/MacOS/kaju /usr/local/bin/kaju
```

Tell Claude Code when to use it, for example with this line in `CLAUDE.md`:

```
When you write or change a document I should review, run `kaju open <path>`.
```

Or as a slash command in `.claude/commands/review-doc.md`:

```
Run `kaju open $ARGUMENTS` so I can review the file in kaju.
```

`kaju open` talks to kaju over a local socket. If Claude Code's sandbox is on, allow that socket, and allow the command so Claude Code does not ask each time. In `~/.claude/settings.json`:

```json
{
  "permissions": { "allow": ["Bash(kaju open:*)"] },
  "sandbox": { "network": { "allowUnixSockets": ["~/Library/Application Support/kaju/kaju.sock"] } }
}
```

Write the path exactly like this: Claude Code expands the `~`, and the space needs no escaping inside the JSON string.

### Adding edited files to the tray

A Claude Code hook adds every markdown file Claude Code writes or edits to the pane's tray, including files that never show on screen. In `~/.claude/settings.json`:

```json
{
  "hooks": {
    "PostToolUse": [
      { "matcher": "Write|Edit", "hooks": [ { "type": "command", "command": "kaju track", "timeout": 5 } ] }
    ]
  }
}
```

If you already have a `PostToolUse` list, add this entry to it rather than replacing it. Hooks run outside Claude Code's sandbox, so `kaju track` needs no sandbox setting. It prints nothing, always succeeds, and gives up after a second, so it never holds up Claude Code. Files written through shell commands do not reach the hook; the screen watcher may still find them.

## Terminal support

Your shell does not matter. Your terminal does, because terminals differ in what they let other apps see and do.

| Terminal | Comment sent automatically | Input opens at the selection | Hides with its tab | Right-click item | Permissions |
|---|---|---|---|---|---|
| iTerm2 | Yes | Yes | Yes | Yes | Automation |
| Terminal.app | Yes | No (at the mouse pointer) | Yes | No | Automation, Accessibility |
| cmux | Yes | No (at the mouse pointer) | Yes | No | None |
| tmux, inside iTerm2, Terminal.app or cmux (untested) | Yes | No (at the mouse pointer) | Yes | No | Same as the terminal it runs in |
| Any other terminal (Ghostty, Warp, Alacritty, kitty, WezTerm, ...) | No: pasted as one line, you press Return | No (at the mouse pointer) | No (hides when the app is not in front) | No | Accessibility |

kitty and WezTerm can get full support with an adapter. Contributions are welcome: see [CONTRIBUTING.md](CONTRIBUTING.md).

### Safety

kaju types into a terminal only when it is sure Claude Code is the program in front. A message pasted into a shell instead could run as commands, because the quoted lines start with `>`.

- **iTerm2, Terminal.app, cmux and tmux:** before sending, kaju checks the foreground process of the pane's terminal. If it is not Claude Code, nothing is typed: your comment goes to the clipboard, or your review stays open.
- **Other terminals:** kaju cannot see which program runs there, so it never presses Return and always pastes the message as a single line with all control characters removed, which no shell will run. It pastes only if the window you commented on is still in front.

## Install

### Homebrew

```sh
brew install aigeano/tap/kaju
brew services start kaju
```

kaju is compiled on your Mac during install, so you need the Xcode command line tools 15.3 or later (`xcode-select --install`), which Homebrew already requires. Full Xcode is not needed.

After `brew upgrade kaju`, run `brew services restart kaju`.

### From source

```sh
git clone https://github.com/aigeano/kaju.git
cd kaju
make install      # builds, installs ~/Applications/kaju.app and a login item
make uninstall    # removes them again
```

### Permissions

| Permission | Needed for | When macOS asks |
|---|---|---|
| Automation › iTerm2 | Finding and typing into iTerm2 sessions | First comment in iTerm2 |
| Automation › Terminal | Finding Terminal.app tabs | First comment in Terminal.app |
| Accessibility | Typing into Terminal.app and other terminals | First comment there |

iTerm2 also needs its Python API: iTerm2 › Settings › General › Magic › **Enable Python API**.

kaju is built on your Mac and signed ad hoc, so macOS treats every upgrade as a new app. kaju clears its old approvals the first time a new build starts, so after an upgrade, approve them again when asked. If a permission looks enabled in System Settings but kaju cannot use it, choose **Reset permissions** in kaju's menu-bar menu.

### Claude Code display modes

kaju reads your selection from the clipboard, where Claude Code's full-screen mode puts it automatically when you select text. In the classic scrolling mode, press **⌘C** after selecting, then the hotkey.

## Configuration

kaju's menu-bar menu has **Open config file**, which opens `~/Library/Application Support/kaju/config.json`:

```json
{
  "hotkey": "ctrl+opt+k",
  "openHotkey": "ctrl+opt+o",
  "tags": ["fix", "question", "nit"],
  "tmuxPath": null,
  "tmuxSocket": null,
  "clipboardWindowSeconds": 30,
  "watchScreen": true
}
```

Choose **Reload config** after editing. If the hotkey is taken by another app, the menu says so.

## Privacy

kaju makes no network connections. The markdown viewer cannot load anything from the network either: it blocks every request outside kaju's own viewer files, shows images as text, and opens web links in your browser only when you click them. It reads the clipboard to see your selection, never quotes items that password managers mark as concealed, and, in terminals other than iTerm2, Terminal.app and tmux, only uses clipboard changes made while a terminal was in front. While **Watch terminal for documents** is on, kaju reads the visible text of the front pane where Claude Code is in front, looking for markdown paths. It keeps only paths that are real markdown files, in memory, never logs or stores the text, and never reads panes where Claude Code is not running. Comments are stored on your Mac only while a review is open. The log at `~/Library/Logs/kaju.log` records events, never comment text.

## Licence

Apache License 2.0. If you redistribute or build on kaju, keep the [NOTICE](NOTICE) file, which credits the author and links to this repository.

The iTerm2 helper uses the [`iterm2`](https://pypi.org/project/iterm2/) Python package (GPL-2.0-or-later), which is installed separately on your machine and not distributed with kaju.

kaju is an independent project and is not affiliated with Anthropic.
