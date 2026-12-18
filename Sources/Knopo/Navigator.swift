import SwiftUI
import Combine
import KnopoCore


/// Per-window/per-tab navigation state over the shared `AppState` graph model.
/// Each tab has its own current page, history, right-sidebar panes, and search
/// sheet, so tabs are independent views of one graph (SPEC §12).
@MainActor
final class Navigator: ObservableObject {
    /// The shared graph model (one per open graph, shared across all tabs).
    let app: AppState

    @Published var current: NavTarget = .journalHome
    @Published var rightPanes: [RightPane] = [] {
        didSet { if restored { app.persistRightPanes(rightPanes.map(\.encoded)) } }
    }
    @Published var searchPresented = false
    @Published var askPresented = false

    /// Reopening the first pane must reveal it even when the pane list is unchanged.
    @Published private(set) var rightPaneRevealToken = 0
    /// Every sidebar open cancels older block reveals, including another block result.
    private(set) var rightPaneNavigationToken = 0

    /// Page name whose first block the outline should focus once it loads — set
    /// right after creating a page so you can start typing immediately. The
    /// editor consumes (clears) it when it matches the page it just loaded.
    @Published var focusFirstBlock: String?
    /// Page whose writing block should take the caret now, at the user's explicit
    /// request (`⌘J`) — so it may take focus from another day in the feed, which
    /// the automatic version deliberately never does. Set it through
    /// `requestWritingFocus(in:)`, never on its own: the request only reaches an
    /// outline together with `focusWritingToken`.
    @Published var focusWritingIn: String?
    /// Bumped by every writing-focus request, and read by the outline's SwiftUI
    /// view — which is what makes that view differ from its previous value. The
    /// page name alone lives here on the Navigator, so without the token every
    /// stored property of the editor's view is unchanged, SwiftUI skips
    /// `updateNSView`, and the request is never delivered (a release build then
    /// does nothing at all on `⌘J`; a debug build happens to update anyway).
    @Published private(set) var focusWritingToken = 0

    /// The block an outline should scroll to and flash after it loads (set by
    /// clicking a search / query / backlink / tag result). The token bumps on each
    /// request so editors react and so each outline applies a given request once
    /// (it records the last token it handled) — no shared mutable clearing, so
    /// nothing is written to nav state during a SwiftUI view update.
    @Published private(set) var highlightToken = 0
    private(set) var highlightTarget: BlockHighlight?

    /// False during init (while restoring saved panes) so the restore itself
    /// doesn't re-persist; true thereafter so user changes are saved (§12).
    private var restored = false

    // In-page find (Cmd+F), scoped to the current page's outline.
    @Published var findActive = false
    @Published var findQuery = ""
    /// Reported back by the outline controller for the find bar's "n of m".
    @Published var findMatchCount = 0
    @Published var findOrdinal = 0           // 1-based current match, 0 = none
    /// Bumped to request a step; the controller reads `findStepForward`.
    @Published var findStepToken = 0
    private(set) var findStepForward = true
    /// Bumped by `openFind()` to (re)focus and select the find field.
    @Published var findFocusToken = 0

    /// Aggregates in-page find across every outline in this window (the
    /// journal home has several).
    let find = FindCoordinator()

    private weak var mainOutline: OutlineEditorController?
    private var readingPositions: [(target: NavTarget, anchor: OutlineEditorController.BlockAnchor)] = []
    private var returningTo: NavTarget?

    private func changeDestination(to destination: NavTarget, fromHistory: Bool) {
        if let outline = mainOutline,
           current.showsSame(as: .page(name: outline.pageName, zoom: outline.zoom)),
           outline.tableView.window != nil {
            readingPositions.removeAll { $0.target.showsSame(as: current) }
            if let anchor = outline.readingAnchor() {
                readingPositions.append((current, anchor))
                if readingPositions.count > 50 { readingPositions.removeFirst() }
            }
        }
        returningTo = fromHistory ? destination : nil
        current = destination
    }

    func presentMainOutline(_ outline: OutlineEditorController) {
        let target = NavTarget.page(name: outline.pageName, zoom: outline.zoom)
        guard target == current else { return }
        mainOutline = outline
        guard returningTo == target else { return }
        returningTo = nil
        outline.restoreReadingPosition(readingPositions.first { $0.target.showsSame(as: target) }?.anchor)
    }

    private var history = NavHistory()
    private var graphChanges: AnyCancellable?

