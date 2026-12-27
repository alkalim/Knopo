import Foundation
import GRDB
import Testing
@testable import KnopoCore

/// Opt-in scaling checks for the index. Run in release:
/// KNOPO_BENCH=1 ./scripts/test.sh -c release --filter CacheDBBenchmark
@Suite struct CacheDBBenchmark {
    /// An index on disk with `pages` pages of `blocksPerPage` blocks each.
    static func fixture(pages: Int, blocksPerPage: Int) throws -> (cache: CacheDB, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-bench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cache = try CacheDB(url: directory.appendingPathComponent("cache.db"))
        for page in 0..<pages {
            try cache.indexPage(document(page, blocks: blocksPerPage), stamp: nil)
        }
        return (cache, directory)
    }

    static func document(_ page: Int, blocks: Int) -> PageDocument {
        let words = ["garden", "trail", "harbor", "lantern", "meadow", "orchard", "quarry", "ridge"]
        return PageDocument(
            name: "Page \(page)",
            blocks: (0..<blocks).map { block in
                Block(content: "note \(page) item \(block) about \(words[(page + block) % words.count]) "
                    + "and \(words[(page * 7 + block * 3) % words.count]) #topic\(page % 50)")
            },
            isJournal: false, fileExists: true)
    }

    private static func milliseconds(_ runs: Int, _ body: (Int) throws -> Void) rethrows -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        for run in 0..<runs { try body(run) }
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 / Double(runs)
    }

    /// Removing or rebuilding one page must cost the same in a small and a large graph.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["KNOPO_BENCH"] != nil))
    func pageRemovalAndRebuildScaling() throws {
        for pages in [500, 2_000, 4_000] {
            let buildStart = DispatchTime.now().uptimeNanoseconds
            let (cache, directory) = try Self.fixture(pages: pages, blocksPerPage: 100)
            defer { try? FileManager.default.removeItem(at: directory) }
            let build = Double(DispatchTime.now().uptimeNanoseconds - buildStart) / 1_000_000_000

            let absent = try Self.milliseconds(20) { try cache.removePage(key: "absent \($0)") }
            // One more block is a structural change, so the whole page is rebuilt.
            let rebuild = try Self.milliseconds(20) { try cache.indexPage(Self.document($0, blocks: 101), stamp: nil) }
            let remove = try Self.milliseconds(20) { try cache.removePage(key: PageName.key("Page \($0 + 100)")) }
            expectEqual(try cache.searchBlocks("item 100").count > 0, true)
            // The one-time upgrade of an index that has no search row recorded yet.
            let db = try DatabaseQueue(path: directory.appendingPathComponent("cache.db").path)
            try db.write { try $0.execute(sql: "UPDATE blocks SET fts_rowid = NULL") }
            let upgrade = try Self.milliseconds(1) { _ in try db.write { try CacheDB.mapSearchRows($0) } }
            print(String(format: "CacheDB bench: %7d blocks  build %6.1f s  absent page %7.3f ms  "
                         + "rebuild page %7.3f ms  remove page %7.3f ms  upgrade %6.0f ms",
                         pages * 100, build, absent, rebuild, remove, upgrade))
        }
    }
}
