import Foundation

/// Column alignment of a GFM table, from its delimiter row: `:---` left,
/// `:---:` center, `---:` right (a bare `---` is left).
public enum TableAlignment: String, Equatable, Sendable {
    case left, center, right
}

/// Block-level classification of a block's content (SPEC §5.2).
public enum BlockKind: Equatable, Sendable {
    case paragraph(text: String, todo: TodoState?)
    case heading(level: Int, text: String)
    case quote(text: String)
    case fence(language: String, code: String)
    /// A GFM pipe table — like a fence, one block holding every table line.
    /// Cells carry raw inline Markdown (refs, tags, emphasis render normally).
    case table(header: [String], alignments: [TableAlignment], rows: [[String]])
    case horizontalRule

    /// Whether this is a table, without spelling out its payload.
    public var isTable: Bool {
        if case .table = self { return true }
        return false
    }

    static func isHorizontalRule(_ line: some StringProtocol) -> Bool {
        let text = line.drop { $0 == " " || $0 == "\t" }
        guard let marker = text.first, "-*_".contains(marker) else { return false }
        var count = 0
        for character in text {
            if character == marker { count += 1 }
            else if character != " " && character != "\t" { return false }
        }
        return count >= 3
    }

    private static let quotePrefix = "> "

    public static func quoteLines(_ text: String) -> [String] {
        var lines = text.components(separatedBy: "\n")
        for i in lines.indices.dropFirst() {
            if lines[i].hasPrefix(quotePrefix) { lines[i].removeFirst(quotePrefix.count) }
            else if lines[i] == ">" { lines[i] = "" }
        }
        return lines
    }

    public static func headingLevel(_ line: some StringProtocol) -> Int? {
        guard line.first == "#" else { return nil }
        let level = line.prefix(6).prefix { $0 == "#" }.count
        return line.dropFirst(level).first == " " ? level : nil
    }

    public static func classify(_ content: String) -> BlockKind {
        classify(content, tableMarker: nil)
    }

    private static func classify(_ content: String, tableMarker: ((NSRange) -> Void)?) -> BlockKind {
        if isHorizontalRule(content) { return .horizontalRule }
        if let table = tableKind(content, marker: tableMarker) { return table }
        if let fence = openingFence(in: content) {
            var lines = content.components(separatedBy: "\n").dropFirst()
            if let last = lines.last, fence.closes(last) { lines.removeLast() }
            return .fence(language: fence.info.trimmingCharacters(in: .whitespaces),
                          code: lines.joined(separator: "\n"))
        }
        // Logseq/org-mode compatibility: `#+BEGIN_QUOTE … #+END_QUOTE` is a
        // quote container. Render-only — the markers round-trip untouched.
        if content.hasPrefix("#+"), content.uppercased().hasPrefix("#+BEGIN_QUOTE") {
            var lines = content.components(separatedBy: "\n")
            lines.removeFirst()
            if let last = lines.last,
               last.trimmingCharacters(in: .whitespaces).uppercased() == "#+END_QUOTE" {
                lines.removeLast()
            }
            return .quote(text: lines.joined(separator: "\n"))
        }
        if let level = headingLevel(content) {
            return .heading(level: level, text: String(content.dropFirst(level + 1)))
        }
        if content.hasPrefix(quotePrefix) {
            return .quote(text: String(content.dropFirst(quotePrefix.count)))
        }
        if let marker = TodoState.marker(in: content) {
            let text = String(content.dropFirst(marker.spelling.count))
                .trimmingCharacters(in: .whitespaces)
            return .paragraph(text: text, todo: marker.state)
        }
        return .paragraph(text: content, todo: nil)
    }

    static func openingFence(in content: String) -> CodeFence? {
        guard content.hasPrefix("```") || content.hasPrefix("~~~") else { return nil }
        return CodeFence(String(content.prefix { !$0.isNewline }))
    }

    /// Whether a newline inserted at `utf16Caret` falls inside a fenced code
    /// block — i.e. the block opens with a ``` / `~~~` fence and the caret is
    /// on or before the closing fence line (SPEC §5.5.1). The editor uses this
    /// to keep `Enter` from splitting a code block mid-fence: inside, `Enter`
    /// inserts a newline; only past the closing fence does it split.
    public static func caretInsideFence(_ content: String, utf16Caret: Int) -> Bool {
        guard let fence = openingFence(in: content) else { return false }
        var offset = 0 // UTF-16 offset at the start of the current line
        for (i, line) in content.components(separatedBy: "\n").enumerated() {
            let lineEnd = offset + (line as NSString).length
            if i > 0, fence.closes(line) {
                // On or before the closing fence line → inside.
                return utf16Caret <= lineEnd
            }
            offset = lineEnd + 1 // + the "\n"
        }
        // No closing fence yet: the whole block is an open fence.
        return true
    }

    // MARK: - Tables (GFM pipe tables, SPEC §5.2)

    /// Classifies `content` as a table, or nil if it isn't one. The GFM
    /// signature is a first line starting with `|` followed by a delimiter row
    /// (`| --- | :---: |`) of the same cell count — a pipe in prose, or a run of
    /// pipe lines with no delimiter, stays a paragraph.
    private static func tableKind(_ content: String, marker: ((NSRange) -> Void)?) -> BlockKind? {
        guard content.hasPrefix("|") else { return nil }
        let lines = content.components(separatedBy: "\n")
        guard lines.count >= 2 else { return nil }
        var offset = 0
        func cells(in line: String) -> [String] {
            defer { offset += line.utf16.count + 1 }
            return tableCells(line) { column in marker?(NSRange(location: offset + column, length: 1)) }
        }
        let header = cells(in: lines[0])
        guard !header.isEmpty,
              let alignments = tableAlignments(lines[1]),
              alignments.count == header.count
        else { return nil }
        marker?(NSRange(location: offset, length: lines[1].utf16.count))
        offset += lines[1].utf16.count + 1
        // Every remaining line is a row, padded/truncated to the header's width
        // (GFM discards extra cells and treats missing ones as empty).
        let rows = lines.dropFirst(2).map { line in
            var cells = cells(in: line)
            if cells.count > header.count { cells.removeLast(cells.count - header.count) }
            cells += Array(repeating: "", count: max(0, header.count - cells.count))
            return cells
        }
        return .table(header: header, alignments: alignments, rows: rows)
    }