    init(app: AppState, initialTarget: NavTarget? = nil) {
        self.app = app
        find.nav = self
        if let initialTarget {
            current = resolve(initialTarget) ?? .journalHome
        } else {
            restoreRightPanes()
        }
        restored = true
        graphChanges = app.$dataVersion.dropFirst().sink { [weak self] _ in
            self?.refreshResolvedTargets()
        }
    }

    private func restoreRightPanes() {
        // Restore the right-sidebar panes saved for this graph (§12). Done after
        // stored-property init so `resolve` (which reads `app`) is available.
        // Duplicates saved by earlier builds are dropped here, keeping the
        // one-pane-per-target invariant that `openInRightSidebar` now holds.
        // Earlier builds saved a Journal pane. Save today's date in its place,
        // so the pane keeps that day on later launches. Only those entries
        // change: a pane that fails to restore stays saved.
        let saved = app.store.config.rightPanes
        let migrated = saved.map { encoded in
            guard let pane = RightPane(encoded: encoded), pane.target == .journalHome
            else { return encoded }
            return RightPane(target: .page(name: JournalDate.today().pageName),
                             collapsed: pane.collapsed).encoded
        }
        if migrated != saved { app.persistRightPanes(migrated) }
        rightPanes = migrated
            .compactMap(RightPane.init(encoded:))
            .compactMap { pane in paneTarget(pane.target).map { RightPane(target: $0, collapsed: pane.collapsed) } }
            .deduplicatedByTarget()
    }

    // MARK: - Navigation

    func navigate(to target: NavTarget, recordVisit: Bool = true) {
        guard target != current else { return }
        app.flushPendingSaves()
        guard let resolved = resolve(target) else { return }
        guard resolved != current else { return }
        history.push(from: current)
        changeDestination(to: resolved, fromHistory: false)
        closeFind() // find is per-page; navigating away dismisses it
        if recordVisit, let name = resolved.pageName {
            app.recordVisit(toPageNamed: name)
        }
    }

    /// `⌘J`: take me to today, every time. From anywhere else this opens the
    /// journal home (days in descending date order); with the feed already showing it
    /// stays put, so repeated presses never cycle between two views. Either way it
    /// asks for the caret in today's writing block (§5.4, §10) — explicitly, so
    /// unlike the automatic "a journal day opens ready to write" it fires however
    /// often it's asked for and may take the caret from another day in the feed.
    func goToJournal() {
        // Navigate first: the request is consumed by whichever outline presents
        // today next, and pressed on today's *own* page that would otherwise be
        // the outline being torn down rather than the feed's.
        navigate(to: .journalHome)   // a no-op when the feed is already showing
        requestWritingFocus(in: JournalDate.today().pageName)
    }

    /// Asks the outline showing `pageName` to put the caret in its writing block.
    func requestWritingFocus(in pageName: String) {
        focusWritingIn = pageName
        focusWritingToken += 1
    }

    /// Navigate to a just-created page and focus its (empty) first block so the
    /// user can type immediately.
    func navigateToNewPage(named name: String) {
        focusFirstBlock = app.store.canonicalPageName(for: name)
        navigate(to: .page(name: name))
    }

    /// Open a target as a right-sidebar pane (§12). A target that's already open
    /// moves back to the top and expands rather than opening a second identical
    /// card: the sidebar is a set of reference views, and two editors over one
    /// document would alias.
    func openInRightSidebar(_ target: NavTarget, reveal: Bool = true) {
        app.flushPendingSaves()
        guard let resolved = paneTarget(target) else { return }
        // A previously opened stub may now be an alias of another pane's page.
        refreshResolvedTargets()
        rightPaneNavigationToken += 1
        defer { if reveal { rightPaneRevealToken += 1 } }
        guard let i = rightPanes.firstIndex(where: { $0.target.showsSame(as: resolved) }) else {
            rightPanes.insert(RightPane(target: resolved), at: 0) // newest on top
            return
        }
        // Keep the pane's own target (its stored casing) — only its place in the
        // stack and its collapse state change.
        var moved = rightPanes
        var pane = moved.remove(at: i)
        pane.collapsed = false   // re-opening a collapsed card reveals it
        moved.insert(pane, at: 0)
        if moved != rightPanes { rightPanes = moved }
    }

    /// A missing block falls back to the pane header after the view update finishes.
    func revealRightPane(ifCurrent token: Int) {
        guard token == rightPaneNavigationToken, !rightPanes.isEmpty else { return }
        rightPaneRevealToken += 1
    }

