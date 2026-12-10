// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import Foundation

/// A `kaju open` request, as received on kaju's socket. kaju trusts nothing in it
/// except the file to open; the caller's pane comes from the caller's own process.
public struct OpenRequest: Equatable {
    public var path: String
    public var line: Int?
    /// The tmux server socket from the caller's `$TMUX`; checked separately (see `TmuxSocket`).
    public var tmuxSocket: String?

    public init(path: String, line: Int?, tmuxSocket: String?) {
        self.path = path
        self.line = line
        self.tmuxSocket = tmuxSocket
    }

    public enum Failure: Error, Equatable { case tooLong, badRequest, notMarkdown, notFound }

    public static let maxBytes = 4096

    /// `isRegularFile` must be false for anything but a regular file; the path returned is the real one.
    public static func parse(_ line: String, realPath: (String) -> String = DocPath.realPath,
                             isRegularFile: (String) -> Bool) -> Result<OpenRequest, Failure> {
        guard line.utf8.count <= maxBytes else { return .failure(.tooLong) }
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              obj["op"] as? String == "open",
              let raw = obj["path"] as? String, raw.hasPrefix("/") else { return .failure(.badRequest) }
        var lineNo: Int?
        if let l = obj["line"], !(l is NSNull) {
            guard let n = l as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  n.doubleValue == n.doubleValue.rounded(), (1...10_000_000).contains(n.doubleValue) else {
                return .failure(.badRequest)
            }
            lineNo = n.intValue
        }
        let named = URL(fileURLWithPath: raw).standardized.path
        guard DocPath.isMarkdown(named) else { return .failure(.notMarkdown) }
        let path = realPath(named)
        guard isRegularFile(path) else { return .failure(.notFound) }
        guard DocPath.isMarkdown(path) else { return .failure(.notMarkdown) }
        let tmux = (obj["tmux"] as? String)?.split(separator: ",", omittingEmptySubsequences: false).first.map(String.init)
        return .success(OpenRequest(path: path, line: lineNo, tmuxSocket: tmux?.isEmpty == false ? tmux : nil))
    }
}

public enum TmuxSocket {
    /// The caller's tmux socket, only if it is a socket owned by the caller.
    /// `socketOwner` returns the owner's uid, or nil if the path is not a socket (`lstat`).
    public static func accept(_ socket: String?, callerUID: uid_t, socketOwner: (String) -> uid_t?) -> String? {
        guard let s = socket, s.hasPrefix("/"), socketOwner(s) == callerUID else { return nil }
        return s
    }

    /// Owner of a Unix socket at `path`, nil for anything else.
    public static func owner(_ path: String) -> uid_t? {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK else { return nil }
        return st.st_uid
    }
}

public enum ProcessWalk {
    public struct Hit: Equatable {
        public var pid: pid_t
        public var tty: String
        public init(pid: pid_t, tty: String) { self.pid = pid; self.tty = tty }
    }

    /// The first process, from `pid` up through its parents, with a controlling terminal.
    public static func firstTTY(from pid: pid_t, parent: (pid_t) -> pid_t?, tty: (pid_t) -> String?) -> Hit? {
        var p = pid
        var seen = Set<pid_t>()
        while p > 1, seen.insert(p).inserted, seen.count <= 64 {
            if let t = tty(p), !t.isEmpty { return Hit(pid: p, tty: t) }
            guard let next = parent(p) else { return nil }
            p = next
        }
        return nil
    }
}

/// Finding the pane a tty belongs to. kaju binds a viewer only to exactly one match.
public enum TTYMap {
    static func name(_ tty: String) -> String { tty.hasPrefix("/dev/") ? String(tty.dropFirst(5)) : tty }

    /// The id of the only entry whose tty matches; nil for none or several.
    public static func only(_ entries: [(id: String, tty: String)], tty: String) -> String? {
        let hits = entries.filter { name($0.tty) == name(tty) }
        return hits.count == 1 ? hits[0].id : nil
    }

    public struct TerminalTab: Equatable {
        public var windowID: Int
        public var index: Int
        public var tty: String
    }

    /// Terminal.app tabs as "window id<TAB>tab index<TAB>tty" lines.
    public static func terminalTabs(_ out: String) -> [TerminalTab] {
        out.split(separator: "\n").compactMap { row in
            let f = row.split(separator: "\t", omittingEmptySubsequences: false)
            guard f.count == 3, let w = Int(f[0]), let i = Int(f[1]), !f[2].isEmpty else { return nil }
            return TerminalTab(windowID: w, index: i, tty: String(f[2]))
        }
    }

    public struct TmuxPane: Equatable {
        public var tty: String
        public var id: String
        public var session: String
    }

    public static let tmuxPaneFormat = "#{pane_tty}\t#{pane_id}\t#{session_name}"

    public static func tmuxPanes(_ out: String) -> [TmuxPane] {
        out.split(separator: "\n").compactMap { row in
            let f = row.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard f.count == 3, f[1].hasPrefix("%") else { return nil }
            return TmuxPane(tty: String(f[0]), id: String(f[1]), session: String(f[2]))
        }
    }

    public static func tmuxClients(_ out: String) -> [String] {
        out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

}
