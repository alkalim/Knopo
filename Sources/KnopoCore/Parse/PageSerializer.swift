import Foundation

/// Serializes a block tree back to the on-disk format (SPEC §4.2).
///
/// Unedited blocks (with intact `raw` at an unchanged depth) are emitted
/// verbatim, byte for byte. Edited or new blocks are emitted canonically:
/// the indentation of their siblings (2 spaces per level in a new file),
/// content lines, then property lines (`key:: value`, then `id::`, then
/// `collapsed:: true`).
public enum PageSerializer {

    public static func serialize(_ page: ParsedPage) -> String {
        serialize(preamble: page.preamble, blocks: page.blocks)
    }

    public static func serialize(preamble: String, blocks: [Block]) -> String {
        var out = preamble
        emit(blocks, depth: 0, parentIndent: nil, unit: indentUnit(of: blocks) ?? "  ", into: &out)
        return out
    }

    /// One indent level as the file already writes it, such as a tab in a Logseq file.
    private static func indentUnit(of blocks: [Block]) -> String? {
        for block in blocks {
            if let raw = block.raw, raw.depth > 0, raw.indent > 0, raw.indent % raw.depth == 0 {
                return String(raw.text.prefix(raw.indent / raw.depth))
            }
            if let unit = indentUnit(of: block.children) { return unit }
        }
        return nil
    }

    private static func emit(
        _ blocks: [Block], depth: Int, parentIndent: String?, unit: String, into out: inout String
    ) {
        // The parser nests by comparing indent widths. A block must sit deeper
        // than its parent and no deeper than the sibling before it.
        let parentWidth = parentIndent?.count ?? -1
        var previous: String?
        for (index, block) in blocks.enumerated() {
            // If a previous raw slice lacked a trailing newline (file ended
            // without one) but more content follows, repair the separator.
            if !out.isEmpty, out.last?.isNewline != true { out += "\n" }
            let indent: String
            if let raw = block.raw, raw.depth == depth,
               raw.indent > parentWidth, raw.indent <= previous?.count ?? .max {
                out += raw.text
                indent = String(raw.text.prefix(raw.indent))
            } else {
                // Match the siblings on disk, so they keep their place.
                indent = previous
                    ?? blocks[(index + 1)...].lazy.compactMap { sibling -> String? in
                        guard let raw = sibling.raw, raw.depth == depth, raw.indent > parentWidth
                        else { return nil }
                        return String(raw.text.prefix(raw.indent))
                    }.first
                    ?? parentIndent.map { $0 + unit } ?? ""
                emitCanonical(block, indent: indent, into: &out)
            }
            emit(block.children, depth: depth + 1, parentIndent: indent, unit: unit, into: &out)
            previous = indent
        }
    }

    private static func emitCanonical(_ block: Block, indent: String, into out: inout String) {
        let contIndent = indent + "  "
        let lines = block.content.isEmpty ? [] : block.content.components(separatedBy: "\n")
        var propLines = block.properties.map { "\($0.key):: \($0.value)" }
        if block.idPersisted {
            propLines.append("id:: \(block.id.uuidString.lowercased())")
        }
        if block.collapsed {
            propLines.append("collapsed:: true")
        }

        if let first = lines.first {
            var fence = CodeFence(first)
            out += indent + "- " + PageParser.escapeContentLine(first, first: true) + "\n"
            for line in lines.dropFirst() {
                if line.isEmpty {
                    out += "\n"
                } else if CodeFence.consume(line, active: &fence) {
                    out += contIndent + line + "\n"
                } else {
                    out += contIndent + PageParser.escapeContentLine(line, first: false) + "\n"
                }
            }
            // An open fence would take the properties and children as code on reload.
            if let fence { out += contIndent + fence.delimiter + "\n" }
        } else if let firstProp = propLines.first {
            // Properties-only block (e.g. the page-properties front block):
            // the first property rides the bullet line, Logseq-style.
            out += indent + "- " + firstProp + "\n"
            propLines.removeFirst()
        } else {
            out += indent + "-\n"
        }
        for line in propLines {
            out += contIndent + line + "\n"
        }
    }
}
