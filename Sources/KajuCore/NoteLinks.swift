// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import Foundation

/// An Obsidian `[[target#heading|text]]` link.
public struct NoteLink: Equatable {
    public var target: String
    public var heading: String?
    public var text: String

    public init(target: String, heading: String?, text: String) {
        self.target = target
        self.heading = heading
        self.text = text
    }

    /// Parse the inside of `[[...]]`.
    public init?(_ inner: String) {
        let parts = inner.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        let link = parts[0].split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let target = NoteLink.stripMD(link[0].trimmingCharacters(in: .whitespaces))
        guard !target.isEmpty else { return nil }
        let heading = link.count > 1 ? link[1].trimmingCharacters(in: .whitespaces) : ""
        let text = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        self.init(target: target, heading: heading.isEmpty ? nil : heading, text: text.isEmpty ? target : text)
    }

    static func stripMD(_ s: String) -> String {
        s.lowercased().hasSuffix(".md") ? String(s.dropLast(3)) : s
    }

    /// The note a target names, as a path relative to the vault root, from the
    /// vault's `index`. Matching is case-insensitive. A target with `/` is matched
    /// against the whole relative path; otherwise by file name, preferring the
    /// folder of `from`, then the shortest path, then the first alphabetically.
    /// Absolute targets and targets with `..` are rejected.
    public static func resolve(_ target: String, from: String, index: [String]) -> String? {
        let t = stripMD(target.trimmingCharacters(in: .whitespaces)).lowercased()
        guard !t.isEmpty, !t.hasPrefix("/"), !t.split(separator: "/").contains("..") else { return nil }
        let key = { (p: String) in stripMD(p).lowercased() }
        let order = { (a: String, b: String) in
            a.lowercased() != b.lowercased() ? a.lowercased() < b.lowercased() : a < b
        }
        if t.contains("/") {
            return index.filter { key($0) == t }.sorted(by: order).first
        }
        let matches = index.filter { key(($0 as NSString).lastPathComponent) == t }
        let folder = (from as NSString).deletingLastPathComponent
        if let near = matches.filter({ ($0 as NSString).deletingLastPathComponent == folder }).sorted(by: order).first {
            return near
        }
        return matches.min { a, b in
            let (ca, cb) = (a.split(separator: "/").count, b.split(separator: "/").count)
            return ca != cb ? ca < cb : a.count != b.count ? a.count < b.count : order(a, b)
        }
    }
}

/// The markdown files of a vault, for resolving `[[links]]`.
public struct NoteIndex: Equatable {
    /// Paths relative to the vault root.
    public var paths: [String]
    /// True if the listing stopped early (too many entries or too slow).
    public var truncated: Bool

    /// The nearest folder above the file that contains `.obsidian`, else the file's folder,
    /// with symlinks resolved. Paths in the index, and `from` in `NoteLink.resolve`, are
    /// relative to this real root.
    public static func vaultRoot(forFile file: String, isDirectory: (String) -> Bool,
                                 realPath: (String) -> String = DocPath.realPath) -> String {
        let own = (file as NSString).deletingLastPathComponent
        var dir = own
        while !dir.isEmpty {
            if isDirectory(dir + "/.obsidian") { return realPath(dir) }
            if dir == "/" { break }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return realPath(own)
    }

    /// The real path of `relative` under `root`, only if it is a regular `.md` file
    /// that is really inside `root`. Checked again right before a note is opened,
    /// since the index may be older than a symlink swap.
    public static func open(_ relative: String, root: String) -> String? {
        open(relative, realRoot: DocPath.realPath(root))
    }

    static func open(_ relative: String, realRoot base: String) -> String? {
        guard !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else { return nil }
        let real = DocPath.realPath(base + "/" + relative)
        guard real.hasPrefix(base + "/"), real.lowercased().hasSuffix(".md"), DocPath.isRegularFile(real) else { return nil }
        return real
    }

    /// List the `.md` files under `root`, skipping hidden folders and `node_modules`,
    /// and files whose real path is outside `root`. A note that is a symlink to
    /// another note is listed under its own name. Stops after
    /// `maxEntries` entries or `timeLimit` seconds. Call it off the main thread.
    public static func build(root: String, maxEntries: Int = 20_000, timeLimit: TimeInterval = 1) -> NoteIndex {
        let base = DocPath.realPath(root)
        guard let walk = FileManager.default.enumerator(atPath: base) else { return NoteIndex(paths: [], truncated: false) }
        let deadline = Date().addingTimeInterval(timeLimit)
        var paths: [String] = []
        var seen = 0
        while let rel = walk.nextObject() as? String {
            seen += 1
            if seen > maxEntries || Date() > deadline { return NoteIndex(paths: paths, truncated: true) }
            let name = (rel as NSString).lastPathComponent
            let isDir = walk.fileAttributes?[.type] as? FileAttributeType == .typeDirectory
            if name.hasPrefix(".") || (isDir && name == "node_modules") {
                if isDir { walk.skipDescendants() }
                continue
            }
            guard !isDir, name.lowercased().hasSuffix(".md"), open(rel, realRoot: base) != nil else { continue }
            paths.append(rel)
        }
        return NoteIndex(paths: paths, truncated: false)
    }
}
