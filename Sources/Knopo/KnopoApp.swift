import SwiftUI
import KnopoCore

/// Owns every open graph for the process. Each window points at one graph; a
/// graph's `AppState` (store, index, undo) is created once and shared by all
/// windows showing that same folder — so two windows on one graph never
/// double-open its store, while different windows can show different graphs.
@MainActor
final class GraphManager: ObservableObject {
    private var apps: [String: AppState] = [:]   // canonical root path → graph
    let preferences: Preferences

    private static let lastGraphKey = "lastGraphPath"

    convenience init() {
        self.init(preferences: .standard)
    }

    init(preferences: Preferences) {
        self.preferences = preferences
        // Saves are debounced (§9.3), so quitting or switching away with a save
        // still pending would drop it: nothing else persists on the way out.
        // `flushPendingSaves` waits behind any write already on its queue.
        for name in [NSApplication.willTerminateNotification,
                     NSApplication.didResignActiveNotification] {
            NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushAll() }
            }
        }
    }

    /// Persists every open graph's pending edits now.
    func flushAll() {
        for app in apps.values { app.flushPendingSaves() }
    }

    /// The shared `AppState` for a graph root, opening + seeding it on first use.
    /// Kept for the process lifetime (a handful of graphs); reopening one is
    /// instant and a still-open window keeps it alive regardless.
    func acquire(_ root: URL) throws -> AppState {
        let key = root.standardizedFileURL.path
        if let existing = apps[key] { return existing }
        let app = AppState(store: try openStore(at: root), preferences: preferences)
        app.onSaveFailure = Self.reportSaveFailure
        app.onConfigSaveFailure = Self.reportConfigSaveFailure
        apps[key] = app
        return app
    }

    /// Not modal from here: a flush can run in the middle of navigation or undo.
    private static func reportSaveFailure(pages: [String], error: Error) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Some changes could not be saved",
                                       comment: "Save error alert title")
            var lines = [error.localizedDescription]
            // The system text names only the first file. List them when there are more.
            if pages.count > 1 {
                lines.append(String(localized: "Not saved: \(ListFormatter.localizedString(byJoining: pages))",
                                    comment: "Save error alert; the placeholder is the list of page names"))
            }
            lines.append(String(localized: "The changes stay in memory and Knopo keeps trying to save them.",
                                comment: "Save error alert; what happens to the unsaved changes"))
            alert.informativeText = lines.joined(separator: "\n\n")
            alert.addButton(withTitle: L("OK"))
            alert.runModal()
        }
    }

    /// Not modal from here: layout is saved while SwiftUI updates its views.
    private static func reportConfigSaveFailure(error: Error) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Favourites and layout could not be saved",
                                       comment: "Alert title when the graph's config.json cannot be written")
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: L("OK"))
            alert.runModal()
        }
    }

    /// Saves everything, then asks before quitting with edits that are still not on disk.
    func confirmQuit() -> Bool {
        flushAll()
        let unsaved = apps.values.flatMap(\.unsavedPageNames)
        guard !unsaved.isEmpty else { return true }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(localized: "Quit without saving?", comment: "Quit confirmation title")
        alert.informativeText = String(
            localized: "The latest changes to these pages could not be saved and will be lost: \(ListFormatter.localizedString(byJoining: unsaved))",
            comment: "Quit confirmation body; the placeholder is the list of page names")
        let quit = alert.addButton(withTitle: L("Quit Anyway"))
        quit.hasDestructiveAction = true
        quit.keyEquivalent = ""
        alert.addButton(withTitle: L("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    func rememberLast(_ root: URL) {
        UserDefaults.standard.set(root.path, forKey: Self.lastGraphKey)
    }

    /// File → Open Graph…: pick (or create) a directory; any directory works —
    /// `GraphStore` lays out pages/, journals/ and .knopo/ on first open.
    /// Returns nil if cancelled.
    static func runOpenPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = String(
            localized: "Choose a graph folder (or create a new one). It will hold your pages as Markdown files.",
            comment: "Open-graph file picker explanation"
        )
        panel.prompt = L("Open Graph")
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func openStore(at root: URL) throws -> GraphStore {
        let store = try GraphStore(root: root)
        preferences.migrateThemeIfNeeded(from: store.config.legacyTheme)
        preferences.migrateDateFormatIfNeeded(from: store.config.legacyDateFormat)
        Self.seedIfEmpty(store)
        return store
    }

    /// The graph a new window or tab starts in: the one you are looking at.
    /// At launch there is none, so the last graph opened wins.
    static func rootForNewWindow(inheriting focused: URL?) -> URL {
        focused ?? defaultRoot()
    }

    /// KNOPO_GRAPH env var wins; then the last graph opened from the app;
    /// then ~/Documents/Knopo.
    static func defaultRoot(
        environmentPath: String? = ProcessInfo.processInfo.environment["KNOPO_GRAPH"],
        defaults: UserDefaults = .standard
    ) -> URL {
        if let path = environmentPath, !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        if let saved = defaults.string(forKey: lastGraphKey),
           FileManager.default.fileExists(atPath: saved) {
            return URL(fileURLWithPath: saved, isDirectory: true)
        }
        return FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Knopo", isDirectory: true)
    }

    private static func seedIfEmpty(_ store: GraphStore) {
        guard (try? store.cache.allPages())?.isEmpty ?? false else { return }
        var welcome = store.page(named: "Welcome to Knopo")
        welcome.blocks = PageParser.parse("""
        - **Knopo** is a local-first outliner: everything is a block, pages are trees of blocks.
        - Your notes live as plain Markdown files in `pages/` and `journals/` — nothing is held hostage.
        - The journal is your home: one page per day, opening at today. `⌘J` gets you back to today from anywhere.
        - Try the basics: #getting-started
          - Make a page: press `⌘K`, type its name, and choose “Create page …” — or use New Page in All Pages.
          - Type `[[` to link to a page — like [[Ideas]] (links to pages that don't exist yet create *stubs*, which become real pages as soon as you write in them).
          - Type `((` to search blocks and insert a durable `((block-id))` reference.
          - Use embeds to show read-only content in place: `{{embed [[Page]]}}` embeds a page, `{{embed ((block-id))}}` embeds a block subtree.
          - Type `/` at a word start for slash commands like `/today`, `/link`, `/code-block`, `/query`, `/image`, `/page-embed`, and `/block-embed`.
          - Type `#` to add a tag, like #getting-started. Tags are labels, not pages: click one to see every block that carries it.
          - `Enter` makes a new block, `Tab` indents, `Shift+Tab` outdents, `⌥↑` / `⌥↓` move it.
          - Click a bullet to zoom into a block, the triangle to fold, or drag a bullet to move the block and its children anywhere.
        - Keep tasks where you wrote them: `⌘Enter` cycles a block from plain to `TODO` to `DONE`, and clicking the checkbox ticks it off — in query results and embeds too, where it updates the source block. #tips
          - TODO Click the checkbox here, or press `⌘Enter`, to tick this off
          - To cancel an open task, right-click its bullet and choose **Cancel Task**. Click its × checkbox to reopen it.
        - Queries collect matching blocks from the whole graph and stay live — `/query` writes one for you: #tips
          - {{query TODO}}
        - Tables are plain pipe Markdown, rendered as a grid: #tips
          - | Shortcut | What it does |
            |---|---|
            | `⌘K` | Search everything |
            | `⌘F` | Find inside the page |
            | `⌘Enter` | Cycle TODO / DONE |
        - A few more things to try: #tips
          - Drag an image in from Finder, paste a screenshot, or use `/image` — then drag its right edge to resize it.
          - `⇧`-click or `⌘`-click a link to open it in the right sidebar instead of navigating.
          - Right-click a bullet for the block menu: a background color, or a copyable block reference.
          - Right-click a page in the sidebar to favourite it — this page already is.
        """).blocks
        store.updatePage(welcome)
        try? store.savePage(named: "Welcome to Knopo")
        // Seed the sidebar's Favourites section with the one page there is
        // (§11.1), so a new graph opens with somewhere to go back to.
        try? store.updateConfig { $0.toggleFavourite("Welcome to Knopo") }
    }
}

/// One window's current graph: which root it shows and the shared `AppState`
/// for it. Switching (Open Graph…) repoints just this window; other windows
/// keep their own graph.
@MainActor
final class GraphHandle: ObservableObject {
    private let manager: GraphManager
    /// Nil when the folder could not be opened. The window then shows `openError`.
    @Published private(set) var app: AppState?
    @Published private(set) var openError: String?
    @Published private(set) var root: URL

    let openedSeparately: Bool
    private(set) var initialTarget: NavTarget?

    init(manager: GraphManager, request: WindowRequest?) {
        self.manager = manager
        // A tab is built before its own window takes key, so the active graph
        // is still that of the window it was opened from.
        let root = request?.root ?? GraphManager.rootForNewWindow(
            inheriting: ActiveGraph.shared.actions?.app.store.root)
        self.root = root
        // No alert here: this runs inside a SwiftUI update, where a modal crashes.
        do { self.app = try manager.acquire(root) }
        catch { self.openError = error.localizedDescription }
        self.initialTarget = request?.target
        self.openedSeparately = request != nil
    }

    func openGraph() {
        guard let url = GraphManager.runOpenPanel() else { return }
        do {
            app = try manager.acquire(url)
            openError = nil
            initialTarget = nil
            root = url
            manager.rememberLast(url)
        } catch {
            NSAlert(for: error).runModal()
        }
    }
}

/// The focused window's graph, surfaced to menu commands so File/Edit/View
/// actions target the active window rather than a single global graph.
struct GraphActions {
    let app: AppState
    let openGraph: () -> Void
    let openGraphSettings: () -> Void
}

/// The graph of the most recently activated window.
///
/// `@FocusedValue` is the right answer whenever SwiftUI knows what has focus, but
/// the outline's editor is an AppKit text view: while it holds first responder,
/// SwiftUI publishes *no* focused scene value, so every graph-scoped menu command
/// went disabled — including Undo, which is why `⌘Z` did nothing precisely while
/// you were editing a block. This is the fallback those commands use.
@MainActor
final class ActiveGraph: ObservableObject {
    static let shared = ActiveGraph()
    @Published var actions: GraphActions?
}

struct GraphActionsFocusedKey: FocusedValueKey {
    typealias Value = GraphActions
}

extension FocusedValues {
    var graphActions: GraphActions? {
        get { self[GraphActionsFocusedKey.self] }
        set { self[GraphActionsFocusedKey.self] = newValue }
    }
}

/// Holds back Quit while edits could not be written to disk.
final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static weak var manager: GraphManager?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Self.manager?.confirmQuit() == false ? .terminateCancel : .terminateNow
    }
}

