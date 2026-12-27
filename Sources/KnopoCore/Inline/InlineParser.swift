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

/// Recursive-descent tokenizer for the inline grammar. Emphasis nests
/// (`**bold with [[Page]]**` keeps the page ref); code spans and math are
/// opaque. Unmatched delimiters fall back to literal text.
public enum InlineParser {

    /// Backslashes only escape Markdown openers.
    static let escapable: Set<Character> = ["#", "[", "(", "{", "<", "`", "*", "_", "~", "=", "$"]

    struct DelimiterSearch {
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

        mutating func bracketedName(at start: Int) -> Range<Int>? {
            guard chars[start...].starts(with: "[["), let end = find(["]", "]"], from: start + 2),
                  end > start + 2, !chars[start + 2..<end].contains(where: { $0 == "[" || $0 == "]" })
            else { return nil }
            return start + 2..<end
        }

        mutating func blockRef(at start: Int) -> (id: UUID, end: Int)? {
            let from = start + 2
            guard chars[start...].starts(with: "(("),
                  let end = find([")", ")"], from: from), end - from == 36,
                  let id = UUID(uuidString: String(chars[from..<end])) else { return nil }
            return (id, end + 2)
        }

        /// Links and images share the same label and balanced destination.
        mutating func link(at start: Int, editing: Bool = false) -> (label: String, url: String, end: Int)? {
            guard start < chars.count, chars[start] == "[", let label = find(["]"], from: start + 1),
                  label + 1 < chars.count, chars[label + 1] == "(" else { return nil }
            // While typing, show the link up to the first ')' if the outer pair is unfinished.
            guard let end = findURLEnd(from: label + 2) ?? (editing ? find([")"], from: label + 2) : nil)
            else { return nil }
            return (String(chars[start + 1..<label]), String(chars[label + 2..<end]), end + 1)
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

    /// Page links, tags, embeds and queries with their source ranges, at any
    /// emphasis depth. Code, URLs and plain text hold none.
    public static func referenceSpans(_ text: String) -> [InlineSpan] {
        tokenize(text).references
    }

    /// Source styling keeps the markup inside macros, images and math visible.
    /// The same scanner returns flat ranges instead of building the node tree.
    static func sourceSyntax(_ line: String, offset: Int) -> [MarkdownSyntax.Span] {
        tokenize(line, offset: offset, editing: true).syntax
    }

    /// Keep source positions for editing, including tokens nested inside emphasis.
    private struct Parsed {
        var spans: [InlineSpan] = []
        var syntax: [MarkdownSyntax.Span] = []
        var underscores: [UnderscoreRange] = []
        var images: [(range: NSRange, alt: String, src: String)] = []
        var references: [InlineSpan] = []
    }

    private static func tokenize(
        _ text: String, offset: Int = 0, editing: Bool = false, underscorePairs: [Int: Int] = [:]
    ) -> Parsed {
        // Discover pairs while walking tokens so underscores inside code and links stay opaque.
        var openUnderscores: [Int: Int] = [:]
        var pairs: [Int: Int] = [:]
        let chars = Array(text)
        var search = DelimiterSearch(chars: chars)
        var result = Parsed()
        var literal: String? = editing ? nil : ""
        var literalStart = 0
        var codeEnd = 0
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
            guard let text = literal, !text.isEmpty else { return }
            result.spans.append(InlineSpan(node: .text(text), range: span(literalStart, i)))
            literal = ""
        }

        func emit(_ node: @autoclosure () -> InlineNode, to end: Int, syntax: MarkdownSyntax? = nil) {
            let range = span(i, end)
            defer { i = end }
            if editing {
                if let syntax { result.syntax.append((syntax, range)) }
                return
            }
            flush()
            let node = node()
            result.spans.append(InlineSpan(node: node, range: range))
            switch node {
            case .image(let alt, let src, _): result.images.append((range, alt, src))
            case .pageRef, .tag, .embed, .query: result.references.append(InlineSpan(node: node, range: range))
            default: break
            }
        }

        func children(_ start: Int, _ end: Int) -> [InlineNode] {
            let inner = tokenize(slice(start, end), offset: offset + utf16Offsets[start], editing: editing)
            result.syntax += inner.syntax
            result.underscores += inner.underscores
            result.images += inner.images
            result.references += inner.references
            return inner.spans.map(\.node)
        }

        func emphasize(_ width: Int, until close: Int) {
            if editing {
                let range = span(i, close + width)
                if width >= 2 { result.syntax.append((.bold, range)) }
                if width != 2 { result.syntax.append((.italic, range)) }
            }
            let inner = children(i + width, close)
            switch width {
            case 1: emit(.italic(inner), to: close + width)
            case 2: emit(.bold(inner), to: close + width)
            default: emit(.bold([.italic(inner)]), to: close + width)
            }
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

        let checkFences = !editing && offset == 0 && (text.contains("```") || text.contains("~~~"))
        var fence: CodeFence?
        while i < chars.count {
            let start = i
            let c = chars[i]
            let prev: Character? = i > 0 ? chars[i - 1] : nil
            if literal?.isEmpty == true { literalStart = i }

            // A paragraph or heading can contain a fenced example on continuation lines.
            if checkFences, !c.isNewline, i == 0 || prev?.isNewline == true {
                let line = String(chars[i...].prefix { !$0.isNewline })
                if CodeFence.consume(line, active: &fence) {
                    emit(.text(line), to: i + line.count)
                    continue
                }
            }

            // Only references, links and their escapes remain active in inline code while editing.
            if i < codeEnd, !"[(#\\".contains(c) {
                i += 1
                continue
            }
            switch c {
            case "\\":
                if i + 1 < chars.count, Self.escapable.contains(chars[i + 1]) {
                    literal?.append(chars[i + 1])
                    i += 2
                }

            case "\n":
                openUnderscores.removeAll(keepingCapacity: true)
                emit(.lineBreak, to: i + 1)

            case "`":
                let run = search.codeRun(at: i)
                if let range = run.body {
                    if editing {
                        result.syntax.append((.code, span(i, run.end)))
                        codeEnd = run.end
                        i = range.lowerBound
                        continue
                    }
                    var body = chars[range]
                    if body.first == " ", body.last == " ", body.contains(where: { $0 != " " }) {
                        body = body.dropFirst().dropLast()
                    }
                    emit(.code(String(body)), to: run.end)
                } else {
                    literal?.append(slice(i, run.end))
                    i = run.end
                }

            case "<":
                if let link = angleLink(chars, at: i) {
                    emit(link.node, to: link.end)
                }

            case "[":
                if let name = search.bracketedName(at: i) {
                    emit(.pageRef(String(chars[name])), to: name.upperBound + 2, syntax: .link)
                } else if let link = search.link(at: i, editing: editing) {
                    emit(.link(label: link.label, url: link.url), to: link.end, syntax: .link)
                }

            case "!" where !editing:
                guard let link = search.link(at: i + 1) else { break }
                let alt = pipeImageSize(in: link.label)
                var size = alt.size
                var end = link.end
                if end < chars.count, chars[end] == "{",
                   let close = search.find(["}"], from: end + 1),
                   let suffix = parseLogseqSize(slice(end + 1, close)) {
                    size = size ?? suffix
                    end = close + 1
                }
                emit(.image(alt: alt.alt, src: link.url, size: size), to: end)

            case "(":
                if let ref = search.blockRef(at: i) {
                    emit(.blockRef(ref.id), to: ref.end, syntax: .blockRef)
                }

            case "{" where !editing:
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
                }

            case "#":
                // A tag must start the text or follow whitespace/bracketing
                // punctuation; `x#y` is not a tag. (SPEC §8.1)
                let boundaryOK = prev == nil || prev!.isWhitespace
                    || "([{'\"".contains(prev!)
                guard boundaryOK else { break }
                if let range = search.bracketedName(at: i + 1) {
                    let name = String(chars[range]).trimmingCharacters(in: .whitespaces).lowercased()
                    if !name.isEmpty {
                        emit(.tag(name), to: range.upperBound + 2, syntax: .tag)
                        continue
                    }
                }
                var j = i + 1
                while j < chars.count, isTagChar(chars[j]) { j += 1 }
                if j > i + 1 {
                    recordTrailingUnderscores(before: j)
                    emit(.tag(slice(i + 1, j).lowercased()), to: j, syntax: .tag)
                }

            case "_":
                var end = i + 1
                while end < chars.count, chars[end] == "_" { end += 1 }
                let width = end - i
                if let close = underscorePairs[i] {
                    if !editing { result.underscores.append((span(i, close + width), width)) }
                    emphasize(width, until: close)
                } else {
                    recordUnderscores(i..<end)
                    literal?.append(slice(i, end))
                    i = end
                }

            case "*":
                // Try triple emphasis first, then shorter pairs.
                let run = chars[i...].prefix(3).prefix { $0 == "*" }
                for width in (1...run.count).reversed() {
                    if let close = search.find(Array(run.prefix(width)), from: i + width), close > i + width {
                        emphasize(width, until: close)
                        break
                    }
                }

            case "~", "=":
                if i + 1 < chars.count, chars[i + 1] == c,
                   let end = search.find([c, c], from: i + 2), end > i + 2 {
                    if editing { result.syntax.append((c == "~" ? .strike : .highlight, span(i, end + 2))) }
                    let inner = children(i + 2, end)
                    emit(c == "~" ? .strike(inner) : .highlight(inner), to: end + 2)
                }

            case "$" where !editing:
                if let end = search.find(["$"], from: i + 1), end > i + 1 {
                    emit(.math(slice(i + 1, end)), to: end + 1)
                }

            case "h", "H":
                // A bare URL must start the text or follow whitespace / opening
                // punctuation, so `foohttp://x` and `…#http` don't linkify.
                let boundaryOK = prev == nil || prev!.isWhitespace
                    || "([{<'\"".contains(prev!)
                if boundaryOK, let end = autolinkEnd(from: i) {
                    recordTrailingUnderscores(before: end)
                    emit(.autolink(slice(i, end)), to: end)
                }

            default: break
            }
            // Unmatched openers are ordinary text.
            if i == start {
                literal?.append(c)
                i += 1
            }
        }
        if !pairs.isEmpty { return tokenize(text, offset: offset, editing: editing, underscorePairs: pairs) }
        flush()
        return result
    }

