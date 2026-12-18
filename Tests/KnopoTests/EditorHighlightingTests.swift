import AppKit
import Testing
@testable import Knopo

@MainActor
@Suite struct EditorHighlightingTests {
    @Test func underscoreEmphasisInTheSourceEditor() throws {
        let editor = BlockEditorTextView.create()
        editor.setContent("_one_ snake_case_name `_code_` __two__ ___three___ _#work_")
        let storage = try #require(editor.textStorage)
        let tag = (storage.string as NSString).range(of: "#work")
        #expect(storage.attribute(.foregroundColor, at: tag.location, effectiveRange: nil) as? NSColor == .systemPurple)
        #expect(storage.attribute(.foregroundColor, at: NSMaxRange(tag), effectiveRange: nil) as? NSColor != .systemPurple)
        for (word, italic, bold) in [("one", true, false), ("case", false, false), ("code", false, false),
                                     ("two", false, true), ("three", true, true)] {
            let at = (storage.string as NSString).range(of: word).location
            #expect((storage.attribute(.obliqueness, at: at, effectiveRange: nil) != nil) == italic)
            let font = try #require(storage.attribute(.font, at: at, effectiveRange: nil) as? NSFont)
            #expect((font == BlockRenderer.bolder(BlockEditorTextView.editorFont)) == bold)
        }
    }

    @Test func blockMarkersAndNestedStyles() throws {
        let editor = BlockEditorTextView.create()
        editor.setContent("TODO 🌿 **_[[Page]]_**\n## Title\n> quote\nmy.key:: text")
        let storage = try #require(editor.textStorage)
        func attribute(_ key: NSAttributedString.Key, _ text: String) -> Any? {
            storage.attribute(key, at: (storage.string as NSString).range(of: text).location, effectiveRange: nil)
        }
        #expect(attribute(.foregroundColor, "TODO") as? NSColor == .controlAccentColor)
        #expect(attribute(.foregroundColor, "[[Page]]") as? NSColor == .linkColor)
        #expect(attribute(.obliqueness, "Page") != nil)
        #expect(attribute(.font, "Page") as? NSFont == BlockRenderer.bolder(BlockEditorTextView.editorFont))
        #expect(attribute(.foregroundColor, "##") as? NSColor == .tertiaryLabelColor)
        #expect(attribute(.foregroundColor, ">") as? NSColor == .secondaryLabelColor)
        #expect(attribute(.foregroundColor, "my.key") as? NSColor == .tertiaryLabelColor)
    }

    @Test func operatorsInsideCodeDoNotStyleInterveningText() throws {
        let editor = BlockEditorTextView.create()
        editor.setContent("`a == b` or `c == d`")
        let storage = try #require(editor.textStorage)
        for word in ["a", "or", "d"] {
            let at = (storage.string as NSString).range(of: word).location
            let font = try #require(storage.attribute(.font, at: at, effectiveRange: nil) as? NSFont)
            #expect(font.isFixedPitch == (word != "or"))
            #expect((storage.attribute(.backgroundColor, at: at, effectiveRange: nil) != nil) == (word != "or"))
        }
    }

    @Test func tablePipesFollowCellBoundaries() throws {
        let editor = BlockEditorTextView.create()
        editor.setContent("| Name |\n| --- |\n| 🌿 \\| `a|b` |")
        let storage = try #require(editor.textStorage)
        let source = storage.string as NSString
        for (text, dim) in [("---", true), ("\\|", false), ("a|b", false), ("` |", true)] {
            let at = source.range(of: text).location + (text.firstIndex(of: "|")?.utf16Offset(in: text) ?? 0)
            let color = storage.attribute(.foregroundColor, at: at, effectiveRange: nil) as? NSColor
            #expect((color == .tertiaryLabelColor) == dim)
        }
    }

    @Test func linkColorsPreserveBoundariesAndIncompleteText() throws {
        let cases: [(String, [String])] = [
            ("before [label](url) after", ["[label](url)"]),
            ("[a](x) [b](y)", ["[a](x)", "[b](y)"]),
            ("[[label](url)", ["[[label](url)"]),
            ("![image](x.png)", ["[image](x.png)"]),
            ("[]()", ["[]()"]),
            ("![a|80](x){:width 80}", ["[a|80](x)"]),
            ("{{embed [[Page]]}}", ["[[Page]]"]),
            ("[wiki](a_(b))", ["[wiki](a_(b))"]),
            ("[label] (url)", []),
            ("[unfinished", []),
            ("[unfinished]", []),
            ("[unfinished](url", []),
            ("[broken] [real](url)", ["[real](url)"]),
            ("[broken\n[real](url)", ["[real](url)"]),
            ("[broken](\n[real](url)", ["[real](url)"]),
            (#"\[escaped](url) [real](url)"#, ["[real](url)"]),
            (#"\[[inner](url)"#, ["[inner](url)"]),
            ("👩🏽‍💻 e\u{301} [label](url)", ["[label](url)"]),
            ("[outer](unfinished [inner](url)", ["[outer](unfinished [inner](url)"]),
            ("`[label](url)`", ["[label](url)"]),
            ("```\n[label](url)\n```", []),
            ("[[Page]] #[[tag]] [label](url)", ["[[Page]]", "[label](url)"]),
        ]
        let editor = BlockEditorTextView.create()
        for (source, links) in cases {
            editor.setContent(source)
            let storage = try #require(editor.textStorage)
            #expect(storage.string == source)
            let ranges = links.map { (source as NSString).range(of: $0) }
            #expect(ranges.allSatisfy { $0.location != NSNotFound })
            for index in 0..<storage.length {
                let color = storage.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor
                #expect((color == .linkColor) == ranges.contains { NSLocationInRange(index, $0) },
                        "Source: \(source), UTF-16 offset: \(index)")
            }
        }
    }
}