@main
struct KnopoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var preferences: Preferences
    @StateObject private var manager: GraphManager

    init() {
        let preferences = Preferences.standard
        let manager = GraphManager(preferences: preferences)
        _preferences = StateObject(wrappedValue: preferences)
        _manager = StateObject(wrappedValue: manager)
        MainActor.assumeIsolated { AppDelegate.manager = manager }
        // KNOPO_BENCH=1: run the headless perf harness and exit (see Bench.swift).
        MainActor.assumeIsolated { Bench.runIfRequested() }
        MainActor.assumeIsolated { TabShortcuts.install() }
        // SPM executables aren't app bundles; make us a regular GUI app.
        // The app icon comes from the bundle (see scripts/build-app.sh) so the
        // OS can theme it ("Icon & widget style" on macOS 26); we deliberately
        // do NOT override `applicationIconImage` at runtime, which would defeat
        // that theming.
        DispatchQueue.main.async {
            NSApplication.shared.setActivationPolicy(.regular)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }

    var body: some Scene {
        // Each window owns its own graph (a `GraphHandle`); a new window opens
        // the last-used graph, and Open Graph… switches only that window.
        // `as String`: the app's name is a proper noun, not a translatable key.
        WindowGroup("Knopo" as String, for: WindowRequest.self) { request in
            WindowRoot(manager: manager, request: request.wrappedValue)
                // The request sets the starting page. Discard it before scene restoration.
                .onAppear { request.wrappedValue = nil }
        }
        // Open at the remembered size so the window doesn't flash a default
        // size and then resize to the restored frame. (Position is still
        // restored by WindowGeometry.)
        .defaultSize(WindowGeometry.savedFrame()?.size ?? CGSize(width: 1100, height: 720))
        .commands {
            // All graph-scoped actions target whichever window is focused.
            GraphCommands()
            NavigationCommands()
            CommandGroup(replacing: .help) {
                Link("Knopo Help", destination: URL(
                    string: "https://github.com/alkalim/Knopo/blob/main/docs/features.md")!)
                    .keyboardShortcut("?", modifiers: .command)
            }
        }

        Settings {
            GeneralSettingsView()
                .environmentObject(preferences)
        }
    }
}