    /// Open the page holding a block (full page, in context — not zoomed) and
    /// request that the block be scrolled to and flashed. Used by every
    /// "result" surface (search, query, backlinks, tag view) so they behave alike.
    func navigateToBlock(pageName: String, blockID: UUID, content: String, inSidebar: Bool) {
        // Capture the index's preorder position now: the target page is parsed
        // fresh on open, so an un-persisted block's id won't match there, and
        // content alone is ambiguous (duplicates, empty blocks).
        let position = (try? app.store.cache.position(ofBlock: blockID)) ?? nil
        highlightTarget = BlockHighlight(
            pageKey: PageName.key(pageName), blockID: blockID, content: content,
            position: position, inSidebar: inSidebar)
        highlightToken += 1
        let target = NavTarget.page(name: pageName)
        // A block result scrolls to its block, rather than the card header.
        inSidebar ? openInRightSidebar(target, reveal: false) : navigate(to: target)
    }

    /// Spends the pending scroll-to/flash request — called by the outline that
    /// applies it. A request left standing is honoured again by the *next* outline
    /// created for that page (a fresh one starts having handled no token at all),
    /// so a later page-title click, sidebar pick, or ⌘K would jump to a block the
    /// user last clicked minutes ago.
    func consumeHighlight() { highlightTarget = nil }

    func closeRightPane(at index: Int) {
        guard rightPanes.indices.contains(index) else { return }
        rightPanes.remove(at: index)
    }

    func closeAllRightPanes() { rightPanes.removeAll() }

    /// Closes every right-sidebar pane except the one at `index`.
    func closeOtherRightPanes(at index: Int) {
        guard rightPanes.indices.contains(index) else { return }
        rightPanes = [rightPanes[index]]
    }

    /// Collapse/expand a pane to its header (SPEC §12). Persisted.
    func toggleRightPaneCollapsed(at index: Int) {
        guard rightPanes.indices.contains(index) else { return }
        rightPanes[index].collapsed.toggle()
    }

    var canGoBack: Bool { history.canGoBack }
    var canGoForward: Bool { history.canGoForward }

    /// Back/forward history entries, nearest first — for the toolbar buttons'
    /// click-and-hold menus (jump N steps).
    var backTitles: [String] { history.back.reversed().map(historyTitle) }
    var forwardTitles: [String] { history.forward.reversed().map(historyTitle) }

    func goBack(steps: Int = 1) {
        followHistory(steps: steps, forward: false)
    }

    func goForward(steps: Int = 1) {
        followHistory(steps: steps, forward: true)
    }

    private func followHistory(steps: Int, forward: Bool) {
        var destination: NavTarget?
        for _ in 0..<max(1, steps) {
            let from = destination ?? current
            guard let next = forward ? history.goForward(from: from) : history.goBack(from: from)
            else { break }
            destination = next
        }
        if let destination { changeDestination(to: resolve(destination) ?? destination, fromHistory: true) }
    }

    private func historyTitle(_ target: NavTarget) -> String {
        switch target {
        case .page(let name, _): return app.displayTitle(for: name)
        case .tag(let tag): return "#\(tag)"
        case .journalHome: return SectionName.journal
        case .allPages: return SectionName.allPages
        }
    }

    /// Handles a click on any rendered link: internal targets navigate,
    /// external URLs open in the system browser (SPEC §5.1).
    func openURL(_ url: URL, inSidebar: Bool = false, sourceBlockID: UUID? = nil) {
        if url.scheme == "knopo", url.host == "toggle-todo" {
            if let id = KnopoURL.checkboxBlockID(from: url) ?? sourceBlockID {
                app.applyTaskAction(.toggle, to: id)
            }
            return
        }
        guard let target = KnopoURL.decode(url) else {
            NSWorkspace.shared.open(url)
            return
        }
        // A `…/page/<name>?block=<id>` link (query / backlink result): open the
        // page and flash the block, rather than zooming into it. The name comes
        // from `decode` — never from `lastPathComponent`, which collapses a
        // namespaced name to its last segment (see `KnopoURL.decode`).
        if url.host == "page", case .page(let name, let zoom) = target, let zoom {
            let content = ((try? app.store.cache.locateBlock(zoom)) ?? nil)?.content ?? ""
            navigateToBlock(pageName: name, blockID: zoom, content: content, inSidebar: inSidebar)
            return
        }
        inSidebar ? openInRightSidebar(target) : navigate(to: target)
    }

