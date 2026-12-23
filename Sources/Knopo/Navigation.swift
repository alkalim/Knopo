import AppKit
import Foundation
import KnopoCore

/// A navigable destination. Pages and tag views can also open in right-sidebar
/// panes (SPEC §12).
enum NavTarget: Hashable, Codable {
    /// A page, optionally zoomed into one block (breadcrumb root).
    case page(name: String, zoom: UUID? = nil)
    /// The generated, read-only tag view (SPEC §8.2).
    case tag(String)
    /// Journal home: days in descending date order, infinite scroll (SPEC §10).
    case journalHome
    case allPages

    var pageName: String? {
        if case .page(let name, _) = self { return name }
        return nil
    }

    /// Whether two targets show the same thing. Page and tag identity is
    /// case-insensitive (SPEC §4.1, §8), so `[[foo]]` and `[[Foo]]` are one
    /// destination; a zoomed page stays distinct from the whole page, since
    /// those are genuinely different views. Used to keep the right sidebar free
    /// of duplicate panes (§12).
    func showsSame(as other: NavTarget) -> Bool {
        switch (self, other) {
        case (.page(let a, let zoomA), .page(let b, let zoomB)):
            return PageName.key(a) == PageName.key(b) && zoomA == zoomB
        case (.tag(let a), .tag(let b)):
            return a.caseInsensitiveCompare(b) == .orderedSame
        default:
            return self == other
        }
    }

    /// Stable string form for persisting open right-sidebar panes (SPEC §12).
    /// Tab-delimited; page/tag names never contain tabs (PageName validation).
    var encoded: String {
        switch self {
        case .page(let name, let zoom): return "page\t\(name)\t\(zoom?.uuidString ?? "")"
        case .tag(let tag): return "tag\t\(tag)"
        case .journalHome: return "journalHome"
        case .allPages: return "allPages"
        }
    }

    init?(encoded: String) {
        let parts = encoded.components(separatedBy: "\t")
        switch parts.first {
        case "page" where parts.count == 3:
            self = .page(name: parts[1], zoom: parts[2].isEmpty ? nil : UUID(uuidString: parts[2]))
        case "tag" where parts.count == 2:
            self = .tag(parts[1])
        case "journalHome": self = .journalHome
        case "allPages": self = .allPages
        default: return nil
        }
    }
}

/// One open right-sidebar pane: a target plus whether it's collapsed to its
/// header (Mail-style thread cards, SPEC §12). Persisted via `encoded`.
struct RightPane: Hashable {
    var target: NavTarget
    var collapsed: Bool = false

    /// `"<0|1>\t<target.encoded>"` — the collapse flag, then the target's own
    /// (also tab-delimited) form.
    var encoded: String {
        (collapsed ? "1" : "0") + "\t" + target.encoded
    }

    init(target: NavTarget, collapsed: Bool = false) {
        self.target = target
        self.collapsed = collapsed
    }

    init?(encoded: String) {
        // New form: a leading "0"/"1" collapse flag.
        if let tab = encoded.firstIndex(of: "\t") {
            let flag = encoded[..<tab]
            if flag == "0" || flag == "1" {
                guard let t = NavTarget(encoded: String(encoded[encoded.index(after: tab)...]))
                else { return nil }
                self.init(target: t, collapsed: flag == "1")
                return
            }
        }
        // Legacy form (predating collapse): a bare NavTarget encoding.
        guard let t = NavTarget(encoded: encoded) else { return nil }
        self.init(target: t)
    }
}

extension Array where Element == RightPane {
    /// Drops panes whose target an earlier pane already shows, keeping the first
    /// (and its collapse state) — the sidebar's one-pane-per-target rule (§12).
    func deduplicatedByTarget() -> [RightPane] {
        reduce(into: []) { panes, pane in
            guard !panes.contains(where: { $0.target.showsSame(as: pane.target) }) else { return }
            panes.append(pane)
        }
    }
}

/// A request to scroll to and briefly flash one block on a page, set when a
/// query / backlink / tag result is clicked. Matched by `blockID` first, then by
/// `content` — block UUIDs aren't stable across a re-parse unless `id::`-pinned,
/// so the content fallback keeps the highlight working when the id has drifted.
/// One request belongs to one click: the outline that applies it clears it
/// (`Navigator.consumeHighlight`).
struct BlockHighlight: Equatable {
    let pageKey: String
    let blockID: UUID
    let content: String
    /// The block's DFS-preorder position in the index — used to relocate it in a
    /// freshly-parsed page when its volatile id no longer matches (SPEC §7.1),
    /// so the flash lands even on un-`id::`-persisted blocks.
    let position: Int?
    /// Which surface the click asked for, so the request is applied by the
    /// outline it was meant for — a `⇧`-click's pane, or the document area — and
    /// not by whichever of the two happens to present the page first.
    let inSidebar: Bool
}

/// Back/forward history (Cmd+[, Cmd+]).
struct NavHistory {
    private(set) var back: [NavTarget] = []
    private(set) var forward: [NavTarget] = []

