import Foundation
import Testing
@testable import Knopo
import KnopoCore

@Suite struct NavigatorTests {

    @MainActor
    @Test func pageWindowStartsAtZoomWithFreshHistoryAndPanes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = GraphManager()
        let app = try manager.acquire(root)
        defer { app.shutdown() }
        let store = app.store
        let page = try store.createPage(named: "Notes")
        let source = Navigator(app: app)
        source.openInRightSidebar(.page(name: "Reference"))
        let saved = store.config.rightPanes
        let target = NavTarget.page(name: page.name, zoom: try #require(page.blocks.first?.id))
        let request = WindowRequest(root: root, target: target)
        let handle = GraphHandle(manager: manager, request: request)
        #expect(handle.app === app)
        let window = Navigator(app: try #require(handle.app), initialTarget: handle.initialTarget)
        #expect(window.current == target)
        #expect(!window.canGoBack)
        #expect(window.rightPanes.isEmpty)
        #expect(store.config.rightPanes == saved)
        #expect(Navigator(app: app).rightPanes == source.rightPanes)

        window.navigate(to: .allPages)
        window.goBack()
        #expect(window.current == target)
        window.openInRightSidebar(.page(name: "Another reference"))
        #expect(window.rightPanes.map(\.target) == [.page(name: "Another reference")])
        #expect(store.config.rightPanes == window.rightPanes.map(\.encoded))
        #expect(source.rightPanes.map(\.target) == [.page(name: "Reference")])
        #expect(source.current == .journalHome)
    }

    /// `⌘J` is "take me to today" — every press, not a toggle. It lands on the feed
    /// and asks for the caret in today from wherever you were, and each press is a
    /// fresh request: the token has to bump, or an outline whose SwiftUI view is
    /// otherwise unchanged is never asked to present again and the press does
    /// nothing at all.
    @MainActor
    @Test func journalShortcutAlwaysAsksForTodaysWritingBlock() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-nav-journal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppState(store: try GraphStore(root: root))
        defer { app.shutdown() }
        let nav = Navigator(app: app)
        let today = JournalDate.today().pageName

        // Somewhere else → the feed, caret asked for in today.
        nav.navigate(to: .allPages)
        nav.goToJournal()
        #expect(nav.current == .journalHome)
        #expect(nav.focusWritingIn == today)
        let firstToken = nav.focusWritingToken

        // Already on the feed → stay, and ask again with a new token (the caret may
        // be in another day, as it is when this is pressed from the feed at all).
        nav.focusWritingIn = nil             // as the outline does on consuming it
        nav.goToJournal()
        #expect(nav.current == .journalHome)
        #expect(nav.focusWritingIn == today)
        #expect(nav.focusWritingToken > firstToken)

        // Pressing it repeatedly never navigates away, and every press is a request.
        let beforeRepeats = nav.focusWritingToken
        nav.goToJournal()
        nav.goToJournal()
        #expect(nav.current == .journalHome)
        #expect(nav.focusWritingIn == today)
        #expect(nav.focusWritingToken == beforeRepeats + 2)

        // From today's own page it still takes you to the journal.
        nav.navigate(to: .page(name: today))
        nav.goToJournal()
        #expect(nav.current == .journalHome)
        #expect(nav.focusWritingIn == today)
    }
    @MainActor
    @Test func allPagesCollapseStatePersistsPerGraph() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-all-pages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try GraphStore(root: root)
        try store.updateConfig {
            $0.allPagesCollapsedSections = ["journal"]
        }
        let app = AppState(store: store)
        defer { app.shutdown() }

        #expect(app.allPagesCollapsedSections == ["journal"])
        app.toggleAllPagesSection("pages")
        app.toggleAllPagesSection("journal")

