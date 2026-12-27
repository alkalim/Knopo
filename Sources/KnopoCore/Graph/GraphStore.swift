import CryptoKit
import Foundation

/// English is the library's default; the app localizes these cases at its own
/// boundary (`NSAlert(for:)`), so the engine never reads `Bundle.main`.
public enum GraphError: LocalizedError {
    case invalidPageName(String)
    case pageAlreadyExists(String)
    case pageNotFound(String)
    case pageChanged(String)
    case pageUnreadable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPageName(let n): return "Invalid page name: “\(n)”"
        case .pageAlreadyExists(let n): return "A page named “\(n)” already exists"
        case .pageNotFound(let n): return "No page named “\(n)”"
        case .pageChanged(let n): return "The page “\(n)” has changed."
        case .pageUnreadable(let n): return "The file of “\(n)” can’t be read as UTF-8 text."
        }
    }
}

/// A graph: a directory on disk containing all pages of one knowledge base
/// (SPEC §2, §4.1). Owns file IO, the cache index, and config; pages are the
/// source of truth, everything else is derived.
public final class GraphStore {
    /// The sendable, rebuildable portion of a graph. It owns no loaded pages or
    /// authoritative config, so AppState can run maintenance off the main actor.
    public struct IndexMaintenance: Sendable {
        private let root: URL
        private let cache: CacheDB

        fileprivate init(root: URL, cache: CacheDB) {
            self.root = root
            self.cache = cache
        }

        @discardableResult
        public func rebuild() throws -> Set<String> {
            let onDisk = try GraphStore.synchronizeIndexFiles(
                at: root, cache: cache, force: true)
            try cache.setIndexVersion(CacheDB.indexVersion)
            return onDisk
        }

        /// Logical SQLite database size. Unlike filesystem allocation for the
        /// WAL/SHM sidecars, this is stable across equivalent rebuilds.
        public func sizeOnDisk() -> Int64? {
            cache.logicalSize()
        }
    }

    /// Immutable input for page persistence. `revision` ties a completed write
    /// back to the in-memory version it came from, so a slow older save cannot
    /// mark newer edits clean.
    public struct PageSaveSnapshot: Sendable {
        public let document: PageDocument
        fileprivate let revision: UInt64
    }

    /// The thread-safe half of GraphStore persistence. It owns no loaded-page or
    /// configuration state, so AppState can use it from its serial save queue.
    public final class PagePersistence: @unchecked Sendable {
        private let root: URL
        private let cache: CacheDB
        /// Digest of the text last written for each page key, so a save that
        /// serializes to what is already on disk writes nothing. Typing a
        /// character and deleting it again, or any save with no net change,
        /// would otherwise rewrite the whole file and reindex the whole page —
        /// and each rewrite is a new version for file-versioning cloud storage.
        private let writtenLock = NSLock()
        private var writtenDigests: [String: SHA256Digest] = [:]
        /// Files found by a directory search because their names differ from
        /// `PageName.fileName`. Kept so each save does not search again.
        private var foreignFiles: [String: URL] = [:]

        fileprivate init(root: URL, cache: CacheDB) {
            self.root = root
            self.cache = cache
        }

        @discardableResult
        public func persist(
            _ snapshot: PageSaveSnapshot
        ) throws -> CacheDB.FileStamp? {
            var doc = snapshot.document
            let text = PageSerializer.serialize(preamble: doc.preamble, blocks: doc.blocks)
            let directory = doc.isJournal
                ? GraphStore.journalsDir(at: root) : GraphStore.pagesDir(at: root)
            let url = fileURL(forPageNamed: doc.name, in: directory, expected: doc.fileExists)
            let data = Data(text.utf8)
            let digest = SHA256.hash(data: data)

            writtenLock.lock()
            let unchanged = writtenDigests[doc.nameKey] == digest
            writtenLock.unlock()
            // Only trust the digest while the file it describes is still there:
            // a page deleted or restored behind our back must be rewritten.
            if unchanged, let stamp = GraphStore.stamp(of: url) { return stamp }

            try GraphStore.write(data, to: url)
            doc.fileExists = true
            doc.isDirty = false
            let stamp = GraphStore.stamp(of: url)
            try cache.indexPage(doc, stamp: stamp)
            // Only after indexing: a retry of a failed index must not be skipped as unchanged.
            writtenLock.lock()
            writtenDigests[doc.nameKey] = digest
            writtenLock.unlock()
            return stamp
        }