    var canGoBack: Bool { !back.isEmpty }
    var canGoForward: Bool { !forward.isEmpty }

    mutating func push(from current: NavTarget) {
        back.append(current)
        forward.removeAll()
        if back.count > 100 { back.removeFirst() }
    }

    mutating func goBack(from current: NavTarget) -> NavTarget? {
        guard let target = back.popLast() else { return nil }
        forward.append(current)
        return target
    }

    mutating func goForward(from current: NavTarget) -> NavTarget? {
        guard let target = forward.popLast() else { return nil }
        back.append(current)
        return target
    }
}

/// Cmd+click and Shift+click both open in the right sidebar (SPEC §12 names
/// Cmd; Shift matches Logseq muscle memory).
@MainActor
func wantsSidebarClick() -> Bool {
    let flags = NSEvent.modifierFlags
    return flags.contains(.command) || flags.contains(.shift)
}

/// Internal URL scheme used by rendered links.
/// knopo://page/<name>, knopo://block/<uuid>, knopo://tag/<name>
enum KnopoURL {
    static func page(_ name: String) -> URL {
        URL(string: "knopo://page/\(name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? name)")!
    }

    static func block(_ id: UUID) -> URL {
        URL(string: "knopo://block/\(id.uuidString.lowercased())")!
    }

    /// Navigate to a block *on a known page* — carries the page name (so it
    /// opens reliably) plus the block to zoom into. Used by query/backlink
    /// results, where the block's index id may not survive a re-parse (only
    /// `id::`-persisted blocks have stable ids), so a bare `block(id)` can fail
    /// to resolve its page.
    static func block(_ id: UUID, onPage name: String) -> URL {
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? name
        return URL(string: "knopo://page/\(encoded)?block=\(id.uuidString.lowercased())")!
    }

    static func checkboxBlockID(from url: URL) -> UUID? {
        guard url.scheme == "knopo", url.host == "toggle-todo" else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "block" }?.value.flatMap(UUID.init(uuidString:))
    }

    static func tag(_ name: String) -> URL {
        URL(string: "knopo://tag/\(name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? name)")!
    }

    /// The page a `knopo://page/<name>[?block=…]` link names.
    ///
    /// Always go through this (or `decode`) rather than `url.lastPathComponent`:
    /// a namespaced name encodes its `/` as `%2F`, and once the URL has been
    /// through an `NSAttributedString` `.link` attribute (every rendered link
    /// has), `lastPathComponent` decodes that escape *and* treats it as a
    /// separator — "Tests%2FPage1" comes back as "Page1", which opened a stub.
    static func pageName(from url: URL) -> String? {
        guard case .page(let name, _) = decode(url), !name.isEmpty else { return nil }
        return name
    }

    /// Decodes an internal or external URL into a navigation action.
    static func decode(_ url: URL) -> NavTarget? {
        guard url.scheme == "knopo" else { return nil }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        // Decode from the *percent-encoded* path: a namespaced name like
        // "Test/Page1" encodes its `/` as `%2F`, and `url.lastPathComponent`
        // would decode that back into a separator and return just "Page1",
        // opening the wrong (stub) page.
        let rawPath = comps?.percentEncodedPath ?? ""
        let stripped = rawPath.hasPrefix("/") ? String(rawPath.dropFirst()) : rawPath
        let value = stripped.removingPercentEncoding ?? stripped
        switch url.host {
        case "page":
            // `knopo://page/<name>?block=<uuid>` zooms into that block.
            if let item = comps?.queryItems?.first(where: { $0.name == "block" }),
               let raw = item.value, let id = UUID(uuidString: raw) {
                return .page(name: value, zoom: id)
            }
            return .page(name: value)
        case "tag": return .tag(value)
        case "block":
            guard let id = UUID(uuidString: value) else { return nil }
            return .page(name: "", zoom: id) // resolved by AppState via index
        default: return nil
        }
    }
}

/// Section names shared by the sidebar, window tab titles, pane headers and the
/// history menu. Handed out already-localized, so `Text`/`Label` sites can take
/// it through their verbatim overload. A tag's name is data, and stays out.
@MainActor
enum SectionName {
    static var journal: String {
        String(localized: "Journal", comment: "Sidebar section and window title: the journal")
    }
    static var allPages: String {
        String(localized: "All Pages", comment: "Sidebar section and window title: the page list")
    }
}

extension NSAlert {
    /// Presents any error, localizing `GraphError` here: the engine is a UI-free
    /// library and must not read the app's `Bundle.main`. Anything else falls
    /// back to `localizedDescription`, like `NSAlert(error:)`.
    convenience init(for error: Error) {
        self.init()
        alertStyle = .warning
        messageText = Self.message(for: error)
        addButton(withTitle: L("OK"))
    }

    /// Delete is destructive and not the default, so Return does not delete.
    func addDeleteAndCancelButtons() {
        let delete = addButton(withTitle: L("Delete"))
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""
        addButton(withTitle: L("Cancel"))
    }

