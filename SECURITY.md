# Security

## What kaju does on your Mac

- **Reads the clipboard** to see the text you selected in Claude Code. Items marked concealed by password managers (`org.nspasteboard.ConcealedType`) are never quoted. In terminals other than iTerm2, Terminal.app and tmux, only clipboard changes made while a terminal was in front, and in the last 30 seconds by default, are used.
- **Types into terminals.** In iTerm2, Terminal.app and tmux, kaju submits a comment only after checking that Claude Code is the foreground process of the pane's terminal. If the check fails, nothing is typed. In other terminals kaju cannot see which program is running, so it never presses Return and always pastes a single line with all control characters removed.
- **Controls iTerm2 and Terminal** through their scripting interfaces (Automation permission), and posts paste and Return keystrokes (Accessibility permission) for Terminal.app and other terminals.
- **Shows markdown files** you open with ⌃⌥O or `kaju open`, in a web view that renders them with the bundled markdown-it. Raw HTML in a file is shown as text, scripts in files never run, and a content rule blocks every load outside kaju's viewer folder. Images are not loaded. Web links open in your browser only when clicked; other link types are ignored.
- **Listens on a local socket** at `~/Library/Application Support/kaju/kaju.sock` (folder and socket readable by you only) for `kaju open` and `kaju track`. kaju checks that the caller runs as you, and opens only existing `.md` or `.markdown` files. It finds the caller's pane from the caller's own process, never from what the request says. `kaju track` (a Claude Code hook) can only add an existing markdown file to a pane's document tray: it cannot open windows, run anything or send text to a terminal.
- **Watches the screen for document paths** while **Watch terminal for documents** is on (the default): the visible text of the front pane, only where Claude Code is the foreground program, every 2 to 3 seconds. Only paths that resolve to real markdown files are kept, in memory. The text is never logged or stored. kaju never asks for a permission to do this; in Terminal.app it reads only if it may already control Terminal.
- **Stores** open reviews in `~/Library/Application Support/kaju/reviews/` until they are sent or discarded, and writes an event log without comment text to `~/Library/Logs/kaju.log`.
- **Makes no network connections.**

## Reporting a vulnerability

Please report security problems privately through GitHub's "Report a vulnerability" on the repository's Security tab, rather than in a public issue.
