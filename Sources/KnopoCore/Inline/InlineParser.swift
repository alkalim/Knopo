import Foundation

public struct ImageSize: Equatable, Sendable {
    public var width: Int?
    public var height: Int?

    public init(width: Int? = nil, height: Int? = nil) {
        self.width = width
        self.height = height
    }
}

/// Inline Markdown node tree for one block's content (SPEC §5.1).
public indirect enum InlineNode: Equatable, Sendable {
    case text(String)
    case bold([InlineNode])
    case italic([InlineNode])
    case strike([InlineNode])
    case highlight([InlineNode])
    case code(String)
    case math(String)
    case link(label: String, url: String)
    /// An automatic link. An email address can have a separate mailto destination.
    case autolink(String, destination: String? = nil)
    case image(alt: String, src: String, size: ImageSize? = nil)
    case pageRef(String)
    case blockRef(UUID)
    /// Normalized (lowercased) tag name.
    case tag(String)
    /// `{{embed ((uuid))}}` / `{{embed [[Page]]}}` — read-only transclusion of
    /// a block subtree or page (SPEC §7.6).
    case embed(EmbedTarget)
    /// `{{query …}}` — a read-only query whose results render in place (§17).
    case query(QueryExpr)
    case lineBreak
}

/// One top-level inline node plus the UTF-16 range of the source it came from.
public struct InlineSpan: Equatable, Sendable {
    public var node: InlineNode
    public var range: NSRange

    public init(node: InlineNode, range: NSRange) {
        self.node = node
        self.range = range
    }
}

