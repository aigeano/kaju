// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import CoreGraphics
import Foundation

/// tmux support. tmux is never targeted on its own: it is used only when a
/// tmux client is attached on the tty of the terminal tab the user is in, so a
/// background tmux server can never receive a comment by accident.
public struct Tmux {
    public var path: String
    public var socket: String?
    public var shell: Shell

    public init(path: String, socket: String? = nil, shell: Shell = .system) {
        self.path = path
        self.socket = socket
        self.shell = shell
    }

    /// Find tmux: the configured path, else the usual Homebrew and system locations.
    public static func locate(configured: String?, fileExists: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) -> String? {
        let candidates = [configured, "/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/opt/local/bin/tmux", "/usr/bin/tmux"]
        return candidates.compactMap { $0 }.first(where: fileExists)
    }

    func run(_ args: [String], input: String? = nil) -> String? {
        let base = socket.map { ["-S", $0] } ?? []
        return shell.run(path, base + args, input: input)
    }

    /// A pane as kaju sees it.
    public struct Pane: Equatable {
        public var id: String         // "%3"
        public var tty: String        // "/dev/ttys007"
        public var address: String    // "work:1.0" (session:window.pane), stable across server restarts
        public var windowActive: Bool
        public var title: String
        public var server: String = ""   // the server's socket path, as tmux reports it
        /// Another pane of the window is zoomed, so this one is hidden.
        public var hiddenByZoom = false

        /// Shown in its tmux window: the window is active and no other pane is zoomed over it.
        public var visible: Bool { windowActive && !hiddenByZoom }

        /// Unique across tmux servers: two servers can each have a "work:0.0".
        public var key: String { server.isEmpty ? "tmux:\(address)" : "tmux:\(server):\(address)" }
    }

    static let paneFormat = "#{pane_id}\t#{pane_tty}\t#{session_name}:#{window_index}.#{pane_index}\t#{window_active}\t#{socket_path}\t#{window_zoomed_flag}\t#{pane_active}\t#{pane_title}"

    public static func parsePane(_ line: String) -> Pane? {
        let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard f.count >= 5, f[0].hasPrefix("%") else { return nil }
        if f.count == 5 { return Pane(id: f[0], tty: f[1], address: f[2], windowActive: f[3] == "1", title: f[4]) }
        guard f.count >= 8 else { return nil }
        return Pane(id: f[0], tty: f[1], address: f[2], windowActive: f[3] == "1",
                    title: f[7...].joined(separator: "\t"), server: f[4], hiddenByZoom: f[5] == "1" && f[6] != "1")
    }

    /// The client attached on a host terminal tty, if any (e.g. "/dev/ttys004").
    public func client(onTTY tty: String) -> String? {
        guard let out = run(["list-clients", "-F", "#{client_tty}"]) else { return nil }
        return out.split(separator: "\n").map(String.init).first { $0 == tty }
    }

    /// The active pane shown by a client.
    public func activePane(client: String) -> Pane? {
        run(["display-message", "-p", "-c", client, Tmux.paneFormat]).flatMap {
            Tmux.parsePane($0.trimmingCharacters(in: .newlines))
        }
    }

    /// A pane by id, to re-check it at send time.
    public func pane(id: String) -> Pane? {
        run(["display-message", "-p", "-t", id, Tmux.paneFormat]).flatMap {
            Tmux.parsePane($0.trimmingCharacters(in: .newlines))
        }
    }

    /// Where a pane sits in its window, in cells: left, top, width, height, window width, window height.
    /// The client's rows include the status line(s), which the window's do not.
    public struct Layout: Equatable {
        public var left, top, width, height, windowWidth, windowHeight: Int
        public var clientHeight = 0
        public var statusOnTop = false
    }

    static let layoutFormat = "#{pane_left} #{pane_top} #{pane_width} #{pane_height} #{window_width} #{window_height} #{client_height} #{status-position}"

    public static func parseLayout(_ line: String) -> Layout? {
        let w = line.split(separator: " ")
        let n = w.prefix(7).compactMap { Int($0) }
        guard n.count >= 6, n[4] > 0, n[5] > 0 else { return nil }
        return Layout(left: n[0], top: n[1], width: n[2], height: n[3], windowWidth: n[4], windowHeight: n[5],
                      clientHeight: n.count > 6 ? n[6] : 0, statusOnTop: w.count > 7 && w[7] == "top")
    }

    /// `client`: the client's tty, so the client's height (with its status line) is known.
    public func layout(paneID: String, client: String?) -> Layout? {
        let c = client.map { ["-c", $0] } ?? []
        return run(["display-message", "-p"] + c + ["-t", paneID, Tmux.layoutFormat]).flatMap {
            Tmux.parseLayout($0.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// The pane's part of `host` (the host terminal's content rectangle, bottom-left origin),
    /// scaled from cells. A pane that fills its window gets all of `host`.
    public static func area(of l: Layout, in host: CGRect) -> CGRect {
        let rows = max(l.clientHeight, l.windowHeight)
        let status = rows - l.windowHeight
        if l.width >= l.windowWidth && l.height >= l.windowHeight && status == 0 { return host }
        let above = l.statusOnTop ? status : 0
        let cw = host.width / CGFloat(l.windowWidth), ch = host.height / CGFloat(rows)
        return CGRect(x: host.minX + CGFloat(l.left) * cw,
                      y: host.maxY - CGFloat(above + l.top + l.height) * ch,
                      width: CGFloat(l.width) * cw, height: CGFloat(l.height) * ch).integral
    }

    /// The one pane whose tty is `tty`, or nil.
    public func pane(forTTY tty: String) -> TTYMap.TmuxPane? {
        guard let out = run(["list-panes", "-a", "-F", TTYMap.tmuxPaneFormat]) else { return nil }
        let hits = TTYMap.tmuxPanes(out).filter { TTYMap.name($0.tty) == TTYMap.name(tty) }
        return hits.count == 1 ? hits[0] : nil
    }

    /// The clients attached to a session.
    public func clients(session: String) -> [TTYMap.TmuxClient] {
        run(["list-clients", "-t", "=" + session, "-F", "#{client_tty}\t#{client_pid}"]).map(TTYMap.tmuxClients) ?? []
    }

    /// Text visible in a pane, for the stale-clipboard check.
    public func visibleText(paneID: String) -> String? {
        run(["capture-pane", "-p", "-J", "-t", paneID])
    }

    /// Bracketed paste of `text` into a pane, then (if `submit`) Enter after a short pause.
    public func deliver(_ text: String, paneID: String, submit: Bool) -> Bool {
        let buffer = "kaju"
        guard run(["load-buffer", "-b", buffer, "-"], input: text) != nil,
              run(["paste-buffer", "-p", "-d", "-b", buffer, "-t", paneID]) != nil else { return false }
        if submit {
            Thread.sleep(forTimeInterval: 0.2)
            return run(["send-keys", "-t", paneID, "Enter"]) != nil
        }
        return true
    }
}
