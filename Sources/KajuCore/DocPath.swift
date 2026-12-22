// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import Foundation

/// Paths of markdown documents: cleaning a selected path, resolving it, and
/// showing it relative to Claude Code's working directory.
public enum DocPath {
    public struct Cleaned: Equatable {
        public var path: String
        /// The line from a `:N` or `:N-M` suffix, to scroll to.
        public var line: Int?
    }

    public enum Failure: Error, Equatable {
        case notMarkdown, notFound, relativeWithoutDirectory
    }

    static let extensions: Set<String> = ["md", "markdown"]

    public static func isMarkdown(_ path: String) -> Bool {
        extensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// A selected path without surrounding quotes, backticks, brackets or punctuation,
    /// and without a `:N` or `:N-M` line suffix.
    public static func clean(_ selection: String) -> Cleaned? {
        let leading = Set("`'\"([<")
        let trailing = Set("`'\")]>.,;:!?")
        var s = Substring(selection.trimmingCharacters(in: .whitespacesAndNewlines))
        var line: Int?
        while true {
            let before = s
            while let f = s.first, leading.contains(f) { s = s.dropFirst() }
            while let l = s.last, trailing.contains(l) { s = s.dropLast() }
            if line == nil, let r = s.range(of: #":(\d+)(-\d+)?$"#, options: .regularExpression) {
                line = Int(s[r].dropFirst().prefix { $0.isNumber })
                s = s[..<r.lowerBound]
            }
            if s == before { break }
        }
        return s.isEmpty ? nil : Cleaned(path: String(s), line: line)
    }

    /// The real path of an existing markdown file for `path`: absolute, `~`, or relative
    /// to Claude Code's working directory, then to the git root above it. Symlinks are
    /// followed first, so a `.md` link to any other kind of file is refused.
    /// `isFile` must be true only for regular files.
    public static func resolve(_ path: String, cwd: String?, gitRoot: String?, home: String = NSHomeDirectory(),
                               realPath: (String) -> String = DocPath.realPath,
                               isFile: (String) -> Bool) -> Result<String, Failure> {
        guard isMarkdown(path) else { return .failure(.notMarkdown) }
        var p = path
        if p == "~" || p.hasPrefix("~/") { p = home + p.dropFirst() }
        let candidates: [String]
        if p.hasPrefix("/") {
            candidates = [p]
        } else {
            candidates = [cwd, gitRoot].compactMap { $0 }.map { $0 + "/" + p }
            if candidates.isEmpty { return .failure(.relativeWithoutDirectory) }
        }
        for c in candidates {
            let real = realPath(URL(fileURLWithPath: c).standardized.path)
            guard isFile(real) else { continue }
            return isMarkdown(real) ? .success(real) : .failure(.notMarkdown)
        }
        return .failure(.notFound)
    }

    /// The path with symlinks resolved.
    public static func realPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// True for an existing regular file (after following symlinks); false for
    /// folders, FIFOs and devices, which kaju must never read.
    public static func isRegularFile(_ path: String) -> Bool {
        (try? URL(fileURLWithPath: path).resolvingSymlinksInPath()
            .resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
    }

    /// `file` relative to `cwd` when it is inside it, else unchanged.
    public static func display(_ file: String, cwd: String?) -> String {
        guard var dir = cwd, !dir.isEmpty else { return file }
        while dir.count > 1 && dir.hasSuffix("/") { dir.removeLast() }
        let prefix = dir == "/" ? "/" : dir + "/"
        return file.hasPrefix(prefix) ? String(file.dropFirst(prefix.count)) : file
    }
}