    // MARK: - In-page find

    func openFind() {
        if !findActive {
            // Release a live block editor (an NSTextView first responder) so the
            // find field can take focus — otherwise the field appears but the
            // caret stays in the block. Committing that block's edit is expected:
            // Cmd+F moves you to the search field (Esc returns).
            NSApp.keyWindow?.makeFirstResponder(nil)
            findActive = true
        }
        // Always (re)focus the field and select its text — a repeat Cmd+F after
        // navigating to a match returns focus to the search field.
        findFocusToken += 1
    }

    func closeFind() {
        findActive = false
        findQuery = ""
        findMatchCount = 0
        findOrdinal = 0
    }

    func findNext() { findStepForward = true; findStepToken += 1 }
    func findPrevious() { findStepForward = false; findStepToken += 1 }

    /// Block targets arrive with an empty page name; resolve via the graph.
    /// A pane shows one page, so the journal home opens as today's page.
    /// The pane then has the date as its title and stays on that day.
    private func paneTarget(_ target: NavTarget) -> NavTarget? {
        if case .journalHome = target { return .page(name: JournalDate.today().pageName) }
        return resolve(target)
    }

    private func resolve(_ target: NavTarget) -> NavTarget? {
        if case .page(let name, let zoom) = target, name.isEmpty, let zoom {
            guard let pageName = app.resolvePageName(forZoom: zoom) else { return nil }
            return .page(name: pageName, zoom: zoom)
        }
        if case .page(let name, let zoom) = target {
            return .page(name: app.store.canonicalPageName(for: name), zoom: zoom)
        }
        return target
    }

    // MARK: - Page operations that affect this window's current target

    private func refreshResolvedTargets() {
        if let resolved = resolve(current), resolved != current {
            current = resolved
            closeFind()
        }
        let panes = rightPanes.compactMap { pane in
            paneTarget(pane.target).map { RightPane(target: $0, collapsed: pane.collapsed) }
        }.deduplicatedByTarget()
        if panes != rightPanes { rightPanes = panes }
    }

    private func forgetReadingPositions(for name: String) {
        let key = PageName.key(name)
        readingPositions.removeAll { $0.target.pageName.map(PageName.key) == key }
    }

    @discardableResult
    func renamePage(from old: String, to proposed: String,
                    confirmMerge: ((String, String) -> Bool)? = nil) throws -> Bool {
        // Resolve names and find backlinks after pending edits reach the index.
        app.flushPendingSaves()
        refreshResolvedTargets()
        let old = app.store.canonicalPageName(for: old)
        let new: String
        do {
            try app.renamePage(from: old, to: proposed)
            new = proposed
        } catch GraphError.pageAlreadyExists where confirmMerge != nil {
            new = app.store.canonicalPageName(for: proposed)
            guard confirmMerge?(old, new) == true else { return false }
            try app.mergePage(from: old, into: new)
        }
        let oldKey = PageName.key(old)
        forgetReadingPositions(for: old)
        forgetReadingPositions(for: new)
        if case .page(let name, let zoom) = current, PageName.key(name) == oldKey {
            current = .page(name: new, zoom: zoom)
        }
        let renamedPanes = rightPanes.map { pane in
            guard case .page(let name, let zoom) = pane.target,
                  PageName.key(name) == oldKey else { return pane }
            return RightPane(
                target: .page(name: new, zoom: zoom),
                collapsed: pane.collapsed
            )
        }.deduplicatedByTarget()
        if renamedPanes != rightPanes {
            rightPanes = renamedPanes
        }
        return true
    }

    func deletePage(named name: String) throws {
        app.flushPendingSaves()
        refreshResolvedTargets()
        let name = app.store.canonicalPageName(for: name)
        try app.deletePage(named: name)
        forgetReadingPositions(for: name)
        if current.pageName.map({ PageName.key($0) == PageName.key(name) }) == true {
            current = .journalHome
        }
        // Any pane showing the deleted page falls back to nothing.
        rightPanes.removeAll { $0.target.pageName.map { PageName.key($0) == PageName.key(name) } == true }
    }
}

/// Focused-window Navigator, so menu commands target the active tab (SPEC §12).
struct NavigatorFocusedKey: FocusedValueKey {
    typealias Value = Navigator
}

extension FocusedValues {
    var navigator: Navigator? {
        get { self[NavigatorFocusedKey.self] }
        set { self[NavigatorFocusedKey.self] = newValue }
    }
}
