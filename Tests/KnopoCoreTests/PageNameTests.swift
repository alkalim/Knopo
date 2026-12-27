import Testing
@testable import KnopoCore

@Suite struct PageNameTests {
    @Test func pageNameRules() {
        expectTrue(PageName.isValid("Project X"))
        expectTrue(PageName.isValid("Projects/Outliner"))
        expectFalse(PageName.isValid("bad[name]"))
        expectFalse(PageName.isValid("bad#name"))
        expectFalse(PageName.isValid(" leading"))
        expectFalse(PageName.isValid(""))
        expectEqual(PageName.key("Project X"), PageName.key("project x"))
        expectEqual(PageName.fileName(for: "Projects/Outliner"), "Projects%2FOutliner.md")
        expectEqual(PageName.name(fromFileName: "Projects%2FOutliner.md"), "Projects/Outliner")
        expectEqual(PageName.name(fromFileName: "Plain.md"), "Plain")
        expectNil(PageName.name(fromFileName: "not-a-page.txt"))
    }

    @Test func keyAndFileNameDoNotDependOnHowAnAccentIsWritten() {
        let composed = "Jalape\u{F1}o", decomposed = "Jalapen\u{303}o"
        expectEqual(Array(PageName.key(decomposed).utf8), Array("jalape\u{F1}o".utf8))
        expectEqual(Array(PageName.key(composed).utf8), Array("jalape\u{F1}o".utf8))
        expectEqual(PageName.name(fromFileName: decomposed + ".md").map { Array($0.utf8) }, Array(composed.utf8))
    }
}
