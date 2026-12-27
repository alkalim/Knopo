import Foundation
import Testing
@testable import Knopo
import KnopoCore

@Suite struct AppStateTests {
    @MainActor
    @Test func failedConfigWriteIsReported() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-failed-config-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)
        let app = AppState(store: store)
        defer { app.shutdown() }
        var reports = 0
        app.onConfigSaveFailure = { _ in reports += 1 }
        let fm = FileManager.default
        func blockConfig() throws {
            try? fm.removeItem(at: store.configURL)
            try fm.createDirectory(at: store.configURL, withIntermediateDirectories: false)
        }

        try blockConfig()
        // Layout is saved often: one report for the whole run of failures.
        app.persistRightPaneFraction(0.3)
        app.persistRightPaneFraction(0.4)
        #expect(reports == 1)
        // A favourite is a direct request: every failure is reported.
        app.toggleFavourite("Bread")
        app.toggleFavourite("Bread")
        #expect(reports == 3)
        #expect(store.config.favourites.isEmpty)

        try fm.removeItem(at: store.configURL)
        app.toggleFavourite("Bread")
        #expect(reports == 3)
        #expect(GraphConfig.load(from: store.configURL).favourites == ["Bread"])
        try blockConfig()
        app.persistRightPaneFraction(0.5)
        #expect(reports == 4)
    }

    @MainActor
    @Test func failedSaveIsReportedOnceAndRetried() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-failed-save-\(UUID().uuidString)")
        let store = try GraphStore(root: root)
        let pages = store.pagesDir.path
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pages)
            try? FileManager.default.removeItem(at: root)
        }
        let app = AppState(store: store, saveDebounce: 0.05, saveCeiling: 0.2)
        defer { app.shutdown() }
        var reported: [[String]] = []
        app.onSaveFailure = { names, _ in reported.append(names) }

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: pages)
        var doc = try store.createPage(named: "Notes")
        doc.blocks[0].content = "kept in memory"
        app.commit(doc)
        app.flushPendingSaves()
        app.flushPendingSaves()
        #expect(reported == [["Notes"]])
        #expect(app.unsavedPageNames == ["Notes"])
        #expect(store.page(named: "Notes").isDirty)

        // No further edit: the retry alone must write the page.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pages)
        let url = store.fileURL(forPageNamed: "Notes")
        try await waitUntil { (try? String(contentsOf: url, encoding: .utf8)) == "- kept in memory\n" }
        try await waitUntil { app.unsavedPageNames.isEmpty }
        #expect(reported.count == 1)
    }

    @MainActor
    @Test func pageRenamedAfterAFailedFirstSaveIsStillSaved() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-failed-rename-\(UUID().uuidString)")
        let store = try GraphStore(root: root)
        let pages = store.pagesDir.path
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pages)
            try? FileManager.default.removeItem(at: root)
        }
        let app = AppState(store: store, saveDebounce: 0.05, saveCeiling: 0.2)
        defer { app.shutdown() }

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: pages)
        var doc = try store.createPage(named: "Notes")
        doc.blocks[0].content = "never written"
        app.commit(doc)
        app.flushPendingSaves()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pages)
        try app.renamePage(from: "Notes", to: "Ideas")
        app.flushPendingSaves()

        let saved = try String(contentsOf: store.fileURL(forPageNamed: "Ideas"), encoding: .utf8)
        #expect(saved == "- never written\n")
        #expect(app.unsavedPageNames.isEmpty)
    }

    /// Dropping a merge from history must also drop older edits of the merged
    /// pages. Their snapshots predate the merge and would undo it by half.
    @MainActor
    @Test func olderEditIsNotUndoneOnceItsMergeLeftTheHistory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-undo-merge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)
        for (name, text) in [("Oak", "moved block"), ("Elm", "kept"), ("Index", "see [[Oak]]")] {
            var doc = try store.createPage(named: name)
            doc.blocks[0].content = text
            store.updatePage(doc)
            try store.savePage(named: name)
        }
        let app = AppState(store: store, saveDebounce: 0.05, saveCeiling: 0.2)
        defer { app.shutdown() }

        var elm = store.page(named: "Elm")
        elm.blocks[0].content = "kept, edited"
        app.commit(elm, undoLabel: "Edit Block")
        app.flushPendingSaves()
        try app.mergePage(from: "Oak", into: "Elm")
        try app.deletePage(named: "Index")
        app.undo()

        #expect(store.page(named: "Elm").blocks.map(\.content) == ["kept, edited", "moved block"])
    }

    @MainActor
    @Test func undoAfterRenameDoesNotBringBackTheOldPage() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-undo-rename-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)
        let app = AppState(store: store, saveDebounce: 0.05, saveCeiling: 0.2)
        defer { app.shutdown() }

        var doc = try store.createPage(named: "Draft")
        doc.blocks[0].content = "first"
        app.commit(doc, undoLabel: "Edit Block")
        doc.blocks[0].content = "second"
        app.commit(doc, undoLabel: "Edit Block")
        app.flushPendingSaves()
        try app.renamePage(from: "Draft", to: "Final")
        app.undo()
        app.flushPendingSaves()

        #expect(!FileManager.default.fileExists(atPath: store.pagesDir.appendingPathComponent("Draft.md").path))
        #expect(store.page(named: "Final").blocks.map(\.content) == ["second"])
    }
    @MainActor
    @Test func debouncedSaveThenFlushPersistsAndIndexesLatestEdit() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-async-save-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)
        let app = AppState(store: store, saveDebounce: 0.05, saveCeiling: 0.2)
        defer { app.shutdown() }

        var doc = try store.createPage(named: "Notes")
        doc.blocks[0].content = "first snapshot"
        app.commit(doc)

        let url = store.fileURL(forPageNamed: "Notes")
        // Observe the first background write before editing and flushing again.
        try await waitUntil {
            (try? String(contentsOf: url, encoding: .utf8))?.contains("first snapshot") == true
        }
        doc.blocks[0].content = "latest snapshot marker"
        app.commit(doc)
        app.flushPendingSaves()

        let saved = try String(contentsOf: store.fileURL(forPageNamed: "Notes"), encoding: .utf8)
        #expect(saved.contains("latest snapshot marker"))
        #expect(!saved.contains("first snapshot"))
        #expect(!store.page(named: "Notes").isDirty)
        #expect(try store.cache.searchBlocks("latest snapshot marker", limit: 10).count == 1)
    }

    /// Tracking internal writes must not suppress the next external edit.
    @MainActor
    @Test func externalEditAfterDebouncedAndFlushedSavesIsSeen() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-superseded-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)
        var doc = try store.createPage(named: "Notes")
        doc.blocks[0].content = "original"
        store.updatePage(doc)
        try store.savePage(named: "Notes")

        let app = AppState(store: store, saveDebounce: 0.05, saveCeiling: 0.2)
        defer { app.shutdown() }
        let url = store.fileURL(forPageNamed: "Notes")
        doc.blocks[0].content = "first"
        app.commit(doc)
        try await waitUntil {
            (try? String(contentsOf: url, encoding: .utf8)) == "- first\n"
        }
        doc.blocks[0].content = "second"
        app.commit(doc)
        app.flushPendingSaves()
        let before = app.dataVersion

        try Data("- changed by someone else\n".utf8).write(to: url, options: .atomic)

        try await waitUntil {
            app.document(for: "Notes").blocks[0].content == "changed by someone else"
        }
        #expect(app.dataVersion > before)
        #expect(app.document(for: "Notes").blocks[0].content == "changed by someone else")
    }

    @MainActor
    @Test func watcherReloadsAnExternalMarkdownEdit() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-external-watch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)
        var doc = try store.createPage(named: "Notes")
        doc.blocks[0].content = "original"
        store.updatePage(doc)
        try store.savePage(named: "Notes")

        let app = AppState(store: store)
        defer { app.shutdown() }
        let before = app.dataVersion
        let url = store.fileURL(forPageNamed: "Notes")
        try Data("- externally changed content\n".utf8).write(to: url, options: .atomic)

        try await waitUntil {
            app.document(for: "Notes").blocks[0].content == "externally changed content"
        }
        #expect(app.dataVersion > before)
        #expect(app.document(for: "Notes").blocks[0].content == "externally changed content")
    }

    /// Typing `[[Mar` should surface real content pages (Marina, Mars) ahead of
    /// demoted matches — journal days and file-less reference stubs (e.g. a
    /// `[[Mar 1st, 2026]]` reference left by an unconverted Logseq import) — which
    /// otherwise flood the list.
    @MainActor
    @Test func pageAutocompleteRanksRealPagesAboveStubs() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-pagenames-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try GraphStore(root: root)
        func makePage(_ name: String, _ content: String) throws {
            var doc = try store.createPage(named: name)
            doc.blocks[0].content = content
            store.updatePage(doc)
            try store.savePage(named: name)
        }
        // Two real, created pages, plus a note that only *references* a
        // date-titled page — making "Mar 1st, 2026" a stub (no file).
        try makePage("Marina", "coastal notes")
        try makePage("Mars", "planet notes")
        try makePage("Log", "watched on [[Mar 1st, 2026]]")

        let app = AppState(store: store)
        defer { app.shutdown() }

        let names = app.pageNames(matching: "Mar")
        let marina = try #require(names.firstIndex(of: "Marina"))
        let mars = try #require(names.firstIndex(of: "Mars"))
        let stub = try #require(names.firstIndex(of: "Mar 1st, 2026"))
        #expect(marina < stub)
        #expect(mars < stub)
    }

    @MainActor
    @Test func pageSearchKeepsNewestUnicodeEquivalentRecent() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-search-recents-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)
        let cafe = "Caf\u{00e9}"
        let decomposedCafe = "Cafe\u{0301}"
        for name in [cafe, "Cabin"] {
            var doc = try store.createPage(named: name)
            doc.blocks[0].content = "notes"
            store.updatePage(doc)
            try store.savePage(named: name)
        }
        let app = AppState(store: store)
        defer { app.shutdown() }

        app.recordVisit(toPageNamed: cafe)
        app.recordVisit(toPageNamed: "Cabin")
        app.recordVisit(toPageNamed: decomposedCafe)
        // SQLite keeps both spellings, but Swift considers their keys equal.
        let recentKeys = try store.cache.recentPageKeys()
        try #require(recentKeys.count == 3)
        #expect(recentKeys[0] == recentKeys[2])
        #expect(!recentKeys[0].utf8.elementsEqual(recentKeys[2].utf8))

        #expect(Array(app.pageNames(matching: "").prefix(2)) == [cafe, "Cabin"])
        #expect(app.pageNames(matching: "Ca") == [cafe, "Cabin"])
        #expect(app.pageNames(matching: "CAFE") == [cafe])
    }

    /// Undo must close pending typing before popping the most recent entry.
    @MainActor
    @Test func undoClosesThePendingEditSessionBeforePopping() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-undo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)
        var doc = try store.createPage(named: "Notes")
        doc.blocks[0].content = "alpha bravo"
        store.updatePage(doc)
        try store.savePage(named: "Notes")

        let app = AppState(store: store)
        defer { app.shutdown() }
        let before = app.document(for: "Notes")

        // Typing/deleting inside the focused block: committed, but deliberately
        // *not* an undo entry yet.
        var edited = before
        edited.blocks[0].content = "alpha"
        app.commit(edited)
        #expect(app.document(for: "Notes").blocks[0].content == "alpha")

        // The focused outline registers this; it turns the open session into an
        // entry. Undo must run it first — otherwise the stack is still empty.
        // Modelled on the real hook: it pushes only when the content actually
        // moved, and re-baselines afterwards (an unconditional push would clear
        // the redo stack and break redo).
        var sessionBefore = before
        var closes = 0
        app.closePendingEdit = { [weak app] in
            guard let app else { return }
            let current = app.document(for: "Notes")
            guard current.blocks[0].content != sessionBefore.blocks[0].content else { return }
            closes += 1
            app.commit(current, undoLabel: "Edit Block", before: sessionBefore)
            sessionBefore = current
        }

        app.undo()
        #expect(closes == 1)
        #expect(app.document(for: "Notes").blocks[0].content == "alpha bravo")

        // What the controller's re-baseline does once the undo has landed.
        sessionBefore = app.document(for: "Notes")
        app.redo()
        #expect(closes == 1) // nothing new to close, so redo isn't discarded
        #expect(app.document(for: "Notes").blocks[0].content == "alpha")
    }

    @MainActor
    @Test func journalDaysKeepFutureEntriesInDateOrderAcrossRollover() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-future-journals-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)
        for day in ["2026-11-07", "2026-11-09", "2026-11-12"] {
            var doc = try store.createPage(named: day)
            doc.blocks[0].content = "Entry for \(day)"
            store.updatePage(doc)
            try store.savePage(named: day)
        }
        let empty = try store.createPage(named: "2026-11-10")
        try store.savePage(named: empty.name)
        let app = AppState(store: store)
        defer { app.shutdown() }

        #expect(app.journalDays(today: "2026-11-07") == ["2026-11-12", "2026-11-09", "2026-11-07"])
        #expect(app.journalDays(today: "2026-11-08") == ["2026-11-12", "2026-11-09", "2026-11-08", "2026-11-07"])
        #expect(app.journalDays(today: "2026-11-09") == ["2026-11-12", "2026-11-09", "2026-11-07"])
        #expect(app.journalDays(today: "2026-11-10") == ["2026-11-12", "2026-11-10", "2026-11-09", "2026-11-07"])

        var future = store.page(named: "2026-11-12")
        future.blocks = []
        store.updatePage(future)
        try store.savePage(named: future.name)
        #expect(app.journalDays(today: "2026-11-08") == ["2026-11-09", "2026-11-08", "2026-11-07"])
    }

    /// An app left open over midnight must roll the journal feed over by itself:
    /// nothing on disk changes at the boundary, so without the day watch the feed
    /// keeps offering the finished day as today. Afterwards the new day heads the
    /// feed and the day that just ended stays below it.
    @MainActor
    @Test func dayRolloverRefreshesTheJournalFeed() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-rollover-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try GraphStore(root: root)
        let app = AppState(store: store)
        defer { app.shutdown() }

        // The day about to end, with content — so it stays in the feed as history.
        var doc = try store.createPage(named: "2026-06-11")
        doc.blocks[0].content = "standup notes"
        store.updatePage(doc)
        try store.savePage(named: "2026-06-11")
        #expect(app.journalDays(today: "2026-06-11").first == "2026-06-11")

        let before = app.dataVersion
        let justPastMidnight = try #require(DateComponents(
            calendar: .current, year: 2026, month: 6, day: 12, hour: 0, minute: 0, second: 1
        ).date)
        app.checkDayRollover(now: justPastMidnight)
        #expect(app.dataVersion > before) // journal home refetches its day list

        // Re-checking the same day is a no-op — the backstop notifications fire
        // far more often than the day changes and must not re-render the feed.
        let settled = app.dataVersion
        app.checkDayRollover(now: justPastMidnight)
        #expect(app.dataVersion == settled)

        let days = app.journalDays(today: "2026-06-12")
        #expect(days.first == "2026-06-12")
        #expect(days.contains("2026-06-11"))
    }

    /// The rollover check is armed off calendar arithmetic, not a fixed 24 h step,
    /// so it lands on the real local midnight across DST shifts.
    @MainActor
    @Test func rolloverIsArmedForTheNextLocalMidnight() throws {
        let cal = Calendar.current
        let noon = try #require(DateComponents(
            calendar: cal, year: 2026, month: 6, day: 11, hour: 12
        ).date)
        let fires = noon.addingTimeInterval(AppState.secondsUntilNextDay(from: noon))
        #expect(cal.startOfDay(for: fires) == fires)
        let day = cal.dateComponents([.year, .month, .day], from: fires)
        #expect(day.year == 2026 && day.month == 6 && day.day == 12)
    }
}