    /// The delimiter row's per-column alignments, or nil if `line` isn't one.
    /// Every cell must be dashes with optional leading/trailing colons.
    private static func tableAlignments(_ line: String) -> [TableAlignment]? {
        let cells = tableCells(line)
        guard !cells.isEmpty else { return nil }
        var alignments: [TableAlignment] = []
        for cell in cells {
            let left = cell.hasPrefix(":")
            let right = cell.hasSuffix(":")
            let dashes = cell.dropFirst(left ? 1 : 0).dropLast(right && cell.count > 1 ? 1 : 0)
            guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            switch (left, right) {
            case (true, true): alignments.append(.center)
            case (false, true): alignments.append(.right)
            default: alignments.append(.left)
            }
        }
        return alignments
    }

    /// Splits one table line into trimmed cells. The outer pipes are structure,
    /// not content; a `\|` is a literal pipe in the cell, and a `|` inside a
    /// `` `code span` `` doesn't split (both per GFM).
    static func tableCells(_ line: String, separator: (Int) -> Void = { _ in }) -> [String] {
        var cells: [String] = []
        var cell = ""
        var escaped = false
        let chars = Array(line)
        var search = InlineParser.DelimiterSearch(chars: chars)
        var codeEnd = 0
        var column = 0
        for (index, character) in chars.enumerated() {
            if escaped {
                // Only `\|` is ours to unescape; every other escape belongs to
                // the inline parser and must reach it intact.
                cell += character == "|" ? "|" : "\\\(character)"
                escaped = false
            } else if character == "\\" {
                // Splitting and unescaping run before inline parsing, so `\|`
                // is a literal pipe even inside a code span (GFM §4.10).
                escaped = true
            } else if character == "`" {
                if index >= codeEnd {
                    codeEnd = search.codeRun(at: index).end
                }
                cell.append(character)
            } else if character == "|", index >= codeEnd {
                separator(column)
                cells.append(cell)
                cell = ""
            } else {
                cell.append(character)
            }
            column += character.utf16.count
        }
        if escaped { cell += "\\" }
        cells.append(cell)
        // A leading pipe opens the row (empty first cell) and a trailing one
        // closes it — drop both, but never the cells of a `|` -only line.
        if let first = cells.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            cells.removeFirst()
        }
        if cells.count > 1, let last = cells.last,
           last.trimmingCharacters(in: .whitespaces).isEmpty {
            cells.removeLast()
        }
        return cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Whether a newline inserted at `utf16Caret` falls inside a table — i.e.
    /// the block is a table and the caret sits on one of its lines. The editor
    /// uses this to keep `Enter` from splitting a table: inside, `Enter` adds a
    /// row; on a trailing blank line (Enter pressed twice) it splits as usual.
    public static func caretInsideTable(_ content: String, utf16Caret: Int) -> Bool {
        guard case .table = classify(content) else { return false }
        var offset = 0 // UTF-16 offset at the start of the current line
        for line in content.components(separatedBy: "\n") {
            let lineEnd = offset + (line as NSString).length
            if utf16Caret <= lineEnd {
                return !line.trimmingCharacters(in: .whitespaces).isEmpty
            }
            offset = lineEnd + 1 // + the "\n"
        }
        return false
    }
}

/// Source ranges use UTF-16 offsets so the editor can style the original text.
public enum MarkdownSyntax {
    case marker, quote, task(TodoState)
    case bold, italic, strike, highlight, code, link, blockRef, tag

    public typealias Span = (syntax: MarkdownSyntax, range: NSRange)
}

extension BlockKind {
    public static func parseSource(_ source: String) -> (kind: BlockKind, spans: [MarkdownSyntax.Span]) {
        var table: [MarkdownSyntax.Span] = []
        let kind = classify(source) { table.append((.marker, $0)) }
        if case .fence = kind { return (kind, []) }

        var spans: [MarkdownSyntax.Span] = []
        if let task = TodoState.marker(in: source) {
            spans.append((.task(task.state), NSRange(location: 0, length: task.spelling.utf16.count)))
        }
        var offset = 0
        var fence: CodeFence?
        for line in source.components(separatedBy: "\n") {
            defer { offset += line.utf16.count + 1 }
            guard !CodeFence.consume(line, active: &fence) else { continue }
            func prefix(_ length: Int, _ syntax: MarkdownSyntax = .marker) {
                spans.append((syntax, NSRange(location: offset, length: length)))
            }
            if let level = headingLevel(line) {
                prefix(level)
            } else if line.hasPrefix(quotePrefix) {
                prefix(quotePrefix.utf16.count, .quote)
            } else if line.hasPrefix("#+"), line.prefixMatch(of: #/(?i:#\+(?:BEGIN|END)_[A-Z_])/#) != nil {
                prefix(line.utf16.count)
            } else if let property = PageParser.matchProperty(line) {
                prefix(line.utf16.count - property.value.utf16.count)
            }
            spans += InlineParser.sourceSyntax(line, offset: offset)
        }
        if kind.isTable { spans += table }
        return (kind, spans)
    }
}