/// File/Edit/View actions that act on a graph, routed to the focused window's
/// graph via `\.graphActions` (so two windows on different graphs each get
/// their own undo, zoom, etc.).
private struct GraphCommands: Commands {
    @FocusedValue(\.graphActions) private var focusedGraph: GraphActions?
    @ObservedObject private var activeGraph = ActiveGraph.shared
    /// The focused window's graph, or the last activated one when SwiftUI reports
    /// no focus at all (see `ActiveGraph`).
    private var graph: GraphActions? { focusedGraph ?? activeGraph.actions }
    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Tab") {
                guard let current = NSApp.keyWindow,
                      let controller = current.windowController else { return }
                controller.newWindowForTab(nil)
                // Attach the new window if SwiftUI left it separate. Inserting
                // an existing tab again can put tab labels in the wrong order.
                if let added = NSApp.keyWindow, added !== current,
                   current.tabbedWindows?.contains(where: { $0 === added }) != true {
                    current.addTabbedWindow(added, ordered: .above)
                }
            }
            .keyboardShortcut("t", modifiers: .command)
            Button("Open Graph…") { graph?.openGraph() }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(graph == nil)
            Button("Graph Settings…") { graph?.openGraphSettings() }
                .keyboardShortcut(",", modifiers: [.command, .option])
                .disabled(graph == nil)
        }
        CommandGroup(replacing: .undoRedo) {
            Button("Undo") { graph?.app.undo() }
                .keyboardShortcut("z").disabled(graph == nil)
            Button("Redo") { graph?.app.redo() }
                .keyboardShortcut("z", modifiers: [.command, .shift]).disabled(graph == nil)
        }
        CommandGroup(after: .toolbar) {
            Button("Zoom In") { graph?.app.adjustZoom(by: 0.1) }
                .keyboardShortcut("+", modifiers: .command).disabled(graph == nil)
            Button("Zoom Out") { graph?.app.adjustZoom(by: -0.1) }
                .keyboardShortcut("-", modifiers: .command).disabled(graph == nil)
            Button("Actual Size") { graph?.app.resetZoom() }
                .keyboardShortcut("0", modifiers: .command).disabled(graph == nil)
            Divider()
            // Text density: scales line spacing within and between blocks in
            // 10% steps (independent of font zoom).
            Button("Increase Line Spacing") { graph?.app.adjustDensity(by: 0.1) }
                .keyboardShortcut("=", modifiers: [.command, .control]).disabled(graph == nil)
            Button("Decrease Line Spacing") { graph?.app.adjustDensity(by: -0.1) }
                .keyboardShortcut("-", modifiers: [.command, .control]).disabled(graph == nil)
            Button("Reset Line Spacing") { graph?.app.resetDensity() }
                .keyboardShortcut("0", modifiers: [.command, .control]).disabled(graph == nil)
        }
    }
}