        #expect(app.allPagesCollapsedSections == ["pages"])
        #expect(store.config.allPagesCollapsedSections == ["pages"])
        #expect(
            GraphConfig.load(from: store.configURL).allPagesCollapsedSections
                == ["pages"]
        )
    }

    /// A scroll-to/flash request belongs to the click that made it. It used to stay
    /// pending, and every outline created afterwards for that page starts having
    /// handled no token — so simply navigating there again (a page-title click in
    /// the same results, the sidebar, ⌘K) jumped to the block clicked before.
    @MainActor
    @Test func aResultClickRequestIsSpentByTheOutlineThatAppliesIt() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-nav-highlight-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try GraphStore(root: root)
        var page = try store.createPage(named: "Target")
        page.blocks[0].content = "the clicked hit"
        store.updatePage(page)
        try store.savePage(named: page.name)

        let app = AppState(store: store)
        defer { app.shutdown() }
        let nav = Navigator(app: app)

        nav.navigateToBlock(pageName: "Target", blockID: page.blocks[0].id,
                            content: "the clicked hit", inSidebar: false)
        #expect(nav.highlightTarget?.blockID == page.blocks[0].id)
        #expect(nav.highlightTarget?.inSidebar == false)

        // The outline that applied it clears it; navigating back to the page must
        // not find a request waiting.
        nav.consumeHighlight()
        nav.navigate(to: .allPages)
        nav.navigate(to: .page(name: "Target"))
        #expect(nav.highlightTarget == nil)
    }

    /// The clicked id comes from the index, which parsed the page separately, so
    /// only `id::`-pinned blocks match by id; the rest rely on the recorded preorder
    /// position. A position read against an index that has moved on points at an
    /// unrelated block — the flash (and the scroll with it) landed somewhere random.
    @MainActor
    @Test func theHighlightMatcherOnlyAcceptsABlockThatStillCarriesTheContent() {
        typealias Candidate = OutlineEditorController.BlockAnchor
        let rows = [
            Candidate(id: UUID(), path: [0], content: "first"),
            Candidate(id: UUID(), path: [1], content: "second"),
            Candidate(id: UUID(), path: [2], content: "third"),
            Candidate(id: UUID(), path: [3], content: "second"),
            Candidate(id: UUID(), path: [4], content: "fifth"),
        ]
        let paths: (Int) -> [Int]? = { $0 < rows.count ? [$0] : nil }
        func target(_ id: UUID, _ content: String, position: Int?) -> BlockHighlight {
            BlockHighlight(pageKey: "target", blockID: id, content: content,
                           position: position, inSidebar: false)
        }

        // An id that still exists wins outright, whatever the position says.
        #expect(OutlineEditorController.highlightRow(
            target(rows[2].id, "third", position: 0), in: rows, pathAtPosition: paths) == 2)

        // A drifted id with a position whose block still reads the same: trusted.
        #expect(OutlineEditorController.highlightRow(
            target(UUID(), "third", position: 2), in: rows, pathAtPosition: paths) == 2)

        // A stale position — the block there says something else now — is refused,
        // and the content search picks the occurrence nearest to it.
        #expect(OutlineEditorController.highlightRow(
            target(UUID(), "second", position: 4), in: rows, pathAtPosition: paths) == 3)
        #expect(OutlineEditorController.highlightRow(
            target(UUID(), "second", position: 0), in: rows, pathAtPosition: paths) == 1)

        // Nothing on the page carries that content any more: flash nothing rather
        // than a block the user never clicked.
        #expect(OutlineEditorController.highlightRow(
            target(UUID(), "gone", position: 1), in: rows, pathAtPosition: paths) == nil)

        // An empty clicked block is only ever found by id or position — searching
        // for no content would match the first blank row on the page.
        let blanks = [Candidate(id: UUID(), path: [0], content: "first"),
                      Candidate(id: UUID(), path: [1], content: "")]
        #expect(OutlineEditorController.highlightRow(
            target(UUID(), "", position: nil), in: blanks, pathAtPosition: paths) == nil)
        #expect(OutlineEditorController.highlightRow(
            target(UUID(), "", position: 1), in: blanks, pathAtPosition: paths) == 1)
    }

    /// After scrolling, the target row must be visible and its position must have settled.
    @MainActor
    @Test func aRevealKeepsAimingUntilTheRowIsInSightAndStill() {
        let visible = NSRect(x: 0, y: 100, width: 700, height: 900)
        let toolbar: CGFloat = 52

        // The first scroll is still pending.
        #expect(!OutlineEditorController.revealHasSettled(
            rowRect: NSRect(x: 0, y: 300, width: 700, height: 27),
            visibleRect: visible, topOverlap: toolbar, scrolledTo: nil))

        // The row is fully visible at the previous scroll target.
        #expect(OutlineEditorController.revealHasSettled(
            rowRect: NSRect(x: 0, y: 300, width: 700, height: 27),
            visibleRect: visible, topOverlap: toolbar, scrolledTo: 300))

        // Layout moved the row after the scroll.
        #expect(!OutlineEditorController.revealHasSettled(
            rowRect: NSRect(x: 0, y: 1500, width: 700, height: 27),
            visibleRect: visible, topOverlap: toolbar, scrolledTo: 300))

        // The toolbar covers the row even though it lies inside AppKit's visible rect.
        #expect(!OutlineEditorController.revealHasSettled(
            rowRect: NSRect(x: 0, y: 120, width: 700, height: 27),
            visibleRect: visible, topOverlap: toolbar, scrolledTo: 120))

        // A row taller than the viewport is shown once it covers it.
        #expect(OutlineEditorController.revealHasSettled(
            rowRect: NSRect(x: 0, y: 90, width: 700, height: 2_000),
            visibleRect: visible, topOverlap: toolbar, scrolledTo: 90))

        // The seen area is the visible rect less the toolbar band.
        #expect(OutlineEditorController.shownRect(visibleRect: visible, topOverlap: toolbar)
            == NSRect(x: 0, y: 152, width: 700, height: 848))
    }

    /// `⌘X` on selected blocks is one action, so the undo menu offers to bring them
    /// back rather than naming a delete the user never asked for.
    @MainActor
    @Test func aCutIsLabelledAsACutInUndo() {
        #expect(OutlineEditorController.removalLabel(count: 1, isCut: true) == "Cut Block")
        #expect(OutlineEditorController.removalLabel(count: 3, isCut: true) == "Cut Blocks")
        #expect(OutlineEditorController.removalLabel(count: 1, isCut: false) == "Delete Block")
        #expect(OutlineEditorController.removalLabel(count: 3, isCut: false) == "Delete Blocks")
    }

    /// A query/backlink result row links as `knopo://page/<name>?block=<id>`, and
    /// a namespaced name percent-encodes its `/`. Decoding that name back with
    /// `lastPathComponent` kept only the trailing part, so clicking the row opened
    /// a stub ("Knopo") instead of the real page ("Projects/Knopo").
    @MainActor
    @Test func openingAResultRowKeepsTheNamespaceInThePageName() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-nav-namespace-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try GraphStore(root: root)
        var page = try store.createPage(named: "Projects/Knopo")
        page.blocks[0].content = "a namespaced hit"
        store.updatePage(page)
        try store.savePage(named: page.name)

        let app = AppState(store: store)
        defer { app.shutdown() }
        let nav = Navigator(app: app)
        let blockID = page.blocks[0].id

        // Take the URL back out of an `.link` attribute, as a click does: after
        // that NSURL round-trip `url.lastPathComponent` answers "Knopo", so a
        // URL built inline would not reproduce the bug.
        func asClicked(_ url: URL) -> URL {
            let s = NSAttributedString(string: "row", attributes: [.link: url])
            return s.attribute(.link, at: 0, effectiveRange: nil) as! URL
        }

        nav.openURL(asClicked(KnopoURL.block(blockID, onPage: "Projects/Knopo")))

        #expect(nav.current == .page(name: "Projects/Knopo"))
        #expect(nav.highlightTarget?.pageKey == PageName.key("Projects/Knopo"))

        // The page header above the rows (a plain page link) must agree.
        nav.openURL(asClicked(KnopoURL.page("Projects/Knopo")))
        #expect(nav.current == .page(name: "Projects/Knopo"))

        // And in the right sidebar, which takes the same path.
        nav.openURL(asClicked(KnopoURL.block(blockID, onPage: "Projects/Knopo")), inSidebar: true)
        #expect(nav.rightPanes.map(\.target) == [.page(name: "Projects/Knopo")])

        // The hover-preview lookup reads the same link attribute.
        #expect(KnopoURL.pageName(from: asClicked(KnopoURL.page("Projects/Knopo")))
            == "Projects/Knopo")
    }

    /// Shift/Cmd+Clicking the same reference twice used to stack a second
    /// identical card (two editors over one document). Re-opening now promotes
    /// the pane that's already there.
    @MainActor
    @Test func reopeningATargetPromotesItsPaneInsteadOfDuplicating() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-panes-dedup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try GraphStore(root: root)
        let page = try store.createPage(named: "Alpha")
        let app = AppState(store: store)
        defer { app.shutdown() }
        let nav = Navigator(app: app)

        nav.openInRightSidebar(.page(name: "Alpha"))
        nav.openInRightSidebar(.page(name: "Beta"))
        #expect(nav.rightPanes.map(\.target) == [.page(name: "Beta"), .page(name: "Alpha")])

        // Same page again — differently cased, as a `[[alpha]]` ref would be.
        nav.rightPanes[1].collapsed = true
        nav.openInRightSidebar(.page(name: "alpha"))
        #expect(nav.rightPanes.count == 2)
        #expect(nav.rightPanes[0].target == .page(name: "Alpha"))  // stored casing kept
        #expect(!nav.rightPanes[0].collapsed)                      // and revealed
        #expect(nav.rightPanes[1].target == .page(name: "Beta"))

        // A zoom is a different view of the page, so it gets its own pane.
        nav.openInRightSidebar(.page(name: "Alpha", zoom: page.blocks[0].id))
        #expect(nav.rightPanes.count == 3)

        // Tags dedup case-insensitively too (§8).
        nav.openInRightSidebar(.tag("todo"))
        nav.openInRightSidebar(.tag("TODO"))
        #expect(nav.rightPanes.count == 4)
        #expect(nav.rightPanes[0].target == .tag("todo"))
    }

    /// The journal home opens in a pane as today's page, titled by its date.
    @MainActor
    @Test func journalHomeOpensTodayInAPane() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-panes-journal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let app = AppState(store: try GraphStore(root: root))
        defer { app.shutdown() }
        let nav = Navigator(app: app)
        let today = JournalDate.today().pageName

        nav.openInRightSidebar(.journalHome)
        #expect(nav.rightPanes.map(\.target) == [.page(name: today)])
        // Today's page by name reuses that pane.
        nav.openInRightSidebar(.page(name: today))
        #expect(nav.rightPanes.count == 1)
    }

    /// A Journal pane saved by an earlier build reopens as today's page, and
    /// that date is saved so later launches keep the same day. Other saved
    /// panes stay as they were.
    @MainActor
    @Test func restoringALegacyJournalPaneSavesItsDate() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-panes-legacy-journal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try GraphStore(root: root)
        // A zoom on a block that can't be found doesn't restore, but stays saved.
        let missingZoom = RightPane(target: .page(name: "", zoom: UUID())).encoded
        try store.updateConfig {
            $0.rightPanes = [RightPane(target: .journalHome).encoded,
                             missingZoom,
                             RightPane(target: .page(name: "Alpha"), collapsed: true).encoded]
        }
        let app = AppState(store: store)
        defer { app.shutdown() }
        let nav = Navigator(app: app)

        let today = RightPane(target: .page(name: JournalDate.today().pageName))
        let alpha = RightPane(target: .page(name: "Alpha"), collapsed: true)
        #expect(nav.rightPanes == [today, alpha])
        #expect(store.config.rightPanes == [today.encoded, missingZoom, alpha.encoded])
    }

    /// Duplicates persisted by earlier builds collapse to one pane on restore.
    @MainActor
    @Test func restoringPanesDropsDuplicates() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-panes-restore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try GraphStore(root: root)
        try store.updateConfig {
            $0.rightPanes = [
                RightPane(target: .page(name: "Alpha"), collapsed: true).encoded,
                RightPane(target: .page(name: "alpha")).encoded,
                RightPane(target: .tag("todo")).encoded,
                RightPane(target: .page(name: "Beta")).encoded,
                RightPane(target: .tag("Todo")).encoded,
            ]
        }
        let app = AppState(store: store)
        defer { app.shutdown() }
        let nav = Navigator(app: app)

        // First occurrence wins, order and collapse state preserved.
        #expect(nav.rightPanes.map(\.target)
            == [.page(name: "Alpha"), .tag("todo"), .page(name: "Beta")])
        #expect(nav.rightPanes[0].collapsed)
    }

    /// `GraphStore.renamePage` rejects a target name only when a file sits behind
    /// it, so renaming onto a *stub* (referenced but never written) succeeds — and
    /// a pane already open on that stub then names the same page as the renamed
    /// one. The two must fold into a single pane.
    @MainActor
    @Test func renamingOntoAnOpenStubDoesNotDuplicateItsPane() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-rename-stub-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try GraphStore(root: root)
        var foo = try store.createPage(named: "Foo")
        foo.blocks[0].content = "points at [[Bar]]"   // Bar becomes a stub
        store.updatePage(foo)
        try store.savePage(named: foo.name)

        let app = AppState(store: store)
        defer { app.shutdown() }
        let nav = Navigator(app: app)
        nav.rightPanes = [
            RightPane(target: .page(name: "Foo")),
            RightPane(target: .page(name: "Bar"), collapsed: true),
            RightPane(target: .page(name: "Other")),
        ]

        try nav.renamePage(from: "Foo", to: "Bar")

        #expect(nav.rightPanes.map(\.target) == [.page(name: "Bar"), .page(name: "Other")])
        #expect(!nav.rightPanes[0].collapsed)   // the renamed pane came first, expanded
    }

    /// The same rename onto a page that *does* have a file is refused outright,
    /// so no pane is touched.
    @MainActor
    @Test func renamingOntoARealPageIsRefused() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-rename-clash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try GraphStore(root: root)
        for (name, text) in [("Foo", "FOO"), ("Bar", "BAR")] {
            var p = try store.createPage(named: name)
            p.blocks[0].content = text
            store.updatePage(p)
            try store.savePage(named: p.name)
        }
        let app = AppState(store: store)
        defer { app.shutdown() }
        let nav = Navigator(app: app)
        nav.rightPanes = [RightPane(target: .page(name: "Foo")), RightPane(target: .page(name: "Bar"))]

        #expect(throws: (any Error).self) { try nav.renamePage(from: "Foo", to: "Bar") }
        #expect(nav.rightPanes.map(\.target) == [.page(name: "Foo"), .page(name: "Bar")])
        #expect(store.page(named: "Bar").blocks.map(\.content) == ["BAR"])   // not clobbered
    }

    @MainActor
    @Test func confirmedMergeKeepsBothOutlinesAndMovesReferences() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)
        let app = AppState(store: store)
        defer { app.shutdown() }
        let target = "Archive/Blue"
        let moved = Block(content: "Source", children: [Block(content: "Nested")], idPersisted: true,
                          properties: [BlockProperty(key: "alias", value: "Scarlet")])
        for doc in [PageDocument(name: "Red", blocks: [moved]),
                    PageDocument(name: target, blocks: [Block(content: "Destination")]),
                    PageDocument(name: "Notes", blocks: [Block(content: "[[red]] #[[Red]]")])] {
            app.commit(doc)
        }
        let nav = Navigator(app: app, initialTarget: .page(name: "Red"))
        let proposed = "archive/blue"
        let cancelled = try nav.renamePage(from: "Red", to: proposed) { _, _ in false }
        #expect(!cancelled)
        #expect(store.page(named: "Red").fileExists)
        try nav.renamePage(from: "Red", to: proposed) { source, destination in
            source == "Red" && destination == target
        }
        #expect(nav.current == .page(name: target))
        let reopened = try GraphStore(root: root)
        #expect(reopened.page(named: target).blocks.map(\.content) == ["Destination", "Source"])
        #expect(reopened.page(named: "Scarlet").blocks.last?.children.first?.content == "Nested")
        #expect(reopened.resolveBlock(moved.id)?.pageName == target)
        #expect(reopened.page(named: "Notes").blocks.first?.content == "[[Archive/Blue]] #[[Red]]")
        #expect(!reopened.page(named: "Red").fileExists)
        app.undo()
        #expect(store.resolveBlock(moved.id)?.pageName == "Red")
        #expect(store.page(named: target).blocks.count == 1)
        #expect(store.page(named: "Notes").blocks.first?.content == "[[red]] #[[Red]]")
        app.redo()
        #expect(store.resolveBlock(moved.id)?.pageName == target)
        #expect(!store.page(named: "Red").fileExists)
    }

    @MainActor
    @Test func staleMergeKeepsUnrelatedUndoAvailable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)
        let app = AppState(store: store)
        defer { app.shutdown() }
        for name in ["Red", "Blue", "Green"] {
            app.commit(PageDocument(name: name, blocks: [Block(content: name)]))
        }
        app.flushPendingSaves()
        var green = app.document(for: "Green")
        green.blocks[0].content = "edited"
        app.commit(green, undoLabel: "Edit")
        let merge = try store.mergePage(from: "Red", into: "Blue")
        app.pushUndo(.init(label: "Merge", before: merge.before + [merge.source], after: merge.after, merge: merge))
        let url = store.fileURL(forPageNamed: "Blue")
        try Data("- external edit\n".utf8).write(to: url)
        #expect(throws: GraphError.self) { try app.restoreMerge(merge, undo: true) }
        app.undo()
        #expect(app.document(for: "Green").blocks[0].content == "Green")
        #expect(try String(contentsOf: url, encoding: .utf8) == "- external edit\n")
    }

    @MainActor
    @Test func renamePageUpdatesRightSidebarTargets() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-navigator-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try GraphStore(root: root)
        var page = try store.createPage(named: "Old Name")
        page.blocks[0].content = "Kept content"
        store.updatePage(page)
        try store.savePage(named: page.name)

        let app = AppState(store: store)
        defer { app.shutdown() }
        let nav = Navigator(app: app)
        let zoom = page.blocks[0].id
        nav.rightPanes = [
            RightPane(target: .page(name: "Old Name", zoom: zoom), collapsed: true),
            RightPane(target: .page(name: "old name")),
            RightPane(target: .page(name: "Other Page")),
        ]

        try nav.renamePage(from: "Old Name", to: "New Name")

        #expect(nav.rightPanes.count == 3)
        #expect(nav.rightPanes[0].target == .page(name: "New Name", zoom: zoom))
        #expect(nav.rightPanes[0].collapsed)
        #expect(nav.rightPanes[1].target == .page(name: "New Name"))
        #expect(nav.rightPanes[2].target == .page(name: "Other Page"))
        #expect(app.document(for: "New Name").blocks.map(\.content) == ["Kept content"])
    }
}
