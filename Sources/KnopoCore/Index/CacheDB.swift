import Accelerate
import CryptoKit
import Foundation
import GRDB
import OSLog

private enum CacheAIPerformanceLog {
    private static let isEnabled =
        ProcessInfo.processInfo.environment["KNOPO_AI_PERF"] == "1"

    static func now() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    static func milliseconds(from start: UInt64, to end: UInt64? = nil) -> Double {
        let end = end ?? now()
        guard end >= start else { return 0 }
        return Double(end - start) / 1_000_000
    }

    static func emit(
        requestID: String?, event: String, startedAt: UInt64? = nil,
        fields: [String] = []
    ) {
        guard isEnabled, let requestID else { return }
        let timestamp = now()
        var parts = [
            "KNOPO_AI_PERF",
            "request=\(requestID)",
            "event=\(event)",
            "uptime_ms=\(format(Double(timestamp) / 1_000_000))",
        ]
        if let startedAt {
            parts.append("duration_ms=\(format(milliseconds(from: startedAt, to: timestamp)))")
        }
        parts.append(contentsOf: fields)
        print(parts.joined(separator: " "))
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.3f", value)
    }
}

/// One row of backlink lookup: a block somewhere in the graph that references
/// the page in question (SPEC §9.1).
public struct BacklinkHit: Equatable, Sendable {
    public var isPageResult: Bool { blockID == CacheDB.pageHitBlockID }
    public var blockID: UUID
    public var pageKey: String
    public var pageDisplayName: String
    public var content: String
}

/// One ancestor of a block, for a clickable breadcrumb.
public struct BreadcrumbItem: Equatable, Sendable {
    public var id: UUID
    public var content: String
}

public struct SearchHit: Equatable, Sendable {
    public var isSemantic = false
    public var blockID: UUID
    public var pageKey: String
    public var pageDisplayName: String
    public var content: String
}

public struct PageListing: Equatable, Sendable {
    public var nameKey: String
    public var displayName: String
    public var isJournal: Bool
    public var journalDate: String?
    public var fileExists: Bool
    public var blockCount: Int

    public init(
        nameKey: String, displayName: String, isJournal: Bool,
        journalDate: String?, fileExists: Bool, blockCount: Int
    ) {
        self.nameKey = nameKey
        self.displayName = displayName
        self.isJournal = isJournal
        self.journalDate = journalDate
        self.fileExists = fileExists
        self.blockCount = blockCount
    }
}

/// The rebuildable index in `.knopo/cache.db` (SPEC §4.1, §9.3, §17).
///
/// Stores, per block: content, structure (parent/position/depth), page refs,
/// block refs, tags, properties, task state, and the containing page's
/// name and journal date — the §17 index-completeness commitment. Deleting the
/// file loses nothing but recents.
/// Running top-N by score, so a scan of every stored vector keeps only the few
/// it needs instead of sorting the whole graph.
struct TopScores {
    private let limit: Int
    private var entries: [(id: String, score: Float)] = []

    init(limit: Int) {
        self.limit = limit
        entries.reserveCapacity(limit + 1)
    }

    var count: Int { entries.count }

    mutating func offer(id: String, score: Float) {
        if entries.count < limit {
            entries.append((id, score))
            if entries.count == limit { entries.sort(by: TopScores.isBefore) }
            return
        }
        guard TopScores.isBefore((id, score), entries[limit - 1]) else { return }
        entries[limit - 1] = (id, score)
        var index = limit - 1
        while index > 0, TopScores.isBefore(entries[index], entries[index - 1]) {
            entries.swapAt(index, index - 1)
            index -= 1
        }
    }

    func sorted() -> [(id: String, score: Float)] {
        entries.count < limit ? entries.sorted(by: TopScores.isBefore) : entries
    }

    /// Score first; block id breaks ties so equal scores order deterministically.
    private static func isBefore(
        _ lhs: (id: String, score: Float), _ rhs: (id: String, score: Float)
    ) -> Bool {
        lhs.score == rhs.score ? lhs.id < rhs.id : lhs.score > rhs.score
    }
}

public final class CacheDB: @unchecked Sendable {
    private static let logger = Logger(subsystem: "org.knopo.app", category: "Index")
    private let dbQueue: AnyDatabaseWriter
    /// One block as the index stores it, in walk order.
    private struct FlatBlock {
        let id: UUID
        let parent: UUID?
        let depth: Int
        let content: String
        let todo: String?
        let collapsed: Bool
        let properties: [BlockProperty]
        /// Covers everything this block's own rows are derived from.
        let digest: Data
    }

    private struct SkeletonEntry {
        let id: UUID
        let parent: UUID?
        let depth: Int
        var digest: Data
        /// Covers only what the ref/tag/property rows are built from. Ordinary
        /// typing changes a block's text without touching any of them, and those
        /// rows are the expensive part: each carries several index b-trees, so
        /// rewriting them dirties three times the pages the text itself does.
        var facetDigest: Data
        var ftsRowID: Int64
        var numbered: Bool
    }

    /// What a page's rows were last built from, so indexing it again can touch
    /// only the blocks that changed. Purely a cache — absent, or structurally
    /// mismatched, and the page is rebuilt in full.
    private struct PageSkeleton {
        var entries: [SkeletonEntry]
        var preambleDigest: Data

        /// Same blocks, same nesting, same order. Content may differ.
        func matches(_ plan: [FlatBlock]) -> Bool {
            guard entries.count == plan.count else { return false }
            for (entry, flat) in zip(entries, plan) {
                if entry.id != flat.id || entry.parent != flat.parent
                    || entry.depth != flat.depth { return false }
            }
            return true
        }
    }

    /// Kept for the few most recently indexed pages: editing works on one page,
    /// while a startup scan touches every page in the graph and must not hold a
    /// skeleton for each.
    private let skeletonLock = NSLock()
    private var skeletons: [String: PageSkeleton] = [:]
    private var skeletonOrder: [String] = []
    private let skeletonLimit = 8
    private let numberingLock = NSLock()
    private var numberingSnapshots: [String: OutlineNumbering.Snapshot] = [:]
    private var numberingOrder: [String] = []
    private var numberingReads = 0

    public var numberingReadCount: Int {
        numberingLock.lock()
        defer { numberingLock.unlock() }
        return numberingReads
    }

    private func invalidateNumbering(_ key: String) {
        numberingLock.lock()
        defer { numberingLock.unlock() }
        numberingSnapshots[key] = nil
        numberingOrder.removeAll { $0 == key }
    }

    public func numberingSnapshot(onPageNamed name: String) throws -> OutlineNumbering.Snapshot {
        let key = PageName.key(name)
        numberingLock.lock()
        defer { numberingLock.unlock() }
        if let snapshot = numberingSnapshots[key] { return snapshot }
        let snapshot = OutlineNumbering.Snapshot(blocks: try numberingOutline(onPageNamed: name))
        numberingReads += 1
        numberingSnapshots[key] = snapshot
        numberingOrder.append(key)
        if numberingOrder.count > 128 { numberingSnapshots[numberingOrder.removeFirst()] = nil }
        return snapshot
    }

    /// How each page index resolved, so the cheap path can be asserted on and
    /// measured rather than assumed.
    public struct IndexStats: Equatable, Sendable {
        public var full = 0
        public var incremental = 0
        /// Blocks rewritten by the incremental path.
        public var blocksRewritten = 0
    }
    private var stats = IndexStats()
    public var indexStats: IndexStats {
        skeletonLock.lock()
        defer { skeletonLock.unlock() }
        return stats
    }

    /// Extracted refs per block, so a page reindex only re-parses blocks whose
    /// text changed. Keyed by **block id**, not content: while you type, the
    /// edited block's content is different on every save, so content keys grew a
    /// fresh entry per keystroke and the FIFO eviction threw out the stable
    /// blocks the cache exists for. Keyed by id, a re-typed block replaces its
    /// own entry and the working set stays the page.
    private let refCacheLock = NSLock()
    private var refCache: [UUID: (content: String, refs: ExtractedRefs)] = [:]
    private var refCacheOrder: [UUID] = []
    private let refCacheLimit = 10_000

    /// Bumped whenever the *indexing logic* changes (not the schema) so an
    /// existing cache is repaired on next open.
    /// v2: recognize Logseq `yyyy_MM_dd` journal filenames.
    /// v3: canonicalize date page keys to ISO (cross-spelling journal refs).
    /// v6: recognize the friendly date form `Jun 10th, 2026` as a journal day.
    /// v7: parse CRLF files into individual lines and blocks.
    /// v8: recognize dash-less headings as outline blocks.
    /// v9: index bracket tasks and respect Markdown code and link delimiters.
    /// v10: index references and tags inside underscore emphasis.
    public static let indexVersion: Int = 10

    /// The index version this cache was last built with (PRAGMA user_version,
    /// independent of the schema migrator). 0 on a fresh/old database.
    public var indexVersion: Int {
        let value = try? dbQueue.read { db in
            try Int.fetchOne(db, sql: "PRAGMA user_version")
        }
        return value.flatMap { $0 } ?? 0
    }

