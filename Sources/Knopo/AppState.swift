import SwiftUI
import Combine
import KnopoCore

/// The shared, per-graph model: one open graph, its index, undo, and debounced
/// saves. Navigation (current page, history, panes, search) is *not* here — it
/// lives in `Navigator`, one per window/tab, so tabs are independent views of
/// this one graph.
@MainActor
final class AppState: ObservableObject {
    let store: GraphStore
    let preferences: Preferences

    /// Bumped whenever index/page data changes so derived views refetch.
    @Published var dataVersion = 0
    /// Incremented when the underlying graph is replaced, so each window's
    /// Navigator can reset its navigation state.
    @Published var graphGeneration = 0
    /// Nil until the background semantic model starts; then tracks its
    /// rebuildable, per-block cache progress for Related/search UI.
    @Published private(set) var embeddingIndexStatus: EmbeddingIndexStatus?
    /// Refresh Related when the index first becomes available or finishes
    /// a rebuild. Ordinary edits do not warrant another graph scan.
    @Published private(set) var semanticIndexGeneration = 0
    @Published private(set) var semanticUnavailableReason: String?
    /// Shared by every All Pages view for this graph and persisted in config.
    @Published private(set) var allPagesCollapsedSections: Set<String> = []

    private var preferenceObservers: Set<AnyCancellable> = []
    var sourceNumberingCache: [String: SourceNumbering.Cached] = [:]

    private var watcher: FileWatcher?
    private let pageSaveQueue = DispatchQueue(
        label: "io.knopo.page-save", qos: .utility)
    private var pendingSaves: [String: DispatchWorkItem] = [:]
    private var pendingCeilings: [String: DispatchWorkItem] = [:]
    let saveDebounce: TimeInterval
    let saveCeiling: TimeInterval
    private var dirtySaveNames: [String: String] = [:]
    private var saveGenerations: [String: UInt64] = [:]
    private var internallySavedStamps: [String: CacheDB.FileStamp] = [:]
    private let localAI: OnDeviceAIService
    private var modelObservation: AnyCancellable?
    private var embeddingModel: E5Encoder?
    private var embeddingBackfillTask: Task<Void, Never>?
    private var embeddingBackfillGeneration = 0

    // Memoized journal-home day list (see `journalDays()`): rebuilt only when
    // the day *set* changes, not on every content edit.
    private var journalDayCache: [String] = []
    private var journalDaySignature = ""
    private var journalCacheToday = ""

    // The calendar day the UI is treating as today (see `checkDayRollover`).
    private var currentDay = JournalDate.today().pageName
    private var dayRollover: DispatchWorkItem?
    private var dayObservers: [NSObjectProtocol] = []

    // Global undo (SPEC §13): snapshots of whole-page states; a multi-page
    // operation (rename) is one entry.
    private static let undoLimit = 200

    struct UndoEntry {
        var label: String
        var before: [PageDocument]
        var after: [PageDocument]
        var editor: OutlineEditorUndo? = nil
        var typingSession: UUID? = nil
        var merge: PageMerge? = nil
    }
    private var undoStack: [UndoEntry] = []
    private var redoStack: [UndoEntry] = []

    /// Records pending edits from the focused block.
    /// Undo closes pending typing before popping the newest entry.
    /// Registered by whichever outline holds focus; a stale registration is
    /// harmless, since closing a session with no open session does nothing.
    var closePendingEdit: (() -> Void)?
    weak var activeMetadataSession: PagePropertyEditSession?
    var metadataDrafts: [String: PagePropertyDraft] = [:]
    weak var focusedOutline: OutlineEditorController?

    /// Quiet period after the last keystroke before a page is written, and the
    /// longest a page may stay unwritten while editing continues (SPEC §9.3).
    /// The debounce alone has no ceiling — each keystroke pushes it back — so
    /// steady typing could defer a save indefinitely; and typing just slower than
    /// the debounce used to write and reindex the page on *every* character.
    /// Overridable so tests don't have to sleep for seconds.
    convenience init(
        store: GraphStore,
        saveDebounce: TimeInterval = 2,
        saveCeiling: TimeInterval = 10
    ) {
        self.init(
            store: store, preferences: .standard,
            saveDebounce: saveDebounce, saveCeiling: saveCeiling)
    }