/// One window. Owns the window's `GraphHandle` (its current graph); rebuilds the
/// inner view when the window switches graphs, so the Navigator re-binds.
struct WindowRoot: View {
    @StateObject private var handle: GraphHandle

    init(manager: GraphManager, request: WindowRequest?) {
        _handle = StateObject(wrappedValue: GraphHandle(manager: manager, request: request))
    }

    var body: some View {
        let minimum = WindowGeometry.minimumSize(openedSeparately: handle.openedSeparately)
        Group {
            if let app = handle.app {
                GraphView(app: app, initialTarget: handle.initialTarget, openGraph: handle.openGraph)
                    .id(ObjectIdentifier(app))
            } else {
                ContentUnavailableView {
                    Label("Can’t open the graph “\(handle.root.lastPathComponent)”",
                          systemImage: "exclamationmark.triangle")
                } description: {
                    Text(verbatim: handle.openError ?? "")
                } actions: {
                    Button("Open Graph…", action: handle.openGraph)
                }
            }
        }
            .background(WindowGeometry(openedSeparately: handle.openedSeparately))
            .frame(minWidth: handle.openedSeparately ? nil : minimum.width, minHeight: minimum.height)
    }
}

/// The view of a single graph in a window: its own `Navigator`, published as the
/// focused-scene value (along with `graphActions`) for menu commands.
private struct GraphView: View {
    @ObservedObject var app: AppState
    let openGraph: () -> Void
    @StateObject private var nav: Navigator
    @State private var graphSettingsPresented = false

