// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
import Foundation

/// Lines in a file, 1-based and inclusive.
public struct LineRange: Codable, Equatable {
    public var first: Int
    public var last: Int
    public init(_ first: Int, _ last: Int) { self.first = first; self.last = last }
}

/// One annotation (a comment): the quoted selection, the comment text and an optional tag.
/// Comments made in the markdown viewer also carry the file and lines they point at.
public struct Annotation: Codable, Equatable {
    public var id: UUID
    public var quote: String
    public var comment: String
    public var tag: String
    /// Absolute path of the document, for comments made in the viewer.
    public var file: String?
    public var lines: LineRange?
    /// Up to 20 characters around the quote, to tell repeated quotes apart.
    public var before: String
    public var after: String
    /// The file's modification time when `lines` were last confirmed.
    public var confirmedAt: Double?

    public init(quote: String, comment: String, tag: String = "") {
        id = UUID()
        self.quote = quote
        self.comment = comment
        self.tag = tag
        before = ""
        after = ""
    }

    // Tolerant decoding: a review file written without these fields still loads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        quote = try c.decodeIfPresent(String.self, forKey: .quote) ?? ""
        comment = try c.decode(String.self, forKey: .comment)
        tag = try c.decodeIfPresent(String.self, forKey: .tag) ?? ""
        file = try c.decodeIfPresent(String.self, forKey: .file)
        lines = try c.decodeIfPresent(LineRange.self, forKey: .lines)
        before = try c.decodeIfPresent(String.self, forKey: .before) ?? ""
        after = try c.decodeIfPresent(String.self, forKey: .after) ?? ""
        confirmedAt = try c.decodeIfPresent(Double.self, forKey: .confirmedAt)
    }
}

public enum Message {
    /// Quote the selection above the comment, markdown style; the tag prefixes the comment.
    /// A comment on a document starts with its file and lines; the path is made relative
    /// to `cwd` (Claude Code's working directory) when the file is inside it. `stale`
    /// marks lines that may have moved since the comment was made.
    public static func single(_ c: Annotation, cwd: String? = nil, stale: Bool = false) -> String {
        let text = plain(c)
        guard let file = c.file else { return text }
        var head = singleLine(DocPath.display(file, cwd: cwd))
        if let l = c.lines {
            let lines = l.first == l.last ? "line \(l.first)" : "lines \(l.first)-\(l.last)"
            head += stale ? ", was \(lines)" : " \(lines)"
        }
        return head + ":\n" + text
    }

    static func plain(_ c: Annotation) -> String {
        let comment = clean(c.comment)
        let body = c.tag.isEmpty ? comment : "[\(clean(c.tag))] \(comment)"
        let quote = clean(c.quote).trimmingCharacters(in: .whitespacesAndNewlines)
        if quote.isEmpty { return body }
        let quoted = quote.split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> " + trimTrailing(String($0)) }
            .joined(separator: "\n")
        return "\(quoted)\n\n\(body)"
    }

    /// A whole review as one numbered message.
    public static func review(_ items: [Annotation], cwd: String? = nil,
                              stale: (Annotation) -> Bool = { _ in false }) -> String {
        var parts = ["Review comments (\(items.count)):"]
        for (i, c) in items.enumerated() {
            parts.append("\(i + 1).\n" + single(c, cwd: cwd, stale: stale(c)))
        }
        return parts.joined(separator: "\n\n")
    }

    /// One line with no control characters at all, so that no shell can
    /// execute it on paste even without bracketed paste mode. Line breaks are
    /// shown as " ⏎ "; every other C0 control character and DEL is dropped.
    public static func singleLine(_ text: String) -> String {
        var out = ""
        var lastWasBreak = false
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\r" {
                if !lastWasBreak { out += " ⏎ " }
                lastWasBreak = true
                continue
            }
            lastWasBreak = false
            if scalar.value < 0x20 || scalar.value == 0x7F { continue }
            // C1 controls (U+0080 to U+009F) can also act as escape introducers.
            if (0x80...0x9F).contains(scalar.value) { continue }
            out.unicodeScalars.append(scalar)
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// Remove control characters except newline and tab, so that terminal
    /// output pasted back (for example a stray ESC[201~) cannot end a
    /// bracketed paste early or inject escape sequences. CR becomes LF.
    public static func clean(_ text: String) -> String {
        var out = ""
        for scalar in text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars {
            if scalar == "\r" { out += "\n"; continue }
            if scalar == "\n" || scalar == "\t" { out.unicodeScalars.append(scalar); continue }
            if scalar.value < 0x20 || scalar.value == 0x7F || (0x80...0x9F).contains(scalar.value) { continue }
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    static func trimTrailing(_ s: String) -> String {
        var s = s
        while let last = s.last, last == " " || last == "\t" { s.removeLast() }
        return s
    }

    /// Collapse all whitespace runs to single spaces (for previews and matching).
    public static func squash(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