    init(
        store: GraphStore,
        preferences: Preferences,
        saveDebounce: TimeInterval = 2,
        saveCeiling: TimeInterval = 10
    ) {
        self.store = store
        self.preferences = preferences
        self.saveDebounce = saveDebounce
        self.saveCeiling = saveCeiling
        self.localAI = OnDeviceAIService(cache: store.cache)
        allPagesCollapsedSections = Set(store.config.allPagesCollapsedSections)
        preferences.$renderRevision
            .dropFirst()
            .sink { [weak self] _ in self?.dataVersion += 1 }
            .store(in: &preferenceObservers)
        // Animation changes refresh the UI without invalidating document renders.
        preferences.$animationsEnabled
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &preferenceObservers)
        store.onExternalChange = { [weak self] _ in
            self?.dataVersion += 1
            self?.restartEmbeddingBackfillIfStarted()
        }
        let watcher = FileWatcher(
            paths: [store.pagesDir.path, store.journalsDir.path]
        ) { [weak self] changedPaths in
            guard let self else { return }
            guard self.containsExternalFileChange(changedPaths) else { return }
            // No dataVersion bump here: our own debounced saves trigger this
            // watcher too, and a bump re-renders every visible view. Real
            // external changes bump via `onExternalChange` above.
            _ = try? self.store.handleExternalChanges()
        }
        watcher.start()
        self.watcher = watcher
        startDayRolloverWatch()
    }

    /// Called before this graph session is replaced (File → Open Graph…):
    /// flush unsaved edits and stop watching the old directory.
    func shutdown() {
        flushPendingSaves()
        modelObservation = nil
        embeddingModel = nil
        embeddingBackfillGeneration += 1
        embeddingBackfillTask?.cancel()
        embeddingBackfillTask = nil
        watcher?.stop()
        watcher = nil
        dayRollover?.cancel()
        dayRollover = nil
        dayObservers.forEach(NotificationCenter.default.removeObserver)
        dayObservers = []
    }

    // MARK: - On-device AI

    /// The publisher also delivers the current state to graphs opened after
    /// the download finished. Until verification succeeds, search uses FTS.
    func startLocalAI(download: E5Download) {
        guard modelObservation == nil else { return }
        modelObservation = download.$state.first { $0 == .installed }
            .sink { [weak self, encoder = download.encoder] _ in
                self?.embeddingModel = encoder
                self?.restartEmbeddingBackfillIfStarted()
            }
    }

    private func restartEmbeddingBackfillIfStarted() {
        guard let embeddingModel else { return }
        embeddingBackfillTask?.cancel()
        embeddingBackfillGeneration += 1
        let generation = embeddingBackfillGeneration
        let service = localAI
        semanticUnavailableReason = nil
        embeddingBackfillTask = Task { [weak self] in
            let unavailableReason = await service.backfill(using: embeddingModel) { [weak self] status in
                guard let self, self.embeddingBackfillGeneration == generation,
                      self.embeddingIndexStatus != status else { return }
                let wasIncomplete = self.embeddingIndexStatus?.isComplete != true
                // Only initial indexing and explicit rebuilds refresh all open pages.
                if !wasIncomplete, !status.isComplete { return }
                self.embeddingIndexStatus = status
                if wasIncomplete, status.isComplete { self.semanticIndexGeneration += 1 }
            }
            guard let self, self.embeddingBackfillGeneration == generation else { return }
            self.semanticUnavailableReason = unavailableReason
            self.embeddingBackfillTask = nil
        }
    }

    func retrieve(_ query: String) async -> [SearchHit] {
        await localAI.retrieve(query)
    }

    func related(
        toPageNamed name: String, blockID: UUID? = nil, limit: Int = 6
    ) async -> [SemanticHit] {
        guard !Task.isCancelled else { return [] }
        // Page queries read indexed text. Zoomed blocks already use live text.
        if blockID == nil, dirtySaveNames[PageName.key(name)] != nil {
            flushPendingSave(forPage: name)
        }
        let blockText = blockID.flatMap { store.resolveBlock($0)?.block.content }
        return await localAI.related(
            toPageKey: PageName.key(name), blockID: blockID,
            blockText: blockText, limit: limit)
    }

    func askAvailability() async -> AskAvailability {
        await localAI.askAvailability()
    }

    func answerNotesQuestion(
        _ question: String, phase: @MainActor @escaping @Sendable (AskPhase) -> Void = { _ in }
    ) async throws -> GroundedAnswer {
        let requestID = String(UUID().uuidString.prefix(8)).lowercased()
        let submittedAt = AIPerformanceLog.now()
        AIPerformanceLog.emit(
            requestID: requestID, event: "request.submitted",
            fields: ["question_utf8=\(question.utf8.count)"])
        return try await localAI.answer(
            question, requestID: requestID, submittedAt: submittedAt, phase: phase)
    }

    // MARK: - Day rollover

    /// Keeps journal home on the real calendar day while the app stays open: at
    /// midnight the feed must gain a fresh day for the new today and push the
    /// finished one down (SPEC §10). Nothing else notices — no file changes at
    /// the rollover — so the day boundary is watched explicitly.
    private func startDayRolloverWatch() {
        scheduleDayRollover()
        // Backstops for the scheduled check: a clock or time-zone change (which
        // moves midnight), and returning to the app — e.g. after the Mac slept
        // through the boundary.
        for name in [Notification.Name.NSCalendarDayChanged,
                     NSApplication.didBecomeActiveNotification] {
            dayObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkDayRollover() }
            })
        }
    }

    /// Arms a check just after the next local midnight, then re-arms from there.
    private func scheduleDayRollover() {
        dayRollover?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.checkDayRollover()
                self?.scheduleDayRollover()
            }
        }
        dayRollover = work
        // A wall-clock deadline (not `.now() + interval`, which stalls while the
        // machine sleeps), one second past midnight so the day has really turned.
        DispatchQueue.main.asyncAfter(
            wallDeadline: .now() + Self.secondsUntilNextDay() + 1, execute: work
        )
    }

    /// Re-renders journal home when the calendar day has turned. Pending edits
    /// are flushed first: the day just ended stays in the feed only while the
    /// index knows it has blocks, and a debounced save may still be in flight.
    /// `journalDays()` rebuilds itself on a new today; it just needs re-asking.
    func checkDayRollover(now: Date = Date()) {
        let today = JournalDate(date: now).pageName
        guard today != currentDay else { return }
        currentDay = today
        flushPendingSaves()
        dataVersion += 1
    }

    /// Seconds from `now` to the next local midnight. Uses calendar arithmetic,
    /// so DST shifts (including regions where midnight itself is skipped) give a
    /// real boundary rather than a fixed 24 h step.
    static func secondsUntilNextDay(from now: Date = Date()) -> TimeInterval {
        let midnight = Calendar.current.nextDate(
            after: now,
            matching: DateComponents(hour: 0, minute: 0, second: 0),
            matchingPolicy: .nextTime
        )
        // No match should be impossible; fall back to an hourly re-check.
        guard let midnight else { return 3600 }
        return max(1, midnight.timeIntervalSince(now))
    }

    /// Resolves a block target (empty page name + zoom id) to its page, via the
    /// index. Used by per-window navigation.
    func resolvePageName(forZoom id: UUID) -> String? {
        store.resolveBlock(id)?.pageName
    }

    func recordVisit(toPageNamed name: String) {
        try? store.cache.recordVisit(pageKey: PageName.key(name))
        dataVersion += 1
    }

    // MARK: - Documents and editing

    func document(for name: String) -> PageDocument {
        store.page(named: name)
    }

    /// Applies page metadata to the latest document so concurrent block edits survive.
    @discardableResult
    func commitPagePreamble(_ preamble: String, for name: String, expected: String) -> Bool {
        closePendingEdit?()
        var doc = document(for: name)
        guard doc.preamble == expected else { return false }
        guard doc.preamble != preamble else { return true }
        doc.preamble = preamble
        commit(doc, undoLabel: L("Edit Page Properties"), numberingChanged: false)
        closePendingEdit?()
        dataVersion += 1
        return true
    }

    /// Commits an edited document: updates memory, schedules the save
    /// (`saveDebounce`, bounded by `saveCeiling` — SPEC §9.3), and records undo
    /// state.
    func commit(_ doc: PageDocument, undoLabel: String? = nil, numberingChanged: Bool = true) {
        if let undoLabel {
            let before = store.page(named: doc.name)
            pushUndo(UndoEntry(label: undoLabel, before: [before], after: [doc]))
        }
        store.updatePage(doc, numberingChanged: numberingChanged)
        scheduleSave(doc.name)
    }

    /// Commits an action with its original document and editor state.
    func commit(_ doc: PageDocument, undoLabel: String, before: PageDocument,
                editor: OutlineEditorUndo? = nil, numberingChanged: Bool = true,
                replacingTyping session: UUID? = nil) {
        if let session, let start = typingStartIndex(for: session) {
            undoStack.removeSubrange(start...)
        }
        pushUndo(UndoEntry(label: undoLabel, before: [before], after: [doc], editor: editor))
        store.updatePage(doc, numberingChanged: numberingChanged)
        scheduleSave(doc.name)
    }

    /// Serializes this synchronous cross-page write behind any debounced edits.
    /// Otherwise an older queued snapshot of the same page could land after the
    /// newly persisted `id::` property and remove it again.
    func persistBlockID(_ id: UUID, inPageNamed name: String) throws {
        flushPendingSaves()
        try store.persistBlockID(id, inPageNamed: name)
        let document = store.page(named: name)
        recordInternalSave(
            of: document, stamp: GraphStore.stamp(of: store.fileURL(forPageNamed: name)))
    }

    /// Save the source task immediately so queries reflect its new state.
    func applyTaskAction(_ action: TaskAction, to blockID: UUID) {
        guard let resolved = store.resolveBlock(blockID),
              let current = resolved.block.todoState,
              let next = action.nextState(from: current) else { return }
        var doc = document(for: resolved.pageName)
        guard let path = doc.blocks.path(to: resolved.block.id) else { return }
        closePendingEdit?()
        doc.blocks.update(at: path) { $0.setTodoState(next) }
        let label = switch next {
        case .todo: "Mark Todo"
        case .done: "Mark Done"
        case .cancelled: L("Cancel Task")
        }
        commit(doc, undoLabel: label)
        focusedOutline?.rebaseEditSession()
        flushPendingSave(forPage: doc.name)
    }


    private func scheduleSave(_ name: String) {
        let key = PageName.key(name)
        saveGenerations[key] = saveGenerations[key, default: 0] &+ 1
        dirtySaveNames[key] = name
        pendingSaves[key]?.cancel()
        let debounced = DispatchWorkItem { [weak self] in
            self?.performScheduledSave(key: key)
        }
        pendingSaves[key] = debounced
        DispatchQueue.main.asyncAfter(
            deadline: .now() + saveDebounce, execute: debounced)
        // Scheduled once per dirty run and never pushed back, so the wait is
        // bounded no matter how long typing continues.
        guard pendingCeilings[key] == nil else { return }
        let ceiling = DispatchWorkItem { [weak self] in
            self?.performScheduledSave(key: key)
        }
        pendingCeilings[key] = ceiling
        DispatchQueue.main.asyncAfter(
            deadline: .now() + saveCeiling, execute: ceiling)
    }

    /// Whichever of the two timers fires first saves the page's current state and
    /// stands the other down.
    private func performScheduledSave(key: String) {
        pendingSaves[key]?.cancel()
        pendingSaves[key] = nil
        pendingCeilings[key]?.cancel()
        pendingCeilings[key] = nil
        guard let name = dirtySaveNames[key] else { return }
        enqueuePageSave(
            named: name, key: key, generation: saveGenerations[key, default: 0])
    }

    private func enqueuePageSave(named name: String, key: String, generation: UInt64) {
        guard let snapshot = store.pageSaveSnapshot(named: name) else {
            // A file-less empty stub has nothing to persist.
            dirtySaveNames[key] = nil
            return
        }
        let persistence = store.pagePersistence
        pageSaveQueue.async { [weak self] in
            let result = Result { try persistence.persist(snapshot) }
            DispatchQueue.main.async {
                self?.completePageSave(
                    snapshot, key: key, generation: generation, result: result)
            }
        }
    }

    private func completePageSave(
        _ snapshot: GraphStore.PageSaveSnapshot,
        key: String,
        generation: UInt64,
        result: Result<CacheDB.FileStamp?, Error>
    ) {
        guard case .success(let stamp) = result else { return }
        // Record the stamp even when a newer edit superseded this snapshot: the
        // write still happened, and its FSEvent is still ours. Skipping it here
        // made every superseded save — common while typing — look external and
        // pay for a whole-graph scan that finds nothing.
        recordInternalSave(of: snapshot.document, stamp: stamp)
        let isCurrent = store.finishPageSave(snapshot)
        guard dirtySaveNames[key] != nil,
              saveGenerations[key] == generation,
              isCurrent else { return }
        dirtySaveNames[key] = nil
        dataVersion += 1
        restartEmbeddingBackfillIfStarted()
    }

    /// Saves one page now and drops its pending debounce — used when a change
    /// must hit the index immediately (a TODO toggle feeding a query re-render).
    private func flushPendingSave(forPage name: String) {
        let key = PageName.key(name)
        flushSaveKeys([key])
    }

    func flushPendingSaves() {
        activeMetadataSession?.saveDraft()
        flushSaveKeys(Set(dirtySaveNames.keys))
    }

    private func flushSaveKeys(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        for key in keys {
            pendingSaves[key]?.cancel()
            pendingSaves[key] = nil
            pendingCeilings[key]?.cancel()
            pendingCeilings[key] = nil
        }
        let jobs = keys.compactMap { key -> (
            key: String, generation: UInt64, snapshot: GraphStore.PageSaveSnapshot
        )? in
            guard let name = dirtySaveNames[key],
                  let snapshot = store.pageSaveSnapshot(named: name) else {
                dirtySaveNames[key] = nil
                return nil
            }
            return (key, saveGenerations[key, default: 0], snapshot)
        }
        let persistence = store.pagePersistence
        let results = pageSaveQueue.sync {
            jobs.map { job in
                (job, Result { try persistence.persist(job.snapshot) })
            }
        }
        var changed = false
        for (job, result) in results {
            guard case .success(let stamp) = result else { continue }
            recordInternalSave(of: job.snapshot.document, stamp: stamp)
            let isCurrent = store.finishPageSave(job.snapshot)
            guard dirtySaveNames[job.key] != nil,
                  saveGenerations[job.key] == job.generation,
                  isCurrent else { continue }
            dirtySaveNames[job.key] = nil
            changed = true
        }
        if changed {
            dataVersion += 1
            restartEmbeddingBackfillIfStarted()
        }
    }

    private func recordInternalSave(
        of document: PageDocument, stamp: CacheDB.FileStamp?
    ) {
        guard let stamp else { return }
        internallySavedStamps[canonicalPath(store.fileURL(forPageNamed: document.name))] = stamp
    }

    /// File writes generate FSEvents too. If every changed Markdown path still
    /// has the exact stamp produced by our writer, a graph scan can only confirm
    /// work that just completed. A differing/missing stamp is an external edit.
    private func containsExternalFileChange(_ paths: Set<String>?) -> Bool {
        guard let paths else { return true }
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard url.pathExtension.lowercased() == "md" else { continue }
            let canonical = canonicalPath(url)
            guard let expected = internallySavedStamps[canonical],
                  GraphStore.stamp(of: url) == expected else {
                internallySavedStamps[canonical] = nil
                return true
            }
        }
        return false
    }

    private func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    // MARK: - Undo / redo

    /// The unbroken run of typing that can be promoted to one page property.
    private func typingStartIndex(for session: UUID) -> Int? {
        guard undoStack.last?.typingSession == session else { return nil }
        return undoStack.lastIndex { $0.typingSession != session }.map { $0 + 1 } ?? 0
    }

    func firstTypingEntry(for session: UUID) -> UndoEntry? {
        typingStartIndex(for: session).map { undoStack[$0] }
    }

    func pushUndo(_ entry: UndoEntry) {
        undoStack.append(entry)
        redoStack.removeAll()
        guard undoStack.count > Self.undoLimit else { return }
        // Keep recent words separate. Combine older words from one typing session
        // before evicting an action such as a block move.
        if let i = undoStack.indices.prefix(Self.undoLimit / 2).first(where: {
            undoStack[$0].typingSession != nil && undoStack[$0].typingSession == undoStack[$0 + 1].typingSession
        }) {
            let oldest = undoStack.remove(at: i)
            undoStack[i].before = oldest.before
            undoStack[i].editor?.before = oldest.editor?.before
        } else {
            undoStack.removeFirst()
        }
    }

    func undo() {
        _ = activeMetadataSession?.finish()
        closePendingEdit?()
        guard let entry = undoStack.last, activeMetadataSession?.canApplyUndo(entry.before) != false else { return }
        guard restoreDocuments(entry, undo: true) else { return }
        undoStack.removeLast()
        redoStack.append(entry)
        restoreEditor(entry.editor, undo: true)
        dataVersion += 1
        restartEmbeddingBackfillIfStarted()
    }

    func redo() {
        _ = activeMetadataSession?.finish()
        closePendingEdit?()
        guard let entry = redoStack.last, activeMetadataSession?.canApplyUndo(entry.after) != false else { return }
        guard restoreDocuments(entry, undo: false) else { return }
        redoStack.removeLast()
        undoStack.append(entry)
        restoreEditor(entry.editor, undo: false)
        dataVersion += 1
        restartEmbeddingBackfillIfStarted()
    }

    private func restoreDocuments(_ entry: UndoEntry, undo: Bool) -> Bool {
        if let merge = entry.merge {
            do {
                try restoreMerge(merge, undo: undo)
            } catch {
                let alert = NSAlert(for: error)
                if error is GraphError {
                    let remainingUndo = String(localized: "You can still undo earlier edits on pages the merge didn’t change.",
                                               comment: "Explains which edits can still be undone after a merge conflict")
                    alert.informativeText = [alert.messageText, remainingUndo].joined(separator: "\n\n")
                    alert.messageText = undo
                        ? String(localized: "Can’t undo this merge", comment: "Merge undo alert title")
                        : String(localized: "Can’t redo this merge", comment: "Merge redo alert title")
                }
                alert.runModal()
                return false
            }
        } else {
            for doc in undo ? entry.before : entry.after {
                store.updatePage(doc)
                scheduleSave(doc.name)
            }
            flushPendingSaves()
        }
        return true
    }

    func restoreMerge(_ merge: PageMerge, undo: Bool) throws {
        try flushMergeInputs()
        do {
            try store.apply(merge, undo: undo)
        } catch let error as GraphError {
            // Older snapshots of either page could overwrite the merged outline.
            // Keep undo available for edits to independent pages.
            let pages = Set(merge.before.map(\.nameKey)).union([merge.source.nameKey])
            func touchesMerge(_ entry: UndoEntry) -> Bool {
                entry.before.contains { pages.contains($0.nameKey) }
                    || entry.after.contains { pages.contains($0.nameKey) }
            }
            undoStack.removeAll(where: touchesMerge)
            redoStack.removeAll(where: touchesMerge)
            throw error
        }
    }

    private func restoreEditor(_ state: OutlineEditorUndo?, undo: Bool) {
        if let state {
            let snapshot = undo ? state.before : state.after
            if let restore = state.restore { restore(snapshot) }
            else { state.owner?.restoreEditing(snapshot, onPage: state.page) }
        }
        focusedOutline?.rebaseEditSession()
    }

    // MARK: - Page operations

    func renamePage(from old: String, to new: String) throws {
        try store.renamePage(from: old, to: new)
        dataVersion += 1
        restartEmbeddingBackfillIfStarted()
    }

    private func flushMergeInputs() throws {
        closePendingEdit?()
        flushPendingSaves()
        // A failed debounced save can leave the backlink index behind the editor.
        for name in Array(dirtySaveNames.values) {
            try store.savePage(named: name)
            dirtySaveNames[PageName.key(name)] = nil
        }
    }

    func mergePage(from old: String, into destination: String) throws {
        try flushMergeInputs()
        let merge = try store.mergePage(from: old, into: destination)
        pushUndo(UndoEntry(label: L("Merge Pages"), before: merge.before + [merge.source],
                           after: merge.after, merge: merge))
        dataVersion += 1
        restartEmbeddingBackfillIfStarted()
    }

    /// Flushes pending edits so the index includes newly typed tags.
    func renameTag(from old: String, to new: String) throws {
        flushPendingSaves()
        _ = try store.renameTag(from: old, to: new)
        dataVersion += 1
        restartEmbeddingBackfillIfStarted()
    }

    func deletePage(named name: String) throws {
        try store.deletePage(named: name)
        dataVersion += 1
    }

    func toggleFavourite(_ name: String) {
        try? store.updateConfig { $0.toggleFavourite(name) }
        dataVersion += 1
    }

    func toggleFavouriteTag(_ tag: String) {
        try? store.updateConfig { $0.toggleFavouriteTag(tag) }
        dataVersion += 1
    }

    func moveFavourites(_ visible: [Favourite], from: IndexSet, to: Int) throws {
        var reordered = visible
        reordered.move(fromOffsets: from, toOffset: to)
        let shown = Set(visible)
        try store.updateConfig { config in
            let hidden = config.orderedFavourites.filter { !shown.contains($0) }
            config.orderedFavourites = reordered + hidden
        }
        dataVersion += 1
    }

    // MARK: - Graph display settings

    var journalDateFormat: JournalDateFormat { preferences.defaultDateFormat }

    func displayTitle(for pageName: String) -> String {
        JournalDate(pageName: pageName)?.displayName(using: journalDateFormat) ?? pageName
    }

    func displayTitle(for document: PageDocument) -> String {
        document.displayTitle(using: journalDateFormat)
    }

    func heading(for target: NavTarget) -> String {
        switch target {
        case .page(let name, _): return displayTitle(for: document(for: name))
        case .tag(let tag): return "#\(tag)"
        case .journalHome: return SectionName.journal
        case .allPages: return SectionName.allPages
        }
    }

    func rebuildIndex() async throws {
        closePendingEdit?()
        flushPendingSaves()
        let maintenance = store.indexMaintenance
        let onDisk = try await withCheckedThrowingContinuation { continuation in
            pageSaveQueue.async {
                continuation.resume(with: Result { try maintenance.rebuild() })
            }
        }
        store.pruneStaleFavourites(onDisk: onDisk)
        dataVersion += 1
        embeddingIndexStatus = nil
        restartEmbeddingBackfillIfStarted()
    }

    // MARK: - Content zoom (Cmd +/−/0)

    /// Bumping `dataVersion` makes every open outline (main view + panes) notice
    /// the new `BlockRenderer.zoom` and re-render at the new size.
    func adjustZoom(by step: CGFloat) {
        preferences.zoom += step
    }

    func resetZoom() {
        preferences.zoom = 1
    }

    /// Text density (View ▸ Line Spacing): scales the vertical breathing room
    /// within and between blocks in 10% steps. Like zoom, a `dataVersion` bump
    /// makes every open outline re-render and re-measure at the new spacing.
    func adjustDensity(by step: CGFloat) {
        preferences.density += step
    }

    func resetDensity() {
        preferences.density = 1
    }

    // MARK: - Persisted view layout (SPEC §12)

    func toggleAllPagesSection(_ encoded: String) {
        var collapsed = allPagesCollapsedSections
        if collapsed.contains(encoded) {
            collapsed.remove(encoded)
        } else {
            collapsed.insert(encoded)
        }
        allPagesCollapsedSections = collapsed
        try? store.updateConfig {
            $0.allPagesCollapsedSections = collapsed.sorted()
        }
    }

    /// Encoded open panes, persisted per graph. No `dataVersion` bump — this is
    /// pure layout, not graph data, so it shouldn't trigger view rebuilds.
    func persistRightPanes(_ encoded: [String]) {
        try? store.updateConfig { $0.rightPanes = encoded }
    }

    func persistRightPaneFraction(_ fraction: CGFloat?) {
        try? store.updateConfig { $0.rightPaneFraction = fraction.map(Double.init) }
    }

    // MARK: - Derived lists (sidebar)

    var recents: [String] {
        let keys = (try? store.cache.recentPageKeys()) ?? []
        return keys.compactMap { key in
            (try? store.cache.page(key: key))?.displayName
                ?? (JournalDate(pageName: key) != nil ? key : nil)
        }
    }

    var allTags: [(tag: String, count: Int)] {
        (try? store.cache.allTags()) ?? []
    }

    /// Journal home days: today and existing non-empty days, newest first
    /// (SPEC §10). Memoized — the (relatively expensive) `journalPages()`
    /// scan runs only when the day *set* changes (a day added, deleted, or
    /// crossing empty↔non-empty), detected via a cheap signature, rather than on
    /// every keystroke. Also rebuilds when the calendar day rolls over.
    func journalDays(today: String = JournalDate.today().pageName) -> [String] {
        let signature = (try? store.cache.journalDaySignature()) ?? "?"
        if signature != journalDaySignature || today != journalCacheToday {
            journalDaySignature = signature
            journalCacheToday = today
            var names = [today]
            let existing = (try? store.cache.journalDaysWithContent()) ?? []
            for key in existing where key != today {
                names.append(key)
            }
            journalDayCache = names.sorted(by: >)
        }
        return journalDayCache
    }

    func allPages() -> [PageListing] {
        var listings = (try? store.cache.allPages()) ?? []
        let stubNames = (try? store.cache.stubPageNames()) ?? []
        listings += stubNames.map {
            PageListing(nameKey: PageName.key($0), displayName: $0, isJournal: false,
                        journalDate: nil, fileExists: false, blockCount: 0)
        }
        // A canonical date key is the source of truth for journal identity.
        // Normalize every listing, including cached file-less rows left from
        // earlier in the session, rather than trusting its origin's metadata.
        for index in listings.indices {
            guard let journalDate = JournalDate(pageName: listings[index].nameKey) else { continue }
            listings[index].isJournal = true
            listings[index].journalDate = journalDate.pageName
        }
        return listings.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    func pageExists(named name: String) -> Bool {
        (try? store.cache.hasPage(named: name)) ?? false
    }

    /// Fuzzy page-name match for `[[` autocomplete and Cmd+K, ordered by
    /// recency of access (SPEC §6.1).
    func pageNames(matching query: String) -> [String] {
        let listings = allPages() + (query.isEmpty ? [] : ((try? store.cache.aliasListings()) ?? []))
        let recentKeys = (try? store.cache.recentPageKeys()) ?? []
        // SQLite can store Unicode spellings that Swift treats as equal keys.
        // Keep the newest visit when those keys coincide.
        let recencyRank: [String: Int] = Dictionary(
            recentKeys.enumerated().map { ($1, $0) }, uniquingKeysWith: min
        )
        func recency(_ key: String) -> Int { recencyRank[key] ?? Int.max }
        if query.isEmpty {
            return listings.sorted { a, b in
                let ra = recency(a.nameKey), rb = recency(b.nameKey)
                return ra != rb ? ra < rb
                    : a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
            }.map(\.displayName)
        }
        // Rank by match closeness first (exact → prefix → substring → loose
        // subsequence). Within a tier, created regular pages rank above journal
        // days and stubs (uncreated pages a link merely points at), so typing
        // "[[Mar" surfaces Marina/Marine/Mars ahead of a wall of date pages
        // (e.g. `[[Mar 1st, 2026]]` stubs from an unconverted Logseq import).
        // Then recency, then alphabetically.
        func demoted(_ l: PageListing) -> Bool { l.isJournal || !l.fileExists }
        let dateKey = JournalDate(pageName: query)?.pageName
        return listings.compactMap { l in
            let sameDate = dateKey != nil && l.nameKey == dateKey && PageName.key(l.displayName) == dateKey
            let tier = sameDate ? 0 : matchTier(query: query, in: l.displayName)
            return tier.map { (l, $0) }
        }
            .sorted { a, b in
                if a.1 != b.1 { return a.1 < b.1 }
                if demoted(a.0) != demoted(b.0) { return !demoted(a.0) }
                let ra = recency(a.0.nameKey), rb = recency(b.0.nameKey)
                if ra != rb { return ra < rb }
                return a.0.displayName.localizedCaseInsensitiveCompare(b.0.displayName) == .orderedAscending
            }
            .map(\.0.displayName)
    }
}