        /// The file to read and write for a page. A file from another tool can
        /// spell the name differently, such as `Salt%26Pepper.md` for
        /// "Salt&Pepper". `expected` says a file should exist, so a missing
        /// canonical name is worth a directory search.
        func fileURL(
            forPageNamed name: String, in directory: URL, expected: @autoclosure () -> Bool
        ) -> URL {
            let fm = FileManager.default
            let url = directory.appendingPathComponent(PageName.fileName(for: name))
            guard !fm.fileExists(atPath: url.path) else { return url }
            let key = PageName.key(name)
            writtenLock.lock()
            let known = foreignFiles[key]
            writtenLock.unlock()
            if let known, fm.fileExists(atPath: known.path) { return known }
            guard expected() else { return url }
            let found = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
                .first { PageName.name(fromFileName: $0.lastPathComponent).map(PageName.key) == key }
            writtenLock.lock()
            foreignFiles[key] = found
            writtenLock.unlock()
            return found ?? url
        }

        /// Forgets a page's digest — after a rename or delete, where the next
        /// write targets a different file (or the same name means something new).
        func forget(pageKey: String) {
            writtenLock.lock()
            writtenDigests[pageKey] = nil
            foreignFiles[pageKey] = nil
            writtenLock.unlock()
        }
    }

    public let root: URL
    public let cache: CacheDB
    public let pagePersistence: PagePersistence
    public private(set) var config: GraphConfig

    /// In-memory documents (parsed on demand). Key = normalized page name.
    private var loaded: [String: PageDocument] = [:]
    private var loadedNumbering: [String: OutlineNumbering.Snapshot] = [:]
    private var loadedRevisions: [String: UInt64] = [:]

    /// Called after pages change on disk behind the app's back (external edits).
    public var onExternalChange: ((Set<String>) -> Void)?

    public var pagesDir: URL { Self.pagesDir(at: root) }
    public var journalsDir: URL { Self.journalsDir(at: root) }
    public var dotDir: URL { root.appendingPathComponent(".knopo", isDirectory: true) }
    public var assetsDir: URL { root.appendingPathComponent("assets", isDirectory: true) }
    public var configURL: URL { dotDir.appendingPathComponent("config.json") }
    public var conflictsDir: URL { dotDir.appendingPathComponent("conflicts", isDirectory: true) }
    public var indexMaintenance: IndexMaintenance {
        IndexMaintenance(root: root, cache: cache)
    }