/// What a `{{embed …}}` points at.
public enum EmbedTarget: Equatable, Hashable, Sendable {
    case block(UUID)
    case page(String)
}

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

    public static func classify(_ content: String) -> BlockKind {
        if isHorizontalRule(content) { return .horizontalRule }
        if let table = tableKind(content) { return table }
        if let fence = openingFence(in: content) {
            var lines = content.components(separatedBy: "\n").dropFirst()
            if let last = lines.last, fence.closes(last) { lines.removeLast() }
            return .fence(language: fence.info.trimmingCharacters(in: .whitespaces),
                          code: lines.joined(separator: "\n"))
        }
        // Logseq/org-mode compatibility: `#+BEGIN_QUOTE … #+END_QUOTE` is a
        // quote container. Render-only — the markers round-trip untouched.
        if content.uppercased().hasPrefix("#+BEGIN_QUOTE") {
            var lines = content.components(separatedBy: "\n")
            lines.removeFirst()
            if let last = lines.last,
               last.trimmingCharacters(in: .whitespaces).uppercased() == "#+END_QUOTE" {
                lines.removeLast()
            }
            return .quote(text: lines.joined(separator: "\n"))
        }
        if content.hasPrefix("#") {
            var level = 0
            var idx = content.startIndex
            while idx < content.endIndex, content[idx] == "#", level < 6 {
                level += 1
                idx = content.index(after: idx)
            }
            if level >= 1, idx < content.endIndex, content[idx] == " " {
                return .heading(level: level, text: String(content[content.index(after: idx)...]))
            }
        }
        if content.hasPrefix("> ") {
            return .quote(text: String(content.dropFirst(2)))
        }
        if let marker = TodoState.marker(in: content) {
            let text = String(content.dropFirst(marker.spelling.count))
                .trimmingCharacters(in: .whitespaces)
            return .paragraph(text: text, todo: marker.state)
        }
        return .paragraph(text: content, todo: nil)
    }

    private static func openingFence(in content: String) -> CodeFence? {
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
    static func tableKind(_ content: String) -> BlockKind? {
        guard content.hasPrefix("|") else { return nil }
        let lines = content.components(separatedBy: "\n")
        guard lines.count >= 2 else { return nil }
        let header = tableCells(lines[0])
        guard !header.isEmpty,
              let alignments = tableAlignments(lines[1]),
              alignments.count == header.count
        else { return nil }
        // Every remaining line is a row, padded/truncated to the header's width
        // (GFM discards extra cells and treats missing ones as empty).
        let rows = lines.dropFirst(2).map { line in
            var cells = tableCells(line)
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
    static func tableCells(_ line: String) -> [String] {
        var cells: [String] = []
        var cell = ""
        var escaped = false
        let chars = Array(line)
        var search = InlineParser.DelimiterSearch(chars: chars)
        var codeEnd = 0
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
                cells.append(cell)
                cell = ""
            } else {
                cell.append(character)
            }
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

/// Recursive-descent tokenizer for the inline grammar. Emphasis nests
/// (`**bold with [[Page]]**` keeps the page ref); code spans and math are
/// opaque. Unmatched delimiters fall back to literal text.
public enum InlineParser {

    /// Backslashes only escape Markdown openers.
    static let escapable: Set<Character> = ["#", "[", "(", "{", "<", "`", "*", "_", "~", "=", "$"]

    fileprivate struct DelimiterSearch {
        let chars: [Character]
        var results: [[Character]: (starts: ClosedRange<Int>, end: Int?)] = [:]
        var urlResult: (from: Int, end: Int?)?

        /// Scan backwards once. Each run closes at the next run of equal width on its line.
        lazy var backtickPairs: [Int: Int] = {
            var pairs: [Int: Int] = [:]
            var next: [Int: Int] = [:]
            var end = chars.count
            while end > 0 {
                guard chars[end - 1] == "`" else {
                    if chars[end - 1].isNewline { next.removeAll() }
                    end -= 1
                    continue
                }
                var start = end - 1
                while start > 0, chars[start - 1] == "`" { start -= 1 }
                let width = end - start
                pairs[start] = next[width]
                // An escape can consume the first backtick in an opening run.
                if width > 1 { pairs[start + 1] = next[width - 1] }
                next[width] = start
                end = start
            }
            return pairs
        }()

        mutating func codeRun(at start: Int) -> (body: Range<Int>?, end: Int) {
            let width = chars[start...].prefix { $0 == "`" }.count
            guard let close = backtickPairs[start] else { return (nil, start + width) }
            return (start + width..<close, close + width)
        }

        /// Finds the first closer before a newline or the end of the input.
        mutating func find(_ close: [Character], from: Int) -> Int? {
            if let result = results[close], result.starts.contains(from) { return result.end }
            var index = from
            while index + close.count <= chars.count {
                if chars[index] == "\n" { break }
                if chars[index..<index + close.count].elementsEqual(close) {
                    results[close] = (from...index, index)
                    return index
                }
                index += 1
            }
            // Searches starting anywhere in this range have the same result.
            // The lower bound keeps image lookahead from hiding earlier matches.
            results[close] = (from...index, nil)
            return nil
        }

        /// Finds the destination's closing parenthesis, allowing balanced inner pairs.
        /// Malformed labels can retry the same destination, so remember its result.
        mutating func findURLEnd(from: Int) -> Int? {
            if let result = urlResult, result.from == from { return result.end }
            var depth = 0
            var index = from
            while index < chars.count {
                if chars[index] == "\n" { break }
                switch chars[index] {
                case "(": depth += 1
                case ")":
                    if depth == 0 {
                        urlResult = (from, index)
                        return index
                    }
                    depth -= 1
                default: break
                }
                index += 1
            }
            urlResult = (from, nil)
            return nil
        }
    }

    private static func pipeImageSize(in rawAlt: String) -> (alt: String, size: ImageSize?) {
        guard let pipe = rawAlt.lastIndex(of: "|") else { return (rawAlt, nil) }
        let tail = rawAlt[rawAlt.index(after: pipe)...]
        func decimal(_ value: Substring) -> Int? {
            guard !value.isEmpty,
                  value.unicodeScalars.allSatisfy({ (48...57).contains(Int($0.value)) }) else {
                return nil
            }
            return Int(value)
        }
        if let width = decimal(tail) {
            return (String(rawAlt[..<pipe]), ImageSize(width: width))
        }
        let dimensions = tail.split(separator: "x", omittingEmptySubsequences: false)
        if dimensions.count == 2,
           let width = decimal(dimensions[0]), let height = decimal(dimensions[1]) {
            return (String(rawAlt[..<pipe]), ImageSize(width: width, height: height))
        }
        return (rawAlt, nil)
    }

    /// Parses Logseq's `:width N, :height N` image-size map.
    static func parseLogseqSize(_ inner: String) -> ImageSize? {
        let fields = inner.split(separator: ",", omittingEmptySubsequences: false)
        guard (1...2).contains(fields.count) else { return nil }
        var width: Int?
        var height: Int?
        for field in fields {
            let parts = field.split(whereSeparator: { $0.isWhitespace })
            guard parts.count == 2,
                  parts[1].unicodeScalars.allSatisfy({ (48...57).contains(Int($0.value)) }),
                  let value = Int(parts[1]), value >= 1 else { return nil }
            switch parts[0] {
            case ":width" where width == nil: width = value
            case ":height" where height == nil: height = value
            default: return nil
            }
        }
        guard width != nil || height != nil else { return nil }
        return ImageSize(width: width, height: height)
    }

    private static func imageToken(
        in chars: [Character], at start: Int, search: inout DelimiterSearch
    ) -> (node: InlineNode, end: Int)? {
        guard start + 1 < chars.count, chars[start] == "!", chars[start + 1] == "[",
              let altEnd = search.find(["]"], from: start + 2),
              altEnd + 1 < chars.count, chars[altEnd + 1] == "(",
              let srcEnd = search.findURLEnd(from: altEnd + 2) else { return nil }

        let rawAlt = String(chars[start + 2..<altEnd])
        let parsedAlt = pipeImageSize(in: rawAlt)
        let src = String(chars[altEnd + 2..<srcEnd])
        var end = srcEnd + 1
        var logseqSize: ImageSize?
        if end < chars.count, chars[end] == "{",
           let suffixEnd = search.find(["}"], from: end + 1),
           let parsed = parseLogseqSize(String(chars[end + 1..<suffixEnd])) {
            logseqSize = parsed
            end = suffixEnd + 1
        }
        return (.image(alt: parsedAlt.alt, src: src, size: parsedAlt.size ?? logseqSize), end)
    }

    /// Angle brackets delimit the entire destination, including trailing punctuation.
    private static func angleLink(_ chars: [Character], at start: Int) -> (node: InlineNode, end: Int)? {
        var end = start + 1
        while end < chars.count, !chars[end].isWhitespace, chars[end] != "<", chars[end] != ">" {
            end += 1
        }
        guard end < chars.count, chars[end] == ">", end > start + 1 else { return nil }
        let label = String(chars[start + 1..<end])
        if label.wholeMatch(of: #/[A-Za-z][A-Za-z0-9+.\-]{1,31}:[^\x00-\x20\x7f<>]*/#) != nil {
            return (.autolink(label), end + 1)
        }
        let email = #/[A-Za-z0-9.!#$%&'*+\/=?^_`{|}~\-]+@[A-Za-z0-9](?:[A-Za-z0-9\-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9\-]{0,61}[A-Za-z0-9])?)*/#
        guard label.wholeMatch(of: email) != nil else { return nil }
        var mail = URLComponents()
        mail.scheme = "mailto"
        mail.path = label
        guard let destination = mail.string else { return nil }
        return (.autolink(label, destination: destination), end + 1)
    }

    public static func parse(_ text: String) -> [InlineNode] {
        parseSpans(text).map(\.node)
    }

    public typealias UnderscoreRange = (range: NSRange, width: Int)

    public static func underscoreEmphasis(in source: String) -> [UnderscoreRange] {
        source.contains("_") ? tokenize(source).underscores : []
    }

    /// Keep UTF-16 offsets intact while matching words next to emphasis markers.
    public static func maskingUnderscoreMarkers(
        in source: String, ranges: [UnderscoreRange]? = nil
    ) -> String {
        let spans = ranges ?? underscoreEmphasis(in: source)
        guard !spans.isEmpty else { return source }
        let masked = NSMutableString(string: source)
        for (range, width) in spans {
            let placeholder = String(repeating: "\u{200B}", count: width)
            for start in [range.location, NSMaxRange(range) - width] {
                masked.replaceCharacters(in: NSRange(location: start, length: width), with: placeholder)
            }
        }
        return masked as String
    }

    /// Like `parse`, but each top-level node keeps the UTF-16 range of the source
    /// it was parsed from. The renderer carries those offsets onto the rendered
    /// runs so a click in rendered text maps back to the right place in the
    /// source (SPEC §5.4) — the rendered form drops markers and rewrites titles,
    /// so the two index spaces don't line up on their own.
    public static func parseSpans(_ text: String) -> [InlineSpan] {
        tokenize(text).spans
    }

    /// Keep source positions for editing, including tokens nested inside emphasis.
    private struct Parsed {
        var spans: [InlineSpan] = []
        var underscores: [UnderscoreRange] = []
        var images: [(range: NSRange, alt: String, src: String)] = []
    }

    private static func tokenize(
        _ text: String, offset: Int = 0, underscorePairs: [Int: Int] = [:]
    ) -> Parsed {
        // Discover pairs while walking tokens so underscores inside code and links stay opaque.
        var openUnderscores: [Int: Int] = [:]
        var pairs: [Int: Int] = [:]
        let chars = Array(text)
        var search = DelimiterSearch(chars: chars)
        var result = Parsed()
        var literal = ""
        var literalStart = 0
        var i = 0

        // Node ranges are reported in UTF-16 (what the editor's selection uses)
        // while the scanner walks Characters, so map between them up front.
        var utf16Offsets = [Int](repeating: 0, count: chars.count + 1)
        for index in chars.indices {
            utf16Offsets[index + 1] = utf16Offsets[index] + chars[index].utf16.count
        }
        func span(_ from: Int, _ to: Int) -> NSRange {
            NSRange(location: offset + utf16Offsets[from], length: utf16Offsets[to] - utf16Offsets[from])
        }

        func flush() {
            guard !literal.isEmpty else { return }
            result.spans.append(InlineSpan(node: .text(literal), range: span(literalStart, i)))
            literal = ""
        }

        func emit(_ node: InlineNode, to end: Int) {
            flush()
            let range = span(i, end)
            result.spans.append(InlineSpan(node: node, range: range))
            if case .image(let alt, let src, _) = node {
                result.images.append((range, alt, src))
            }
            i = end
        }

        func children(_ start: Int, _ end: Int) -> [InlineNode] {
            let inner = tokenize(slice(start, end), offset: offset + utf16Offsets[start])
            result.underscores += inner.underscores
            result.images += inner.images
            return inner.spans.map(\.node)
        }

        func emphasize(_ width: Int, until close: Int) {
            let inner = children(i + width, close)
            let node: InlineNode
            switch width {
            case 1: node = .italic(inner)
            case 2: node = .bold(inner)
            default: node = .bold([.italic(inner)])
            }
            emit(node, to: close + width)
        }

        func slice(_ a: Int, _ b: Int) -> String { String(chars[a..<b]) }

        func isTagChar(_ c: Character) -> Bool {
            c.isLetter || c.isNumber || c == "-" || c == "_"
        }

        /// End index of a bare `http(s)://…` URL starting at `from`, or nil if
        /// there isn't one. The run stops at whitespace / `<` / `>` / backtick,
        /// then sheds trailing sentence punctuation and an unbalanced `)` — so
        /// `(see https://x.com/a_(b)).` links `https://x.com/a_(b)`, not the
        /// trailing `).`. (GFM-style autolink.)
        func autolinkEnd(from: Int) -> Int? {
            // Only copy the scheme prefix, never the remaining block.
            let prefix = String(chars[from...].prefix(8)).lowercased()
            let scheme = prefix.hasPrefix("https://") ? 8 : (prefix.hasPrefix("http://") ? 7 : 0)
            guard scheme > 0 else { return nil }
            var end = from + scheme
            // Count once so trimming closing parentheses does not rescan the URL.
            var parenthesisBalance = 0
            while end < chars.count, !chars[end].isWhitespace, !"<>`".contains(chars[end]) {
                if chars[end] == "(" { parenthesisBalance += 1 }
                else if chars[end] == ")" { parenthesisBalance -= 1 }
                end += 1
            }
            guard end > from + scheme else { return nil } // need a host
            trim: while end > from + scheme {
                switch chars[end - 1] {
                case ".", ",", ";", ":", "!", "?", "'", "\"":
                    end -= 1
                case ")":
                    guard parenthesisBalance < 0 else { break trim }
                    parenthesisBalance += 1
                    end -= 1
                default:
                    break trim
                }
            }
            return end > from + scheme ? end : nil
        }

        func recordUnderscores(_ run: Range<Int>) {
            guard underscorePairs.isEmpty, (1...3).contains(run.count) else { return }
            let before = run.lowerBound > 0 ? chars[run.lowerBound - 1] : nil
            let after = run.upperBound < chars.count ? chars[run.upperBound] : nil
            func boundary(_ c: Character?) -> Bool {
                guard let c else { return true }
                return c.isWhitespace || c.isPunctuation || c.isSymbol
            }
            if before?.isWhitespace == false, boundary(after),
               let start = openUnderscores.removeValue(forKey: run.count) {
                pairs[start] = run.lowerBound
                openUnderscores = openUnderscores.filter { $0.value < start }
            } else if boundary(before), after?.isWhitespace == false {
                openUnderscores[run.count] = run.lowerBound
            }
        }

        // A tag or bare URL can end at the closing marker of an enclosing emphasis run.
        func recordTrailingUnderscores(before end: Int) {
            guard !openUnderscores.isEmpty else { return }
            var start = end
            while start > 0, chars[start - 1] == "_" { start -= 1 }
            if start < end { recordUnderscores(start..<end) }
        }

        let checkFences = offset == 0 && (text.contains("```") || text.contains("~~~"))
        var fence: CodeFence?
        while i < chars.count {
            let c = chars[i]
            let prev: Character? = i > 0 ? chars[i - 1] : nil
            if literal.isEmpty { literalStart = i }

            // A paragraph or heading can contain a fenced example on continuation lines.
            if checkFences, !c.isNewline, i == 0 || prev?.isNewline == true {
                let line = String(chars[i...].prefix { !$0.isNewline })
                if CodeFence.consume(line, active: &fence) {
                    emit(.text(line), to: i + line.count)
                    continue
                }
            }

            switch c {
            case "\\":
                if i + 1 < chars.count, Self.escapable.contains(chars[i + 1]) {
                    literal.append(chars[i + 1])
                    i += 2
                } else {
                    literal.append(c); i += 1
                }

            case "\n":
                openUnderscores.removeAll(keepingCapacity: true)
                emit(.lineBreak, to: i + 1)

            case "`":
                let run = search.codeRun(at: i)
                if let range = run.body {
                    var body = chars[range]
                    if body.first == " ", body.last == " ", body.contains(where: { $0 != " " }) {
                        body = body.dropFirst().dropLast()
                    }
                    emit(.code(String(body)), to: run.end)
                } else {
                    literal += slice(i, run.end)
                    i = run.end
                }

            case "<":
                if let link = angleLink(chars, at: i) {
                    emit(link.node, to: link.end)
                } else {
                    literal.append(c); i += 1
                }

            case "[":
                if i + 1 < chars.count, chars[i + 1] == "[" {
                    if let end = search.find(["]", "]"], from: i + 2),
                       end > i + 2,
                       !chars[i + 2..<end].contains(where: { $0 == "[" || $0 == "]" }) {
                        emit(.pageRef(slice(i + 2, end)), to: end + 2)
                        continue
                    }
                }
                if let labelEnd = search.find(["]"], from: i + 1),
                   labelEnd + 1 < chars.count, chars[labelEnd + 1] == "(",
                   let urlEnd = search.findURLEnd(from: labelEnd + 2) {
                    emit(.link(label: slice(i + 1, labelEnd), url: slice(labelEnd + 2, urlEnd)), to: urlEnd + 1)
                } else {
                    literal.append(c); i += 1
                }

            case "!":
                if let image = Self.imageToken(in: chars, at: i, search: &search) {
                    emit(image.node, to: image.end)
                } else {
                    literal.append(c); i += 1
                }

            case "(":
                if i + 1 < chars.count, chars[i + 1] == "(",
                   let end = search.find([")", ")"], from: i + 2),
                   end - (i + 2) == 36,
                   let uuid = UUID(uuidString: slice(i + 2, end)) {
                    emit(.blockRef(uuid), to: end + 2)
                } else {
                    literal.append(c); i += 1
                }

            case "{":
                // Recognize embeds and queries. Keep unknown `{{…}}` forms as literal text (§17).
                if i + 1 < chars.count, chars[i + 1] == "{",
                   let end = search.find(["}", "}"], from: i + 2) {
                    let inner = slice(i + 2, end)
                    if let target = Self.embedTarget(inner) {
                        emit(.embed(target), to: end + 2)
                    } else if let query = Self.queryExpr(inner) {
                        emit(.query(query), to: end + 2)
                    } else {
                        emit(.text(slice(i, end + 2)), to: end + 2)
                    }
                } else {
                    literal.append(c); i += 1
                }

            case "#":
                // A tag must start the text or follow whitespace/bracketing
                // punctuation; `x#y` is not a tag. (SPEC §8.1)
                let boundaryOK = prev == nil || prev!.isWhitespace
                    || "([{'\"".contains(prev!)
                guard boundaryOK else { literal.append(c); i += 1; continue }
                if i + 2 < chars.count, chars[i + 1] == "[", chars[i + 2] == "[" {
                    if let end = search.find(["]", "]"], from: i + 3),
                       !chars[i + 3..<end].contains(where: { $0 == "[" || $0 == "]" }),
                       case let name = slice(i + 3, end)
                           .trimmingCharacters(in: .whitespaces).lowercased(),
                       !name.isEmpty {
                        emit(.tag(name), to: end + 2)
                        continue
                    }
                    literal.append(c); i += 1
                    continue
                }
                var j = i + 1
                while j < chars.count, isTagChar(chars[j]) { j += 1 }
                if j > i + 1 {
                    recordTrailingUnderscores(before: j)
                    emit(.tag(slice(i + 1, j).lowercased()), to: j)
                } else {
                    literal.append(c); i += 1
                }

            case "_":
                var end = i + 1
                while end < chars.count, chars[end] == "_" { end += 1 }
                let width = end - i
                if let close = underscorePairs[i] {
                    result.underscores.append((span(i, close + width), width))
                    emphasize(width, until: close)
                } else {
                    recordUnderscores(i..<end)
                    literal += slice(i, end)
                    i = end
                }

            case "*":
                if i + 2 < chars.count, chars[i + 1] == "*", chars[i + 2] == "*",
                   let end = search.find(["*", "*", "*"], from: i + 3), end > i + 3 {
                    // `***text***` → bold + italic (CommonMark strong+emphasis).
                    emphasize(3, until: end)
                } else if i + 1 < chars.count, chars[i + 1] == "*",
                   let end = search.find(["*", "*"], from: i + 2), end > i + 2 {
                    emphasize(2, until: end)
                } else if let end = search.find(["*"], from: i + 1), end > i + 1,
                          chars[i + 1] != "*" {
                    emphasize(1, until: end)
                } else {
                    literal.append(c); i += 1
                }

            case "~":
                if i + 1 < chars.count, chars[i + 1] == "~",
                   let end = search.find(["~", "~"], from: i + 2), end > i + 2 {
                    emit(.strike(children(i + 2, end)), to: end + 2)
                } else {
                    literal.append(c); i += 1
                }

            case "=":
                if i + 1 < chars.count, chars[i + 1] == "=",
                   let end = search.find(["=", "="], from: i + 2), end > i + 2 {
                    emit(.highlight(children(i + 2, end)), to: end + 2)
                } else {
                    literal.append(c); i += 1
                }

            case "$":
                if let end = search.find(["$"], from: i + 1), end > i + 1 {
                    emit(.math(slice(i + 1, end)), to: end + 1)
                } else {
                    literal.append(c); i += 1
                }

            case "h", "H":
                // A bare URL must start the text or follow whitespace / opening
                // punctuation, so `foohttp://x` and `…#http` don't linkify.
                let boundaryOK = prev == nil || prev!.isWhitespace
                    || "([{<'\"".contains(prev!)
                if boundaryOK, let end = autolinkEnd(from: i) {
                    recordTrailingUnderscores(before: end)
                    emit(.autolink(slice(i, end)), to: end)
                } else {
                    literal.append(c); i += 1
                }

            default:
                literal.append(c); i += 1
            }
        }
        if !pairs.isEmpty { return tokenize(text, offset: offset, underscorePairs: pairs) }
        flush()
        return result
    }

    /// Parses the inside of `{{…}}` as an embed target, else nil (not an embed).
    /// Accepts `embed ((uuid))` and `embed [[Page Name]]`, leniently spaced.
    static func embedTarget(_ inner: String) -> EmbedTarget? {
        let trimmed = inner.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("embed") else { return nil }
        let rest = trimmed.dropFirst("embed".count).trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("(("), rest.hasSuffix("))") {
            let id = rest.dropFirst(2).dropLast(2)
            if let uuid = UUID(uuidString: String(id)) { return .block(uuid) }
        }
        if rest.hasPrefix("[["), rest.hasSuffix("]]") {
            let name = String(rest.dropFirst(2).dropLast(2))
            if !name.isEmpty, !name.contains("["), !name.contains("]") { return .page(name) }
        }
        return nil
    }

    /// Parses the inside of `{{…}}` as a `{{query …}}` expression, else nil.
    static func queryExpr(_ inner: String) -> QueryExpr? {
        let trimmed = inner.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("query") else { return nil }
        let rest = trimmed.dropFirst("query".count)
        // The keyword must be followed by whitespace or an opening paren (so a
        // word like "querying" isn't mistaken for a query).
        guard rest.isEmpty || rest.first!.isWhitespace || rest.first! == "(" else { return nil }
        return QueryParser.parse(String(rest))
    }

    /// Plain-text rendering of nodes (for previews, search snippets).
    public static func plainText(_ nodes: [InlineNode]) -> String {
        nodes.map { node in
            switch node {
            case .text(let s): return s
            case .bold(let n), .italic(let n), .strike(let n), .highlight(let n):
                return plainText(n)
            case .code(let s), .math(let s): return s
            case .link(let label, _): return label
            case .autolink(let label, _): return label
            case .image(let alt, _, _): return alt
            case .pageRef(let name): return name
            case .blockRef: return "(…)"
            case .tag(let t): return "#" + t
            case .embed, .query: return ""
            case .lineBreak: return "\n"
            }
        }.joined()
    }

    /// Rewrites the n-th parsed image token to the pipe width form, preserving
    /// every character outside that token. A nil width removes either size form.
    public static func settingImageWidth(
        _ content: String, imageIndex: Int, width: Int?
    ) -> String? {
        guard imageIndex >= 0 else { return nil }
        let images = tokenize(content).images
        guard images.indices.contains(imageIndex) else { return nil }
        let image = images[imageIndex]
        let sizedAlt = width.map { "\(image.alt)|\($0)" } ?? image.alt
        return (content as NSString).replacingCharacters(in: image.range, with: "![\(sizedAlt)](\(image.src))")
    }
}
