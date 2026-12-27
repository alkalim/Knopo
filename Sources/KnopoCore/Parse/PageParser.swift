import Foundation

public struct ParsedPage: Sendable {
    /// Page properties and other text before the first outline block.
    public var preamble: String
    public var blocks: [Block]
    var rootMarkers: [ClipboardMarker] = []

    public init(preamble: String = "", blocks: [Block] = []) {
        self.preamble = preamble
        self.blocks = blocks
    }
}

enum ClipboardMarker: Sendable { case plain, bullet, numbered }

/// Parses the on-disk Markdown bullet-list format (SPEC §4.2) into a block tree.
///
/// Guarantees, together with `PageSerializer`, a byte-stable round trip: each
/// block keeps its exact source slice in `Block.raw`, re-emitted verbatim as
/// long as the block is unedited and its depth is unchanged.
public enum PageParser {

    public static func parse(_ text: String) -> ParsedPage {
        parse(text, plainLinesAsBlocks: false)
    }

    static func parse(
        _ text: String, plainLinesAsBlocks: Bool
    ) -> ParsedPage {
        let lines = splitKeepingTerminators(text)
        let preambleFences = plainLinesAsBlocks ? Set<Int>() : preambleFenceLines(lines)
        var preamble = ""
        var roots: [Block] = []
        var rootMarkers: [ClipboardMarker] = []
        // Open-ancestor chain: (indent, depth) plus the index path of the most
        // recently started block within the tree.
        var stack: [(indent: Int, depth: Int, contentColumn: Int)] = []
        var pathStack: [Int] = []
        var current: PendingBlock? = nil
        var fence: CodeFence?
        var protectedThrough = -1
        var hasList = false
        var seenIDs = Set<UUID>()

        func finishCurrent() {
            guard var pending = current else { return }
            // A copied block can repeat an `id::`. Only the first one keeps it.
            if let id = pending.id, !seenIDs.insert(id).inserted {
                pending.id = nil
                pending.idPersisted = false
            }
            let block = pending.build(preserveID: !plainLinesAsBlocks)
            if plainLinesAsBlocks, pending.parentPath.isEmpty { rootMarkers.append(pending.marker) }
            insert(block, at: pending.parentPath, into: &roots)
            current = nil
        }

        for (lineIndex, line) in lines.enumerated() {
            if preambleFences.contains(lineIndex) {
                preamble += line
                continue
            }
            let leadingIndent = plainLinesAsBlocks ? clipboardIndent(line)
                : line.prefix { $0 == " " || $0 == "\t" }.count
            // Only a sibling on disk can interrupt an unfinished fence.
            let outsideItem = !plainLinesAsBlocks && current?.marker == .bullet
                && leadingIndent <= (current?.indent ?? -1)
            var bullet: BulletMatch?
            if fence == nil || (outsideItem && lineIndex > protectedThrough) {
                bullet = plainLinesAsBlocks ? matchClipboardBullet(line, indent: leadingIndent) : matchBullet(line)
                if !plainLinesAsBlocks, BlockKind.headingLevel(line) != nil {
                    bullet = BulletMatch(indent: 0, text: chomp(String(line)), width: 0, marker: .plain)
                }
                // A closed example can contain unindented bullets and headings.
                if bullet != nil, let fence, let current,
                   let close = lines.indices.dropFirst(lineIndex + 1).first(where: { index in
                       let candidate = lines[index]
                       return candidate.prefix { $0 == " " || $0 == "\t" }.count <= current.indent
                           && fence.closes(String(candidate))
                   }) {
                    protectedThrough = close
                    bullet = nil
                }
            }
            if bullet != nil, !hasList {
                hasList = true
                stack.removeAll()
                pathStack.removeAll()
            } else if plainLinesAsBlocks, fence == nil, bullet == nil {
                let content = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                if !content.isEmpty, !hasList || leadingIndent < (current?.contentColumn ?? 0),
                   current == nil || matchProperty(content) == nil {
                    bullet = BulletMatch(indent: 0, text: content, marker: .plain)
                    hasList = false
                }
            }
            if let bullet {
                finishCurrent()
                while let top = stack.last, bullet.indent < top.indent {
                    stack.removeLast()
                    pathStack.removeLast()
                }
                let depth: Int
                if let top = stack.last {
                    if bullet.indent == top.indent
                        || (plainLinesAsBlocks && bullet.indent < top.contentColumn) {
                        depth = top.depth
                        stack.removeLast()
                        pathStack.removeLast()
                    } else {
                        depth = top.depth + 1
                    }
                } else {
                    depth = 0
                }
                let parentPath = pathStack
                let position = childCount(at: parentPath, in: roots)
                stack.append((bullet.indent, depth, bullet.indent + bullet.width))
                pathStack.append(position)

                var pending = PendingBlock(
                    indent: bullet.indent, depth: depth, parentPath: parentPath,
                    contentColumn: hasList ? bullet.indent + bullet.width : leadingIndent,
                    marker: bullet.marker
                )
                pending.appendRaw(line)
                pending.acceptFirstLine(bullet.text, unescape: !plainLinesAsBlocks)
                fence = CodeFence(bullet.text)
                current = pending
            } else if var pending = current {
                pending.appendRaw(line)
                let stripped = stripContinuationIndent(line, contentColumn: pending.contentColumn,
                                                       expandTabs: plainLinesAsBlocks)
                let propertySource = plainLinesAsBlocks || pending.marker == .plain
                    ? stripped.trimmingCharacters(in: .whitespaces) : stripped
                if CodeFence.consume(stripped, active: &fence) {
                    pending.appendContentLine(stripped)
                } else if stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // Always kept in raw. Part of the content only when another
                    // content line of a bullet follows, as the serializer writes it.
                    if !plainLinesAsBlocks, pending.marker == .bullet { pending.noteBlankLine() }
                } else if let prop = matchProperty(propertySource) {
                    pending.acceptProperty(prop)
                } else {
                    pending.appendContentLine(plainLinesAsBlocks ? unescapeClipboardMarker(stripped)
                                              : unescapeContentLine(stripped, first: false))
                }
                current = pending
            } else {
                preamble += line
            }
        }
        // Close pasted fences so they cannot absorb existing blocks on reload.
        if plainLinesAsBlocks, let fence {
            current?.appendContentLine(String(fence.delimiter))
        }
        finishCurrent()
        var parsed = ParsedPage(preamble: preamble, blocks: roots)
        parsed.rootMarkers = rootMarkers
        return parsed
    }

    // MARK: - Pending block accumulator

    private struct PendingBlock {
        var indent: Int
        var depth: Int
        var parentPath: [Int]
        var contentColumn: Int
        var marker: ClipboardMarker
        var rawText = ""
        var contentLines: [String] = []
        var id: UUID? = nil
        var idPersisted = false
        var collapsed = false
        var properties: [BlockProperty] = []
        /// Blank lines since the last content line. The next content line takes
        /// them in. A property line, the next block or the end of the file drops them.
        private var pendingBlanks = 0
        private var lastLineWasContent = false

        mutating func appendRaw(_ line: Substring) { rawText += line }

        mutating func noteBlankLine() {
            if lastLineWasContent { pendingBlanks += 1 }
        }

        mutating func acceptFirstLine(_ text: String, unescape: Bool) {
            // A bullet line that is itself a `key:: value` line (page-properties
            // block style) counts as a property, not content.
            if let prop = PageParser.matchProperty(text) {
                acceptProperty(prop)
            } else {
                contentLines.append(unescape ? PageParser.unescapeContentLine(text, first: true) : text)
                lastLineWasContent = true
            }
        }

        mutating func appendContentLine(_ line: String) {
            contentLines += Array(repeating: "", count: pendingBlanks)
            pendingBlanks = 0
            lastLineWasContent = true
            contentLines.append(PageParser.chomp(line))
        }

        mutating func acceptProperty(_ prop: BlockProperty) {
            pendingBlanks = 0
            lastLineWasContent = false
            switch prop.key {
            case "id":
                if let uuid = UUID(uuidString: prop.value) {
                    id = uuid
                    idPersisted = true
                } else {
                    properties.append(prop)
                }
            case "collapsed":
                if prop.value == "true" { collapsed = true }
                else { properties.append(prop) }
            default:
                properties.append(prop)
            }
        }

        func build(preserveID: Bool) -> Block {
            var block = Block(
                id: preserveID ? (id ?? UUID()) : UUID(),
                content: contentLines.joined(separator: "\n"),
                children: [],
                collapsed: collapsed,
                idPersisted: preserveID && idPersisted,
                properties: properties,
                raw: RawSource(text: rawText, depth: depth, indent: indent)
            )
            if marker == .numbered { block.setNumbered(true) }
            return block
        }
    }

    // MARK: - Line helpers

    /// Only closed fences protect preamble examples. Without a closing fence,
    /// later outline blocks remain editable. Closed examples may contain bullets and headings.
    static func preambleFenceLines(_ lines: [Substring]) -> Set<Int> {
        var protected = Set<Int>()
        var opening: (index: Int, fence: CodeFence, indent: Int)?
        for (index, line) in lines.enumerated() {
            let text = chomp(String(line)).trimmingCharacters(in: .whitespaces)
            let indent = line.prefix { $0 == " " || $0 == "\t" }.count
            if let start = opening {
                if indent <= start.indent, start.fence.closes(text) {
                    protected.formUnion(start.index...index)
                    opening = nil
                }
            } else {
                if matchBullet(line) != nil { break }
                if BlockKind.headingLevel(line) != nil { break }
                if let fence = CodeFence(text) { opening = (index, fence, indent) }
            }
        }
        return protected
    }

    /// Splits text into lines, each retaining its terminator, so concatenating
    /// all lines reproduces the input exactly.
    static func splitKeepingTerminators(_ text: String) -> [Substring] {
        var lines: [Substring] = []
        var start = text.startIndex
        // Swift treats CRLF as one Character.
        for i in text.indices where text[i] == "\n" || text[i] == "\r\n" || text[i] == "\r" {
            lines.append(text[start...i])
            start = text.index(after: i)
        }
        if start < text.endIndex { lines.append(text[start...]) }
        return lines
    }

    /// Strips a trailing line terminator, if any.
    static func chomp(_ line: String) -> String {
        var l = line
        if l.hasSuffix("\r\n") { l.removeLast() }
        else if l.hasSuffix("\n") || l.hasSuffix("\r") { l.removeLast() }
        return l
    }

    struct BulletMatch {
        var indent: Int
        /// Text after "- " (terminator stripped). Empty for a bare "-".
        var text: String
        var width: Int = 2
        var marker: ClipboardMarker = .bullet
    }

    /// Clipboard bullets use the marker's actual width, including tab stops.
    private static func matchClipboardBullet(_ line: Substring, indent: Int) -> BulletMatch? {
        let text = line.last?.isNewline == true ? line.dropLast() : line
        let source = text.drop { $0 == " " || $0 == "\t" }
        let digits = source.prefix { $0 >= "0" && $0 <= "9" }.count
        let suffix = source.dropFirst(digits)
        guard isClipboardMarker(suffix, digits: digits) else { return nil }
        let body = suffix.dropFirst()
        if BlockKind.isHorizontalRule(source) {
            // A copied dash bullet can itself contain a divider.
            guard source.hasPrefix("- "), BlockKind.isHorizontalRule(body) else { return nil }
        }
        let padding = body.prefix { $0 == " " || $0 == "\t" }
        let gap = digits == 0 ? padding.prefix(1) : padding
        let markerEnd = indent + digits + 1
        let column = gap.reduce(markerEnd) { $1 == "\t" ? ($0 / 4 + 1) * 4 : $0 + 1 }
        return BulletMatch(indent: indent, text: String(body.dropFirst(gap.count)),
                           width: max(markerEnd + 1, column) - indent, marker: digits == 0 ? .bullet : .numbered)
    }

    private static func isClipboardMarker(_ suffix: Substring, digits: Int) -> Bool {
        guard digits <= 9, let marker = suffix.first,
              (digits == 0 ? "-+*" : ".)").contains(marker) else { return false }
        guard let next = suffix.dropFirst().first else { return true }
        return next == " " || next == "\t" || next.isNewline
    }

    private static func clipboardIndent(_ line: Substring) -> Int {
        line.prefix { $0 == " " || $0 == "\t" }
            .reduce(0) { $1 == "\t" ? ($0 / 4 + 1) * 4 : $0 + 1 }
    }

    static func escapeClipboardMarker(_ line: String) -> String {
        guard let position = clipboardEscapePosition(line) else { return line }
        var escaped = line
        escaped.insert("\\", at: position)
        return escaped
    }

    private static func unescapeClipboardMarker(_ line: String) -> String {
        guard let position = clipboardEscapePosition(line), line[position] == "\\" else { return line }
        var unescaped = line
        unescaped.remove(at: position)
        return unescaped
    }

    // Add and remove one escape layer, preserving backslashes already in the body.
    private static func clipboardEscapePosition(_ line: String) -> String.Index? {
        let indent = line.prefix { $0 == " " || $0 == "\t" }.count
        let digits = line.dropFirst(indent).prefix { $0 >= "0" && $0 <= "9" }.count
        let position = line.index(line.startIndex, offsetBy: indent + digits)
        let suffix = line[position...].drop { $0 == "\\" }
        return isClipboardMarker(suffix, digits: digits) ? position : nil
    }

    /// True for content the file parser would read as a child bullet or a property.
    /// Leading backslashes are skipped, so escaping adds and removes one layer.
    private static func readsAsMarkup(_ line: String, first: Bool) -> Bool {
        let body = line.drop { $0 == "\\" }
        return (!first && matchBullet(body) != nil) || matchProperty(String(body)) != nil
    }

    static func escapeContentLine(_ line: String, first: Bool) -> String {
        readsAsMarkup(line, first: first) ? "\\" + line : line
    }

    static func unescapeContentLine(_ line: String, first: Bool) -> String {
        line.hasPrefix("\\") && readsAsMarkup(line, first: first) ? String(line.dropFirst()) : line
    }

    /// Matches `^(\s*)- (.*)$` or a bare `^(\s*)-$` (empty block).
    static func matchBullet(_ line: Substring) -> BulletMatch? {
        var indent = 0
        var i = line.startIndex
        while i < line.endIndex, line[i] == " " || line[i] == "\t" {
            indent += 1
            i = line.index(after: i)
        }
        guard i < line.endIndex, line[i] == "-" else { return nil }
        let afterDash = line.index(after: i)
        if afterDash == line.endIndex || line[afterDash].isNewline {
            return BulletMatch(indent: indent, text: "")
        }
        guard line[afterDash] == " " else { return nil }
        let text = chomp(String(line[line.index(after: afterDash)...]))
        return BulletMatch(indent: indent, text: text)
    }

    /// Removes up to `contentColumn` leading whitespace characters.
    static func stripContinuationIndent(
        _ line: Substring, contentColumn: Int, expandTabs: Bool = false
    ) -> String {
        var removed = 0
        var i = line.startIndex
        while removed < contentColumn, i < line.endIndex,
              line[i] == " " || line[i] == "\t" {
            removed = expandTabs && line[i] == "\t" ? (removed / 4 + 1) * 4 : removed + 1
            i = line.index(after: i)
        }
        return String(repeating: " ", count: max(0, removed - contentColumn)) + line[i...]
    }

    /// `key:: value` (or `key::` with empty value) — key starts with a letter,
    /// then letters/digits/`-`/`_`/`.`.
    public static func matchProperty(_ line: String) -> BlockProperty? {
        let l = chomp(line)
        let sep: Range<String.Index>
        if let r = l.range(of: ":: ") {
            sep = r
        } else if l.hasSuffix("::"), let r = l.range(of: "::", options: .backwards) {
            sep = r
        } else {
            return nil
        }
        let key = String(l[l.startIndex..<sep.lowerBound])
        guard let first = key.first, first.isLetter,
              key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." })
        else { return nil }
        let value = String(l[sep.upperBound...])
        return BlockProperty(key: key, value: value)
    }

    // MARK: - Tree building

    private static func insert(_ block: Block, at parentPath: [Int], into roots: inout [Block]) {
        if parentPath.isEmpty {
            roots.append(block)
            return
        }
        var path = parentPath
        let first = path.removeFirst()
        guard roots.indices.contains(first) else {
            roots.append(block) // malformed indentation; degrade gracefully
            return
        }
        insert(block, at: path, into: &roots[first].children)
    }

    private static func childCount(at parentPath: [Int], in roots: [Block]) -> Int {
        if parentPath.isEmpty { return roots.count }
        return roots.block(at: parentPath)?.children.count ?? 0
    }
}

/// Opening delimiter and info string of a fenced code block.
struct CodeFence {
    let delimiter: Substring
    let info: Substring

    init?(_ line: String) {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        guard let marker = text.first, marker == "`" || marker == "~" else { return nil }
        delimiter = text.prefix { $0 == marker }
        guard delimiter.count >= 3 else { return nil }
        info = text[delimiter.endIndex...]
        guard marker != "`" || !info.contains("`") else { return nil }
    }

    func closes(_ line: String) -> Bool {
        let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasPrefix(delimiter) && text.allSatisfy { $0 == delimiter.first }
    }

    /// Includes both delimiter lines in the code region.
    static func consume(_ line: String, active: inout CodeFence?) -> Bool {
        if let opening = active {
            if opening.closes(line) { active = nil }
            return true
        }
        active = CodeFence(line)
        return active != nil
    }
}