    public init(root: URL) throws {
        self.root = root
        let fm = FileManager.default
        for dir in [Self.pagesDir(at: root), Self.journalsDir(at: root),
                    root.appendingPathComponent(".knopo", isDirectory: true)] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let index: (cache: CacheDB, onDisk: Set<String>)
        do {
            index = try Self.openIndex(at: root)
        } catch where CacheDB.isDamaged(error) {
            // The cache can be rebuilt from the files. Drop a damaged one and try once more.
            let path = root.appendingPathComponent(".knopo/cache.db").path
            for suffix in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: path + suffix) }
            index = try Self.openIndex(at: root)
        }
        self.cache = index.cache
        self.pagePersistence = PagePersistence(root: root, cache: index.cache)
        self.config = GraphConfig.load(from: root.appendingPathComponent(".knopo/config.json"))
        pruneStaleFavourites(onDisk: index.onDisk)
    }

    /// Opens the cache and brings it up to date with the files.
    private static func openIndex(at root: URL) throws -> (cache: CacheDB, onDisk: Set<String>) {
        let cache = try CacheDB(url: root.appendingPathComponent(".knopo/cache.db"))
        // Parser upgrades scan existing files but only reindex affected pages.
        // Earlier versions changed page identity and need a full rebuild.
        let previousVersion = cache.indexVersion
        let staleIndex = previousVersion != CacheDB.indexVersion
        let repairParsing = (6...12).contains(previousVersion) && CacheDB.indexVersion == 13
        if staleIndex { try cache.repairSearchRows() }
        let onDisk = try synchronizeIndexFiles(at: root, cache: cache,
            force: staleIndex && !repairParsing, parsingVersion: repairParsing ? previousVersion : nil)
        if staleIndex { try cache.setIndexVersion(CacheDB.indexVersion) }
        return (cache, onDisk)
    }

    // MARK: - Index synchronization

    /// Walks pages/ and journals/, (re)indexing files whose (mtime, size)
    /// changed since last indexed, and dropping index rows for deleted files.
    /// With an intact cache this touches no file contents — the <3s cold-start
    /// path (SPEC §14).
    public func synchronizeIndex(force: Bool = false) throws {
        let onDisk = try Self.synchronizeIndexFiles(at: root, cache: cache, force: force)
        pruneStaleFavourites(onDisk: onDisk)
    }

    /// Removes favourites whose files disappeared. Rebuild runs its file walk
    /// off the main actor and then calls this config-owning part on AppState.
    public func pruneStaleFavourites(onDisk: Set<String>) {
        // A favourite may point at a journal stub (today), so only drop ones
        // that are neither on disk nor valid journal dates.
        let missing = Set(config.favourites.filter {
            !onDisk.contains(PageName.key($0)) && JournalDate(pageName: $0) == nil
        })
        guard !missing.isEmpty else { return }
        config.orderedFavourites.removeAll { item in
            guard case .page(let name) = item else { return false }
            return missing.contains(name)
        }
        try? saveConfig()
    }

    /// Shared file synchronization for startup, external force-sync, and the
    /// user-triggered rebuild. Returns the on-disk keys for config cleanup.
    private static func synchronizeIndexFiles(
        at root: URL, cache: CacheDB, force: Bool, parsingVersion: Int? = nil
    ) throws -> Set<String> {
        let files = resolvedFiles(at: root)
        let onDisk = Set(files.map(\.key))
        // Free persisted block IDs under obsolete page keys before inserting
        // their current pages. Forced rebuilds also repair orphaned rows.
        // A key from index version 12 or older can be decomposed. Swift finds it
        // in `onDisk`, SQLite keeps it as a second page, so it goes as well.
        // Recents move to the composed key first, or they would go with the page.
        for key in try cache.recentPageKeys() where !PageName.isComposed(key) {
            try cache.renameInRecents(oldKey: key, newKey: PageName.composed(key))
        }
        for listing in try cache.allPages()
        where !onDisk.contains(listing.nameKey) || !PageName.isComposed(listing.nameKey) {
            try cache.removePage(key: listing.nameKey)
        }
        if force { try cache.removeOrphanedRows() }
        let known = try cache.fileStamps()
        for (url, name, key, isJournal) in files {
            guard let stamp = Self.stamp(of: url) else { continue }
            var text: String?
            if !force, known[key] == stamp {
                guard let parsingVersion else { continue }
                text = try? String(contentsOf: url, encoding: .utf8)
                // Version 12 could index one file under two keys. Read it again under the composed one.
                let hadTwoKeys = !PageName.isComposed(url.lastPathComponent)
                guard let text, hadTwoKeys || needsReindex(text, from: parsingVersion) else { continue }
            }
            guard var doc = try? Self.read(url: url, name: name, isJournal: isJournal, text: text) else {
                // Listed as a page with no blocks, so it can be found and opened.
                // No stamp, so the next scan reads the file again.
                try cache.indexPage(unreadablePage(name: name, isJournal: isJournal), stamp: nil)
                continue
            }
            if known[key] == stamp {
                try cache.reuseIndexedIDs(in: &doc, stamp: stamp)
            }
            try cache.indexPage(doc, stamp: stamp, force: force)
        }
        return onDisk
    }

    private static func needsReindex(_ source: String, from version: Int) -> Bool {
        // Version 12 kept a decomposed link or alias under its own key.
        if !PageName.isComposed(source) { return true }
        guard version < 12 else { return false }
        // Version 11 dropped a blank line inside a block. Reindex files with a
        // blank line before a line that is not a bullet, which is where one can sit.
        // Matched as NSString. A Swift string reads CRLF as one character, and a
        // match that begins inside it is lost.
        let blankThenText = (source as NSString).range(
            of: #"\n[ \t]*\r?\n[ \t]*(?!- )\S"#, options: .regularExpression)
        if blankThenText.location != NSNotFound { return true }
        guard version < 11 else { return false }
        // Version 10 read "[[Marble 3 2024]]" as a date. Reindex links shaped like that.
        if source.contains(#/\[\[[A-Za-z]{4,}[ ,]+\d{1,2}(?:st|nd|rd|th)?[ ,]+\d{4}\]\]/#) { return true }
        guard version < 10 else { return false }
        // Emphasis can expose a tag or turn a URL containing brackets into an autolink.
        if source.contains("_"), source.contains("#") || source.localizedCaseInsensitiveContains("_http") {
            return true
        }
        guard version < 9 else { return false }
        if ["[ ]", "[x]", "[X]", "``", "~~~"].contains(where: source.contains) { return true }
        if source.contains("<"), source.contains(">"), source.contains(":") || source.contains("@") { return true }
        guard version < 8 else { return false }
        if source.contains("\r") || (version == 6 && source.contains("\r\n")) { return true }
        // All fenced examples already matched the code markers above.
        return PageParser.splitKeepingTerminators(source).contains { line in
            BlockKind.headingLevel(line) != nil
        }
    }

    private static func pagesDir(at root: URL) -> URL {
        root.appendingPathComponent("pages", isDirectory: true)
    }

    private static func journalsDir(at root: URL) -> URL {
        root.appendingPathComponent("journals", isDirectory: true)
    }

    private static func pageFiles(at root: URL) -> [(url: URL, isJournal: Bool)] {
        let fm = FileManager.default
        func list(_ dir: URL, journal: Bool) -> [(URL, Bool)] {
            ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension.lowercased() == "md" }
                .map { ($0, journal) }
        }
        return list(pagesDir(at: root), journal: false)
            + list(journalsDir(at: root), journal: true)
    }

    /// `pageFiles()` with journal identity resolved. `PageName.key` already folds
    /// a Logseq `2026_03_01` and a native `2026-03-01` onto the same canonical ISO
    /// key, so when both files exist for one day this keeps only the native one
    /// (the Logseq file is ignored, SPEC §10) — otherwise directory order would
    /// decide which spelling backs the day. Regular pages pass through unchanged.
    /// `name` is the on-disk stem (so `page(named:)`/`savePage` reach the real
    /// file); `key` is what the index and the `loaded` cache key on.
    private static func resolvedFiles(
        at root: URL
    ) -> [(url: URL, name: String, key: String, isJournal: Bool)] {
        var regular: [(url: URL, name: String, key: String, isJournal: Bool)] = []
        var journals: [String: (url: URL, name: String, native: Bool)] = [:]
        for (url, isJournal) in pageFiles(at: root) {
            guard let name = PageName.name(fromFileName: url.lastPathComponent) else { continue }
            guard isJournal, let date = JournalDate(pageName: name) else {
                regular.append((url, name, PageName.key(name), isJournal))
                continue
            }
            let key = PageName.key(date.pageName)
            let native = url.lastPathComponent == PageName.fileName(for: date.pageName)
            if let existing = journals[key] {
                if native && !existing.native { journals[key] = (url, name, native) }
            } else {
                journals[key] = (url, name, native)
            }
        }
        return regular + journals.map { (key, j) in (j.url, j.name, key, true) }
    }

    /// Writes a page file in one step. An existing file keeps its Finder tags,
    /// comment, creation date and permissions, which a plain atomic write drops.
    static func write(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        // Only a plain file has something to keep. A new file takes the atomic
        // write. So does a symlink, which `replaceItemAt` cannot swap, and a
        // folder in the way, which must fail and not be replaced.
        guard (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeRegular,
              let scratch = try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                        appropriateFor: url, create: true)
        else { return try data.write(to: url, options: .atomic) }
        defer { try? fm.removeItem(at: scratch) }
        let copy = scratch.appendingPathComponent(url.lastPathComponent)
        try data.write(to: copy)
        _ = try fm.replaceItemAt(url, withItemAt: copy)
    }

    public static func stamp(of url: URL) -> CacheDB.FileStamp? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date,
              let size = attrs[.size] as? Int else { return nil }
        return CacheDB.FileStamp(mtime: mtime.timeIntervalSince1970, size: size)
    }

    /// Throws when the file is not readable UTF-8. Callers must not treat that
    /// as an empty page: saving it would replace the file.
    private static func read(
        url: URL, name: String, isJournal: Bool, text: String? = nil
    ) throws -> PageDocument {
        let text = try text ?? String(contentsOf: url, encoding: .utf8)
        let parsed = PageParser.parse(text)
        return PageDocument(
            name: name, blocks: parsed.blocks, preamble: parsed.preamble,
            isJournal: isJournal, fileExists: true
        )
    }

    private static func unreadablePage(name: String, isJournal: Bool) -> PageDocument {
        var doc = PageDocument(name: name, isJournal: isJournal, fileExists: true)
        doc.isUnreadable = true
        return doc
    }

    // MARK: - Page access

    public func canonicalPageName(for name: String) -> String {
        pageIdentity(for: name).name
    }

    private func pageIdentity(for name: String) -> (key: String, name: String) {
        let originalKey = PageName.key(name)
        if let doc = loaded[originalKey],
           doc.fileExists || doc.isJournal || (doc.isDirty && !doc.isEffectivelyEmpty) {
            return (originalKey, doc.name)
        }
        guard let indexed = try? cache.pageIdentity(named: name) else { return (originalKey, name) }
        return (indexed.key, loaded[indexed.key]?.name ?? indexed.name)
    }

    public func fileURL(forPageNamed name: String) -> URL {
        // Search only for a file the index knows. A stub has none.
        pagePersistence.fileURL(
            forPageNamed: name, in: JournalDate(pageName: name) != nil ? journalsDir : pagesDir,
            expected: (try? cache.page(key: PageName.key(name)))?.fileExists == true)
    }

    /// Loads a page, or materializes an in-memory stub if no file exists.
    /// Every navigable name resolves: real pages, stubs, journal days.
    public func page(named name: String) -> PageDocument {
        let (key, name) = pageIdentity(for: name)
        if let doc = loaded[key] { return doc }
        let url = fileURL(forPageNamed: name)
        var doc: PageDocument
        if FileManager.default.fileExists(atPath: url.path) {
            let isJournal = JournalDate(pageName: name) != nil
            doc = (try? Self.read(url: url, name: name, isJournal: isJournal))
                ?? Self.unreadablePage(name: name, isJournal: isJournal)
            try? cache.reuseIndexedIDs(in: &doc, stamp: Self.stamp(of: url))
        } else {
            // New page/stub. A journal stub canonicalizes to its ISO name, so a
            // freshly-created journal gets an ISO filename.
            let newName = JournalDate(pageName: name)?.pageName ?? name
            doc = PageDocument(
                name: newName, blocks: [Block(content: "")],
                isJournal: JournalDate(pageName: newName) != nil, fileExists: false
            )
        }
        loaded[key] = doc
        return doc
    }

    public func isLoaded(_ name: String) -> Bool {
        loaded[pageIdentity(for: name).key] != nil
    }

    public func numbering(onPageNamed name: String) throws -> OutlineNumbering.Snapshot {
        try numbering(onCanonicalPageNamed: canonicalPageName(for: name))
    }

    /// Names from documents and index results already identify the owning page.
    public func numbering(onCanonicalPageNamed name: String) throws -> OutlineNumbering.Snapshot {
        let key = PageName.key(name)
        guard let doc = loaded[key] else { return try cache.numberingSnapshot(onPageNamed: name) }
        if let snapshot = loadedNumbering[key] { return snapshot }
        let snapshot = OutlineNumbering.Snapshot(blocks: doc.blocks)
        loadedNumbering[key] = snapshot
        return snapshot
    }

    /// Replaces the in-memory document (marks dirty). Call `savePage` to flush.
    public func updatePage(_ doc: PageDocument, numberingChanged: Bool = true) {
        // Nothing may replace a file that could not be read.
        guard !doc.isUnreadable, loaded[doc.nameKey]?.isUnreadable != true else { return }
        var d = doc
        d.isDirty = true
        loaded[d.nameKey] = d
        if numberingChanged { loadedNumbering[d.nameKey] = nil }
        loadedRevisions[d.nameKey, default: 0] &+= 1
    }

    /// Serializes and writes the page, then reindexes it. Stubs with no real
    /// content stay file-less (lazy creation, SPEC §3.2, §10).
    public func savePage(named name: String) throws {
        guard let snapshot = pageSaveSnapshot(named: name) else { return }
        _ = try persistPageSnapshot(snapshot)
        finishPageSave(snapshot)
    }

    /// Captures only main-thread-owned state. The returned value is independent
    /// of `loaded` and can be serialized/indexed by a background writer.
    public func pageSaveSnapshot(named name: String) -> PageSaveSnapshot? {
        let key = pageIdentity(for: name).key
        guard let doc = loaded[key], !doc.isUnreadable else { return nil }
        if !doc.fileExists && doc.isEffectivelyEmpty {
            // Empty journal days and reference stubs remain file-less (§10).
            return nil
        }
        return PageSaveSnapshot(
            document: doc, revision: loadedRevisions[key, default: 0])
    }

    /// Performs no access to mutable in-memory graph state: only immutable paths,
    /// the supplied value snapshot, and CacheDB's thread-safe writer are touched.
    /// AppState serializes calls to preserve file-write order.
    @discardableResult
    public func persistPageSnapshot(
        _ snapshot: PageSaveSnapshot
    ) throws -> CacheDB.FileStamp? {
        try pagePersistence.persist(snapshot)
    }

    /// Reconciles a completed snapshot with the live document. Returns true only
    /// when no edit superseded the snapshot.
    @discardableResult
    public func finishPageSave(_ snapshot: PageSaveSnapshot) -> Bool {
        let key = snapshot.document.nameKey
        guard var current = loaded[key] else { return false }
        current.fileExists = true
        let isCurrent = loadedRevisions[key, default: 0] == snapshot.revision
        if isCurrent { current.isDirty = false }
        loaded[key] = current
        return isCurrent
    }

    public func createPage(named name: String) throws -> PageDocument {
        guard PageName.isValid(name) else { throw GraphError.invalidPageName(name) }
        let key = try cache.canonicalPageKey(for: name)
        if let existing = try cache.page(key: key), existing.fileExists {
            throw GraphError.pageAlreadyExists(name)
        }
        var doc = page(named: name)
        if doc.blocks.isEmpty { doc.blocks = [Block(content: "")] }
        loaded[key] = doc
        return doc
    }

    /// Moves the page's file to the OS trash (SPEC §13). Incoming `[[refs]]`
    /// now point at a stub; incoming `((refs))` go broken.
    public func deletePage(named name: String) throws {
        let name = canonicalPageName(for: name)
        let key = PageName.key(name)
        // Trash the actual backing file, which for an imported journal may be a
        // Logseq `2026_03_01.md` rather than the canonical `2026-03-01.md`.
        let resolvedName = (try? cache.page(key: key))?.displayName ?? name
        let url = fileURL(forPageNamed: resolvedName)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
        unloadPage(key)
        try cache.removePage(key: key)
        config.removeFavourite(name)
        try saveConfig()
    }

    func unloadPage(_ key: String) {
        loaded.removeValue(forKey: key)
        loadedNumbering[key] = nil
        loadedRevisions.removeValue(forKey: key)
        pagePersistence.forget(pageKey: key)
    }

    // MARK: - Block references

    /// Marks a block's id as persisted (so `((id))` stays durable) and saves
    /// its page. (SPEC §7.1)
    public func persistBlockID(_ blockID: UUID, inPageNamed name: String) throws {
        var doc = page(named: name)
        if let path = doc.blocks.path(to: blockID) {
            doc.blocks.update(at: path) { $0.idPersisted = true }
        } else if let position = try cache.position(ofBlock: blockID),
                  let path = doc.blocks.path(atPreorderPosition: position) {
            // The id handed to us came from the index, where un-persisted blocks
            // get a fresh random id on every parse — so it won't match this
            // freshly-loaded page. Relocate the block by its structural position
            // and force it to adopt the referenced id, so the just-inserted
            // `((id))` / `{{embed ((id))}}` stays resolvable.
            doc.blocks.update(at: path) {
                $0 = Block(id: blockID, content: $0.content, children: $0.children,
                           collapsed: $0.collapsed, idPersisted: true,
                           properties: $0.properties, raw: nil)
            }
        } else {
            return
        }
        updatePage(doc)
        try savePage(named: name)
    }

    /// Resolves a block id to (page, content), preferring in-memory documents.
    public func resolveBlock(_ id: UUID) -> (pageName: String, block: Block)? {
        for (_, doc) in loaded {
            if let path = doc.blocks.path(to: id), let block = doc.blocks.block(at: path) {
                return (doc.name, block)
            }
        }
        if let hit = (try? cache.locateBlock(id)) ?? nil {
            let doc = page(named: (try? cache.page(key: hit.pageKey))?.displayName ?? hit.pageKey)
            // Direct id match (a persisted `id::`), else relocate by the index's
            // preorder position: an un-persisted block gets a fresh random id on
            // every parse, so the index id won't match this freshly-loaded page
            // (SPEC §7.1). Same idiom as `persistBlockID`.
            var path = doc.blocks.path(to: id)
            if path == nil, let position = (try? cache.position(ofBlock: id)) ?? nil {
                path = doc.blocks.path(atPreorderPosition: position)
            }
            if let path, let block = doc.blocks.block(at: path) {
                return (doc.name, block)
            }
        }
        return nil
    }

    // MARK: - Rename (SPEC §6.2)

    /// Rewrites every `[[old]]` to `[[new]]` across the graph (case-insensitive,
    /// not touching `#[[...]]` tags), renames the file, follows favourites.
    /// Returns the keys of all modified pages (for UI refresh / undo grouping).
    @discardableResult
    public func renamePage(from oldName: String, to newName: String) throws -> Set<String> {
        guard PageName.isValid(newName) else { throw GraphError.invalidPageName(newName) }
        let oldName = canonicalPageName(for: oldName)
        guard oldName != newName else { return [] }
        let oldKey = PageName.key(oldName)
        let newKey = PageName.key(newName)
        let targetKey = try cache.canonicalPageKey(for: newName)
        // An unreadable file is on disk but not in the index.
        if targetKey != oldKey, try cache.page(key: targetKey)?.fileExists == true
            || FileManager.default.fileExists(atPath: fileURL(forPageNamed: newName).path) {
            throw GraphError.pageAlreadyExists(newName)
        }
        // A page typed but not yet saved has no file and no index row. It still must not be replaced.
        if newKey != oldKey, let unsaved = loaded[newKey], unsaved.isDirty, !unsaved.isEffectivelyEmpty {
            throw GraphError.pageAlreadyExists(newName)
        }

        let regex = try InlineReferenceEditing.pagePattern(oldName)
        let replacement = "[[\(newName)]]"
        let candidates = try renameCandidates(cache.pagesReferencing(pageKey: oldKey)).filter { $0 != oldKey }
        let rewrites = try rewrites(inPages: candidates) {
            rewriteBlocks(&$0.blocks, regex: regex, replacement: replacement)
        }
        let original = page(named: oldName)
        var doc = original
        _ = rewriteBlocks(&doc.blocks, regex: regex, replacement: replacement) // self-refs
        doc.name = newName
        doc.isJournal = JournalDate(pageName: newName) != nil
        let oldURL = fileURL(forPageNamed: original.name)
        let revision = loadedRevisions[oldKey] ?? 0

        // The page itself goes last, so a failure before it leaves its file alone.
        try write(rewrites) {
            var movedTo: URL?
            var recentsRenamed = false
            do {
                unloadPage(oldKey)
                loadedNumbering[newKey] = nil
                loaded[newKey] = doc
                loadedRevisions[newKey] = revision &+ 1
                // Clear the old page from the index *before* re-indexing the same blocks
                // under the new key. Block ids are globally unique (`blocks.id` PRIMARY
                // KEY); a loaded page keeps its ids across the rename, so re-indexing
                // while the old rows survive collides ("UNIQUE constraint: blocks.id").
                // Recents go first: removing a page also removes its recents entry.
                try cache.renameInRecents(oldKey: oldKey, newKey: newKey)
                recentsRenamed = true
                try cache.removePage(key: oldKey)
                if doc.fileExists {
                    let newURL = fileURL(forPageNamed: newName)
                    if FileManager.default.fileExists(atPath: oldURL.path), oldURL != newURL {
                        try FileManager.default.moveItem(at: oldURL, to: newURL)
                        movedTo = newURL
                    }
                    updatePage(doc)
                    try savePage(named: newName) // writes the file and re-indexes under newKey
                }
                config.renameFavourite(from: oldName, to: newName)
                try saveConfig()
            } catch {
                // Put the page back under its old name. `write` restores the rest.
                unloadPage(newKey)
                if recentsRenamed { try? cache.renameInRecents(oldKey: newKey, newKey: oldKey) }
                try? cache.removePage(key: newKey)
                if let movedTo { try? FileManager.default.moveItem(at: movedTo, to: oldURL) }
                loadedRevisions[oldKey] = revision &+ 1
                if original.fileExists {
                    try? restorePage(original)
                } else {
                    loaded[oldKey] = original
                }
                throw error
            }
        }
        return Set(rewrites.map(\.original.nameKey)).union([oldKey, newKey])
    }

    /// Rewrites `#old` / `#[[old]]` to the new tag everywhere (SPEC §8.2).
    @discardableResult
    public func renameTag(from oldTag: String, to newTag: String) throws -> Set<String> {
        let old = oldTag.lowercased()
        let new = newTag.lowercased()
        let replacement = new.contains(where: { $0.isWhitespace }) ? "#[[\(new)]]" : "#\(new)"
        let regex = try InlineReferenceEditing.tagPattern(old)
        let rewrites = try rewrites(inPages: renameCandidates(cache.pagesUsingTag(old))) { doc in
            var changed = rewriteBlocks(&doc.blocks, regex: regex, replacement: replacement, tags: true)
            for (index, property) in doc.preambleProperties.enumerated() where property.key.lowercased() == "tags" {
                let value = PageTagValue.rename(old, to: new, in: property.value)
                if value != property.value {
                    doc.setPreambleProperty(at: index, to: BlockProperty(key: property.key, value: value))
                    changed = true
                }
            }
            return changed
        }
        try write(rewrites) {
            // A favourited tag follows the rename (§11.1, extended to tags).
            if config.isFavouriteTag(old) {
                config.renameFavouriteTag(from: old, to: new)
                try saveConfig()
            }
        }
        return Set(rewrites.map(\.original.nameKey))
    }

    private typealias PageRewrite = (original: PageDocument, rewritten: PageDocument)

    /// A query names its pages and tags without being indexed as a reference
    /// (SPEC §17). So every page with a query is checked as well.
    func renameCandidates(_ indexed: [String]) throws -> [String] {
        let known = Set(indexed)
        return indexed + (try cache.pagesWithQueries()).filter { !known.contains($0) }
    }

    /// Works out the new text of each page without writing anything.
    private func rewrites(
        inPages keys: [String], _ rewrite: (inout PageDocument) -> Bool
    ) throws -> [PageRewrite] {
        try keys.compactMap { key in
            guard let display = try cache.page(key: key)?.displayName else { return nil }
            let original = page(named: display)
            var rewritten = original
            return rewrite(&rewritten) ? (original, rewritten) : nil
        }
    }

    /// Writes the pages, then runs `rest`. If anything fails, the pages already
    /// written and the config go back to what they were, and the error is rethrown.
    private func write(_ rewrites: [PageRewrite], then rest: () throws -> Void) throws {
        let previousConfig = config
        var written: [PageDocument] = []
        do {
            for rewrite in rewrites {
                written.append(rewrite.original)
                updatePage(rewrite.rewritten)
                try savePage(named: rewrite.rewritten.name)
            }
            try rest()
        } catch {
            if config != previousConfig {
                config = previousConfig
                try? saveConfig()
            }
            for original in written { try? restorePage(original) }
            throw error
        }
    }

    /// Applies the regex only inside what the parser reads as a reference.
    /// Code, URLs and plain text are left alone, as in the index.
    func rewriteBlocks(
        _ blocks: inout [Block], regex: NSRegularExpression, replacement: String, tags: Bool = false
    ) -> Bool {
        var changed = false
        for i in blocks.indices {
            let content = blocks[i].content
            // Every match needs this marker. Most blocks have none and skip the parser.
            if content.contains(tags ? "#" : "[["), BlockKind.openingFence(in: content) == nil {
                var rewritten: NSMutableString?
                for span in InlineParser.referenceSpans(content).reversed() {
                    switch span.node {
                    case .tag where tags, .pageRef where !tags, .embed where !tags, .query: break
                    default: continue
                    }
                    for match in regex.matches(in: content, range: span.range).reversed() {
                        if rewritten == nil { rewritten = NSMutableString(string: content) }
                        rewritten?.replaceCharacters(in: match.range, with: replacement)
                    }
                }
                if let rewritten {
                    blocks[i].content = rewritten as String
                    changed = true
                }
            }
            if rewriteBlocks(&blocks[i].children, regex: regex, replacement: replacement, tags: tags) {
                changed = true
            }
        }
        return changed
    }

    // MARK: - External changes (SPEC §4.2)

    /// Reloads pages whose files changed externally. If a page has unsaved
    /// in-memory edits, last-writer-wins: the on-disk version (newer) wins and
    /// the losing in-memory version is saved to `.knopo/conflicts/`.
    /// Returns the set of affected page keys.
    @discardableResult
    public func handleExternalChanges() throws -> Set<String> {
        var affected = Set<String>()
        var onDisk = Set<String>()
        let knownStamps = try cache.fileStamps()
        for (url, name, key, isJournal) in Self.resolvedFiles(at: root) {
            onDisk.insert(key)
            guard let stamp = Self.stamp(of: url) else { continue }
            if knownStamps[key] == stamp { continue }

            if let inMemory = loaded[key], inMemory.isDirty {
                try saveConflictCopy(of: inMemory)
            }
            let read = try? Self.read(url: url, name: name, isJournal: isJournal)
            // Still unreadable: nothing new to show.
            if read == nil, loaded[key]?.isUnreadable == true { continue }
            let doc = read ?? Self.unreadablePage(name: name, isJournal: isJournal)
            loaded[key] = doc
            loadedNumbering[key] = nil
            loadedRevisions[key, default: 0] &+= 1
            // The file changed outside the app: whatever we last wrote is moot.
            pagePersistence.forget(pageKey: key)
            // No stamp for an unreadable file, so the next scan reads it again.
            try cache.indexPage(doc, stamp: read == nil ? nil : stamp)
            affected.insert(key)
        }
        for listing in try cache.allPages() where listing.fileExists && !onDisk.contains(listing.nameKey) {
            try cache.removePage(key: listing.nameKey)
            loaded.removeValue(forKey: listing.nameKey)
            loadedNumbering[listing.nameKey] = nil
            loadedRevisions.removeValue(forKey: listing.nameKey)
            affected.insert(listing.nameKey)
        }
        if !affected.isEmpty { onExternalChange?(affected) }
        return affected
    }

    /// Timestamp for a conflict copy's filename.
    ///
    /// Pinned to `en_US_POSIX`, which forces Gregorian and ASCII digits: under a
    /// Thai or Japanese regional calendar an unpinned formatter writes `2569` or
    /// `0008` as the year, and the file in `.knopo/conflicts/` ends up with a
    /// nonsense name. Same pin as the pasted-image name in the editor.
    static func conflictStamp(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    private func saveConflictCopy(of doc: PageDocument) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: conflictsDir, withIntermediateDirectories: true)
        // Only the extension goes. A page can have ".md" inside its name.
        let stem = PageName.fileName(for: doc.name).dropLast(3) + "-" + Self.conflictStamp(for: Date())
        // The stamp counts whole seconds. Another copy in the same second gets a number.
        var url = conflictsDir.appendingPathComponent("\(stem).md")
        var copy = 2
        while fm.fileExists(atPath: url.path) {
            url = conflictsDir.appendingPathComponent("\(stem)-\(copy).md")
            copy += 1
        }
        let text = PageSerializer.serialize(preamble: doc.preamble, blocks: doc.blocks)
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    // MARK: - Config

    public func saveConfig() throws {
        try config.save(to: configURL)
    }

    public func updateConfig(_ transform: (inout GraphConfig) -> Void) throws {
        let previous = config
        transform(&config)
        do {
            try saveConfig()
        } catch {
            config = previous
            throw error
        }
    }
}