    /// Parses the inside of `{{…}}` as an embed target, else nil (not an embed).
    /// Accepts `embed ((uuid))` and `embed [[Page Name]]`, leniently spaced.
    static func embedTarget(_ inner: String) -> EmbedTarget? {
        let trimmed = inner.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("embed") else { return nil }
        return reference(trimmed.dropFirst("embed".count).trimmingCharacters(in: .whitespaces))
    }

    static func reference(_ text: String) -> EmbedTarget? {
        guard text.hasPrefix("[[") || text.hasPrefix("((") else { return nil }
        var search = DelimiterSearch(chars: Array(text))
        if let ref = search.blockRef(at: 0), ref.end == search.chars.count { return .block(ref.id) }
        guard let name = search.bracketedName(at: 0), name.upperBound + 2 == search.chars.count else { return nil }
        return .page(String(search.chars[name]))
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
        // Escape the width separator inside a table. Tokenizing the whole
        // block leaves the previous escape at the end of the image label.
        let table = content.hasPrefix("|") && BlockKind.classify(content).isTable
        var alt = image.alt
        if table, alt.hasSuffix("\\"), (content as NSString).substring(with: image.range).hasPrefix("![\(alt)|") {
            alt.removeLast()
        }
        let separator = table ? "\\|" : "|"
        let sizedAlt = width.map { alt + separator + String($0) } ?? alt
        return (content as NSString).replacingCharacters(in: image.range, with: "![\(sizedAlt)](\(image.src))")
    }
}
