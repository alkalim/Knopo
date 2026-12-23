import Foundation
import Testing
@testable import KnopoCore

/// An edited block is written canonically next to untouched neighbours.
/// Saving and reloading must give back the same outline.
@Suite struct EditedRoundTripTests {

    private func outline(_ blocks: [Block], depth: Int = 0) -> [String] {
        blocks.flatMap {
            [String(repeating: ">", count: depth) + $0.content] + outline($0.children, depth: depth + 1)
        }
    }

    private func paths(_ blocks: [Block], prefix: [Int] = []) -> [[Int]] {
        blocks.indices.flatMap { [prefix + [$0]] + paths(blocks[$0].children, prefix: prefix + [$0]) }
    }

    private func reload(_ blocks: [Block]) -> [Block] {
        PageParser.parse(PageSerializer.serialize(preamble: "", blocks: blocks)).blocks
    }

    @Test func editingAnyBlockKeepsTheOutline() {
        let sources = [
            "- rivers\n\t- Danube\n\t\t- Vienna\n\t\t- Budapest\n\t- Loire\n- lakes\n\t- Garda\n",
            "- rivers\n    - Danube\n        - Vienna\n    - Loire\n    - Ebro\n",
            "- rivers\n      - Danube\n   - Loire\n- lakes\n",
            "  - rivers\n  - lakes\n    - Garda\n",
        ]
        for source in sources {
            let original = PageParser.parse(source).blocks
            for path in paths(original) {
                var edited = original
                edited.update(at: path) { $0.content += " (edited)" }
                expectEqual(outline(reload(edited)), outline(edited), "edit at \(path) in \(source.debugDescription)")
            }
        }
    }

    @Test func editedBlockKeepsTheIndentationOfTheFile() {
        var tabs = PageParser.parse("- rivers\n\t- Danube\n\t\t- Vienna\n").blocks
        tabs.update(at: [0, 0]) { $0.content = "Donau" }
        expectEqual(PageSerializer.serialize(preamble: "", blocks: tabs), "- rivers\n\t- Donau\n\t\t- Vienna\n")

        var wide = PageParser.parse("- rivers\n    - Danube\n    - Loire\n").blocks
        wide.update(at: [0, 0]) { $0.content = "Donau" }
        expectEqual(PageSerializer.serialize(preamble: "", blocks: wide), "- rivers\n    - Donau\n    - Loire\n")
    }

    @Test func newFirstChildDoesNotAdoptItsSiblings() {
        var blocks = PageParser.parse("- rivers\n\t- Danube\n\t- Loire\n").blocks
        blocks.insert(Block(content: "Ebro"), at: [0, 0])
        expectEqual(outline(reload(blocks)), ["rivers", ">Ebro", ">Danube", ">Loire"])
    }

    @Test func unclosedFenceKeepsIDAndChildren() {
        let id = UUID()
        let blocks = [Block(id: id, content: "```\nlet speed = 3", children: [Block(content: "note")],
                            idPersisted: true)]
        let loaded = reload(blocks)
        expectEqual(loaded.first?.id, id)
        expectEqual(loaded.first?.content, "```\nlet speed = 3\n```")
        expectEqual(loaded.first?.children.map(\.content), ["note"])
    }

    @Test func softLinesThatLookLikeMarkupStayContent() {
        for content in ["Packing\n- tent\n  - pegs\n-", "Packing\n\\- tent", "Packing\ncollapsed:: true",
                        "Packing\nid:: 6f1c9e2a-3b4d-4c5e-8f90-1a2b3c4d5e6f", "id:: not a property here"] {
            let original = Block(content: content, children: [Block(content: "child")])
            let loaded = reload([original])
            expectEqual(loaded.first?.content, content)
            expectEqual(loaded.first?.id == original.id, false, "the id is not persisted")
            expectEqual(loaded.first?.collapsed, false)
            expectEqual(loaded.first?.properties, [])
            expectEqual(loaded.first?.children.map(\.content), ["child"])
        }
    }

    @Test func repeatedIDKeepsOnlyTheFirstBlock() {
        let source = """
        - original
          id:: 6f1c9e2a-3b4d-4c5e-8f90-1a2b3c4d5e6f
        - copy
          id:: 6f1c9e2a-3b4d-4c5e-8f90-1a2b3c4d5e6f

        """
        let page = PageParser.parse(source)
        expectEqual(page.blocks[0].id.uuidString.lowercased(), "6f1c9e2a-3b4d-4c5e-8f90-1a2b3c4d5e6f")
        expectTrue(page.blocks[0].idPersisted)
        expectTrue(page.blocks[1].id != page.blocks[0].id)
        expectFalse(page.blocks[1].idPersisted)
        expectEqual(PageSerializer.serialize(page), source)
    }
}
