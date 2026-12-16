// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import CoreGraphics
import Foundation

/// The file a Claude Code `PostToolUse` hook reports, from the hook's JSON on stdin.
/// Everything else in the payload (session, cwd, transcript, the file's content) is ignored.
public enum HookInput {
    public static func filePath(_ data: Data) -> String? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tool = obj["tool_name"] as? String, tool == "Write" || tool == "Edit",
              let input = obj["tool_input"] as? [String: Any],
              let path = input["file_path"] as? String, !path.isEmpty else { return nil }
        return path
    }
}

/// Markdown paths mentioned in terminal text.
public enum DocMentions {
    public static let maxPerRead = 50
    /// Claude Code's frame and bullet characters, split on like whitespace.
    static let frame = Set("│┃⎿●⏺✻╭╮╰╯─")

    /// Candidates in the order they appear, without duplicates. Paths with spaces and
    /// paths wrapped over two lines are not found.
    public static func find(in text: String) -> [DocPath.Cleaned] {
        var out: [DocPath.Cleaned] = []
        var seen = Set<String>()
        // iTerm2 reports cells Claude Code skipped over as NUL characters, which separate words like spaces.
        let tokens = text.split { $0.isWhitespace || $0 == "\u{0}" || frame.contains($0) }
        for raw in tokens {
            guard out.count < maxPerRead else { break }
            var token = Substring(raw)
            // [text](path.md) and Claude Code's tool headers, Write(path.md): what is inside the brackets.
            if let open = token.range(of: "](") { token = token[open.upperBound...] }
            else if let open = token.firstIndex(of: "("), open != token.startIndex,
                    token[..<open].allSatisfy(\.isLetter) { token = token[token.index(after: open)...] }
            // @path, as Claude Code writes file references.
            if token.first == "@" { token = token.dropFirst() }
            guard let c = DocPath.clean(String(token)), DocPath.isMarkdown(c.path), seen.insert(c.path).inserted else { continue }
            out.append(c)
        }
        return out
    }
}

/// The documents of one pane's tray, newest first.
public struct DocList: Equatable {
    public enum Source: Equatable { case edited, mentioned }
    public struct Item: Equatable {
        public var path: String
        public var source: Source
        public var at: Double
    }

    public static let cap = 20
    public private(set) var items: [Item] = []
    /// Dismissed paths and when they were dismissed.
    public private(set) var dismissedAt: [String: Double] = [:]
    public var dismissed: Set<String> { Set(dismissedAt.keys) }

    public init() {}

    /// Add a resolved real path. A mention of a listed document changes nothing; an edit
    /// moves it to the top and marks it edited. Dismissed documents return only when edited
    /// after they were dismissed (an edit received before Clear, but added later, stays out).
    /// Returns true if the list changed.
    @discardableResult
    public mutating func add(_ path: String, _ source: Source, at time: Double) -> Bool {
        if source == .mentioned {
            guard dismissedAt[path] == nil, !items.contains(where: { $0.path == path }) else { return false }
        } else {
            if let d = dismissedAt[path] { guard time >= d else { return false } }
            dismissedAt[path] = nil
            items.removeAll { $0.path == path }
        }
        items.insert(Item(path: path, source: source, at: time), at: 0)
        if items.count > Self.cap { items.removeLast(items.count - Self.cap) }
        return true
    }

    /// Remove a document until it is next edited.
    public mutating func dismiss(_ path: String, at time: Double = Date().timeIntervalSince1970) {
        items.removeAll { $0.path == path }
        dismissedAt[path] = time
    }

    /// The tray's Clear button: remove every document until it is next edited.
    public mutating func dismissAll(at time: Double = Date().timeIntervalSince1970) {
        for i in items { dismissedAt[i.path] = time }
        items.removeAll()
    }

    public mutating func clear() {
        items.removeAll()
        dismissedAt.removeAll()
    }
}

/// Paths from `kaju track`, grouped per tty so one pane lookup adds them all.
/// When `add` returns true the caller starts a lookup, and that lookup must always end
/// with `take(tty:)` (in a `defer`), or later paths for the tty never start another one.
public struct TrackQueue {
    public static let capPerTTY = 20
    /// A path and when kaju received it, so a lookup that ends after Clear cannot bring it back.
    public struct Item: Equatable { public var path: String; public var at: Double }
    private var pending: [String: [Item]] = [:]

    public init() {}

    /// Queue a path. Returns true if this tty had nothing pending, so a lookup must be started.
    public mutating func add(_ path: String, tty: String, at time: Double = Date().timeIntervalSince1970) -> Bool {
        var list = pending[tty] ?? []
        let first = list.isEmpty
        // A repeated path moves to the end, so the last edit is added last and shows first.
        list.removeAll { $0.path == path }
        list.append(Item(path: path, at: time))
        if list.count > Self.capPerTTY { list.removeFirst(list.count - Self.capPerTTY) }
        pending[tty] = list
        return first
    }

    /// Everything pending for a tty, oldest first, and forget it.
    public mutating func take(tty: String) -> [Item] {
        pending.removeValue(forKey: tty) ?? []
    }
}

/// Resolved mentions per pane: hits kept (at most `cap`, oldest dropped), misses kept briefly,
/// since Claude Code often names a file before writing it. Key by cwd and candidate (the same
/// relative path means another file in another folder), and check a hit still exists before use.
public struct ResolveCache {
    public static let cap = 500
    public static let missSeconds = 10.0
    private var hits: [String: String] = [:]
    private var order: [String] = []
    private var misses: [String: Double] = [:]

    public init() {}

    public enum Lookup: Equatable { case hit(String), miss, unknown }

    public func lookup(_ key: String, now: Double) -> Lookup {
        if let p = hits[key] { return .hit(p) }
        if let t = misses[key], now - t < Self.missSeconds { return .miss }
        return .unknown
    }

    public mutating func store(_ key: String, _ path: String?, now: Double) {
        guard let path else {
            if hits.removeValue(forKey: key) != nil { order.removeAll { $0 == key } }
            misses[key] = now
            if misses.count > Self.cap {
                misses = misses.filter { now - $0.value < Self.missSeconds }
                // Still over the cap with only recent misses: keep the newest.
                if misses.count > Self.cap {
                    misses = Dictionary(uniqueKeysWithValues: misses.sorted { $0.value > $1.value }.prefix(Self.cap).map { ($0.key, $0.value) })
                }
            }
            return
        }
        misses.removeValue(forKey: key)
        if hits.updateValue(path, forKey: key) == nil {
            order.append(key)
            if order.count > Self.cap { hits.removeValue(forKey: order.removeFirst()) }
        }
    }
}

/// Where a docked viewer goes: the right part of the pane's content area.
public enum DockLayout {
    public static let minFraction = 0.3
    public static let maxFraction = 1.0
    public static let minWidth: CGFloat = 320

    public static func clamp(_ fraction: Double) -> Double {
        fraction.isFinite ? min(maxFraction, max(minFraction, fraction)) : 0.5
    }

    /// The right `fraction` of `area`, at least `minWidth` wide (or all of a narrower area),
    /// kept inside `screen` when given.
    public static func frame(area: CGRect, fraction: Double, screen: CGRect? = nil) -> CGRect {
        var a = area
        if let screen { a = a.intersection(screen) }
        guard !a.isNull, a.width > 0, a.height > 0 else { return .zero }
        let w = min(a.width, max(minWidth, (a.width * clamp(fraction)).rounded()))
        return CGRect(x: a.maxX - w, y: a.minY, width: w, height: a.height)
    }
}
