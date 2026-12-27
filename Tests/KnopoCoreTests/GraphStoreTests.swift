import Testing
import Foundation
import GRDB
@testable import KnopoCore

@Suite struct GraphStoreTests {

    @Test func underscoreEmphasisRefreshesIndexedTags() throws {
        let store = try makeGraph(["Notes": "- _#work_\n", "Other": "- [[Notes]] ![](img_1.png)\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let db = try DatabaseQueue(path: store.dotDir.appendingPathComponent("cache.db").path)
        try db.write { try $0.execute(sql: "DELETE FROM tags") }
        try store.cache.setIndexVersion(9)
        let reopened = try GraphStore(root: store.root)
        expectEqual(reopened.cache.indexStats.full, 1)
        expectEqual(try reopened.cache.blocks(taggedWith: "work").map(\.content), ["_#work_"])
    }

    @Test func parserUpgradeRepairsTasksAndReferencesInExistingFiles() throws {
        let source = "- [ ] open\n- [X] closed\n- ``a ` [[Example]]``\n"
        let store = try makeGraph(["List": source, "Other": "- unaffected\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let db = try DatabaseQueue(path: store.dotDir.appendingPathComponent("cache.db").path)
        try db.write { db in
            try db.execute(sql: "UPDATE blocks SET todo = NULL")
            try db.execute(sql: """
                INSERT INTO page_refs (block_id, page_key, target_key, target_display)
                SELECT id, page_key, 'example', 'Example' FROM blocks WHERE content LIKE '%[[Example]]%'
                """)
        }
        expectEqual(try store.cache.backlinks(of: "example").count, 1)
        try store.cache.setIndexVersion(8)
        let reopened = try GraphStore(root: store.root)
        for (keyword, content) in [("TODO", "[ ] open"), ("DONE", "[X] closed")] {
            let query = try #require(QueryParser.parse(keyword))
            expectEqual(try reopened.cache.runQuery(query, limit: 10).hits.map(\.content), [content])
        }
        expectTrue(try reopened.cache.backlinks(of: "example").isEmpty)
        expectEqual(reopened.cache.indexStats.full, 1)
        expectEqual(try String(contentsOf: store.fileURL(forPageNamed: "List"), encoding: .utf8), source)
    }

    @Test func existingCacheFindsCancelledTasksWithoutReindexingPages() throws {
        let text = "- CANCELLED buy milk\n- CANCELLED\n- CANCELLEDLY plain\n- cancelled plain\n- DONE finished\n"
        let store = try makeGraph(["Tasks": text])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let db = try DatabaseQueue(path: store.dotDir.appendingPathComponent("cache.db").path)
        try db.write {
            try $0.execute(sql: "UPDATE blocks SET todo = NULL WHERE todo = 'CANCELLED'")
            try $0.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v9-cancelled-tasks'")
        }
        let reopened = try GraphStore(root: store.root)
        let cancelled = try #require(QueryParser.parse("CANCELLED"))
        let closed = try #require(QueryParser.parse("(task DONE CANCELLED)"))
        expectEqual(try reopened.cache.runQuery(cancelled, limit: 10).hits.map(\.content),
                    ["CANCELLED buy milk", "CANCELLED"])
        expectEqual(try reopened.cache.runQuery(closed, limit: 10).total, 3)
        expectEqual(reopened.cache.indexStats.full, 0)
        expectEqual(reopened.cache.indexStats.incremental, 0)
    }

    @Test func parserUpgradeSkipsNonUTF8Files() throws {
        let store = try makeGraph(["Other": "- unchanged\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let url = store.fileURL(forPageNamed: "Legacy")
        try Data([0xff, 0xfe, 0x41, 0x00]).write(to: url)
        try store.cache.indexPage(PageDocument(name: "Legacy", fileExists: true),
                                  stamp: GraphStore.stamp(of: url))
        try store.cache.setIndexVersion(7)
        let reopened = try GraphStore(root: store.root)
        expectEqual(reopened.cache.indexVersion, CacheDB.indexVersion)
        expectEqual(try reopened.cache.searchBlocks("unchanged").count, 1)
        expectEqual(try Data(contentsOf: url), Data([0xff, 0xfe, 0x41, 0x00]))
    }

    @Test func olderIndexesDiscoverDashlessHeadingsWithoutRewritingFiles() throws {
        let text = "status:: open\n# Heading [[Target]] #match\n  status:: closed\n- body\n"
        let store = try makeGraph(["Logseq": text, "Other": "- ordinary `inline` example\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let url = store.fileURL(forPageNamed: "Logseq")
        try store.cache.indexPage(PageDocument(name: "Logseq", blocks: [Block(content: "body")],
                                              fileExists: true), stamp: GraphStore.stamp(of: url))
        try store.cache.setIndexVersion(7)
        let reopened = try GraphStore(root: store.root)
        expectEqual(reopened.cache.indexVersion, CacheDB.indexVersion)
        expectEqual(try reopened.cache.searchBlocks("Heading").count, 1)
        expectEqual(try reopened.cache.backlinks(of: PageName.key("Target")).count, 1)
        expectEqual(try reopened.cache.blocks(taggedWith: "match").count, 1)
        expectEqual(reopened.cache.indexStats.full, 1)
        expectEqual(try String(contentsOf: url, encoding: .utf8), text)
    }

    @Test func oldIndexVersionsRebuildUnchangedCRLFFiles() throws {
        let store = try makeGraph([
            "Windows": "title\r\n- one #match\r\n  knopo.list-type:: ordered\r\n- two [[Target]]\r\n",
            "Unix": "- untouched unix\n",
        ])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let unixID = try #require(try store.cache.searchBlocks("untouched").first?.blockID)
        let url = store.fileURL(forPageNamed: "Windows")
        try store.cache.indexPage(PageDocument(name: "Windows", blocks: [], fileExists: true),
                                  stamp: GraphStore.stamp(of: url))
        try store.cache.setIndexVersion(6)
        let reopened = try GraphStore(root: store.root)
        expectEqual(reopened.cache.indexVersion, CacheDB.indexVersion)
        expectEqual(try reopened.cache.blocks(taggedWith: "match").count, 1)
        expectEqual(try reopened.cache.backlinks(of: "target").count, 1)
        expectEqual(try reopened.cache.numberingOutline(onPageNamed: "Windows").count, 2)
        expectEqual(reopened.cache.indexStats.full, 1)
        expectEqual(reopened.cache.indexStats.incremental, 0)
        expectEqual(try reopened.cache.searchBlocks("untouched").first?.blockID, unixID)
        let sameVersion = try GraphStore(root: store.root)
        expectEqual(sameVersion.cache.indexStats.full, 0)
        expectEqual(sameVersion.cache.indexStats.incremental, 0)
    }

    @Test(arguments: [false, true], [false, true])
    func rebuildFreesPersistedIDsUnderObsoleteKeys(orphan: Bool, upgrade: Bool) throws {
        let id = UUID()
        let store = try makeGraph(["Current": "- target #match\n  id:: \(id)\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        // Simulate an older page-key policy, or a damaged cache with no owning page.
        let db = try DatabaseQueue(path: store.dotDir.appendingPathComponent("cache.db").path)
        try db.write { db in
            for table in ["blocks", "blocks_fts", "page_refs", "block_refs", "tags", "props", "page_props"] {
                try db.execute(sql: "UPDATE \(table) SET page_key = 'obsolete' WHERE page_key = 'current'")
            }
            try db.execute(sql: "UPDATE pages SET name_key = 'obsolete' WHERE name_key = 'current'")
            if orphan { try db.execute(sql: "DELETE FROM pages") }
        }
        let rebuilt: GraphStore
        if upgrade {
            try store.cache.setIndexVersion(5)
            rebuilt = try GraphStore(root: store.root)
        } else {
            try store.indexMaintenance.rebuild()
            rebuilt = store
        }
        expectFalse(rebuilt.isLoaded("Current"))
        expectEqual(try rebuilt.cache.locateBlock(id)?.pageKey, "current")
        expectEqual(rebuilt.resolveBlock(id)?.block.content, "target #match")
        expectEqual(try rebuilt.cache.blocks(taggedWith: "match").map(\.blockID), [id])
        let leftovers = try db.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM blocks_fts WHERE page_key = 'obsolete'")
        }
        expectEqual(leftovers, 0)
    }

    /// A conflict copy's filename must carry the Gregorian year whatever the
    /// region's calendar is - a Buddhist calendar would write 2569 (phase 2c).
    @Test func conflictFilenameStampIsGregorianAndASCII() {
        var comps = DateComponents()
        comps.year = 2026; comps.month = 6; comps.day = 10
        comps.hour = 14; comps.minute = 30; comps.second = 5
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let date = cal.date(from: comps)!

        expectEqual(GraphStore.conflictStamp(for: date), "20260610-143005")
    }
    /// A save whose serialized text matches what is already on disk must not
    /// rewrite the file: every rewrite is a fresh version on file-versioning
    /// cloud storage, and a whole-page reindex besides.
    @Test func savingUnchangedContentDoesNotRewriteTheFile() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-noop-write-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)

        var doc = try store.createPage(named: "Notes")
        doc.blocks[0].content = "settled"
        store.updatePage(doc)
        try store.savePage(named: "Notes")
        let url = store.fileURL(forPageNamed: "Notes")
        let firstWrite = try #require(GraphStore.stamp(of: url))

        // A save with no net change (typed and undone, say): same text, so the
        // file must be left exactly as it was.
        store.updatePage(doc)
        try store.savePage(named: "Notes")
        expectEqual(GraphStore.stamp(of: url), firstWrite)

        // A real change still writes.
        // Different *length* too, so the comparison cannot pass on mtime alone.
        doc.blocks[0].content = "changed, and rather longer than before"
        store.updatePage(doc)
        try store.savePage(named: "Notes")
        expectTrue(GraphStore.stamp(of: url) != firstWrite)
        let text = try String(contentsOf: url, encoding: .utf8)
        expectTrue(text.contains("rather longer"))
    }

    @Test func staleSaveSnapshotDoesNotMarkNewerEditsClean() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-stale-save-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)

        var doc = try store.createPage(named: "Notes")
        doc.blocks[0].content = "first"
        store.updatePage(doc)
        let stale = try #require(store.pageSaveSnapshot(named: "Notes"))

        doc.blocks[0].content = "second"
        store.updatePage(doc)
        _ = try store.persistPageSnapshot(stale)

        expectFalse(store.finishPageSave(stale))
        let current = store.page(named: "Notes")
        expectEqual(current.blocks[0].content, "second")
        expectTrue(current.isDirty)

        let latest = try #require(store.pageSaveSnapshot(named: "Notes"))
        _ = try store.persistPageSnapshot(latest)
        expectTrue(store.finishPageSave(latest))
        expectFalse(store.page(named: "Notes").isDirty)
        let saved = try String(contentsOf: store.fileURL(forPageNamed: "Notes"), encoding: .utf8)
        expectTrue(saved.contains("second"))
    }


    private func makeGraph(_ files: [String: String], journals: [String: String] = [:]) throws -> GraphStore {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("knopo-test-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("pages"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("journals"), withIntermediateDirectories: true)
        for (name, text) in files {
            try Data(text.utf8).write(
                to: root.appendingPathComponent("pages/\(PageName.fileName(for: name))")
            )
        }
        for (name, text) in journals {
            try Data(text.utf8).write(
                to: root.appendingPathComponent("journals/\(PageName.fileName(for: name))")
            )
        }
        return try GraphStore(root: root)
    }

    @Test func fileThatIsNotUTF8IsNeverReplaced() throws {
        let store = try makeGraph(["Menu": "- soup\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let url = store.pagesDir.appendingPathComponent("Latin.md")
        let bytes = Data([0x2D, 0x20, 0x63, 0x61, 0x66, 0xE9, 0x0A]) // "- café" in Latin-1
        try bytes.write(to: url)

        let reopened = try GraphStore(root: store.root)
        // Listed, so the page can be found and opened. No stamp, so it is read again next time.
        expectEqual(try reopened.cache.page(key: "latin")?.blockCount, 0)
        expectNil(try reopened.cache.fileStamps()["latin"])
        var doc = reopened.page(named: "Latin")
        expectTrue(doc.isUnreadable)
        doc.blocks = [Block(content: "typed over it")]
        reopened.updatePage(doc)
        try reopened.savePage(named: "Latin")
        expectEqual(try Data(contentsOf: url), bytes)

        // Its name is taken.
        #expect(throws: GraphError.self) { try reopened.renamePage(from: "Menu", to: "Latin") }
        expectEqual(try Data(contentsOf: url), bytes)
        expectEqual(reopened.page(named: "Menu").blocks.map(\.content), ["soup"])
    }

    @Test func movedCopyOfABlockDoesNotShareItsIDAfterReopening() throws {
        let line = "  id:: 6f1c9e2a-3b4d-4c5e-8f90-1a2b3c4d5e6f\n"
        let store = try makeGraph(["List": "- original\n\(line)- copy\n\(line)"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        var doc = store.page(named: "List")
        doc.blocks.swapAt(0, 1)
        store.updatePage(doc)
        try store.savePage(named: "List")

        let ids = try GraphStore(root: store.root).page(named: "List").blocks.map(\.id)
        expectEqual(Set(ids).count, 2)
    }

    @Test func stricterDateNamesRepairLinksIndexedAsDates() throws {
        let store = try makeGraph(["Source": "- see [[Marble 3 2024]]\n", "Marble 3 2024": "- stone\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let db = try DatabaseQueue(path: store.dotDir.appendingPathComponent("cache.db").path)
        try db.write { try $0.execute(sql: "UPDATE page_refs SET target_key = '2024-03-03'") }
        try store.cache.setIndexVersion(10)
        let reopened = try GraphStore(root: store.root)
        expectEqual(try reopened.cache.backlinks(of: "marble 3 2024").count, 1)
        expectEqual(reopened.cache.indexStats.full, 1)
    }

    @Test func blankLinesInsideBlocksAreReindexedOnce() throws {
        let store = try makeGraph([
            "Hike": "- Walk\r\n\r\n  then rest\r\n", "Camp": "- Pitch\n\nthe tent\n",
            "Other": "- unaffected\n\n- still\n",
        ])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let db = try DatabaseQueue(path: store.dotDir.appendingPathComponent("cache.db").path)
        // What version 11 stored for these blocks.
        try db.write { db in
            try db.execute(sql: "UPDATE blocks SET content = 'Walk\nthen rest' WHERE content LIKE 'Walk%'")
            try db.execute(sql: "UPDATE blocks SET content = 'Pitch\nthe tent' WHERE content LIKE 'Pitch%'")
        }
        try store.cache.setIndexVersion(11)
        let reopened = try GraphStore(root: store.root)
        expectEqual(try reopened.cache.searchBlocks("Walk").map(\.content), ["Walk\n\nthen rest"])
        expectEqual(try reopened.cache.searchBlocks("Pitch").map(\.content), ["Pitch\n\nthe tent"])
        expectEqual(reopened.cache.indexStats.full, 2)
        expectEqual(reopened.cache.indexVersion, CacheDB.indexVersion)
    }

    // "ñ" as one code point, and as "n" plus a tilde. macOS writes file names the second way.
    private static let composedName = "Jalape\u{F1}o"
    private static let decomposedName = "Jalapen\u{303}o"

    @Test func accentedPageNameIsOnePageHoweverItIsSpelled() throws {
        let composed = Self.composedName
        let store = try makeGraph([
            composed: "- goes in [[Salsa]]\n",
            "Tacos": "- add [[\(composed)]]\n- more [[\(Self.decomposedName)]]\n",
        ])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let key = Array(PageName.key(composed).utf8)
        func check(_ store: GraphStore) throws {
            let listed = try store.cache.allPages().filter { $0.displayName == composed }
            expectEqual(listed.map { Array($0.nameKey.utf8) }, [key])
            expectEqual(listed.map { Array($0.displayName.utf8) }, [Array(composed.utf8)])
            expectEqual(try store.cache.backlinks(of: PageName.key(composed)).count, 2)
            expectEqual(try store.cache.backlinks(of: "salsa").count, 1)
            expectEqual(try store.cache.stubPageNames(), ["Salsa"])
        }
        try check(store)
        try store.indexMaintenance.rebuild()
        try check(store)
        try Data("- goes in [[Salsa]]\n- hot\n".utf8).write(to: store.fileURL(forPageNamed: composed))
        try check(GraphStore(root: store.root))
    }

    @Test func renameRewritesALinkSpelledDecomposed() throws {
        let store = try makeGraph([Self.composedName: "- hot\n", "Tacos": "- add [[\(Self.decomposedName)]]\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        try store.renamePage(from: Self.composedName, to: "Chili")
        expectEqual(store.page(named: "Tacos").blocks.map(\.content), ["add [[Chili]]"])
    }

    @Test func decomposedKeysOfAnOlderIndexAreRepaired() throws {
        let composed = Self.composedName
        let id = UUID()
        let store = try makeGraph([
            composed: "- goes in [[Salsa]]\n  id:: \(id.uuidString.lowercased())\n",
            "Tacos": "- add [[\(Self.decomposedName)]]\n",
            "Rice": "- plain\n",
        ])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let key = PageName.key(composed)
        let oldKey = key.decomposedStringWithCanonicalMapping
        try store.cache.recordVisit(pageKey: key)
        // What version 12 stored: the page under its file name, the link as typed.
        let db = try DatabaseQueue(path: store.dotDir.appendingPathComponent("cache.db").path)
        try db.write { db in
            for (table, column) in [("pages", "name_key"), ("blocks", "page_key"), ("page_refs", "page_key"),
                                    ("page_refs", "target_key"), ("recents", "page_key")] {
                try db.execute(sql: "UPDATE \(table) SET \(column) = ? WHERE \(column) = ?", arguments: [oldKey, key])
            }
        }
        // A save from the app then added the same page under the composed key.
        store.updatePage(store.page(named: composed))
        try store.savePage(named: composed)
        expectEqual(try store.cache.backlinks(of: "salsa").count, 2)
        try store.cache.setIndexVersion(12)

        let reopened = try GraphStore(root: store.root)
        let listed = try reopened.cache.allPages().filter { $0.displayName == composed }
        expectEqual(listed.map { Array($0.nameKey.utf8) }, [Array(key.utf8)])
        expectEqual(try reopened.cache.backlinks(of: "salsa").count, 1)
        expectEqual(try reopened.cache.backlinks(of: key).count, 1)
        expectEqual(try reopened.cache.locateBlock(id).map { Array($0.pageKey.utf8) }, Array(key.utf8))
        expectEqual(try reopened.cache.recentPageKeys().map { Array($0.utf8) }, [Array(key.utf8)])
        expectEqual(reopened.cache.indexStats.full, 2)
        expectEqual(reopened.cache.indexVersion, CacheDB.indexVersion)
    }

    @Test func blocksIndexedByAnOlderVersionGetTheirSearchRowsBack() throws {
        let store = try makeGraph(["Harbor": "- boats at anchor\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        // An older app version rebuilt the index in between. It records no search row.
        let db = try DatabaseQueue(path: store.dotDir.appendingPathComponent("cache.db").path)
        try db.write { try $0.execute(sql: "UPDATE blocks SET fts_rowid = NULL") }
        try store.cache.setIndexVersion(11)

        let reopened = try GraphStore(root: store.root)
        var doc = reopened.page(named: "Harbor")
        doc.blocks.append(Block(content: "nets drying"))
        reopened.updatePage(doc)
        try reopened.savePage(named: "Harbor")
        expectEqual(try reopened.cache.searchBlocks("boats").count, 1)
    }

    @Test func fileNamedByAnotherToolIsLoadedAndSavedInPlace() throws {
        let store = try makeGraph(["Menu": "- soup\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let url = store.pagesDir.appendingPathComponent("Salt%26Pepper.md")
        try Data("- seasoning\n".utf8).write(to: url)

        let reopened = try GraphStore(root: store.root)
        var doc = reopened.page(named: "Salt&Pepper")
        expectEqual(doc.blocks.map(\.content), ["seasoning"])
        doc.blocks[0].content = "seasoning, twice"
        reopened.updatePage(doc)
        try reopened.savePage(named: "Salt&Pepper")
        expectEqual(try String(contentsOf: url, encoding: .utf8), "- seasoning, twice\n")
        expectEqual(try FileManager.default.contentsOfDirectory(atPath: store.pagesDir.path).sorted(),
                    ["Menu.md", "Salt%26Pepper.md"])
    }

    @Test func damagedCacheIsRebuiltOnOpen() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("knopo-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("pages"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent(".knopo"), withIntermediateDirectories: true)
        try Data("- soup\n".utf8).write(to: root.appendingPathComponent("pages/Menu.md"))
        try Data(repeating: 0x5A, count: 4096).write(to: root.appendingPathComponent(".knopo/cache.db"))

        let store = try GraphStore(root: root)
        expectEqual(try store.cache.searchBlocks("soup", limit: 10).count, 1)
    }

    @Test func indexAndBacklinks() throws {
        let store = try makeGraph([
            "Project X": "- the project\n- TODO ship it #urgent\n",
            "Notes": "- thinking about [[Project X]] today\n  - nested detail\n- unrelated\n",
        ])
        let backlinks = try store.cache.backlinks(of: "project x")
        expectEqual(backlinks.count, 1)
        expectEqual(backlinks.first?.pageDisplayName, "Notes")
        expectEqual(backlinks.first?.content, "thinking about [[Project X]] today")
        // Breadcrumb is now looked up on demand (not carried on every hit); a
        // top-level source block has no ancestors.
        if let id = backlinks.first?.blockID {
            expectEqual(try store.cache.breadcrumb(ofBlock: id), [])
        }
    }

    @Test func backlinksKeepDocumentOrderAndBatchBreadcrumbs() throws {
        let store = try makeGraph([
            "Notes": "- Root\n  - Zed [[Target]]\n    - Alpha [[Target]]\n  - Beta [[Target]]\n",
        ])
        let hits = try store.cache.backlinks(of: "target")
        // Preorder, not alphabetical: a parent comes before its child.
        expectEqual(hits.map(\.content), ["Zed [[Target]]", "Alpha [[Target]]", "Beta [[Target]]"])
        let crumbs = try store.cache.breadcrumbs(ofBlocks: hits.map(\.blockID))
        expectEqual(crumbs[hits[0].blockID]?.map(\.content), ["Root"])
        expectEqual(crumbs[hits[1].blockID]?.map(\.content), ["Root", "Zed [[Target]]"])
        expectEqual(crumbs[hits[1].blockID]?.last?.id, hits[0].blockID)
        expectEqual(crumbs[hits[2].blockID]?.map(\.content), ["Root"])
        let root = try #require(crumbs[hits[0].blockID]?.first?.id)
        expectTrue(try store.cache.breadcrumbs(ofBlocks: [root]).isEmpty)
    }

    @Test func taggedBlocksKeepDocumentOrder() throws {
        let store = try makeGraph([
            "Notes": "- Zed #idea\n  - Alpha #idea\n- Beta #idea\n",
        ])
        expectEqual(try store.cache.blocks(taggedWith: "idea").map(\.content),
                    ["Zed #idea", "Alpha #idea", "Beta #idea"])
    }

    @Test func blockRefCountsAsPageBacklink() throws {
        // A ((ref)) to block B counts as a linked reference to B's page (§7.5).
        let id = "6f1c9e2a-3b4d-4c5e-8f90-1a2b3c4d5e6f"
        let store = try makeGraph([
            "Source": "- referenced block\n  id:: \(id)\n",
            "Quoter": "- see ((\(id)))\n",
        ])
        let backlinks = try store.cache.backlinks(of: "source")
        expectEqual(backlinks.count, 1)
        expectEqual(backlinks.first?.pageDisplayName, "Quoter")
    }

    @Test func duplicateBlockIDsDoNotBreakIndexing() throws {
        // Two files sharing the same persisted id:: (copy/paste, file dup, or a
        // Logseq import) must not abort the sync — the graph has to open, and
        // both blocks stay searchable. (`blocks.id` is a PRIMARY KEY; a naive
        // insert would throw and `GraphStore.init` would fail.)
        let id = "6f1c9e2a-3b4d-4c5e-8f90-1a2b3c4d5e6f"
        let store = try makeGraph([
            "First": "- alpha block\n  id:: \(id)\n",
            "Second": "- beta block\n  id:: \(id)\n",
        ])
        // Both blocks indexed and findable despite the id clash.
        expectEqual(try store.cache.searchBlocks("alpha block").count, 1)
        expectEqual(try store.cache.searchBlocks("beta block").count, 1)
        // The shared id still resolves (to the first-indexed copy).
        expectNotNil(store.resolveBlock(UUID(uuidString: id)!))
    }

    @Test func selfReferencesExcluded() throws {
        let store = try makeGraph(["Self": "- I link to [[Self]]\n"])
        expectEqual(try store.cache.backlinks(of: "self").count, 0)
    }

    @Test func tagsIndexedNotBacklinked() throws {
        let store = try makeGraph([
            "A": "- #urgent things and #[[Multi Word]] stuff\n",
            "urgent": "- a page that shares a tag's name\n",
        ])
        // Tag occurrences never appear in linked references (§8.2).
        expectEqual(try store.cache.backlinks(of: "urgent").count, 0)
        let tags = try store.cache.allTags()
        expectEqual(tags.map(\.tag).sorted(), ["multi word", "urgent"])
        let tagged = try store.cache.blocks(taggedWith: "Urgent")
        expectEqual(tagged.count, 1)
        expectEqual(tagged.first?.pageDisplayName, "A")
    }

    @Test func resolveBlockByVolatileIndexID() throws {
        // A query hit carries the *index* block id. Un-persisted blocks get a
        // fresh random id on every parse, so that id won't match a freshly
        // loaded page — `resolveBlock` must relocate by preorder position.
        let store = try makeGraph(["Tasks": "- TODO buy milk\n- DONE call mom\n"])
        let hits = try store.cache.runQuery(QueryParser.parse("TODO")!, limit: 10).hits
        expectEqual(hits.count, 1)
        let resolved = store.resolveBlock(hits[0].blockID)
        expectEqual(resolved?.pageName, "Tasks")
        expectEqual(resolved?.block.content, "TODO buy milk")
        // The resolved block's id is the live in-memory one (usable for edits),
        // not the volatile index id we looked up with.
        expectEqual(store.page(named: "Tasks").blocks.path(to: resolved!.block.id) != nil, true)
    }

    @Test func stubPages() throws {
        let store = try makeGraph(["A": "- mentions [[Ghost Page]]\n"])
        expectEqual(try store.cache.stubPageNames(), ["Ghost Page"])
        let stub = store.page(named: "Ghost Page")
        expectFalse(stub.fileExists)
        // Saving an empty stub creates no file (lazy creation).
        try store.savePage(named: "Ghost Page")
        expectFalse(FileManager.default.fileExists(
            atPath: store.fileURL(forPageNamed: "Ghost Page").path))
        // Adding content materializes the file.
        var doc = store.page(named: "Ghost Page")
        doc.blocks = [Block(content: "now real")]
        store.updatePage(doc)
        try store.savePage(named: "Ghost Page")
        expectTrue(FileManager.default.fileExists(
            atPath: store.fileURL(forPageNamed: "Ghost Page").path))
    }

    @Test func renamePageRewritesRefs() throws {
        let store = try makeGraph([
            "Old Name": "- content\n",
            "Refers": "- see [[old name]] and [[Old Name]]\n- tag form #[[Old Name]] stays\n",
        ])
        try store.renamePage(from: "Old Name", to: "New Name")
        let refers = store.page(named: "Refers")
        expectEqual(refers.blocks[0].content, "see [[New Name]] and [[New Name]]")
        // The #[[...]] tag is a tag, not a page ref — untouched (§8).
        expectEqual(refers.blocks[1].content, "tag form #[[Old Name]] stays")
        expectFalse(FileManager.default.fileExists(
            atPath: store.fileURL(forPageNamed: "Old Name").path))
        expectTrue(FileManager.default.fileExists(
            atPath: store.fileURL(forPageNamed: "New Name").path))
        expectEqual(try store.cache.backlinks(of: "new name").count, 1)
    }

    @Test func mergeIgnoresUnsavedWritingRowInBacklink() throws {
        let store = try makeGraph(["Red": "- red\n", "Blue": "- blue\n", "Notes": "- [[Red]]\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        var notes = store.page(named: "Notes")
        notes.blocks.append(Block())
        store.updatePage(notes)
        let merge = try store.mergePage(from: "Red", into: "Blue")
        let url = store.fileURL(forPageNamed: "Notes")
        expectEqual(try String(contentsOf: url, encoding: .utf8), "- [[Blue]]\n")
        notes = store.page(named: "Notes")
        notes.blocks.append(Block())
        store.updatePage(notes)
        try store.savePage(named: "Notes")
        try store.apply(merge, undo: true)
        expectEqual(try String(contentsOf: url, encoding: .utf8), "- [[Red]]\n")
    }

    @Test func mergeUndoAndRedoKeepFoldAndCopiedBlockID() throws {
        let store = try makeGraph(["Red": "- parent\n  - child\n", "Blue": "- blue\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let merge = try store.mergePage(from: "Red", into: "Blue")
        var blue = store.page(named: "Blue")
        let parent = blue.blocks[1].id
        blue.blocks[1].collapsed = true
        store.updatePage(blue)
        try store.persistBlockID(parent, inPageNamed: "Blue")
        try store.apply(merge, undo: true)
        expectTrue(store.page(named: "Red").blocks[0].collapsed)
        expectEqual(try GraphStore(root: store.root).resolveBlock(parent)?.pageName, "Red")
        try store.apply(merge, undo: false)
        expectTrue(store.page(named: "Blue").blocks[1].collapsed)
        expectEqual(try GraphStore(root: store.root).resolveBlock(parent)?.pageName, "Blue")
    }

    @Test func confirmedMergeAcceptsCaseVariantOfLoadedStub() throws {
        let store = try makeGraph(["Blue": "- [[Red]]\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        _ = store.page(named: "red")
        let merge = try store.mergePage(from: "Red", into: "Blue")
        expectEqual(store.page(named: "Blue").blocks.map(\.content), ["[[Blue]]"])
        try store.apply(merge, undo: true)
        expectFalse(store.page(named: "Red").fileExists)
        expectEqual(store.page(named: "Blue").blocks.map(\.content), ["[[Red]]"])
    }

    @Test func failedMergeRestoresPagesAndCanBeRetried() throws {
        let id = UUID()
        let store = try makeGraph(["Old": "- source\n  id:: \(id)\n", "New": "- [[Old]]\n",
                                   "Notes": "- see [[Old]]\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        try store.updateConfig { $0.toggleFavourite("Old") }
        let fm = FileManager.default
        try fm.removeItem(at: store.configURL)
        try fm.createDirectory(at: store.configURL, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try store.mergePage(from: "Old", into: "New") }
        expectEqual(store.page(named: "New").blocks.map(\.content), ["[[Old]]"])
        let notesURL = store.fileURL(forPageNamed: "Notes")
        expectEqual(try String(contentsOf: notesURL, encoding: .utf8), "- see [[Old]]\n")
        expectEqual(try store.cache.locateBlock(id)?.pageKey, "old")
        expectEqual(store.config.favourites, ["Old"])
        try fm.removeItem(at: store.configURL)
        let merge = try store.mergePage(from: "Old", into: "New")
        expectEqual(try String(contentsOf: notesURL, encoding: .utf8), "- see [[New]]\n")
        expectEqual(try store.cache.locateBlock(id)?.pageKey, "new")
        expectEqual(store.config.favourites, ["New"])

        let url = store.fileURL(forPageNamed: "New")
        try Data("- external edit\n".utf8).write(to: url)
        #expect(throws: GraphError.self) { try store.apply(merge, undo: true) }
        expectEqual(try String(contentsOf: url, encoding: .utf8), "- external edit\n")
    }

    @Test func renameLoadedPageKeepsBlocks() throws {
        // Reproduces the live-editing case: the page is loaded in memory, so its
        // blocks keep the same ids the index holds. Re-indexing under the new
        // key must not collide on the globally-unique block id (it used to throw
        // "UNIQUE constraint failed: blocks.id" and drop the page to a stub).
        let store = try makeGraph([:])
        _ = try store.createPage(named: "Test Page")
        var doc = store.page(named: "Test Page")
        doc.blocks[0].content = "New block"
        store.updatePage(doc)
        try store.savePage(named: "Test Page") // loaded ids == indexed ids

        try store.renamePage(from: "Test Page", to: "Renamed Page")

        let renamed = store.page(named: "Renamed Page")
        expectEqual(renamed.blocks.map(\.content), ["New block"])
        expectTrue(renamed.fileExists)
        expectTrue(FileManager.default.fileExists(
            atPath: store.fileURL(forPageNamed: "Renamed Page").path))
        expectFalse(FileManager.default.fileExists(
            atPath: store.fileURL(forPageNamed: "Test Page").path))
        // The block is indexed under the new page and reachable.
        let hit = try store.cache.searchBlocks("New block").first
        expectEqual(hit?.pageDisplayName, "Renamed Page")
    }

    @Test func renameFollowsFavourites() throws {
        let store = try makeGraph(["Fav": "- x\n"])
        try store.updateConfig { $0.toggleFavourite("Fav") }
        try store.renamePage(from: "Fav", to: "Fav2")
        expectEqual(store.config.favourites, ["Fav2"])
    }

    @Test func underscoreBoundariesInTagsAndUnlinkedMentions() throws {
        let store = try makeGraph(["Notes": "- _#work_ and #work_\n- _Project X_\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        try store.renameTag(from: "work", to: "done")
        expectEqual(store.page(named: "Notes").blocks.first?.content, "_#done_ and #work_")
        expectEqual(try store.cache.unlinkedReferences(toPageNamed: "Project X").map(\.content), ["_Project X_"])
    }

    @Test func renameTag() throws {
        let store = try makeGraph([
            "A": "- has #wip marker\n- bracket #[[wip]] too\n- but #wip-extra differs\n",
        ])
        try store.renameTag(from: "wip", to: "in-progress")
        let a = store.page(named: "A")
        expectEqual(a.blocks[0].content, "has #in-progress marker")
        expectEqual(a.blocks[1].content, "bracket #in-progress too")
        expectEqual(a.blocks[2].content, "but #wip-extra differs")
    }

    @Test func renameLeavesCodeURLsAndPlainTextAlone() throws {
        let untouched = [
            "https://example.com/plants#soil and peat#soil",
            "`#soil` and `[[Garden]]`",
            "note\n```\n#soil [[Garden]]\n```",
            "```\n#soil [[Garden]]\n```",
        ]
        let store = try makeGraph([
            "Garden": "- beds\n",
            "Log": "- #soil and [[Garden]] in **bold [[Garden]] #soil**\n"
                + "- {{query (and [[Garden]] #soil)}} {{embed [[Garden]]}}\n"
                + untouched.map { "- " + $0.replacingOccurrences(of: "\n", with: "\n  ") + "\n" }.joined(),
        ])
        defer { try? FileManager.default.removeItem(at: store.root) }
        expectEqual(Array(store.page(named: "Log").blocks.map(\.content).dropFirst(2)), untouched)
        try store.renameTag(from: "soil", to: "earth")
        try store.renamePage(from: "Garden", to: "Orchard")
        expectEqual(store.page(named: "Log").blocks.map(\.content), [
            "#earth and [[Orchard]] in **bold [[Orchard]] #earth**",
            "{{query (and [[Orchard]] #earth)}} {{embed [[Orchard]]}}",
        ] + untouched)
    }

    @Test func saveKeepsFileMetadata() throws {
        let store = try makeGraph(["Recipe": "- flour\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let fm = FileManager.default
        let url = store.fileURL(forPageNamed: "Recipe")
        let created = Date(timeIntervalSince1970: 1_500_000_000)
        try fm.setAttributes([.creationDate: created], ofItemAtPath: url.path)
        expectEqual(setxattr(url.path, "com.example.label", "red", 3, 0, 0), 0)

        var doc = store.page(named: "Recipe")
        doc.blocks[0].content += " and eggs"
        store.updatePage(doc)
        try store.savePage(named: "Recipe")
        expectEqual(try String(contentsOf: url, encoding: .utf8), "- flour and eggs\n")
        expectEqual(getxattr(url.path, "com.example.label", nil, 0, 0, 0), 3)
        expectEqual(try fm.attributesOfItem(atPath: url.path)[.creationDate] as? Date, created)
    }

    /// The favourites file is written last, so blocking it fails a rename after every page is written.
    private func blockingConfig<T>(of store: GraphStore, _ body: () throws -> T) throws -> T {
        let fm = FileManager.default
        try fm.removeItem(at: store.configURL)
        try fm.createDirectory(at: store.configURL, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: store.configURL) }
        return try body()
    }

    @Test func failedPageRenameRestoresEverythingAndCanBeRetried() throws {
        let id = UUID()
        let files = ["River": "- flows past [[River]]\n  id:: \(id.uuidString.lowercased())\n", "Map": "- shows [[River]]\n",
                     "Trip": "- along [[river]]\n"]
        let store = try makeGraph(files)
        defer { try? FileManager.default.removeItem(at: store.root) }
        try store.updateConfig { $0.toggleFavourite("River") }
        try store.cache.recordVisit(pageKey: "river")
        func text(_ name: String) -> String? {
            try? String(contentsOf: store.fileURL(forPageNamed: name), encoding: .utf8)
        }
        try blockingConfig(of: store) {
            #expect(throws: (any Error).self) { try store.renamePage(from: "River", to: "Stream") }
        }
        for (name, source) in files { expectEqual(text(name), source) }
        expectFalse(FileManager.default.fileExists(atPath: store.fileURL(forPageNamed: "Stream").path))
        expectEqual(store.page(named: "Map").blocks.map(\.content), ["shows [[River]]"])
        expectEqual(store.page(named: "River").blocks.map(\.content), ["flows past [[River]]"])
        expectEqual(try store.cache.locateBlock(id)?.pageKey, "river")
        expectEqual(try store.cache.backlinks(of: "river").count, 2)
        expectEqual(try store.cache.backlinks(of: "stream").count, 0)
        expectEqual(store.config.favourites, ["River"])
        expectEqual(try store.cache.recentPageKeys(), ["river"])

        try store.renamePage(from: "River", to: "Stream")
        expectEqual(try store.cache.recentPageKeys(), ["stream"])
        expectEqual(text("Stream"), "- flows past [[Stream]]\n  id:: \(id.uuidString.lowercased())\n")
        expectEqual(text("Map"), "- shows [[Stream]]\n")
        expectEqual(try store.cache.locateBlock(id)?.pageKey, "stream")
        expectEqual(store.config.favourites, ["Stream"])
    }

    @Test func renameReachesPagesThatOnlyQueryTheName() throws {
        let store = try makeGraph(["Garden": "- beds #soil\n", "Board": "- {{query (and [[Garden]] #soil)}}\n",
                                   "Other": "- {{query #seeds}}\n", "Grove": "- trees\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        expectEqual(try store.renameTag(from: "soil", to: "earth"), ["garden", "board"])
        try store.renamePage(from: "Garden", to: "Orchard")
        expectEqual(store.page(named: "Board").blocks.map(\.content), ["{{query (and [[Orchard]] #earth)}}"])
        try store.mergePage(from: "Orchard", into: "Grove")
        expectEqual(store.page(named: "Board").blocks.map(\.content), ["{{query (and [[Grove]] #earth)}}"])
    }

    @Test func renameOntoAnUnsavedPageIsRefused() throws {
        let store = try makeGraph(["River": "- water\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        var draft = store.page(named: "Stream")
        draft.blocks = [Block(content: "typed, not saved yet")]
        store.updatePage(draft)
        #expect(throws: GraphError.self) { try store.renamePage(from: "River", to: "Stream") }
        expectEqual(store.page(named: "Stream").blocks.map(\.content), ["typed, not saved yet"])
        expectEqual(store.page(named: "River").blocks.map(\.content), ["water"])
    }

    @Test func failedTagRenameRestoresPages() throws {
        let files = ["Sketch": "- first #draft\n", "Poem": "tags:: draft\n- second #draft\n"]
        let store = try makeGraph(files)
        defer { try? FileManager.default.removeItem(at: store.root) }
        try store.updateConfig { $0.toggleFavouriteTag("draft") }
        try blockingConfig(of: store) {
            #expect(throws: (any Error).self) { try store.renameTag(from: "draft", to: "final") }
        }
        for (name, source) in files {
            expectEqual(try String(contentsOf: store.fileURL(forPageNamed: name), encoding: .utf8), source)
        }
        expectEqual(store.page(named: "Sketch").blocks.map(\.content), ["first #draft"])
        expectEqual(try store.cache.pagesUsingTag("draft").count, 2)
        expectEqual(try store.cache.pagesUsingTag("final").count, 0)
        expectTrue(store.config.isFavouriteTag("draft"))

        try store.renameTag(from: "draft", to: "final")
        expectEqual(try store.cache.pagesUsingTag("final").count, 2)
        expectTrue(store.config.isFavouriteTag("final"))
    }

    @Test func deletePageRemovesIndexAndFavourite() throws {
        let store = try makeGraph(["Doomed": "- bye\n", "Other": "- [[Doomed]]\n"])
        try store.updateConfig { $0.toggleFavourite("Doomed") }
        try store.deletePage(named: "Doomed")
        expectNil(try store.cache.page(key: "doomed"))
        expectEqual(store.config.favourites, [])
        // Now a stub again (still referenced from Other).
        expectEqual(try store.cache.stubPageNames(), ["Doomed"])
    }

    @Test func searchBlocks() throws {
        let store = try makeGraph([
            "Alpha": "- the quick brown fox\n",
            "Beta": "- quicksilver thoughts\n",
        ])
        let hits = try store.cache.searchBlocks("quick")
        expectEqual(hits.count, 2) // prefix match covers both
        let exact = try store.cache.searchBlocks("quick brown")
        expectEqual(exact.count, 1)
        expectEqual(exact.first?.pageDisplayName, "Alpha")
    }

    @Test func propertyLookupUsesTheMatchingBlock() throws {
        let store = try makeGraph(["Atlas": "- Lakes\n  table-width:: min\n- Rivers\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let blocks = store.page(named: "Atlas").blocks
        expectEqual(try store.cache.property("table-width", ofBlock: blocks[0].id), "min")
        expectNil(try store.cache.property("table-width", ofBlock: blocks[1].id))
    }

    @Test func unlinkedReferences() throws {
        let store = try makeGraph([
            "Project X": "- self\n",
            "Mentions": "- talked about project x in standup\n- already linked [[Project X]]\n",
        ])
        let unlinked = try store.cache.unlinkedReferences(toPageNamed: "Project X")
        expectEqual(unlinked.count, 1)
        expectEqual(unlinked.first?.content, "talked about project x in standup")
    }

    @Test func unlinkedReferencesKeepDocumentOrderAfterEditingParent() throws {
        let store = try makeGraph(["Birds": "- Nest\n\t- Owl chick\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        var page = store.page(named: "Birds")
        page.blocks[0].content = "Owl nest"
        store.updatePage(page)
        try store.savePage(named: "Birds")
        let hits = try store.cache.unlinkedReferences(toPageNamed: "Owl")
        expectEqual(hits.map(\.content), ["Owl nest", "Owl chick"])
    }

    @Test func recents() throws {
        let store = try makeGraph(["A": "- a\n", "B": "- b\n"])
        try store.cache.recordVisit(pageKey: "a")
        try store.cache.recordVisit(pageKey: "b")
        try store.cache.recordVisit(pageKey: "a")
        expectEqual(try store.cache.recentPageKeys(), ["a", "b"])
        try store.cache.clearRecents()
        expectEqual(try store.cache.recentPageKeys(), [])
    }

    @Test func externalChangeReloadsAndConflicts() throws {
        let store = try makeGraph(["Shared": "- original\n"])
        // Dirty in-memory edit.
        var doc = store.page(named: "Shared")
        doc.blocks[0].content = "my unsaved edit"
        store.updatePage(doc)
        // External writer changes the file (different mtime/size).
        let url = store.fileURL(forPageNamed: "Shared")
        try Data("- external edit wins\n".utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: url.path)
        let affected = try store.handleExternalChanges()
        expectEqual(affected, ["shared"])
        expectEqual(store.page(named: "Shared").blocks[0].content, "external edit wins")
        // Losing version saved to conflicts.
        let conflicts = (try? FileManager.default.contentsOfDirectory(
            at: store.conflictsDir, includingPropertiesForKeys: nil)) ?? []
        expectEqual(conflicts.count, 1)
        let saved = try String(contentsOf: conflicts[0], encoding: .utf8)
        expectTrue(saved.contains("my unsaved edit"))
    }

    @Test func conflictCopiesKeepTheNameAndDoNotReplaceEachOther() throws {
        let store = try makeGraph(["plan.md.old": "- start\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let url = store.fileURL(forPageNamed: "plan.md.old")
        for (round, edit) in ["first draft", "second draft"].enumerated() {
            var doc = store.page(named: "plan.md.old")
            doc.blocks[0].content = edit
            store.updatePage(doc)
            try Data("- from outside \(round)\n".utf8).write(to: url, options: .atomic)
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(Double(5 + round))], ofItemAtPath: url.path)
            try store.handleExternalChanges()
        }
        let copies = try FileManager.default.contentsOfDirectory(at: store.conflictsDir, includingPropertiesForKeys: nil)
        expectEqual(copies.count, 2)
        expectTrue(copies.allSatisfy { $0.lastPathComponent.hasPrefix("plan.md.old-") })
        expectEqual(Set(try copies.map { try String(contentsOf: $0, encoding: .utf8) }),
                    ["- first draft\n", "- second draft\n"])
    }

    @Test func incomingRefCount() throws {
        let id = "6f1c9e2a-3b4d-4c5e-8f90-1a2b3c4d5e6f"
        let store = try makeGraph([
            "Source": "- target\n  id:: \(id)\n",
            "R1": "- ((\(id)))\n",
            "R2": "- also ((\(id))) and again ((\(id)))\n",
        ])
        expectEqual(try store.cache.incomingRefCount(forBlockIDs: [UUID(uuidString: id)!]), 3)
    }

    @Test func journalIndexing() throws {
        let store = try makeGraph([:], journals: [
            "2026-06-10": "- yesterday's note linking [[2026-06-11]]\n",
            "2026-06-11": "- today\n",
        ])
        let journals = try store.cache.journalPages()
        expectEqual(journals.map(\.nameKey), ["2026-06-11", "2026-06-10"])
        expectEqual(try store.cache.backlinks(of: "2026-06-11").count, 1)
        expectEqual(
            store.page(named: "2026-06-10").displayTitle(using: JournalDateFormat(rawValue: "MMM d{ordinal}, yyyy"), locale: Locale(identifier: "en_US")),
            "Jun 10th, 2026")
    }

    @Test func isoReferenceResolvesToUnderscoreJournal() throws {
        // A Logseq-style underscore journal, referenced by ISO from a page.
        let store = try makeGraph(
            ["Note": "- see [[2026-06-10]] for context\n"],
            journals: ["2026_06_10": "- the imported day\n"]
        )
        // The date key is canonical, so the ISO reference and the underscore
        // file are one identity: the journal has a backlink from Note.
        // Both spellings normalize to the same canonical key (callers always
        // pass PageName.key), so backlinks resolve regardless of how the day
        // was spelled in the reference or the filename.
        expectEqual(try store.cache.backlinks(of: PageName.key("2026-06-10")).count, 1)
        expectEqual(try store.cache.backlinks(of: PageName.key("2026_06_10")).count, 1)
        // Navigating the ISO reference loads the real underscore file, not a stub.
        let day = store.page(named: "2026-06-10")
        expectTrue(day.fileExists)
        expectEqual(day.blocks.first?.content, "the imported day")
        expectEqual(day.displayTitle(using: JournalDateFormat(rawValue: "MMM d{ordinal}, yyyy"), locale: Locale(identifier: "en_US")), "Jun 10th, 2026")
        // No stub created for the ISO spelling.
        expectEqual(try store.cache.stubPageNames(), [])
    }

    @Test func nativeJournalWinsOverLogseqDuplicate() throws {
        // The same day exists as both a native `2026-06-10.md` and a Logseq
        // `2026_06_10.md`. The native file wins: the day is one page keyed on the
        // ISO date, navigating it loads the native content, and the Logseq file is
        // ignored (not indexed as a second page) but left untouched on disk.
        let store = try makeGraph([:], journals: [
            "2026-06-10": "- native day\n",
            "2026_06_10": "- logseq day\n",
        ])
        let journals = try store.cache.journalPages()
        expectEqual(journals.count, 1)
        expectEqual(journals.first?.nameKey, "2026-06-10")
        expectEqual(store.page(named: "2026-06-10").blocks.first?.content, "native day")
        expectTrue(FileManager.default.fileExists(
            atPath: store.journalsDir.appendingPathComponent("2026_06_10.md").path))
    }

    @Test func dateKeysCanonicalize() {
        expectEqual(PageName.key("2026_06_10"), "2026-06-10")
        expectEqual(PageName.key("2026-06-10"), "2026-06-10")
        // The friendly display / Logseq reference form folds to the same day.
        expectEqual(PageName.key("Jun 10th, 2026"), "2026-06-10")
        expectEqual(PageName.key("June 10th, 2026"), "2026-06-10") // full month name
        expectEqual(PageName.key("Mar 1st, 2026"), "2026-03-01")   // ordinal suffix
        expectEqual(PageName.key("Dec 23rd, 2025"), "2025-12-23")
        expectEqual(PageName.key("Project X"), "project x")        // non-dates unchanged
        expectNil(JournalDate(pageName: "Mar 32nd, 2026"))         // invalid day rejected
        expectNil(JournalDate(pageName: "Foo 10th, 2026"))         // not a month
    }

    @Test func friendlyReferenceResolvesToJournal() throws {
        // A note references a journal day in Logseq's friendly form; the day has
        // a real (underscore-named) file. The reference resolves to that day
        // rather than becoming a separate stub, and the backlink lights up.
        let store = try makeGraph(
            ["Note": "- met her on [[Jun 10th, 2026]]\n"],
            journals: ["2026_06_10": "- the imported day\n"]
        )
        expectEqual(try store.cache.backlinks(of: PageName.key("Jun 10th, 2026")).count, 1)
        expectEqual(try store.cache.stubPageNames(), [])
        let day = store.page(named: "Jun 10th, 2026")
        expectTrue(day.fileExists)
        expectEqual(day.blocks.first?.content, "the imported day")
    }

    @Test func persistBlockIDWritesIdProperty() throws {
        let store = try makeGraph(["P": "- target block\n"])
        let doc = store.page(named: "P")
        let blockID = doc.blocks[0].id
        try store.persistBlockID(blockID, inPageNamed: "P")
        let text = try String(contentsOf: store.fileURL(forPageNamed: "P"), encoding: .utf8)
        expectEqual(text, "- target block\n  id:: \(blockID.uuidString.lowercased())\n")
    }

    @Test func persistBlockIDFromSearchHitPersistsAndResolves() throws {
        // The autocomplete flow: `((` search returns an id from the *index*,
        // where an un-persisted block gets a fresh random id on each parse — so
        // the id won't match a freshly-loaded page. persistBlockID must still
        // write `id::` (matching the inserted `((id))`) and resolveBlock find it.
        let store = try makeGraph(["P": "- a\n- the memorable target\n  - child\n"])
        let hits = try store.cache.searchBlocks("memorable target")
        expectNotNil(hits.first)
        guard let hit = hits.first else { return }
        try store.persistBlockID(hit.blockID, inPageNamed: hit.pageDisplayName)

        let text = try String(contentsOf: store.fileURL(forPageNamed: "P"), encoding: .utf8)
        expectTrue(text.contains("id:: \(hit.blockID.uuidString.lowercased())"))
        let resolved = store.resolveBlock(hit.blockID)
        expectEqual(resolved?.block.content, "the memorable target")
    }

    @Test func incrementalSyncSkipsUnchangedFiles() throws {
        let store = try makeGraph(["A": "- a\n"])
        defer { try? FileManager.default.removeItem(at: store.root) }
        let initial = store.cache.indexStats
        expectEqual(initial.full + initial.incremental, 1)

        try store.synchronizeIndex()
        expectEqual(store.cache.indexStats, initial)

        // A changed file must still be indexed by an ordinary sync.
        try Data("- changed content\n".utf8).write(to: store.fileURL(forPageNamed: "A"))
        try store.synchronizeIndex()
        let changed = store.cache.indexStats
        expectEqual(changed.full + changed.incremental, initial.full + initial.incremental + 1)
        expectEqual(try store.cache.searchBlocks("changed").first?.content, "changed content")

        try store.synchronizeIndex()
        expectEqual(store.cache.indexStats, changed)

        // Force ignores the unchanged stamp and rebuilds the page.
        try store.synchronizeIndex(force: true)
        let forced = store.cache.indexStats
        expectEqual(forced.full + forced.incremental, changed.full + changed.incremental + 1)
        expectEqual(try store.cache.allPages().count, 1)
        expectEqual(try store.cache.allPages().first?.displayName, "A")
    }

    @Test func indexMaintenanceRebuildsPagesAndPreservesRecents() throws {
        let store = try makeGraph(["A": "- alpha\n", "B": "- beta\n"])
        try store.cache.recordVisit(pageKey: "a")
        try store.indexMaintenance.rebuild()
        let rebuiltSize = try #require(store.indexMaintenance.sizeOnDisk())
        try store.indexMaintenance.rebuild()

        expectEqual(Set(try store.cache.allPages().map(\.displayName)), Set(["A", "B"]))
        expectEqual(try store.cache.searchBlocks("alpha").first?.pageDisplayName, "A")
        expectEqual(try store.cache.recentPageKeys(), ["a"])
        expectTrue(rebuiltSize > 0)
        expectEqual(store.indexMaintenance.sizeOnDisk(), Optional(rebuiltSize))
    }
}