    let initialTarget: NavTarget?

    init(app: AppState, initialTarget: NavTarget?, openGraph: @escaping () -> Void) {
        self.app = app
        self.initialTarget = initialTarget
        self.openGraph = openGraph
        _nav = StateObject(wrappedValue: Navigator(app: app, initialTarget: initialTarget))
    }

    private var actions: GraphActions {
        GraphActions(
            app: app,
            openGraph: openGraph,
            openGraphSettings: { graphSettingsPresented = true })
    }

    var body: some View {
        MainWindow(hideSidebar: initialTarget != nil)
            // Name the scene after the graph: otherwise SwiftUI writes the app's
            // name, which `refreshTabTitle` reads back as this window's graph.
            .navigationTitle(app.store.root.lastPathComponent)
            .environmentObject(app)
            .environmentObject(nav)
            .focusedSceneValue(\.navigator, nav)
            .focusedSceneValue(\.graphActions, actions)
            .background(WindowConfigurator(
                onActivate: { ActiveGraph.shared.actions = actions },
                graphName: app.store.root.lastPathComponent, pageTitle: app.heading(for: nav.current)))
            .sheet(isPresented: $graphSettingsPresented) {
                GraphSettingsView(app: app)
            }
    }
}

/// `⌘1`-`⌘8` select that tab of the focused window's tab group. `⌘9` selects
/// the last one, as in Safari. Key equivalents, not menu items: nine more rows
/// in the Window menu would be clutter.
enum TabShortcuts {
    /// The tab a digit selects, or nil if there is none. Nil lets the key
    /// through to whatever else is bound to it.
    static func tabIndex(forDigit digit: Int, tabCount: Int) -> Int? {
        guard (1...9).contains(digit), tabCount > 1 else { return nil }
        let index = digit == 9 ? tabCount - 1 : digit - 1
        return index < tabCount ? index : nil
    }

    static func install() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // The handled flag, not the event, crosses back out: `NSEvent` is
            // not `Sendable`.
            let handled = MainActor.assumeIsolated { select(for: event) }
            return handled ? nil : event
        }
    }

    /// The digit of a plain `⌘`-digit event, else nil. `⌃⌘0` is line spacing
    /// and `⇧⌘1` is something else; both must reach their own commands.
    static func digit(for event: NSEvent) -> Int? {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
        else { return nil }
        return event.charactersIgnoringModifiers.flatMap { Int($0) }
    }

    /// Selects the tab the event asks for. Returns true if it used the event.
    private static func select(for event: NSEvent) -> Bool {
        guard let digit = digit(for: event),
              let group = NSApp.keyWindow?.tabGroup,
              let index = tabIndex(forDigit: digit, tabCount: group.windows.count)
        else { return false }
        group.selectedWindow = group.windows[index]
        return true
    }
}