    public func setIndexVersion(_ version: Int) throws {
        // PRAGMA user_version must run outside a transaction (GRDB's `write`
        // wraps one), or the change is discarded.
        try dbQueue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA user_version = \(version)")
        }
    }

    /// Page-count based size of the logical SQLite database. This includes
    /// committed WAL contents without depending on volatile sidecar allocation.
    public func logicalSize() -> Int64? {
        try? dbQueue.read { db in
            let pageCount = try Int64.fetchOne(db, sql: "PRAGMA page_count") ?? 0
            let pageSize = try Int64.fetchOne(db, sql: "PRAGMA page_size") ?? 0
            return pageCount * pageSize
        }
    }

    /// Whether this cache opened as a WAL pool. False means the single-connection
    /// fallback, where a read waits behind a running write.
    public let usesWAL: Bool

    /// - Parameter allowWAL: pass false to force the single-connection fallback
    ///   (what a filesystem without shared memory gets); for tests.
    public init(url: URL, allowWAL: Bool = true) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // A pool lets UI reads continue against the last committed snapshot while
        // a debounced page reindex runs on the background writer.
        //
        // A pool means WAL, and WAL needs a shared-memory file every connection
        // can mmap — which a network filesystem (SMB, NFS) does not provide.
        // GRDB checks and throws rather than degrading, so fall back to one
        // serialized connection: reads then wait behind a write, which is slower
        // but correct, and beats refusing to open the graph at all.
        var pool: DatabasePool?
        if allowWAL { pool = try? DatabasePool(path: url.path) }
        if let pool {
            dbQueue = AnyDatabaseWriter(pool)
            usesWAL = true
        } else {
            dbQueue = AnyDatabaseWriter(try DatabaseQueue(path: url.path))
            usesWAL = false
        }
        try migrate()
    }

    /// In-memory database, for tests.
    public init() throws {
        dbQueue = AnyDatabaseWriter(try DatabaseQueue())
        usesWAL = false
        try migrate()
    }

    private func migrate() throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE pages (
                    name_key TEXT PRIMARY KEY,
                    display_name TEXT NOT NULL,
                    is_journal INTEGER NOT NULL DEFAULT 0,
                    journal_date TEXT,
                    file_exists INTEGER NOT NULL DEFAULT 1,
                    file_mtime REAL,
                    file_size INTEGER
                );
                CREATE TABLE blocks (
                    id TEXT PRIMARY KEY,
                    page_key TEXT NOT NULL,
                    parent_id TEXT,
                    position INTEGER NOT NULL,
                    depth INTEGER NOT NULL,
                    content TEXT NOT NULL,
                    todo TEXT,
                    collapsed INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX blocks_page ON blocks(page_key);
                CREATE TABLE page_refs (
                    block_id TEXT NOT NULL,
                    page_key TEXT NOT NULL,
                    target_key TEXT NOT NULL
                );
                CREATE INDEX page_refs_target ON page_refs(target_key);
                CREATE INDEX page_refs_page ON page_refs(page_key);
                CREATE TABLE block_refs (
                    block_id TEXT NOT NULL,
                    page_key TEXT NOT NULL,
                    target_id TEXT NOT NULL
                );
                CREATE INDEX block_refs_target ON block_refs(target_id);
                CREATE INDEX block_refs_page ON block_refs(page_key);
                CREATE TABLE tags (
                    block_id TEXT NOT NULL,
                    page_key TEXT NOT NULL,
                    tag TEXT NOT NULL
                );
                CREATE INDEX tags_tag ON tags(tag);
                CREATE INDEX tags_page ON tags(page_key);
                CREATE TABLE props (
                    block_id TEXT NOT NULL,
                    page_key TEXT NOT NULL,
                    key TEXT NOT NULL,
                    value TEXT NOT NULL
                );
                CREATE INDEX props_page ON props(page_key);
                CREATE VIRTUAL TABLE blocks_fts USING fts5(
                    content,
                    block_id UNINDEXED,
                    page_key UNINDEXED,
                    tokenize = 'unicode61 remove_diacritics 2'
                );
                CREATE TABLE recents (
                    page_key TEXT PRIMARY KEY,
                    opened_at REAL NOT NULL
                );
                """)
        }
        // Property queries (§17) filter by `key`; index it.
        migrator.registerMigration("v2-props-key") { db in
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS props_key ON props(key);")
        }
        // Page properties (§4.2): un-bulleted `key:: value` preamble lines. Kept
        // page-scoped (not attached to any block) so a query matches them via the
        // page's first block without conflating them with block properties.
        migrator.registerMigration("v3-page-props") { db in
            try db.execute(sql: """
                CREATE TABLE page_props (
                    page_key TEXT NOT NULL,
                    key TEXT NOT NULL,
                    value TEXT NOT NULL
                );
                CREATE INDEX page_props_page ON page_props(page_key);
                CREATE INDEX page_props_key ON page_props(key);
                """)
        }
        // Stubs (§3.2) display with the casing their reference was written in;
        // `target_key` is lowercased, so keep the as-written form beside it.
        migrator.registerMigration("v4-page-refs-display") { db in
            try db.execute(
                sql: "ALTER TABLE page_refs ADD COLUMN target_display TEXT NOT NULL DEFAULT ''")
        }
        // On-device semantic index. Vectors are derived cache data and are kept
        // outside `blocks` so page reindexing can retain unchanged embeddings.
        migrator.registerMigration("v5-block-embeddings") { db in
            try db.execute(sql: """
                ALTER TABLE blocks ADD COLUMN content_hash TEXT NOT NULL DEFAULT '';
                CREATE TABLE block_embeddings (
                    block_id TEXT PRIMARY KEY,
                    page_key TEXT NOT NULL,
                    content_hash TEXT NOT NULL,
                    model_id TEXT NOT NULL,
                    dimension INTEGER NOT NULL,
                    vector BLOB NOT NULL
                );
                CREATE INDEX block_embeddings_page ON block_embeddings(page_key);
                CREATE INDEX block_embeddings_model ON block_embeddings(model_id, dimension);
                """)
            // Existing graphs have the exact block text. Hash it here so
            // starting semantic search doesn't force a full Markdown reparse.
            let hash = DatabaseFunction("knopo_content_hash", argumentCount: 1, pure: true) { values in
                embeddingContentHash(String.fromDatabaseValue(values[0]) ?? "")
            }
            db.add(function: hash)
            defer { db.remove(function: hash) }
            try db.execute(sql: "UPDATE blocks SET content_hash = knopo_content_hash(content)")
        }
        // Incremental reindexing replaces the rows of a single block, so those
        // deletes need to find them by block_id rather than scanning the page.
        migrator.registerMigration("v7-block-id-indexes") { db in
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS page_refs_block ON page_refs(block_id);
                CREATE INDEX IF NOT EXISTS block_refs_block ON block_refs(block_id);
                CREATE INDEX IF NOT EXISTS tags_block ON tags(block_id);
                CREATE INDEX IF NOT EXISTS props_block ON props(block_id);
                """)
        }
        migrator.registerMigration("v8-page-tags") { db in
            try db.execute(sql: """
                CREATE TABLE page_tags (
                    page_key TEXT NOT NULL,
                    tag TEXT NOT NULL,
                    PRIMARY KEY (page_key, tag)
                );
                CREATE INDEX page_tags_tag ON page_tags(tag);
                """)
            // Existing property rows contain everything needed for this upgrade.
            for row in try Row.fetchAll(db, sql: "SELECT page_key, value FROM page_props WHERE lower(key) = 'tags'") {
                let value: String = row["value"]
                for token in PageTagValue.tokens(in: value) {
                    try db.execute(sql: "INSERT OR IGNORE INTO page_tags VALUES (?, ?)",
                                   arguments: [row["page_key"] as String, token.name])
                }
            }
        }
        migrator.registerMigration("v8-page-aliases") { db in
            try db.execute(sql: """
                CREATE TABLE page_aliases (
                    page_key TEXT NOT NULL,
                    alias_name_lc TEXT NOT NULL,
                    alias_name TEXT NOT NULL,
                    PRIMARY KEY (page_key, alias_name_lc)
                );
                CREATE INDEX page_aliases_key ON page_aliases(alias_name_lc);
                CREATE VIEW effective_page_aliases AS
                    SELECT a.* FROM page_aliases a
                    JOIN pages p ON p.name_key = a.page_key
                    WHERE NOT EXISTS (SELECT 1 FROM pages WHERE name_key = a.alias_name_lc)
                      AND NOT EXISTS (
                        SELECT 1 FROM page_aliases other
                        JOIN pages owner ON owner.name_key = other.page_key
                        WHERE other.alias_name_lc = a.alias_name_lc AND other.page_key <> a.page_key
                      );
                """)
            // Existing property rows contain everything needed to add aliases.
            // Keep block IDs and file stamps intact during the upgrade.
            for alias in try Self.storedAliases(db) {
                try db.execute(sql: """
                    INSERT OR IGNORE INTO page_aliases (page_key, alias_name_lc, alias_name)
                    VALUES (?, ?, ?)
                    """, arguments: [alias.pageKey, PageName.key(alias.name), alias.name])
            }
        }
        migrator.registerMigration("v9-cancelled-tasks") { db in
            // The cache already contains the block source. Keep its IDs and file stamps.
            let candidates = try Row.fetchAll(db, sql: "SELECT id, content FROM blocks WHERE content GLOB 'CANCELLED*'")
            for block in candidates where TodoState(content: block["content"]) == .cancelled {
                try db.execute(sql: "UPDATE blocks SET todo = 'CANCELLED' WHERE id = ?",
                               arguments: [block["id"] as String])
            }
        }
        try migrator.migrate(dbQueue)
    }

    private static func storedAliases(_ db: Database) throws -> [(pageKey: String, name: String)] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT page_key, key, value FROM page_props WHERE LOWER(key) = 'alias'
            UNION ALL
            SELECT p.page_key, p.key, p.value FROM props p
            JOIN blocks b ON b.id = p.block_id
            WHERE b.position = 0 AND LOWER(p.key) = 'alias'
            """)
        return rows.flatMap { row in
            let key: String = row["page_key"]
            let property = BlockProperty(key: row["key"], value: row["value"])
            return PageDocument.aliases(in: [property], pageName: key).map { (key, $0) }
        }
    }

    // MARK: - Page indexing

    public struct FileStamp: Equatable, Sendable {
        public var mtime: Double
        public var size: Int
        public init(mtime: Double, size: Int) {
            self.mtime = mtime
            self.size = size
        }
    }

    /// Brings a page's index rows up to date. When the page has the same blocks
    /// in the same places as last time — the common case while typing — only the
    /// blocks whose text actually changed are rewritten; anything else rebuilds
    /// the page. Pass `stamp` for file-backed pages so unchanged files can be
    /// skipped on the next startup scan.
    ///
    /// The full rebuild is a delete-and-reinsert of every row for the page: about
    /// 1.6 MB of database writes for a 3000-block page, per keystroke at a typing
    /// cadence that outruns the save debounce.
    public func indexPage(_ page: PageDocument, stamp: FileStamp?, force: Bool = false) throws {
        let key = page.nameKey
        let plan = Self.flatten(page)
        let preambleDigest = Self.digest(properties: page.preambleProperties)
        let previous = skeleton(forPageKey: key)
        var built: PageSkeleton?
        var rewritten = 0
        do {
            try dbQueue.write { db in
                if !force, let previous, previous.matches(plan) {
                    let changed = zip(previous.entries, plan).reduce(into: 0) {
                        if $1.0.digest != $1.1.digest { $0 += 1 }
                    }
                    rewritten = changed
                    built = try self.updateChangedBlocks(
                        db, page: page, plan: plan, stamp: stamp,
                        preambleDigest: preambleDigest, skeleton: previous)
                    if built != nil {
                        self.countIndex(incremental: true, blocksRewritten: rewritten)
                        return
                    }
                }
                built = try self.rebuildPage(
                    db, page: page, plan: plan, stamp: stamp, preambleDigest: preambleDigest)
                self.countIndex(incremental: false, blocksRewritten: plan.count)
            }
        } catch {
            setSkeleton(nil, forPageKey: key)
            throw error
        }
        setSkeleton(built, forPageKey: key)
        if previous?.matches(plan) != true || zip(previous?.entries ?? [], plan).contains(where: {
            $0.numbered != Block(properties: $1.properties).isNumbered
        }) { invalidateNumbering(key) }
    }

    /// Preorder walk — parent, then its subtree, then the next sibling — which is
    /// the order `position` counts in.
    private static func flatten(_ page: PageDocument) -> [FlatBlock] {
        var flat: [FlatBlock] = []
        func walk(_ blocks: [Block], parent: UUID?, depth: Int) {
            for block in blocks {
                flat.append(FlatBlock(
                    id: block.id, parent: parent, depth: depth, content: block.content,
                    todo: block.todoState?.rawValue, collapsed: block.collapsed,
                    properties: block.properties,
                    digest: digest(content: block.content, todo: block.todoState?.rawValue,
                                   collapsed: block.collapsed, properties: block.properties)))
                walk(block.children, parent: block.id, depth: depth + 1)
            }
        }
        walk(page.blocks, parent: nil, depth: 0)
        return flat
    }

    private static func digest(
        content: String, todo: String?, collapsed: Bool, properties: [BlockProperty]
    ) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data(content.utf8))
        hasher.update(data: Data([collapsed ? 1 : 0]))
        hasher.update(data: Data((todo ?? "").utf8))
        hasher.update(data: Data(propertyBytes(properties)))
        return Data(hasher.finalize())
    }

    private static func facetDigest(
        refs: ExtractedRefs, properties: [BlockProperty]
    ) -> Data {
        var hasher = SHA256()
        for target in refs.pageRefs { hasher.update(data: Data(target.utf8)); hasher.update(data: Data([0])) }
        for target in refs.blockRefs { hasher.update(data: Data(target.uuidString.utf8)) }
        for tag in refs.tags { hasher.update(data: Data(tag.utf8)); hasher.update(data: Data([0])) }
        hasher.update(data: Data(propertyBytes(properties)))
        return Data(hasher.finalize())
    }

    private static func digest(properties: [BlockProperty]) -> Data {
        Data(SHA256.hash(data: Data(propertyBytes(properties))))
    }

    private static func propertyBytes(_ properties: [BlockProperty]) -> [UInt8] {
        var bytes: [UInt8] = []
        for property in properties {
            bytes.append(contentsOf: Array(property.key.utf8))
            bytes.append(0)
            bytes.append(contentsOf: Array(property.value.utf8))
            bytes.append(0)
        }
        return bytes
    }

    private func countIndex(incremental: Bool, blocksRewritten: Int) {
        skeletonLock.lock()
        if incremental { stats.incremental += 1 } else { stats.full += 1 }
        stats.blocksRewritten += blocksRewritten
        skeletonLock.unlock()
    }

    private func skeleton(forPageKey key: String) -> PageSkeleton? {
        skeletonLock.lock()
        defer { skeletonLock.unlock() }
        return skeletons[key]
    }

    private func setSkeleton(_ skeleton: PageSkeleton?, forPageKey key: String) {
        skeletonLock.lock()
        defer { skeletonLock.unlock() }
        guard let skeleton else {
            skeletons[key] = nil
            skeletonOrder.removeAll { $0 == key }
            return
        }
        if skeletons.updateValue(skeleton, forKey: key) == nil {
            skeletonOrder.append(key)
            while skeletonOrder.count > skeletonLimit {
                skeletons[skeletonOrder.removeFirst()] = nil
            }
        }
    }

    /// Rewrites only the blocks whose own content changed. Returns nil when the
    /// page's row has gone missing, leaving the caller to rebuild in full — no
    /// rows have been touched at that point.
    private func updateChangedBlocks(
        _ db: Database, page: PageDocument, plan: [FlatBlock], stamp: FileStamp?,
        preambleDigest: Data, skeleton: PageSkeleton
    ) throws -> PageSkeleton? {
        let key = page.nameKey
        let journalDate = JournalDate(pageName: page.name)
        try db.execute(
            sql: """
                UPDATE pages SET display_name = ?, is_journal = ?, journal_date = ?,
                                 file_exists = ?, file_mtime = ?, file_size = ?
                WHERE name_key = ?
                """,
            arguments: [
                page.name, page.isJournal, page.isJournal ? journalDate?.pageName : nil,
                page.fileExists, stamp?.mtime, stamp?.size, key,
            ])
        guard db.changesCount == 1 else { return nil }

        var updated = skeleton
        let updateBlock = try db.cachedStatement(sql: """
            UPDATE blocks SET content = ?, content_hash = ?, todo = ?, collapsed = ?
            WHERE id = ?
            """)
        let deleteStale = try db.cachedStatement(sql: """
            DELETE FROM block_embeddings WHERE block_id = ? AND content_hash <> ?
            """)
        let deleteFTS = try db.cachedStatement(sql: "DELETE FROM blocks_fts WHERE rowid = ?")
        let statements = try FacetStatements(db)

        for (index, flat) in plan.enumerated()
        where flat.digest != skeleton.entries[index].digest {
            let bid = flat.id.uuidString.lowercased()
            let hash = embeddingContentHash(flat.content)
            try updateBlock.execute(arguments: [flat.content, hash, flat.todo, flat.collapsed, bid])
            try deleteStale.execute(arguments: [bid, hash])
            try deleteFTS.execute(arguments: [skeleton.entries[index].ftsRowID])
            try statements.insertFTS.execute(arguments: [flat.content, bid, key])
            let ftsRowID = db.lastInsertedRowID
            let refs = cachedRefs(for: flat.id, content: flat.content)
            let facets = Self.facetDigest(refs: refs, properties: flat.properties)
            if facets != skeleton.entries[index].facetDigest {
                for statement in statements.facetDeletes {
                    try statement.execute(arguments: [bid])
                }
                try statements.insertFacets(
                    refs: refs, properties: flat.properties, blockID: bid, pageKey: key)
                updated.entries[index].facetDigest = facets
            }
            updated.entries[index].digest = flat.digest
            updated.entries[index].ftsRowID = ftsRowID
            updated.entries[index].numbered = Block(properties: flat.properties).isNumbered
        }
        if updated.preambleDigest != preambleDigest {
            try db.execute(sql: "DELETE FROM page_props WHERE page_key = ?", arguments: [key])
            try Self.insertPageProps(db, page: page, key: key)
            updated.preambleDigest = preambleDigest
        }
        if skeleton.preambleDigest != preambleDigest
            || skeleton.entries.first?.digest != plan.first?.digest {
            try Self.replaceAliases(db, page: page)
        }
        return updated
    }

    private static func replaceAliases(_ db: Database, page: PageDocument) throws {
        try db.execute(sql: "DELETE FROM page_aliases WHERE page_key = ?", arguments: [page.nameKey])
        for alias in page.aliases {
            try db.execute(sql: """
                INSERT INTO page_aliases (page_key, alias_name_lc, alias_name) VALUES (?, ?, ?)
                """, arguments: [page.nameKey, PageName.key(alias), alias])
        }
    }

    /// The prepared statements a block's facet rows need. `db.execute(sql:)`
    /// recompiles its SQL on every call and a page indexes about five statements
    /// per block, which dominated the reindex that follows a pause in typing.
    private struct FacetStatements {
        let insertFTS: Statement
        let insertPageRef: Statement
        let insertBlockRef: Statement
        let insertTag: Statement
        let insertProp: Statement
        let facetDeletes: [Statement]

        init(_ db: Database) throws {
            insertFTS = try db.cachedStatement(
                sql: "INSERT INTO blocks_fts (content, block_id, page_key) VALUES (?, ?, ?)")
            insertPageRef = try db.cachedStatement(sql: """
                INSERT INTO page_refs (block_id, page_key, target_key, target_display)
                VALUES (?, ?, ?, ?)
                """)
            insertBlockRef = try db.cachedStatement(
                sql: "INSERT INTO block_refs (block_id, page_key, target_id) VALUES (?, ?, ?)")
            insertTag = try db.cachedStatement(
                sql: "INSERT INTO tags (block_id, page_key, tag) VALUES (?, ?, ?)")
            insertProp = try db.cachedStatement(
                sql: "INSERT INTO props (block_id, page_key, key, value) VALUES (?, ?, ?, ?)")
            facetDeletes = try ["page_refs", "block_refs", "tags", "props"].map {
                try db.cachedStatement(sql: "DELETE FROM \($0) WHERE block_id = ?")
            }
        }

        func insertFacets(
            refs: ExtractedRefs, properties: [BlockProperty],
            blockID: String, pageKey: String
        ) throws {
            for target in refs.pageRefs {
                try insertPageRef.execute(
                    arguments: [blockID, pageKey, PageName.key(target), target])
            }
            for target in refs.blockRefs {
                try insertBlockRef.execute(
                    arguments: [blockID, pageKey, target.uuidString.lowercased()])
            }
            for tag in refs.tags {
                try insertTag.execute(arguments: [blockID, pageKey, tag])
            }
            for property in properties {
                try insertProp.execute(
                    arguments: [blockID, pageKey, property.key, property.value])
            }
        }
    }

    /// Preamble page properties (un-bulleted `key:: value` lines, the Logseq
    /// convention) are page-scoped: stored on their own, not on any block. A
    /// `{{query key:: value}}` matches them via the page's first block (see
    /// `compile`), surfacing the page without polluting block properties. The
    /// preamble text itself round-trips untouched.
    private static func insertPageProps(
        _ db: Database, page: PageDocument, key: String
    ) throws {
        try db.execute(sql: "DELETE FROM page_tags WHERE page_key = ?", arguments: [key])
        for property in page.preambleProperties {
            if property.key.lowercased() == "tags" {
                for token in PageTagValue.tokens(in: property.value) {
                    try db.execute(sql: "INSERT OR IGNORE INTO page_tags VALUES (?, ?)", arguments: [key, token.name])
                }
            }
            try db.execute(
                sql: "INSERT INTO page_props (page_key, key, value) VALUES (?, ?, ?)",
                arguments: [key, property.key, property.value])
        }
    }

    /// Deletes and reinserts every row for the page. Returns nil when a block id
    /// collided and had to be re-minted, so the next index rebuilds rather than
    /// trusting document ids to address rows.
    private func rebuildPage(
        _ db: Database, page: PageDocument, plan: [FlatBlock], stamp: FileStamp?,
        preambleDigest: Data
    ) throws -> PageSkeleton? {
        let key = page.nameKey
        // Re-parsing a file re-mints the ids of blocks with no persisted `id::`,
        // so snapshot the derived vectors first: identical text can carry its
        // embedding to the new id instead of being computed again.
        let previousEmbeddings = try Row.fetchAll(db, sql: """
            SELECT block_id, content_hash, model_id, dimension, vector
            FROM block_embeddings WHERE page_key = ?
            """, arguments: [key])
        try Self.deletePageRows(db, key: key)
        try Self.replaceAliases(db, page: page)
        let journalDate = JournalDate(pageName: page.name)
        try db.execute(
            sql: """
                INSERT INTO pages
                (name_key, display_name, is_journal, journal_date, file_exists, file_mtime, file_size)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                key, page.name, page.isJournal,
                page.isJournal ? journalDate?.pageName : nil,
                page.fileExists, stamp?.mtime, stamp?.size,
            ])

        let blockColumns = "(id, page_key, parent_id, position, depth, content, content_hash, "
            + "todo, collapsed)"
        let blockValues = "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"
        let insertBlockOrIgnore = try db.cachedStatement(
            sql: "INSERT OR IGNORE INTO blocks \(blockColumns) \(blockValues)")
        let insertBlockPlain = try db.cachedStatement(
            sql: "INSERT INTO blocks \(blockColumns) \(blockValues)")
        let statements = try FacetStatements(db)

        var entries: [SkeletonEntry] = []
        var reminted = false
        // A re-minted id replaces the document's own for this row *and* for its
        // children's parent_id, so the tree still hangs together.
        var rowIDs: [UUID: UUID] = [:]
        for (position, flat) in plan.enumerated() {
            var blockID = flat.id
            var bid = blockID.uuidString.lowercased()
            let parent = flat.parent.map { rowIDs[$0] ?? $0 }
            func insertBlock(orIgnore: Bool) throws {
                try (orIgnore ? insertBlockOrIgnore : insertBlockPlain).execute(
                    arguments: [
                        bid, key, parent?.uuidString.lowercased(), position,
                        flat.depth, flat.content, embeddingContentHash(flat.content),
                        flat.todo, flat.collapsed,
                    ])
            }
            try insertBlock(orIgnore: true)
            if db.changesCount == 0 {
                // Two files carry the same persisted `id::`. A bare INSERT would
                // hit the PRIMARY KEY constraint and abort the whole sync, so the
                // graph would fail to open. Re-mint a fresh index id for this
                // later copy: it stays searchable and structurally intact, while a
                // `((shared-id))` ref resolves to the first-indexed block. (Caused
                // by copy/pasting a block's raw Markdown, duplicating a file, or a
                // Logseq import.)
                blockID = UUID()
                bid = blockID.uuidString.lowercased()
                rowIDs[flat.id] = blockID
                reminted = true
                try insertBlock(orIgnore: false)
            }
            try statements.insertFTS.execute(arguments: [flat.content, bid, key])
            let refs = cachedRefs(for: flat.id, content: flat.content)
            entries.append(SkeletonEntry(
                id: flat.id, parent: flat.parent, depth: flat.depth,
                digest: flat.digest,
                facetDigest: Self.facetDigest(refs: refs, properties: flat.properties),
                ftsRowID: db.lastInsertedRowID, numbered: Block(properties: flat.properties).isNumbered))
            try statements.insertFacets(
                refs: refs, properties: flat.properties, blockID: bid, pageKey: key)
        }
        try Self.insertPageProps(db, page: page, key: key)
        try Self.carryEmbeddings(db, key: key, previous: previousEmbeddings)
        guard !reminted else { return nil }
        return PageSkeleton(entries: entries, preambleDigest: preambleDigest)
    }

    private func cachedRefs(for id: UUID, content: String) -> ExtractedRefs {
        refCacheLock.lock()
        if let cached = refCache[id], cached.content == content {
            refCacheLock.unlock()
            return cached.refs
        }
        refCacheLock.unlock()

        let refs = RefExtractor.extract(from: content)

        refCacheLock.lock()
        // A block already in the cache keeps its place in the eviction order —
        // only its value is replaced, so editing one block can't push the rest out.
        if refCache.updateValue((content, refs), forKey: id) == nil {
            refCacheOrder.append(id)
            if refCacheOrder.count > refCacheLimit {
                let overflow = refCacheOrder.count - refCacheLimit
                for key in refCacheOrder.prefix(overflow) {
                    refCache.removeValue(forKey: key)
                }
                refCacheOrder.removeFirst(overflow)
            }
        }
        refCacheLock.unlock()
        return refs
    }

    /// Re-attaches vectors after a page rebuild, then drops the ones nothing
    /// points at any more.
    ///
    /// An exact id/hash pair already points at the right block. For a re-minted
    /// id, one prior vector with the same text hash is copied — blocks with
    /// identical content are interchangeable here, since their vectors are too.
    private static func carryEmbeddings(
        _ db: Database, key: String, previous: [Row]
    ) throws {
        if !previous.isEmpty {
            let currentBlocks = try Row.fetchAll(db, sql: """
                SELECT id, content_hash FROM blocks WHERE page_key = ?
                """, arguments: [key])
            let exactPairs = Set(previous.map { row in
                "\(row["block_id"] as String)\u{0}\(row["content_hash"] as String)"
            })
            var reusableByHash: [String: Row] = [:]
            for row in previous {
                let hash: String = row["content_hash"]
                if reusableByHash[hash] == nil { reusableByHash[hash] = row }
            }
            for block in currentBlocks {
                let id: String = block["id"]
                let hash: String = block["content_hash"]
                guard !exactPairs.contains("\(id)\u{0}\(hash)"),
                      let old = reusableByHash[hash] else { continue }
                try db.execute(sql: """
                    INSERT OR REPLACE INTO block_embeddings
                        (block_id, page_key, content_hash, model_id, dimension, vector)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """, arguments: [
                        id, key, hash, old["model_id"] as String,
                        old["dimension"] as Int, old["vector"] as Data,
                    ])
            }
        }
        try db.execute(sql: """
            DELETE FROM block_embeddings WHERE page_key = ? AND NOT EXISTS (
                SELECT 1 FROM blocks b WHERE b.id = block_embeddings.block_id
                AND b.page_key = block_embeddings.page_key
                AND b.content_hash = block_embeddings.content_hash)
            """, arguments: [key])
    }

    public func removePage(key: String) throws {
        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM block_embeddings WHERE page_key = ?", arguments: [key])
            try Self.deletePageRows(db, key: key)
            try db.execute(sql: "DELETE FROM recents WHERE page_key = ?", arguments: [key])
        }
        setSkeleton(nil, forPageKey: key)
        invalidateNumbering(key)
    }

    private static func deletePageRows(_ db: Database, key: String) throws {
        try db.execute(sql: "DELETE FROM pages WHERE name_key = ?", arguments: [key])
        try db.execute(sql: "DELETE FROM blocks WHERE page_key = ?", arguments: [key])
        try db.execute(sql: "DELETE FROM blocks_fts WHERE page_key = ?", arguments: [key])
        try db.execute(sql: "DELETE FROM page_refs WHERE page_key = ?", arguments: [key])
        try db.execute(sql: "DELETE FROM block_refs WHERE page_key = ?", arguments: [key])
        try db.execute(sql: "DELETE FROM tags WHERE page_key = ?", arguments: [key])
        try db.execute(sql: "DELETE FROM props WHERE page_key = ?", arguments: [key])
        try db.execute(sql: "DELETE FROM page_props WHERE page_key = ?", arguments: [key])
        try db.execute(sql: "DELETE FROM page_tags WHERE page_key = ?", arguments: [key])
        try db.execute(sql: "DELETE FROM page_aliases WHERE page_key = ?", arguments: [key])
    }

    public func fileStamp(forPageKey key: String) throws -> FileStamp? {
        try dbQueue.read { db in
            let row = try Row.fetchOne(
                db,
                sql: "SELECT file_mtime, file_size FROM pages WHERE name_key = ?",
                arguments: [key]
            )
            guard let row, let mtime: Double = row["file_mtime"],
                  let size: Int = row["file_size"] else { return nil }
            return FileStamp(mtime: mtime, size: size)
        }
    }

    /// All known file stamps in one query — the startup scan and the file
    /// watcher compare every page on disk, and a per-page query each is the
    /// dominant cost of those scans.
    public func fileStamps() throws -> [String: FileStamp] {
        try dbQueue.read { db in
            var stamps: [String: FileStamp] = [:]
            let rows = try Row.fetchAll(
                db, sql: "SELECT name_key, file_mtime, file_size FROM pages")
            for row in rows {
                guard let mtime: Double = row["file_mtime"],
                      let size: Int = row["file_size"] else { continue }
                stamps[row["name_key"]] = FileStamp(mtime: mtime, size: size)
            }
            return stamps
        }
    }

    public func clearAll() throws {
        try dbQueue.write { db in
            for table in ["pages", "blocks", "blocks_fts", "page_refs", "block_refs", "tags", "props", "page_props", "page_tags", "page_aliases", "block_embeddings"] {
                try db.execute(sql: "DELETE FROM \(table)")
            }
        }
        skeletonLock.lock()
        skeletons.removeAll()
        skeletonOrder.removeAll()
        skeletonLock.unlock()
        numberingLock.lock()
        numberingSnapshots.removeAll()
        numberingOrder.removeAll()
        numberingLock.unlock()
    }

    /// A forced rebuild must also remove rows whose owning page is missing.
    func removeOrphanedRows() throws {
        try dbQueue.write { db in
            for table in ["blocks", "blocks_fts", "page_refs", "block_refs", "tags", "props", "page_props", "page_tags", "page_aliases", "block_embeddings"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE page_key NOT IN (SELECT name_key FROM pages)")
            }
        }
    }

    // MARK: - Pages

    /// Resolves one unambiguous alias. Real page names always take precedence.
    public func canonicalPageKey(for name: String) throws -> String {
        try dbQueue.read { try Self.canonicalPageKey($0, key: PageName.key(name)) }
    }

    /// Resolves a name without fetching block counts or other listing metadata.
    func pageIdentity(named name: String) throws -> (key: String, name: String)? {
        let key = PageName.key(name)
        return try dbQueue.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT name_key, display_name FROM pages WHERE name_key = COALESCE(
                    (SELECT page_key FROM effective_page_aliases WHERE alias_name_lc = ?), ?)
                """, arguments: [key, key]) else { return nil }
            return (row["name_key"], row["display_name"])
        }
    }

    /// Includes referenced stubs and aliases, regardless of their display spelling.
    public func hasPage(named name: String) throws -> Bool {
        let key = PageName.key(name)
        return try dbQueue.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (
                    SELECT 1 FROM pages WHERE name_key = ?
                    UNION ALL SELECT 1 FROM effective_page_aliases WHERE alias_name_lc = ?
                    UNION ALL SELECT 1 FROM page_refs WHERE target_key = ?
                )
                """, arguments: [key, key, key]) ?? false
        }
    }

    private static func canonicalPageKey(_ db: Database, key: String) throws -> String {
        try String.fetchOne(db, sql: "SELECT page_key FROM effective_page_aliases WHERE alias_name_lc = ?",
                            arguments: [key]) ?? key
    }

    /// Alias names for autocomplete, carrying their target's identity and recency.
    public func aliasListings() throws -> [PageListing] {
        try dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT p.name_key, a.alias_name AS display_name, p.is_journal, p.journal_date,
                       p.file_exists, 0 AS block_count
                FROM effective_page_aliases a JOIN pages p ON p.name_key = a.page_key
                ORDER BY a.alias_name COLLATE NOCASE
                """).map(Self.listing(from:))
        }
    }

    public func allPages() throws -> [PageListing] {
        try dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT p.*, (SELECT COUNT(*) FROM blocks b WHERE b.page_key = p.name_key) AS block_count
                FROM pages p ORDER BY p.display_name COLLATE NOCASE
                """).map(Self.listing(from:))
        }
    }

    public func page(key: String) throws -> PageListing? {
        try dbQueue.read { db in
            try Row.fetchOne(
                db,
                sql: """
                    SELECT p.*, (SELECT COUNT(*) FROM blocks b WHERE b.page_key = p.name_key) AS block_count
                    FROM pages p WHERE p.name_key = ?
                    """,
                arguments: [key]
            ).map(Self.listing(from:))
        }
    }

    /// Page properties and block text are visible content in the feed.
    /// A blank block with only an ID still has nothing to read.
    private static let hasJournalContent = """
        (EXISTS (
            SELECT 1 FROM blocks b WHERE b.page_key = p.name_key
              AND TRIM(b.content, ' ' || char(9) || char(10) || char(13)) <> ''
        ) OR EXISTS (SELECT 1 FROM page_props pp WHERE pp.page_key = p.name_key))
        """

    /// Journal day keys that have something in them, newest first — what the
    /// journal home lists alongside today (SPEC §10). A day whose text you delete
    /// leaves a file holding one blank block; counting blocks rather than content
    /// kept such a day in the feed for good, showing the empty-page hint on it.
    public func journalDaysWithContent() throws -> [String] {
        try dbQueue.read { db in
            try String.fetchAll(db, sql: """
                SELECT p.name_key FROM pages p
                WHERE p.is_journal = 1 AND p.journal_date IS NOT NULL
                  AND \(Self.hasJournalContent)
                ORDER BY p.journal_date DESC
                """)
        }
    }

    public func journalPages() throws -> [PageListing] {
        try dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT p.*, (SELECT COUNT(*) FROM blocks b WHERE b.page_key = p.name_key) AS block_count
                FROM pages p WHERE p.is_journal = 1 AND p.journal_date IS NOT NULL
                ORDER BY p.journal_date DESC
                """).map(Self.listing(from:))
        }
    }

    /// A cheap fingerprint of the *set* of non-empty journal days, so the
    /// journal home can cache its (expensive) day list and only rebuild it when
    /// a day is actually added, deleted, or crosses empty↔non-empty — not on
    /// every keystroke. Far cheaper than `journalPages()`.
    ///
    /// It identifies *which* days are present, not just how many: a sorted count
    /// would miss "one day removed, another added in the same sync window" (the
    /// count is unchanged but the set differs).
    public func journalDaySignature() throws -> String {
        try dbQueue.read { db in
            try String.fetchOne(db, sql: """
                SELECT GROUP_CONCAT(name_key) FROM (
                    SELECT p.name_key AS name_key FROM pages p
                    WHERE p.is_journal = 1 AND p.journal_date IS NOT NULL
                      AND \(Self.hasJournalContent)
                    ORDER BY p.name_key
                )
                """) ?? ""
        }
    }

    /// Page names referenced somewhere but with no file — stubs (SPEC §3.2).
    /// Returns display-cased names as first encountered in a reference (the
    /// bare `MIN(rowid)` makes SQLite pick `target_display` from that row).
    public func stubPageNames() throws -> [String] {
        try dbQueue.read { db in
            try String.fetchAll(db, sql: """
                SELECT target_display, MIN(rowid) FROM page_refs
                WHERE target_key NOT IN (SELECT name_key FROM pages)
                  AND target_key NOT IN (SELECT alias_name_lc FROM effective_page_aliases)
                GROUP BY target_key
                ORDER BY target_key
                """)
        }
    }

    private static func listing(from row: Row) -> PageListing {
        PageListing(
            nameKey: row["name_key"],
            displayName: row["display_name"],
            isJournal: row["is_journal"],
            journalDate: row["journal_date"],
            fileExists: row["file_exists"],
            blockCount: row["block_count"]
        )
    }

    // MARK: - Backlinks (SPEC §9)

    /// Blocks anywhere in the graph that reference `pageKey` via `[[...]]`,
    /// plus blocks holding a `((ref))` to one of this page's blocks (§7.5).
    /// Self-references are excluded. O(incoming refs).
    public func backlinks(of pageKey: String) throws -> [BacklinkHit] {
        try dbQueue.read { db in
            let pageKey = try Self.canonicalPageKey(db, key: PageName.key(pageKey))
            let direct = try Row.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT b.id, b.page_key, b.content, b.position, p.display_name
                    FROM page_refs r
                    JOIN blocks b ON b.id = r.block_id
                    JOIN pages p ON p.name_key = b.page_key
                    WHERE r.target_key IN (
                        SELECT ? UNION ALL
                        SELECT alias_name_lc FROM effective_page_aliases WHERE page_key = ?
                    ) AND r.page_key <> ?
                    """,
                arguments: [pageKey, pageKey, pageKey]
            )
            let viaBlockRefs = try Row.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT src.id, src.page_key, src.content, src.position, p.display_name
                    FROM block_refs br
                    JOIN blocks tgt ON tgt.id = br.target_id
                    JOIN blocks src ON src.id = br.block_id
                    JOIN pages p ON p.name_key = src.page_key
                    WHERE tgt.page_key = ? AND src.page_key <> ?
                    """,
                arguments: [pageKey, pageKey]
            )
            var seen = Set<String>()
            var hits: [(hit: BacklinkHit, position: Int)] = []
            for row in direct + viaBlockRefs {
                let idString: String = row["id"]
                guard !seen.contains(idString), let uuid = UUID(uuidString: idString) else { continue }
                seen.insert(idString)
                hits.append((BacklinkHit(
                    blockID: uuid,
                    pageKey: row["page_key"],
                    pageDisplayName: row["display_name"],
                    content: row["content"]
                ), row["position"]))
            }
            // Document order within a page, so a parent comes before its children.
            return hits.sorted {
                ($0.hit.pageDisplayName, $0.position) < ($1.hit.pageDisplayName, $1.position)
            }.map(\.hit)
        }
    }

    private static func breadcrumb(_ db: Database, blockID: String) throws -> [String] {
        var crumbs: [String] = []
        var cursor: String? = blockID
        var hops = 0
        while let id = cursor, hops < 64 {
            let row = try Row.fetchOne(
                db,
                sql: "SELECT parent_id, content FROM blocks WHERE id = ?",
                arguments: [id]
            )
            guard let row else { break }
            if id != blockID { crumbs.append(row["content"]) }
            cursor = row["parent_id"]
            hops += 1
        }
        return crumbs.reversed()
    }

    /// Ancestor breadcrumb for one block (outermost first), looked up on
    /// demand. Reference lists no longer walk ancestors for every hit up
    /// front; each row fetches only its own breadcrumb when it renders.
    public func breadcrumb(ofBlock id: UUID) throws -> [String] {
        try dbQueue.read { db in
            try Self.breadcrumb(db, blockID: id.uuidString.lowercased())
        }
    }

    /// Ancestors of many blocks in one query, outermost first. Blocks without
    /// ancestors are absent from the result.
    public func breadcrumbs(ofBlocks ids: [UUID]) throws -> [UUID: [BreadcrumbItem]] {
        guard !ids.isEmpty else { return [:] }
        return try dbQueue.read { db in
            var result: [UUID: [(depth: Int, item: BreadcrumbItem)]] = [:]
            // Chunked to stay under SQLite's bound-variable limit.
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = ids[start..<min(start + 500, ids.count)].map { $0.uuidString.lowercased() }
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        WITH RECURSIVE up(hit, id, hops) AS (
                            SELECT b.id, b.parent_id, 1 FROM blocks b
                            WHERE b.id IN (\(marks)) AND b.parent_id IS NOT NULL
                            UNION ALL
                            SELECT up.hit, b.parent_id, up.hops + 1
                            FROM up JOIN blocks b ON b.id = up.id
                            WHERE b.parent_id IS NOT NULL AND up.hops < 64
                        )
                        SELECT up.hit, up.id, up.hops, b.content
                        FROM up JOIN blocks b ON b.id = up.id
                        """,
                    arguments: StatementArguments(chunk)
                )
                for row in rows {
                    guard let hit = UUID(uuidString: row["hit"]),
                          let id = UUID(uuidString: row["id"]) else { continue }
                    result[hit, default: []].append(
                        (row["hops"], BreadcrumbItem(id: id, content: row["content"])))
                }
            }
            return result.mapValues { $0.sorted { $0.depth > $1.depth }.map(\.item) }
        }
    }

    /// Blocks containing the page's name as plain text without brackets
    /// (case-insensitive, word-boundary). SPEC §9.2.
    public func unlinkedReferences(toPageNamed name: String) throws -> [SearchHit] {
        let candidates = try dbQueue.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT f.block_id, f.page_key, b.content, p.display_name
                    FROM blocks_fts f
                    JOIN blocks b ON b.id = f.block_id
                    JOIN pages p ON p.name_key = f.page_key
                    WHERE blocks_fts MATCH ? AND f.page_key <> ?
                    LIMIT 500
                    """,
                arguments: [ftsPhrase(name), PageName.key(name)]
            )
        }
        let match = InlineReferenceEditing.unlinkedMention(of: name)
        return candidates.compactMap { row in
            let content: String = row["content"]
            guard match(content) != nil,
                  let uuid = UUID(uuidString: row["block_id"]) else { return nil }
            return SearchHit(
                blockID: uuid,
                pageKey: row["page_key"],
                pageDisplayName: row["display_name"],
                content: content
            )
        }
    }

    /// Cheap probe for whether the Unlinked References section is worth
    /// showing: true if any block mentions the page name in the full-text
    /// index. This is the fast half of `unlinkedReferences` (no row fetch, no
    /// word-boundary regex), so the collapsed header costs almost nothing and
    /// the full scan runs only when the user expands the section. May
    /// over-report in the rare case where every candidate fails the precise
    /// word-boundary filter (header shows, expands to nothing).
    public func hasUnlinkedReferences(toPageNamed name: String) throws -> Bool {
        try dbQueue.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(
                    SELECT 1 FROM blocks_fts
                    WHERE blocks_fts MATCH ? AND page_key <> ?
                )
                """, arguments: [ftsPhrase(name), PageName.key(name)]) ?? false
        }
    }

    // MARK: - Tags (SPEC §8)

    public func allTags() throws -> [(tag: String, count: Int)] {
        try dbQueue.read { db in
            var counts: [String: Int] = [:]
            for table in ["tags", "page_tags"] {
                for row in try Row.fetchAll(db, sql: "SELECT tag, COUNT(*) AS n FROM \(table) GROUP BY tag") {
                    counts[row["tag"] as String, default: 0] += row["n"] as Int
                }
            }
            return counts.map { (tag: $0.key, count: $0.value) }.sorted {
                $0.count == $1.count ? $0.tag < $1.tag : $0.count > $1.count
            }
        }
    }

    /// All blocks carrying a tag, for the generated tag view.
    public func blocks(taggedWith tag: String) throws -> [BacklinkHit] {
        try dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT b.id, b.page_key, b.content, b.position, p.display_name
                    FROM tags t
                    JOIN blocks b ON b.id = t.block_id
                    JOIN pages p ON p.name_key = b.page_key
                    WHERE t.tag = ?
                    -- Document order within a page, so a parent comes before its children.
                    ORDER BY p.display_name COLLATE NOCASE, b.position
                    """,
                arguments: [tag.lowercased()]
            )
            return rows.compactMap { row -> BacklinkHit? in
                guard let uuid = UUID(uuidString: row["id"]) else { return nil }
                return BacklinkHit(
                    blockID: uuid,
                    pageKey: row["page_key"],
                    pageDisplayName: row["display_name"],
                    content: row["content"]
                )
            }
        }
    }

    /// Page-scoped tags produce page results, including pages with no blocks.
    public func pages(taggedWith tag: String) throws -> [BacklinkHit] {
        try dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT p.name_key, p.display_name FROM page_tags t
                JOIN pages p ON p.name_key = t.page_key
                WHERE t.tag = ? AND p.file_exists = 1
                ORDER BY p.journal_date DESC, p.display_name COLLATE NOCASE
                """, arguments: [tag.lowercased()]).map { row in
                    BacklinkHit(blockID: Self.pageHitBlockID, pageKey: row["name_key"],
                                pageDisplayName: row["display_name"], content: "")
                }
        }
    }

    // MARK: - Queries (§17)

    /// Runs a `{{query …}}` expression: returns the matching blocks (capped at
    /// `limit`, ordered by page) plus the full match count, so the UI can show
    /// "N of M". `excluding` drops the query's own host block from its results.
    public func runQuery(
        _ expr: QueryExpr, excluding excluded: UUID? = nil, limit: Int
    ) throws -> (hits: [BacklinkHit], total: Int) {
        let compiled = Self.compile(expr)
        var whereSQL = "(\(compiled.sql))"
        var whereArgs = compiled.args
        if let excluded {
            whereSQL += " AND b.id <> ?"
            whereArgs.append(excluded.uuidString.lowercased())
        }
        let pagePred = Self.compilePage(expr)
        return try dbQueue.read { db in
            // Block-level matches.
            let blockTotal = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM blocks b WHERE \(whereSQL)",
                arguments: StatementArguments(whereArgs)) ?? 0
            let rows = try Row.fetchAll(db, sql: """
                SELECT b.id, b.page_key, b.content, p.display_name
                FROM blocks b
                JOIN pages p ON p.name_key = b.page_key
                WHERE \(whereSQL)
                -- Journal days newest-first (journal_date DESC puts non-journal
                -- pages, with NULL dates, last), then other pages alphabetically.
                ORDER BY p.journal_date DESC, p.display_name COLLATE NOCASE,
                         b.position, b.content
                LIMIT ?
                """, arguments: StatementArguments(whereArgs + [limit]))
            var hits = rows.compactMap { row -> BacklinkHit? in
                guard let uuid = UUID(uuidString: row["id"]) else { return nil }
                return BacklinkHit(
                    blockID: uuid,
                    pageKey: row["page_key"],
                    pageDisplayName: row["display_name"],
                    content: row["content"])
            }
            var seenPages = Set(hits.map(\.pageKey))

            // Page-level matches: pages that satisfy a pure page-property query
            // via their preamble properties. These surface the page itself — even
            // one with no blocks (the Logseq page-properties layout) — so a
            // `{{query type:: person}}` lists every person page. A page already
            // present as a block hit isn't repeated.
            var pageTotal = 0
            if let pagePred {
                let pageRows = try Row.fetchAll(db, sql: """
                    SELECT p.name_key, p.display_name
                    FROM pages p
                    WHERE (\(pagePred.sql)) AND p.file_exists = 1
                    ORDER BY p.journal_date DESC, p.display_name COLLATE NOCASE
                    """, arguments: StatementArguments(pagePred.args))
                for row in pageRows {
                    let key: String = row["name_key"]
                    guard !seenPages.contains(key) else { continue }
                    seenPages.insert(key)
                    pageTotal += 1
                    if hits.count < limit {
                        hits.append(BacklinkHit(
                            blockID: Self.pageHitBlockID,
                            pageKey: key,
                            pageDisplayName: row["display_name"],
                            content: ""))
                    }
                }
            }
            return (hits, blockTotal + pageTotal)
        }
    }

    /// Compiles a `QueryExpr` to a parameterized SQL predicate over block `b`.
    /// Every node maps to a known clause — no free-form SQL, no injection.
    private static func compile(_ expr: QueryExpr) -> (sql: String, args: [DatabaseValueConvertible]) {
        switch expr {
        case .and(let subs):
            guard !subs.isEmpty else { return ("1", []) }
            let parts = subs.map(compile)
            return ("(" + parts.map(\.sql).joined(separator: " AND ") + ")", parts.flatMap(\.args))
        case .or(let subs):
            guard !subs.isEmpty else { return ("0", []) }
            let parts = subs.map(compile)
            return ("(" + parts.map(\.sql).joined(separator: " OR ") + ")", parts.flatMap(\.args))
        case .not(let inner):
            let c = compile(inner)
            return ("(NOT \(c.sql))", c.args)
        case .tag(let tag):
            return ("EXISTS (SELECT 1 FROM tags x WHERE x.block_id = b.id AND x.tag = ?)",
                    [tag.lowercased()])
        case .pageRef(let name):
            let canonical = "COALESCE((SELECT page_key FROM effective_page_aliases WHERE alias_name_lc = ?), ?)"
            let key = PageName.key(name)
            return ("""
                EXISTS (SELECT 1 FROM page_refs x WHERE x.block_id = b.id AND x.target_key IN (
                    SELECT \(canonical) UNION ALL
                    SELECT alias_name_lc FROM effective_page_aliases WHERE page_key = \(canonical)
                ))
                """, [key, key, key, key])
        case .task(let states):
            guard !states.isEmpty else { return ("0", []) }
            let marks = databaseQuestionMarks(count: states.count)
            // `IS NOT NULL` first so the clause is a true boolean (not SQL NULL)
            // for task-less blocks — otherwise `(not DONE)` would drop them.
            return ("(b.todo IS NOT NULL AND b.todo IN (\(marks)))", states.map { $0.rawValue })
        case .property(let key, let value):
            // A block's *own* property. Page properties (preamble `key:: value`,
            // which may belong to a page with no blocks at all) are matched
            // separately at the page level — see `compilePage` / `runQuery`.
            if let value {
                return ("EXISTS (SELECT 1 FROM props x WHERE x.block_id = b.id AND x.key = ? AND x.value = ?)",
                        [key, value])
            }
            return ("EXISTS (SELECT 1 FROM props x WHERE x.block_id = b.id AND x.key = ?)", [key])
        }
    }

    /// Sentinel block id for a *page-level* query hit — a page surfaced by a
    /// page-property match rather than a specific block. Such a hit carries empty
    /// content and renders as the page's name, so this id is never navigated to.
    static let pageHitBlockID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    /// Compiles the *page-level* reading of a query: which pages match purely by
    /// their page properties (preamble `key:: value` lines). Returns nil unless
    /// the query is built solely from property or tag terms (with `and`/`or`).
    /// Block-specific refs, tasks, and `not` cannot be decided from page
    /// properties alone, so those queries yield block matches only.
    private static func compilePage(_ expr: QueryExpr) -> (sql: String, args: [DatabaseValueConvertible])? {
        switch expr {
        case .property(let key, let value):
            if let value {
                return ("EXISTS (SELECT 1 FROM page_props pp WHERE pp.page_key = p.name_key AND pp.key = ? AND pp.value = ?)",
                        [key, value])
            }
            return ("EXISTS (SELECT 1 FROM page_props pp WHERE pp.page_key = p.name_key AND pp.key = ?)", [key])
        case .and(let subs):
            let parts = subs.map(compilePage)
            guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
            let ps = parts.compactMap { $0 }
            return ("(" + ps.map(\.sql).joined(separator: " AND ") + ")", ps.flatMap(\.args))
        case .or(let subs):
            let parts = subs.map(compilePage)
            guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
            let ps = parts.compactMap { $0 }
            return ("(" + ps.map(\.sql).joined(separator: " OR ") + ")", ps.flatMap(\.args))
        case .tag(let tag):
            return ("EXISTS (SELECT 1 FROM page_tags pt WHERE pt.page_key = p.name_key AND pt.tag = ?)",
                    [tag.lowercased()])
        case .not, .pageRef, .task:
            return nil
        }
    }

    /// Existing tags matching a prefix, for `#` autocomplete.
    public func tags(withPrefix prefix: String) throws -> [String] {
        try dbQueue.read { db in
            var tags = Set<String>()
            // Limit each indexed scan before merging, even for an empty prefix.
            for table in ["tags", "page_tags"] {
                let matches = try String.fetchAll(db,
                    sql: "SELECT DISTINCT tag FROM \(table) WHERE tag LIKE ? ESCAPE '\\' ORDER BY tag LIMIT 50",
                    arguments: [likePrefix(prefix.lowercased())])
                tags.formUnion(matches)
            }
            return Array(tags.sorted().prefix(50))
        }
    }

    // MARK: - Block refs

    /// Where does this block live? For `((ref))` resolution and navigation.
    public func locateBlock(_ id: UUID) throws -> (pageKey: String, content: String)? {
        try dbQueue.read { db in
            try Row.fetchOne(
                db,
                sql: "SELECT page_key, content FROM blocks WHERE id = ?",
                arguments: [id.uuidString.lowercased()]
            ).map { ($0["page_key"], $0["content"]) }
        }
    }

    /// The DFS-preorder position recorded for a block (its `position` column).
    /// Lets a block be relocated in a freshly-parsed page when its volatile id
    /// no longer matches the index (SPEC §7.1).
    public func position(ofBlock id: UUID) throws -> Int? {
        try dbQueue.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT position FROM blocks WHERE id = ?",
                arguments: [id.uuidString.lowercased()]
            )
        }
    }

    /// Reuses volatile IDs only while the file and parsed block sequence match the index.
    /// Called when loading or reindexing a file, before any live structural edits.
    func reuseIndexedIDs(in page: inout PageDocument, stamp: FileStamp?) throws {
        guard let stamp else { return }
        let rows: [Row] = try dbQueue.read { db in
            guard let row = try Row.fetchOne(db,
                sql: "SELECT file_mtime, file_size FROM pages WHERE name_key = ?",
                arguments: [page.nameKey]),
                let mtime: Double = row["file_mtime"], let size: Int = row["file_size"],
                stamp == FileStamp(mtime: mtime, size: size) else { return [] }
            return try Row.fetchAll(db,
                sql: "SELECT id, content, depth FROM blocks WHERE page_key = ? ORDER BY position",
                arguments: [page.nameKey])
        }
        let flat = page.blocks.flattened
        guard flat.count == rows.count, zip(flat, rows).allSatisfy({
            $0.content == $1["content"] && $0.raw?.depth == $1["depth"]
        }) else { return }
        var position = 0
        func restore(_ blocks: inout [Block]) {
            for i in blocks.indices {
                let block = blocks[i]
                let id = UUID(uuidString: rows[position]["id"])
                position += 1
                if !block.idPersisted, let id {
                    blocks[i] = Block(id: id, content: block.content, children: block.children,
                        collapsed: block.collapsed, idPersisted: false,
                        properties: block.properties, raw: block.raw)
                }
                restore(&blocks[i].children)
            }
        }
        restore(&page.blocks)
    }

    /// Only structure and numbering metadata. Result views need no file reads.
    public func numberingOutline(onPageNamed name: String) throws -> [Block] {
        try dbQueue.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT b.id, b.parent_id, p.key, p.value FROM blocks b
                LEFT JOIN props p ON p.block_id = b.id
                    AND p.key IN ('knopo.list-type', 'logseq.order-list-type')
                WHERE b.page_key = ? ORDER BY b.position
                """, arguments: [PageName.key(name)])
            var roots: [UUID] = []
            var children: [UUID: [UUID]] = [:]
            var properties: [UUID: [BlockProperty]] = [:]
            for row in rows {
                guard let id = UUID(uuidString: row["id"]) else { continue }
                if properties[id] == nil {
                    properties[id] = []
                    if let parent: String = row["parent_id"], let parentID = UUID(uuidString: parent) {
                        children[parentID, default: []].append(id)
                    } else { roots.append(id) }
                }
                if let key: String = row["key"], let value: String = row["value"] {
                    properties[id, default: []].append(BlockProperty(key: key, value: value))
                }
            }
            func build(_ id: UUID) -> Block {
                Block(id: id, children: (children[id] ?? []).map(build), properties: properties[id] ?? [])
            }
            return roots.map(build)
        }
    }

    /// How many blocks reference each of the given block ids (SPEC §7.4).
    public func incomingRefCount(forBlockIDs ids: [UUID]) throws -> Int {
        guard !ids.isEmpty else { return 0 }
        return try dbQueue.read { db in
            let marks = databaseQuestionMarks(count: ids.count)
            return try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM block_refs WHERE target_id IN (\(marks))",
                arguments: StatementArguments(ids.map { $0.uuidString.lowercased() })
            ) ?? 0
        }
    }

    /// Full-text block search for `((` autocomplete and Cmd+K.
    public func searchBlocks(_ query: String, limit: Int = 50) throws -> [SearchHit] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        return try searchBlocks(matching: ftsPrefixQuery(q), limit: limit)
    }

    /// Exact phrase search used by Ask's planned lexical queries. This remains
    /// separate from Cmd+K's token-prefix behavior.
    public func searchBlocks(
        exactPhrase phrase: String, limit: Int = 50, journalRange: ClosedRange<JournalDate>? = nil
    ) throws -> [SearchHit] {
        let phrase = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phrase.isEmpty else { return [] }
        return try searchBlocks(matching: ftsPhrase(phrase), limit: limit, eligibleOnly: true,
                                journalRange: journalRange)
    }

    /// Match any term. Multiword values remain exact phrases.
    public func searchBlocks(anyOf terms: [String], limit: Int = 50) throws -> [SearchHit] {
        let query = ftsTermQuery(terms)
        guard !query.isEmpty else { return [] }
        return try searchBlocks(matching: query, limit: limit, eligibleOnly: true)
    }

    private func searchBlocks(
        matching query: String, limit: Int, eligibleOnly: Bool = false,
        journalRange: ClosedRange<JournalDate>? = nil
    ) throws -> [SearchHit] {
        guard limit > 0 else { return [] }
        let eligibility = eligibleOnly ? "AND (\(embeddingEligibleSQL(alias: "b")))" : ""
        return try dbQueue.read { db in
            var args: StatementArguments = [query]
            if let journalRange {
                args += [journalRange.lowerBound.pageName, journalRange.upperBound.pageName]
            }
            args += [limit]
            return try Row.fetchAll(
                db,
                sql: """
                    SELECT f.block_id, f.page_key, b.content, p.display_name
                    FROM blocks_fts f
                    JOIN blocks b ON b.id = f.block_id
                    JOIN pages p ON p.name_key = f.page_key
                    WHERE blocks_fts MATCH ?
                    \(eligibility)
                    \(journalRange == nil ? "" : "AND p.journal_date BETWEEN ? AND ?")
                    ORDER BY rank LIMIT ?
                    """,
                arguments: args
            ).compactMap { row in
                guard let uuid = UUID(uuidString: row["block_id"]) else { return nil }
                return SearchHit(
                    blockID: uuid,
                    pageKey: row["page_key"],
                    pageDisplayName: row["display_name"],
                    content: row["content"]
                )
            }
        }
    }

    /// Prefer explicit priority markers across the whole selection. Only offer
    /// unmarked tasks for suggestions when there are no marked tasks.
    public func openTasks(
        in range: ClosedRange<JournalDate>?, limit: Int
    ) throws -> (tasks: [SearchHit], marked: Bool) {
        guard limit > 0 else { return ([], false) }
        return try dbQueue.read { db in
            var args = StatementArguments()
            if let range { args += [range.lowerBound.pageName, range.upperBound.pageName] }
            args += [limit]
            let rows = try Row.fetchAll(db, sql: """
                SELECT b.id, b.page_key, p.display_name, b.content,
                       (EXISTS (SELECT 1 FROM tags t WHERE t.block_id = b.id
                                AND t.tag IN ('urgent', 'important', 'critical'))
                        OR EXISTS (SELECT 1 FROM props x WHERE x.block_id = b.id
                                   AND lower(x.key) = 'priority' AND lower(trim(x.value)) IN ('high', 'urgent', 'critical'))
                        OR b.content LIKE 'TODO [#A] %' OR b.content LIKE '[ ] [#A] %') AS marked
                FROM blocks b JOIN pages p ON p.name_key = b.page_key
                WHERE b.todo = 'TODO' AND trim(b.content) NOT IN ('TODO', '[ ]')
                    \(range == nil ? "" : "AND p.journal_date BETWEEN ? AND ?")
                ORDER BY marked DESC, p.journal_date DESC, p.display_name COLLATE NOCASE, b.position
                LIMIT ?
                """, arguments: args)
            let marked: Bool = rows.first?["marked"] ?? false
            let tasks = rows.compactMap { row -> SearchHit? in
                guard row["marked"] as Bool == marked, let id = UUID(uuidString: row["id"]) else { return nil }
                return SearchHit(blockID: id, pageKey: row["page_key"],
                                 pageDisplayName: row["display_name"], content: row["content"])
            }
            return (tasks, marked)
        }
    }

    /// Visit each day before taking another block from the same day.
    /// Sample across the period and within each day in case the prompt fills up.
    public func journalOverview(in range: ClosedRange<JournalDate>, limit: Int) throws -> [SearchHit] {
        guard limit > 0 else { return [] }
        return try dbQueue.read { db in
            let cursor = try Row.fetchCursor(db, sql: """
                WITH days AS (
                    SELECT name_key, display_name, journal_date,
                           NTILE(4) OVER (ORDER BY journal_date DESC) AS period
                    FROM pages WHERE journal_date BETWEEN ? AND ?
                ), sections AS (
                    SELECT b.id, b.position, d.display_name, d.journal_date, d.period,
                           NTILE(4) OVER (PARTITION BY b.page_key ORDER BY b.position) AS section
                    FROM days d JOIN blocks b ON b.page_key = d.name_key
                    WHERE \(embeddingEligibleSQL(alias: "b"))
                ), ranked AS (
                    SELECT id, display_name, journal_date, period, section,
                           ROW_NUMBER() OVER (PARTITION BY journal_date, section ORDER BY position) AS ordinal
                    FROM sections
                ), ordered AS (
                    SELECT id, display_name, ordinal, section, period,
                           ROW_NUMBER() OVER (PARTITION BY period, ordinal, section ORDER BY journal_date DESC) AS turn
                    FROM ranked
                )
                SELECT b.id, b.page_key, o.display_name, substr(b.content, 1, 1000) AS excerpt
                FROM ordered o JOIN blocks b ON b.id = o.id
                ORDER BY o.ordinal, o.section, o.turn, o.period
                """, arguments: [range.lowerBound.pageName, range.upperBound.pageName])
            var seen = Set<String>()
            var hits: [SearchHit] = []
            while hits.count < limit, let row = try cursor.next() {
                try Task.checkCancellation()
                let text: String = row["excerpt"]
                guard seen.insert(text).inserted, let id = UUID(uuidString: row["id"]) else { continue }
                hits.append(SearchHit(blockID: id, pageKey: row["page_key"],
                                      pageDisplayName: row["display_name"], content: text))
            }
            return hits
        }
    }

    /// Direct structural context for an Ask evidence block. Each returned row
    /// keeps its own id so generated citations can point to the block that
    /// actually contains the supporting evidence sentence.
    public func contextBlocks(around blockID: UUID, childLimit: Int = 2) throws -> [SearchHit] {
        guard childLimit >= 0 else { return [] }
        return try dbQueue.read { db in
            guard let focus = try Row.fetchOne(db, sql: """
                SELECT b.parent_id, b.page_key, p.display_name
                FROM blocks b JOIN pages p ON p.name_key = b.page_key
                WHERE b.id = ?
                """, arguments: [blockID.uuidString.lowercased()]) else { return [] }
            let pageKey: String = focus["page_key"]
            let displayName: String = focus["display_name"]
            var rows: [Row] = []
            if let parentID: String = focus["parent_id"],
               let parent = try Row.fetchOne(db, sql: """
                   SELECT id, content FROM blocks b WHERE id = ? AND (\(embeddingEligibleSQL(alias: "b")))
                   """, arguments: [parentID]) {
                rows.append(parent)
            }
            if childLimit > 0 {
                rows += try Row.fetchAll(db, sql: """
                    SELECT id, content FROM blocks b
                    WHERE page_key = ? AND parent_id = ? AND (\(embeddingEligibleSQL(alias: "b")))
                    ORDER BY position LIMIT ?
                    """, arguments: [pageKey, blockID.uuidString.lowercased(), childLimit])
            }
            return rows.compactMap { row in
                guard let id = UUID(uuidString: row["id"]) else { return nil }
                return SearchHit(
                    blockID: id, pageKey: pageKey,
                    pageDisplayName: displayName, content: row["content"])
            }
        }
    }

    // MARK: - On-device semantic index

    /// Resume after the last block so each batch skips the part already indexed.
    /// If that block was deleted, resume from the beginning.
    public func pendingEmbeddingInputs(
        modelID: String, limit: Int = 32, after blockID: UUID? = nil
    ) throws -> [EmbeddingInput] {
        guard limit > 0 else { return [] }
        return try dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT b.id, b.content, b.content_hash
                FROM blocks b
                LEFT JOIN block_embeddings e ON e.block_id = b.id
                WHERE b.rowid > COALESCE((SELECT rowid FROM blocks WHERE id = ?), 0)
                  AND (\(embeddingEligibleSQL(alias: "b")))
                  AND (e.block_id IS NULL OR e.content_hash <> b.content_hash OR e.model_id <> ?)
                ORDER BY b.rowid
                LIMIT ?
                """, arguments: [blockID?.uuidString.lowercased(), modelID, limit]).compactMap { row in
                    guard let id = UUID(uuidString: row["id"]) else { return nil }
                    return EmbeddingInput(
                        blockID: id, content: row["content"], contentHash: row["content_hash"])
                }
        }
    }

    public func embeddingIndexStatus(modelID: String) throws -> EmbeddingIndexStatus {
        try dbQueue.read { db in
            let counts = try Row.fetchOne(db, sql: """
                SELECT COUNT(*) AS total, COUNT(e.block_id) AS completed
                FROM blocks b LEFT JOIN block_embeddings e
                  ON e.block_id = b.id AND e.content_hash = b.content_hash AND e.model_id = ?
                WHERE \(embeddingEligibleSQL(alias: "b"))
                """, arguments: [modelID])!
            return EmbeddingIndexStatus(completed: counts["completed"], total: counts["total"])
        }
    }

    /// Keep the Related query bounded and use the same prose filter as backfill.
    public func embeddingText(forPageKey pageKey: String, characterLimit: Int = 4_000) throws -> String {
        guard characterLimit > 0 else { return "" }
        return try dbQueue.read { db in
            let contents = try String.fetchAll(db, sql: """
                SELECT b.content FROM blocks b
                WHERE b.page_key = ? AND (\(embeddingEligibleSQL(alias: "b")))
                ORDER BY b.position
                """, arguments: [pageKey])
            var result = ""
            for content in contents {
                let separator = result.isEmpty ? "" : "\n"
                let room = characterLimit - result.count - separator.count
                guard room > 0 else { break }
                result += separator + String(content.prefix(room))
            }
            return result
        }
    }

    /// Commits a vector only if the indexed block still has the content that
    /// was embedded. This closes the race with a save or external edit while a
    /// background embedding calculation is in flight.
    public func storeEmbedding(
        _ vector: [Float], for input: EmbeddingInput, modelID: String
    ) throws {
        guard !vector.isEmpty, vector.allSatisfy(\.isFinite) else { return }
        try writeEmbedding(
            vectorData(vector), dimension: vector.count, input: input, modelID: modelID)
    }

    /// Marks text the current system model could not represent. It is still
    /// retried after either the text or model revision changes, without making
    /// every background backfill spin forever on the same block.
    public func skipEmbedding(_ input: EmbeddingInput, modelID: String) throws {
        try writeEmbedding(Data(), dimension: 0, input: input, modelID: modelID)
    }

    private func writeEmbedding(
        _ data: Data, dimension: Int, input: EmbeddingInput, modelID: String
    ) throws {
        try dbQueue.write { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO block_embeddings
                    (block_id, page_key, content_hash, model_id, dimension, vector)
                SELECT id, page_key, content_hash, ?, ?, ? FROM blocks
                WHERE id = ? AND content_hash = ?
                """, arguments: [
                    modelID, dimension, data,
                    input.blockID.uuidString.lowercased(), input.contentHash,
                ])
        }
    }

    public func semanticSearch(
        vector query: [Float], modelID: String, limit: Int = 50,
        excludingPageKey: String? = nil, excludingBlockID: UUID? = nil,
        excludingContent: String? = nil, minimumScore: Float? = nil
    ) throws -> [SemanticHit] {
        try scanEmbeddings(
            vector: query, modelID: modelID, limit: limit,
            excludingPageKey: excludingPageKey, excludingBlockID: excludingBlockID,
            excludingContent: excludingContent, minimumScore: minimumScore).hits
    }

    /// Keep the candidate count from the scan so Cmd+K can judge weak
    /// matches against the size of the index without another database read.
    func scanEmbeddings(
        vector query: [Float], modelID: String, limit: Int = 50,
        excludingPageKey: String? = nil, excludingBlockID: UUID? = nil,
        excludingContent: String? = nil, minimumScore: Float? = nil,
        excludingTextQuery: String? = nil, forEvidence: Bool = false,
        journalRange: ClosedRange<JournalDate>? = nil,
        performanceRequestID: String? = nil,
        performanceQueryIndex: Int? = nil
    ) throws -> (hits: [SemanticHit], scanned: Int) {
        guard !query.isEmpty, limit > 0 else { return ([], 0) }
        let totalStarted = CacheAIPerformanceLog.now()
        var fields = ["dimension=\(query.count)"]
        if let performanceQueryIndex { fields.append("query_index=\(performanceQueryIndex)") }
        CacheAIPerformanceLog.emit(
            requestID: performanceRequestID, event: "semantic.started", fields: fields)

        var top = TopScores(limit: limit)
        var scanned = 0
        var truncated = false
        let result = try dbQueue.read { db -> [SemanticHit] in
            let axis = forEvidence
                ? try Self.sharedDirection(db, modelID: modelID, dimension: query.count) : nil
            var focus = query
            var cutoff = minimumScore ?? -1
            if let axis {
                focus = vDSP.subtract(query, vDSP.multiply(vDSP.dot(query, axis), axis))
                cutoff = max(cutoff, 0.25)
            } else if forEvidence {
                // Without a baseline only trust near-identical matches.
                cutoff = max(cutoff, 0.95)
            }
            let norm = vDSP.sumOfSquares(focus).squareRoot()
            guard norm.isFinite, norm > 0 else { return [] }
            if axis != nil, norm * norm <= Float.ulpOfOne * vDSP.sumOfSquares(query) { return [] }
            // `block_embeddings` carries its own page_key, so exclusions need no
            // join and the scan never touches the blocks table.
            var predicate = "model_id = ? AND dimension = ?"
            var args: [DatabaseValueConvertible] = [modelID, query.count]
            if let journalRange {
                predicate += " AND page_key IN (SELECT name_key FROM pages WHERE journal_date BETWEEN ? AND ?)"
                args += [journalRange.lowerBound.pageName, journalRange.upperBound.pageName]
            }
            if let excludingPageKey {
                predicate += " AND page_key <> ?"
                args.append(excludingPageKey)
            }
            if let excludingBlockID {
                predicate += " AND block_id <> ?"
                args.append(excludingBlockID.uuidString.lowercased())
            }
            if let excludingContent {
                predicate += " AND content_hash <> ?"
                args.append(embeddingContentHash(excludingContent))
            }
            if let excludingTextQuery {
                predicate += " AND block_id NOT IN (SELECT block_id FROM blocks_fts WHERE blocks_fts MATCH ?)"
                args.append(ftsPrefixQuery(excludingTextQuery))
            }
            let cursor = try Row.fetchCursor(db, sql: """
                SELECT block_id, vector FROM block_embeddings
                WHERE \(predicate) LIMIT \(Self.semanticScanLimit + 1)
                """, arguments: StatementArguments(args))
            while let row = try cursor.next() {
                scanned += 1
                if scanned > Self.semanticScanLimit { truncated = true; break }
                let data: Data = row["vector"]
                guard let score = Self.cosine(
                    query: focus, queryNorm: norm, candidate: data, axis: axis) else { continue }
                if score < cutoff { continue }
                top.offer(id: row["block_id"], score: score)
            }
            CacheAIPerformanceLog.emit(
                requestID: performanceRequestID, event: "semantic.scan_complete",
                startedAt: totalStarted, fields: fields + ["scanned=\(scanned)", "kept=\(top.count)"])
            var ranked = top.sorted()
            // More candidates raise the best score expected by chance.
            if axis != nil, scanned > 1 {
                let threshold = 0.145 * sqrt(log(Float(scanned)))
                ranked.removeAll { $0.score < threshold }
            }
            return try Self.materialize(db, ranked)
        }
        if truncated {
            Self.logger.notice(
                "Semantic scan hit its \(Self.semanticScanLimit) vector cap; results are partial")
        }
        CacheAIPerformanceLog.emit(
            requestID: performanceRequestID, event: "semantic.complete",
            startedAt: totalStarted, fields: fields + ["results=\(result.count)"])
        return (result, min(scanned, Self.semanticScanLimit))
    }

    /// Cap on one scan, so a pathological graph degrades to partial results
    /// rather than unbounded work. Logged when reached.
    static let semanticScanLimit = 100_000

    /// Estimate the direction shared across unrelated notes.
    /// Sample by UUID to avoid taking all the examples from the first page.
    private static func sharedDirection(
        _ db: Database, modelID: String, dimension: Int
    ) throws -> [Float]? {
        // Unary plus keeps SQLite on the UUID index. Otherwise it sorts
        // all vectors for this model to find the first 256.
        // Deduplicate only the bounded sample so repeated templates
        // cannot dominate the average.
        let rows = try Data.fetchCursor(db, sql: """
            SELECT DISTINCT vector FROM (
                SELECT vector FROM block_embeddings
                WHERE +model_id = ? AND +dimension = ?
                ORDER BY block_id LIMIT 256
            )
            """, arguments: [modelID, dimension])
        var sum = [Float](repeating: 0, count: dimension)
        var count = 0
        while let data = try rows.next() {
            guard let vector = decodeVector(data), vector.count == dimension else { continue }
            vDSP.add(sum, vector, result: &sum)
            count += 1
        }
        let length = vDSP.sumOfSquares(sum).squareRoot()
        guard count > 1, length.isFinite, length > 0 else { return nil }
        return vDSP.divide(sum, length)
    }

    private static func cosine(
        query: [Float], queryNorm: Float, candidate: Data, axis: [Float]?
    ) -> Float? {
        candidate.withUnsafeBytes { raw -> Float? in
            let floats = raw.bindMemory(to: Float.self)
            guard floats.count == query.count else { return nil }
            var dot: Float = 0
            var candidateNorm: Float = 0
            query.withUnsafeBufferPointer { queryBuffer in
                dot = vDSP.dot(queryBuffer, floats)
                candidateNorm = vDSP.sumOfSquares(floats)
                // The query is already perpendicular to the shared direction.
                // Only the candidate's length still needs adjusting.
                if let axis {
                    let projection = vDSP.dot(axis, floats)
                    candidateNorm -= projection * projection
                    if candidateNorm <= Float.ulpOfOne * projection * projection { candidateNorm = 0 }
                }
            }
            guard dot.isFinite, candidateNorm.isFinite, candidateNorm > 0 else { return nil }
            return min(1, max(-1, dot / (queryNorm * candidateNorm.squareRoot())))
        }
    }

    /// Reads block text and page name for the winners alone.
    private static func materialize(
        _ db: Database, _ ranked: [(id: String, score: Float)]
    ) throws -> [SemanticHit] {
        guard !ranked.isEmpty else { return [] }
        let placeholders = ranked.map { _ in "?" }.joined(separator: ",")
        let rows = try Row.fetchAll(db, sql: """
            SELECT b.id, b.page_key, b.content, b.position, p.display_name
            FROM blocks b JOIN pages p ON p.name_key = b.page_key
            WHERE b.id IN (\(placeholders))
            """, arguments: StatementArguments(ranked.map(\.id)))
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0["id"] as String, $0) })
        return ranked.compactMap { entry in
            guard let row = byID[entry.id], let id = UUID(uuidString: entry.id) else { return nil }
            let hit = SearchHit(
                blockID: id, pageKey: row["page_key"],
                pageDisplayName: row["display_name"], content: row["content"])
            return SemanticHit(hit: hit, score: entry.score, position: row["position"])
        }
    }

    public static let textMatchLimit = 20
    public static let similarMatchLimit = 5

    /// Return text matches in FTS order and reserve a separate allowance
    /// for semantic matches even when the full-text list is full.
    public func retrieve(
        _ query: String, semanticVector: [Float]?, modelID: String?,
        limit: Int = textMatchLimit + similarMatchLimit
    ) throws -> [SearchHit] {
        guard limit > 0 else { return [] }
        var hits = try searchBlocks(query, limit: min(limit, Self.textMatchLimit))
        guard hits.count < limit, let semanticVector, let modelID else { return hits }
        let floor: Float = 0.795
        let window: Float = 0.025
        // A full list may have more literal matches beyond the display limit.
        // Exclude them before ranking so they cannot fill the semantic slots.
        let (neighbors, scanned) = try scanEmbeddings(
            vector: semanticVector, modelID: modelID, limit: Self.textMatchLimit + Self.similarMatchLimit,
            minimumScore: floor - window, excludingTextQuery: hits.count == Self.textMatchLimit ? query : nil)
        var seen = Set(hits.map(\.content))
        let distinct = neighbors.filter { seen.insert($0.hit.content).inserted }
        guard let best = distinct.first?.score else { return hits }

        // A tight cluster of weak E5 scores often means the topic is absent.
        // Strong matches can legitimately tie, especially on repeated topics.
        if best < 0.84, distinct.count >= Self.similarMatchLimit {
            let gap = min(0.025, max(0.015, 0.002 * sqrt(Float(scanned))))
            if best - distinct[Self.similarMatchLimit - 1].score < gap { return hits }
        }
        for neighbor in distinct.prefix(min(limit - hits.count, Self.similarMatchLimit)) {
            if neighbor.score < max(floor, best - window) { break }
            var hit = neighbor.hit
            hit.isSemantic = true
            hits.append(hit)
        }
        return hits
    }

    /// Ask-specific candidate generation from an already focused local query.
    /// There is intentionally no natural-language question parameter:
    /// conversational framing cannot accidentally leak back into retrieval.
    public func retrieveFocused(
        phrases: [String], lexicalTerms: [String], semanticVector: [Float]?,
        modelID: String?, limit: Int = 80, journalRange: ClosedRange<JournalDate>? = nil,
        performanceRequestID: String? = nil
    ) throws -> [SearchHit] {
        guard limit > 0 else { return [] }
        let totalStarted = CacheAIPerformanceLog.now()
        CacheAIPerformanceLog.emit(
            requestID: performanceRequestID, event: "retrieval.focused_started",
            fields: [
                "phrases=\(phrases.count)",
                "terms=\(lexicalTerms.count)",
                "semantic_queries=\(semanticVector == nil ? 0 : 1)",
            ])
        var rankedLists: [(ids: [UUID], weight: Double)] = []
        var hitsByID: [UUID: SearchHit] = [:]
        func add(_ hits: [SearchHit], weight: Double) {
            guard !hits.isEmpty else { return }
            for hit in hits where hitsByID[hit.blockID] == nil { hitsByID[hit.blockID] = hit }
            rankedLists.append((ids: hits.map(\.blockID), weight: weight))
        }
        for (index, phrase) in phrases.enumerated() {
            let exactStarted = CacheAIPerformanceLog.now()
            let exact = try searchBlocks(exactPhrase: phrase, limit: 40, journalRange: journalRange)
            CacheAIPerformanceLog.emit(
                requestID: performanceRequestID, event: "retrieval.fts_exact",
                startedAt: exactStarted,
                fields: [
                    "query_index=\(index)", "query_utf8=\(phrase.utf8.count)",
                    "results=\(exact.count)",
                ])
            add(exact, weight: 1.8)
            let prefixStarted = CacheAIPerformanceLog.now()
            let prefix = try searchBlocks(
                matching: ftsPrefixQuery(phrase), limit: 40, eligibleOnly: true, journalRange: journalRange)
            CacheAIPerformanceLog.emit(
                requestID: performanceRequestID, event: "retrieval.fts_prefix",
                startedAt: prefixStarted,
                fields: [
                    "query_index=\(index)", "query_utf8=\(phrase.utf8.count)",
                    "results=\(prefix.count)",
                ])
            add(prefix, weight: 1.25)
        }
        let termsStarted = CacheAIPerformanceLog.now()
        let terms = ftsTermQuery(lexicalTerms, requirePair: true)
        let termHits = terms.isEmpty ? [] : try searchBlocks(
            matching: terms, limit: 60, eligibleOnly: true, journalRange: journalRange)
        CacheAIPerformanceLog.emit(
            requestID: performanceRequestID, event: "retrieval.fts_terms",
            startedAt: termsStarted,
            fields: ["terms=\(lexicalTerms.count)", "results=\(termHits.count)"])
        add(termHits, weight: 0.7)
        if let modelID, let semanticVector {
            add(try scanEmbeddings(
                vector: semanticVector, modelID: modelID, limit: 60, forEvidence: true, journalRange: journalRange,
                performanceRequestID: performanceRequestID,
                performanceQueryIndex: 0)
                .hits.map(\.hit), weight: 1.25)
        }
        let fusionStarted = CacheAIPerformanceLog.now()
        let fused = SemanticRanker.fuse(rankedLists: rankedLists, limit: limit)
            .compactMap { hitsByID[$0] }
        CacheAIPerformanceLog.emit(
            requestID: performanceRequestID, event: "retrieval.fusion_complete",
            startedAt: fusionStarted,
            fields: ["ranked_lists=\(rankedLists.count)", "results=\(fused.count)"])
        CacheAIPerformanceLog.emit(
            requestID: performanceRequestID, event: "retrieval.focused_complete",
            startedAt: totalStarted,
            fields: [
                "phrases=\(phrases.count)",
                "terms=\(lexicalTerms.count)",
                "semantic_queries=\(semanticVector == nil ? 0 : 1)",
                "results=\(fused.count)",
            ])
        return fused
    }

    // MARK: - Recents (SPEC §11.2)

    public func recordVisit(pageKey: String) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO recents (page_key, opened_at) VALUES (?, ?)",
                arguments: [pageKey, Date().timeIntervalSince1970]
            )
            // Keep only the most recent 20 distinct pages.
            try db.execute(sql: """
                DELETE FROM recents WHERE page_key NOT IN
                (SELECT page_key FROM recents ORDER BY opened_at DESC LIMIT 20)
                """)
        }
    }

    public func recentPageKeys() throws -> [String] {
        try dbQueue.read { db in
            try String.fetchAll(db, sql: "SELECT page_key FROM recents ORDER BY opened_at DESC LIMIT 20")
        }
    }

    public func clearRecents() throws {
        // TODO: expose this from the Recents list itself when that UI is
        // designed; it deliberately does not belong in Graph Settings.
        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM recents")
        }
    }

    public func renameInRecents(oldKey: String, newKey: String) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "UPDATE OR REPLACE recents SET page_key = ? WHERE page_key = ?",
                arguments: [newKey, oldKey]
            )
        }
    }

    // MARK: - Rename support

    /// Page keys of every page holding a `[[target]]` reference.
    public func pagesReferencing(pageKey: String) throws -> [String] {
        try dbQueue.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT DISTINCT page_key FROM page_refs WHERE target_key = ?",
                arguments: [pageKey]
            )
        }
    }

    /// Page keys of every page using a tag.
    public func pagesUsingTag(_ tag: String) throws -> [String] {
        try dbQueue.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT DISTINCT page_key FROM (SELECT page_key, tag FROM tags UNION ALL SELECT page_key, tag FROM page_tags) WHERE tag = ?",
                arguments: [tag.lowercased()]
            )
        }
    }
}

private func vectorData(_ vector: [Float]) -> Data {
    var data = Data(capacity: vector.count * MemoryLayout<UInt32>.size)
    for value in vector {
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }
    return data
}

private func decodeVector(_ data: Data) -> [Float]? {
    let width = MemoryLayout<UInt32>.size
    guard !data.isEmpty, data.count.isMultiple(of: width) else { return nil }
    var vector = Array(repeating: Float.zero, count: data.count / width)
    _ = vector.withUnsafeMutableBytes { destination in
        data.copyBytes(to: destination)
    }
    #if _endian(big)
    for index in vector.indices {
        vector[index] = Float(bitPattern: vector[index].bitPattern.byteSwapped)
    }
    #endif
    return vector
}

// MARK: - FTS query helpers

/// Quotes user input as an FTS5 phrase with prefix matching on the last token.
func ftsPrefixQuery(_ input: String) -> String {
    let tokens = input
        .components(separatedBy: .whitespacesAndNewlines)
        .filter { !$0.isEmpty }
        .map { $0.replacingOccurrences(of: "\"", with: "\"\"") }
    guard !tokens.isEmpty else { return "\"\"" }
    var quoted = tokens.map { "\"\($0)\"" }
    quoted[quoted.count - 1] += "*"
    return quoted.joined(separator: " ")
}

/// Quotes a page name as an exact FTS5 phrase.
func ftsPhrase(_ input: String) -> String {
    "\"" + input.replacingOccurrences(of: "\"", with: "\"\"") + "\""
}

/// Quote and deduplicate the terms before requiring one or two matches.
func ftsTermQuery(_ inputs: [String], requirePair: Bool = false) -> String {
    var seen = Set<String>()
    var phrases: [String] = []
    for input in inputs {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { continue }
        let key = trimmed.folding(
            options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        guard seen.insert(key).inserted else { continue }
        phrases.append(ftsPhrase(trimmed))
    }
    // For multiple keywords a single shared word is weak evidence. Accept
    // any two terms even when the remaining words are missing.
    if requirePair, phrases.count > 1 {
        return phrases.indices.dropLast().map { i in
            let rest = phrases.dropFirst(i + 1).joined(separator: " OR ")
            return "\(phrases[i]) AND (\(rest))"
        }.joined(separator: " OR ")
    }
    return phrases.joined(separator: " OR ")
}

func likePrefix(_ input: String) -> String {
    let escaped = input
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "%", with: "\\%")
        .replacingOccurrences(of: "_", with: "\\_")
    return escaped + "%"
}
