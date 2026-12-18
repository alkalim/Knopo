import Foundation
import KnopoCore
import Testing
@testable import Knopo

@Suite struct E5EncoderTests {
    @Test func missingModelKeepsFullTextSearchAndPendingBlocks() async throws {
        let cache = try CacheDB()
        let block = Block(content: "Book a hotel")
        try cache.indexPage(PageDocument(name: "Travel", blocks: [block]), stamp: nil)
        let service = OnDeviceAIService(cache: cache)
        let model = E5Encoder(directory: URL.temporaryDirectory.appending(path: UUID().uuidString))
        let failure = await service.backfill(using: model) { _ in }
        #expect(failure != nil)
        let hits = await service.retrieve("hotel")
        #expect(hits.map(\.blockID) == [block.id])
        #expect(try cache.pendingEmbeddingInputs(modelID: E5Encoder.modelID).count == 1)
    }

    // Optional integration fixture. Tests never download model files.
    private static let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "build/test-e5")

    @Test(.enabled(if: FileManager.default.fileExists(atPath: fixture.path)))
    func relatedFindsAParaphraseInATwoPageGraph() async throws {
        let cache = try CacheDB()
        let trip = Block(content: "We should reserve a room in Lisbon")
        let hotel = Block(content: "Book a hotel in Lisbon")
        try cache.indexPage(PageDocument(name: "Trip", blocks: [trip]), stamp: nil)
        try cache.indexPage(PageDocument(name: "Stay", blocks: [hotel]), stamp: nil)
        let service = OnDeviceAIService(cache: cache)
        let model = E5Encoder(directory: Self.fixture)
        let failure = await service.backfill(using: model) { _ in }
        try #require(failure == nil)
        let related = await service.related(toPageKey: PageName.key("Trip"))
        #expect(related.map(\.hit.blockID) == [hotel.id])
        let hits = await service.retrieve("забронировать гостиницу")
        #expect(hits.contains { $0.blockID == hotel.id })
        #expect(await service.retrieve("quasar").isEmpty)
    }

    @MainActor
    @Test(.enabled(if: FileManager.default.fileExists(atPath: fixture.path)))
    func verifiedModelReplacesOldVectorsWithoutReopeningGraph() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)
        let app = AppState(store: store)
        defer { app.shutdown() }
        let blocks = [
            "Book a hotel in Lisbon", "Repair the bicycle",
            "The dentist can fit me in on Tuesday at noon.", "The library closes early on Sundays."
        ].map { Block(content: $0) }
        try store.cache.indexPage(PageDocument(name: "Notes", blocks: blocks), stamp: nil)
        let old = try store.cache.pendingEmbeddingInputs(modelID: "apple")
        for input in old {
            try store.cache.storeEmbedding([1, 0], for: input, modelID: "apple")
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PendingResponse.self]
        let download = E5Download(directory: Self.fixture, configuration: config)
        app.startLocalAI(download: download)
        #expect(download.state == .checking)
        #expect(try store.cache.embeddingIndexStatus(modelID: E5Encoder.modelID).completed == 0)
        for _ in 0..<500 {
            if app.embeddingIndexStatus?.isComplete == true || app.semanticUnavailableReason != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(app.embeddingIndexStatus?.isComplete == true)
        #expect(app.semanticIndexGeneration == 1)
        #expect(try store.cache.embeddingIndexStatus(modelID: "apple").completed == 0)

        let search = "забронировать гостиницу"
        let matches = await app.retrieve(search)
        #expect(matches.first?.blockID == blocks.first?.id)
        let query = try await download.encoder.embedding(for: search)
        #expect(query.count == 384)
        #expect(abs(query.reduce(Float(0)) { $0 + $1 * $1 } - 1) < 0.0001)
        let long = String(repeating: "hotel ", count: 600)
        let truncated = try await download.encoder.embedding(for: long)
        let extended = try await download.encoder.embedding(for: long + "bicycle")
        #expect(truncated == extended)

        // A single save updates the index without rerunning Related on every page.
        var doc = try store.createPage(named: "Trip")
        doc.blocks[0].content = "We should reserve a room in Lisbon"
        doc.blocks.append(Block(content: "Take the train"))
        app.commit(doc)
        // Opening Related before the debounce fires must use the latest text.
        let related = await app.related(toPageNamed: doc.name)
        #expect(related.first?.hit.blockID == blocks.first?.id)
        for _ in 0..<100 {
            if app.embeddingIndexStatus?.completed == blocks.count + 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(app.embeddingIndexStatus?.completed == blocks.count + 2)
        #expect(app.semanticIndexGeneration == 1)
    }
}
