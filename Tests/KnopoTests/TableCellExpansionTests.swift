import AppKit
import Testing
@testable import Knopo
import KnopoCore

/// Keep cell layout bounded by its inline content, even for large query results.
@MainActor
@Suite struct TableCellExpansionTests {

    /// Stands in for a real query's rendered results: many lines of text.
    private func bigRegion(lines: Int) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for index in 0..<lines {
            out.append(NSAttributedString(
                string: "result row \(index) — some page name and a bit of content\n",
                attributes: [.font: BlockRenderer.baseFont()]))
        }
        return out
    }

    /// A query in a cell renders as the muted chip, not its results — the same
    /// thing a reference row or preview shows.
    @Test func queryInACellRendersAsAChipNotItsResults() {
        var expansions = 0
        let context = BlockRenderer.Context(journalDateFormat: .default, resolveQuery: { _ in
            expansions += 1
            return self.bigRegion(lines: 200)
        })
        let rendered = BlockRenderer.render(
            content: "| a | b |\n| --- | --- |\n| {{query #work TODO}} | x |",
            context: context)
        #expect(expansions == 0)
        #expect(rendered.string.contains("⧉ query"))
        #expect(!rendered.string.contains("result row"))
        // Still a laid-out table: two lines, and the row ends with the `x` cell.
        #expect(rendered.string.components(separatedBy: "\n").count == 2)
        #expect(rendered.string.hasSuffix("x"))
    }

    @Test func embedInACellRendersAsAChip() {
        var expansions = 0
        let context = BlockRenderer.Context(journalDateFormat: .default, resolveEmbed: { _ in
            expansions += 1
            return self.bigRegion(lines: 50)
        })
        let rendered = BlockRenderer.render(
            content: "| a |\n| --- |\n| {{embed [[Marina]]}} |", context: context)
        #expect(expansions == 0)
        #expect(rendered.string.contains("⧉"))
        #expect(!rendered.string.contains("result row"))
    }

    @Test func longCellKeepsEveryWord() {
        let long = String(repeating: "some long cell content ", count: 400)
        let rendered = BlockRenderer.render(content: "| a |\n| --- |\n| \(long) |",
                                            context: .init(contentWidth: 240))
        let words = rendered.string.split(whereSeparator: \.isWhitespace)
        #expect(words.count == 1 + 400 * 4)
        #expect(words.last == "content")
    }
}