    private static func message(for error: Error) -> String {
        if let error = error as? AssetImportError {
            switch error {
            case .fileTooLarge(let name, let maximumBytes):
                let megabytes = maximumBytes / 1_000_000
                return String(localized: "“\(name)” exceeds the \(megabytes) MB import limit.",
                              comment: "Asset import error; filename and maximum size in decimal megabytes")
            case .notRegularFile(let name):
                return String(localized: "“\(name)” is not a regular file.",
                              comment: "Asset import error; folders cannot be imported as images or PDFs")
            }
        }
        switch error as? GraphError {
        case .invalidPageName(let name):
            return String(localized: "Invalid page name: “\(name)”",
                          comment: "Error alert; the placeholder is the rejected page name")
        case .pageAlreadyExists(let name):
            return String(localized: "A page named “\(name)” already exists",
                          comment: "Error alert; the placeholder is the page name")
        case .pageChanged(let name):
            return String(localized: "The page “\(name)” has changed.",
                          comment: "Merge conflict. The placeholder is the page name.")
        case .pageNotFound(let name):
            return String(localized: "No page named “\(name)”",
                          comment: "Error alert; the placeholder is the page name")
        case .pageUnreadable(let name):
            return String(localized: "The file of “\(name)” can’t be read as UTF-8 text.",
                          comment: "Error alert; the placeholder is the page name")
        case nil:
            return error.localizedDescription
        }
    }
}

/// Page-management actions shared by the page header and the right-pane card
/// menu, so the delete/rename flows have a single source of truth (SPEC §13).
@MainActor
enum PageActions {
    /// The page's file on disk, or nil for a stub that has none yet. Uses the
    /// loaded name, which is the file's: a journal referenced as `2026-06-10`
    /// lives in `2026_06_10.md`.
    static func file(of name: String, app: AppState) -> URL? {
        let doc = app.document(for: name)
        guard doc.fileExists else { return nil }
        let url = app.store.fileURL(forPageNamed: doc.name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func revealInFinder(_ name: String, app: AppState) {
        guard let url = file(of: name, app: app) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Aggregates incoming block-ref counts for the whole page, confirms, then
    /// trashes the file (SPEC §7.4, §13).
    static func confirmDelete(_ name: String, app: AppState, nav: Navigator) {
        let doc = app.document(for: name)
        let ids = doc.blocks.flattened.map(\.id)
        let refCount = (try? app.store.cache.incomingRefCount(forBlockIDs: ids)) ?? 0
        let alert = NSAlert()
        alert.messageText = String(localized: "Delete “\(app.displayTitle(for: doc))”?",
                                   comment: "Confirmation title; the placeholder is the page name")
        // One key for the whole paragraph: the count clause vanishes at zero
        // through the `zero` category, and translators need to reorder it.
        alert.informativeText = String(
            localized: "The file moves to the Trash. Links to this page become stubs. \(refCount) block references into this page will break.",
            comment: "Delete-page confirmation body; the count clause disappears at zero"
        )
        alert.addDeleteAndCancelButtons()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { try nav.deletePage(named: doc.name) }
        catch { NSAlert(for: error).runModal() }
    }

    static func confirmMerge(from source: String, into destination: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Merge “\(source)” into “\(destination)”?",
                                   comment: "Merge confirmation with the source and destination page names")
        alert.informativeText = String(localized: "Blocks from the first page will be appended to the second. Links will follow the merge, and the original file will move to the Trash.",
                                       comment: "Explains what happens when two pages are merged")
        alert.addButton(withTitle: L("Cancel"))
        alert.addButton(withTitle: L("Merge Pages"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Rename via a modal text field (matches the AppKit alert style; the main
    /// page view uses its own inline sheet).
    static func promptRename(_ name: String, nav: Navigator) {
        let alert = NSAlert()
        alert.messageText = L("Rename Page")
        alert.informativeText = String(localized: "Enter a new name for “\(name)”.",
                                       comment: "Rename-page prompt; placeholder is the page name")
        let field = NSTextField(string: name)
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: L("Rename"))
        alert.addButton(withTitle: L("Cancel"))
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            let new = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard PageName.isValid(new), new != name else { return }
            do { try nav.renamePage(from: name, to: new, confirmMerge: confirmMerge) }
            catch { NSAlert(for: error).runModal() }
        }
    }

    /// Rename a tag (a label, not a page — §8) across the graph.
    static func promptRenameTag(_ tag: String, app: AppState, nav: Navigator) {
        let alert = NSAlert()
        alert.messageText = L("Rename Tag")
        alert.informativeText = String(localized: "Enter a new name for #\(tag).",
                                       comment: "Rename-tag prompt; placeholder is the tag name")
        let field = NSTextField(string: tag)
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: L("Rename"))
        alert.addButton(withTitle: L("Cancel"))
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            let new = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !new.isEmpty, new != tag else { return }
            do {
                try app.renameTag(from: tag, to: new)
                nav.navigate(to: .tag(new))
            } catch {
                NSAlert(for: error).runModal()
            }
        }
    }
}