/// Fold case and accents for page-name search. This matches block search with FTS5's
/// `remove_diacritics 2`, so `cafe` also finds the page named Café.
func searchFolded(_ text: String) -> String {
    // Folding costs ~5x lowercasing, and page names are usually plain ASCII,
    // where the two agree. This is on every row of every keystroke.
    guard text.utf8.contains(where: { $0 >= 0x80 }) else { return text.lowercased() }
    return text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
}

/// Match ranks are 0 for exact, 1 for prefix, 2 for substring, and 3 for subsequence.
/// Returns nil if none match.
func matchTier(query: String, in candidate: String) -> Int? {
    let q = searchFolded(query), c = searchFolded(candidate)
    if c == q { return 0 }
    if c.hasPrefix(q) { return 1 }
    if c.contains(q) { return 2 }
    return fuzzySubsequence(query: q, in: c) ? 3 : nil
}

/// Subsequence fuzzy match, case- and accent-insensitive.
func fuzzyMatch(query: String, in candidate: String) -> Bool {
    fuzzySubsequence(query: searchFolded(query), in: searchFolded(candidate))
}

/// The subsequence test itself, on already-folded input.
private func fuzzySubsequence(query q: String, in c: String) -> Bool {
    var qi = q.startIndex
    for ch in c {
        guard qi < q.endIndex else { return true }
        if ch == q[qi] { qi = q.index(after: qi) }
    }
    return qi == q.endIndex
}