/// Reports when the SwiftUI view enters its window.
private final class WindowHookView: NSView {
    var onWindow: ((NSWindow) -> Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { onWindow?(window) }
    }
}

/// Keeps window placement tied to the window even when its graph changes.
struct WindowGeometry: NSViewRepresentable {
    let openedSeparately: Bool
    static let mainFrameKey = "KnopoMainWindowFrame"
    static let separateFrameKey = "KnopoSeparateWindowFrame"

    static func minimumSize(openedSeparately: Bool) -> NSSize {
        NSSize(width: openedSeparately ? MainWindow.mainMinWidth : 900, height: 560)
    }

    /// The last saved window frame, if present, valid, and on an attached
    /// screen. Used both to restore the frame and to seed the WindowGroup's
    /// default size so the window opens at the remembered size (no resize flash).
    static func savedFrame(forKey frameKey: String = mainFrameKey) -> NSRect? {
        guard let saved = UserDefaults.standard.string(forKey: frameKey) else { return nil }
        let rect = NSRectFromString(saved)
        guard rect.width >= 200, rect.height >= 200,
              NSScreen.screens.contains(where: { $0.visibleFrame.intersects(rect) })
        else { return nil }
        return rect
    }

    func makeNSView(context: Context) -> FrameView {
        let view = FrameView()
        view.openedSeparately = openedSeparately
        return view
    }

    func updateNSView(_ view: FrameView, context: Context) {}

    final class FrameView: NSView {
        private static let separateWindows = NSHashTable<NSWindow>.weakObjects()
        var openedSeparately = false
        private var frameKey: String { openedSeparately ? separateFrameKey : mainFrameKey }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return }

            window.minSize = WindowGeometry.minimumSize(openedSeparately: openedSeparately)
            window.tabbingIdentifier = "knopo"
            if openedSeparately {
                Self.separateWindows.add(window)
                // Opt out of automatic grouping for the first presentation only.
                window.tabbingMode = .disallowed
                DispatchQueue.main.async { window.tabbingMode = .preferred }
            } else {
                window.tabbingMode = .preferred
            }

            if let rect = WindowGeometry.savedFrame(forKey: frameKey) {
                window.setFrame(rect, display: false)
            } else if openedSeparately {
                window.setContentSize(NSSize(width: 900, height: 600))
                window.center()
            }
            for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                         NSWindow.didEndLiveResizeNotification] {
                center.addObserver(self, selector: #selector(saveFrame), name: name, object: window)
            }
        }

        @objc private func saveFrame(_ notification: Notification) {
            guard let window, window.isVisible, !window.isMiniaturized,
                  !window.styleMask.contains(.fullScreen) else { return }
            if window.inLiveResize && notification.name != NSWindow.didEndLiveResizeNotification { return }
            if let selected = window.tabGroup?.selectedWindow, selected !== window { return }
            // All tabs share the frame of the window that contains them.
            let hasSeparateTab = window.tabbedWindows?.contains(where: Self.separateWindows.contains) == true
            UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: hasSeparateTab ? separateFrameKey : frameKey)
        }
    }
}

struct WindowConfigurator: NSViewRepresentable {
    /// Called when this window becomes key (and once when it is first set up), so
    /// menu commands can target the graph you're actually working in.
    let onActivate: () -> Void
    let graphName: String
    let pageTitle: String
    /// Posted when a window's graph/page changes or a window closes, so every
    /// tab re-decides whether to graph-qualify its title.
    private static let windowsChanged = Notification.Name("knopoWindowsChanged")

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var configured = false
        var observers: [NSObjectProtocol] = []
        /// Re-hides the titlebar. Released with this coordinator.
        weak var window: NSWindow?
        var graphName = ""
        var pageTitle = ""
        deinit { observers.forEach(NotificationCenter.default.removeObserver) }

