// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import Foundation

/// Decides whether Claude Code is the foreground program on a terminal.
///
/// This is kaju's main safety check: text is only typed and submitted into a
/// pane when Claude Code owns the pane's terminal in the foreground. If a shell
/// were in front instead, the quoted lines ("> ...") would run as redirections
/// and commands. Anything the check cannot place is refused.
public enum Liveness {
    /// True if `argv` (a process's full command line, split on spaces) is Claude Code.
    /// Accepts the native `claude` binary, or `node` running the claude-code
    /// package's entry script (npm installs).
    public static func isClaude(argv: [String]) -> Bool {
        guard let first = argv.first else { return false }
        let program = (first as NSString).lastPathComponent
        if program == "claude" { return true }
        if program == "node", argv.count > 1 {
            let script = argv[1]
            return script.contains("@anthropic-ai/claude-code")
                || (script as NSString).lastPathComponent == "claude"
        }
        return false
    }

    /// Parse `ps -t <tty> -o pid=,tpgid=,args=` output and decide whether the
    /// foreground process group leader is Claude Code.
    public static func claudeInForeground(psOutput: String) -> Bool {
        for row in psOutput.split(separator: "\n") {
            let parts = row.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, parts[0] == parts[1] else { continue }  // leader of the foreground group
            if isClaude(argv: parts[2].split(separator: " ").map(String.init)) { return true }
        }
        return false
    }

    /// Run `ps` for a terminal device such as "/dev/ttys002" and apply the check.
    public static func claudeInForeground(tty: String, shell: Shell = .system) -> Bool {
        let name = tty.hasPrefix("/dev/") ? String(tty.dropFirst(5)) : tty
        guard !name.isEmpty, let out = shell.run("/bin/ps", ["-t", name, "-o", "pid=,tpgid=,args="]) else {
            return false
        }
        return claudeInForeground(psOutput: out)
    }
}

/// Claude Code's working directory, for resolving relative paths and showing paths relative to it.
public enum WorkingDirectory {
    /// The pid of the foreground process group leader in `ps -o pid=,tpgid=` output.
    public static func foregroundLeader(psOutput: String) -> pid_t? {
        for row in psOutput.split(separator: "\n") {
            let p = row.split(separator: " ", omittingEmptySubsequences: true)
            if p.count >= 2, p[0] == p[1], let pid = pid_t(p[0]) { return pid }
        }
        return nil
    }

    /// The directory in `lsof -a -d cwd -p <pid> -Fn` output.
    public static func cwd(lsofOutput: String) -> String? {
        lsofOutput.split(separator: "\n").first { $0.hasPrefix("n/") }.map { unescape(String($0.dropFirst())) }
    }

    /// lsof writes bytes it cannot print in the current locale as `\xHH` (kaju runs without one,
    /// so a folder named "café" arrives as "caf\xc3\xa9"). Turn them back into the path's bytes.
    static func unescape(_ s: String) -> String {
        guard s.contains("\\x") else { return s }
        var bytes: [UInt8] = []
        let u = Array(s.utf8)
        var i = 0
        while i < u.count {
            if u[i] == UInt8(ascii: "\\"), i + 3 < u.count, u[i + 1] == UInt8(ascii: "x"),
               let b = UInt8(String(decoding: u[(i + 2)...(i + 3)], as: UTF8.self), radix: 16) {
                bytes.append(b)
                i += 4
            } else {
                bytes.append(u[i])
                i += 1
            }
        }
        return String(bytes: bytes, encoding: .utf8) ?? s
    }

    /// The working directory of the foreground process on a tty, or nil.
    public static func of(tty: String, shell: Shell = .system) -> String? {
        let name = tty.hasPrefix("/dev/") ? String(tty.dropFirst(5)) : tty
        guard !name.isEmpty, let ps = shell.run("/bin/ps", ["-t", name, "-o", "pid=,tpgid="]),
              let pid = foregroundLeader(psOutput: ps),
              let out = shell.run("/usr/sbin/lsof", ["-a", "-d", "cwd", "-p", String(pid), "-Fn"]) else { return nil }
        return cwd(lsofOutput: out)
    }

    /// The nearest folder at or above `dir` that contains `.git`.
    public static func gitRoot(from dir: String, exists: (String) -> Bool = FileManager.default.fileExists(atPath:)) -> String? {
        var d = dir
        while !d.isEmpty {
            if exists(d + "/.git") { return d }
            if d == "/" { return nil }
            d = (d as NSString).deletingLastPathComponent
        }
        return nil
    }
}