        /// The tab label is just the page — unless this window's tab group mixes
        /// graphs, in which case prepend the graph name so tabs from different
        /// graphs ("Journal | Journal") are distinguishable.
        func refreshTabTitle() {
            guard let window else { return }
            let siblings = window.tabGroup?.windows ?? [window]
            // Read the graph name live from the window title rather than the
            // captured `graphName`: after a graph switch this coordinator may
            // linger, but the stable window already carries the current graph.
            let graph = window.title
            let mixed = Set(siblings.map(\.title)).count > 1
            window.tab.title = mixed ? "\(graph) — \(pageTitle)" : pageTitle
        }
    }

    func makeNSView(context: Context) -> NSView {
        // Install observers as soon as this view enters the window.
        let view = WindowHookView()
        let coordinator = context.coordinator
        view.onWindow = { [self] window in configure(window, coordinator) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let c = context.coordinator
        let changed = c.graphName != graphName || c.pageTitle != pageTitle
        c.graphName = graphName
        c.pageTitle = pageTitle
        // Defer until SwiftUI has attached the representable to its window.
        DispatchQueue.main.async {
            configure(nsView.window, c)
            if nsView.window?.title != graphName {
                nsView.window?.title = graphName
            }
            c.refreshTabTitle()
            // Our change may flip a sibling tab's mixed state too.
            if changed { NotificationCenter.default.post(name: Self.windowsChanged, object: nil) }
        }
    }

    /// Observe this window while it shows the current graph.
    private func configure(_ window: NSWindow?, _ coordinator: Coordinator) {
        guard let window, !coordinator.configured else { return }
        coordinator.configured = true
        coordinator.window = window
        window.title = graphName
        // Menu commands target the graph of whichever window is active. Set it
        // now (this window may already be key) and on every activation after.
        onActivate()
        coordinator.observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
        ) { [onActivate] _ in
            MainActor.assumeIsolated { onActivate() }
        })
        // Re-qualify our title when any window changes graph/page…
        coordinator.observers.append(NotificationCenter.default.addObserver(
            forName: Self.windowsChanged, object: nil, queue: .main) { [weak coordinator] _ in
                coordinator?.refreshTabTitle()
            })
        // …and when a tab closes (the group may no longer be mixed).
        coordinator.observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                NotificationCenter.default.post(name: Self.windowsChanged, object: nil)
            })
        // Moving a tab out to its own window (drag or "Move Tab to New Window")
        // has no tab-group-changed notification, but it does make a window key —
        // so re-evaluate on any key change to drop a now-stale prefix.
        coordinator.observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak coordinator] _ in
                coordinator?.refreshTabTitle()
            })
    }
}

/// Back/Forward/Search/Today, routed to whichever window is focused.
private struct NavigationCommands: Commands {
    @FocusedValue(\.navigator) private var nav: Navigator?

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            // Target the key window while the editor owns first responder.
            // SwiftUI has no focused navigator value then.
            Button("Toggle Sidebar") {
                SidebarTransition.toggle(in: NSApp.keyWindow, preferences: .standard)
            }
            .keyboardShortcut("s", modifiers: [.control, .command])
            Divider()
            Button("Back") { nav?.goBack() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(nav == nil)
            Button("Forward") { nav?.goForward() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(nav == nil)
            Divider()
            Button("Today's Journal") { nav?.goToJournal() }
                .keyboardShortcut("j", modifiers: .command)
                .disabled(nav == nil)
            Button("Search") { nav?.searchPresented = true }
                .keyboardShortcut("k")
                .disabled(nav == nil)
            Divider()
            Button("Find in Page") { nav?.openFind() }
                .keyboardShortcut("f")
                .disabled(nav == nil)
            Button("Find Next") { nav?.findNext() }
                .keyboardShortcut("g")
                .disabled(nav?.findActive != true)
            Button("Find Previous") { nav?.findPrevious() }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(nav?.findActive != true)
            Divider()
            Button("Close All Right Panes") { nav?.closeAllRightPanes() }
                .disabled(nav?.rightPanes.isEmpty ?? true)
        }
    }
}
