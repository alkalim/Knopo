import Foundation
import Testing
@testable import KnopoCore

@Suite struct SemanticIndexTests {

    @Test func pendingEmbeddingsResumeAcrossPages() throws {
        let cache = try CacheDB()
        let first = Block(content: "One")
        let second = Block(content: "Two")
        try cache.indexPage(PageDocument(name: "Z", blocks: [first]), stamp: nil)
        try cache.indexPage(PageDocument(name: "A", blocks: [second]), stamp: nil)
        let batch = try cache.pendingEmbeddingInputs(modelID: model, limit: 1)
        expectEqual(batch.map(\.blockID), [first.id])
        let next = try cache.pendingEmbeddingInputs(modelID: model, after: first.id)
        expectEqual(next.map(\.blockID), [second.id])
        try cache.removePage(key: "z")
        expectEqual(try cache.pendingEmbeddingInputs(modelID: model, after: first.id), next)
    }

    @Test func modelSwitchRebuildsOldVectorsAndSkippedBlocksOnly() throws {
        let cache = try CacheDB()
        let blocks = ["Old", "Skipped", "Current"].map { Block(content: $0) }
        try cache.indexPage(PageDocument(name: "Notes", blocks: blocks), stamp: nil)
        let inputs = try cache.pendingEmbeddingInputs(modelID: "new")
        try cache.storeEmbedding([1, 0], for: inputs[0], modelID: "old")
        try cache.skipEmbedding(inputs[1], modelID: "old")
        try cache.storeEmbedding([0, 1], for: inputs[2], modelID: "new")

        expectEqual(try cache.pendingEmbeddingInputs(modelID: "new"), Array(inputs.prefix(2)))
        expectEqual(try cache.embeddingIndexStatus(modelID: "new").completed, 1)
        let hits = try cache.semanticSearch(vector: [1, 0], modelID: "new")
        expectEqual(hits.map(\.hit.blockID), [blocks[2].id])
    }

    /// The scan keeps a running top-N instead of sorting every stored vector, so
    /// its ordering and tie-breaking are worth pinning down directly.
    @Test func runningTopScoresOrdersByScoreThenID() {
        var top = TopScores(limit: 3)
        for (id, score) in [("d", 0.1), ("a", 0.9), ("c", 0.5), ("b", 0.9), ("e", 0.7)] {
            top.offer(id: id, score: Float(score))
        }
        expectEqual(top.sorted().map(\.id), ["a", "b", "e"])   // ties: id ascending
        expectEqual(top.count, 3)

        // Fewer offers than the limit still come back sorted.
        var small = TopScores(limit: 5)
        small.offer(id: "y", score: 0.2)
        small.offer(id: "x", score: 0.8)
        expectEqual(small.sorted().map(\.id), ["x", "y"])
    }

    private let model = "test-model-v1"

    @Test func cosineAndNearestAreDeterministic() {
        expectEqual(SemanticRanker.cosineSimilarity([1, 0], [1, 0]), 1)
        expectEqual(SemanticRanker.cosineSimilarity([1, 0], [0, 1]), 0)
        expectTrue(SemanticRanker.cosineSimilarity([], []) == nil)
        expectTrue(SemanticRanker.cosineSimilarity([0, 0], [1, 0]) == nil)

        let nearest = SemanticRanker.nearest(
            to: [1, 0], among: [("far", [0 as Float, 1]), ("near", [0.9, 0.1])], limit: 1)
        expectEqual(nearest.map(\.id), ["near"])
    }

    @Test func reciprocalRankFusionCombinesListsWithoutDuplicates() {
        let fused = SemanticRanker.fuse(
            rankedLists: [(["lexical", "both"], 1), (["semantic", "both"], 1.25)], limit: 3)
        expectEqual(fused.first, "both")
        expectEqual(Set(fused), Set(["lexical", "semantic", "both"]))

        let multi = SemanticRanker.fuse(
            rankedLists: [
                (ids: ["phrase", "shared"], weight: 1.8),
                (ids: ["semantic", "shared"], weight: 1.25),
                (ids: ["shared"], weight: 0.7),
            ], limit: 3)
        expectEqual(multi.first, "shared")
    }

    @Test func askLexicalChannelsUsePhraseAndAnyTermSemantics() throws {
        let anomaly = Block(content: "anomaly detection for time series")
        let outlier = Block(content: "outlier screening in telemetry")
        let filler = Block(content: "show me some cool notes")
        let fence = Block(content: "```text\nanomaly detection\n```")
        let cache = try CacheDB()
        try cache.indexPage(
            PageDocument(name: "Research", blocks: [anomaly, outlier, filler, fence]), stamp: nil)

        expectEqual(
            try cache.searchBlocks(exactPhrase: "anomaly detection").map(\.blockID),
            [anomaly.id])
        expectEqual(
            Set(try cache.searchBlocks(anyOf: ["anomaly", "outlier"]).map(\.blockID)),
            Set([anomaly.id, outlier.id]))
        expectTrue(try cache.searchBlocks(anyOf: []).isEmpty)
    }

    @Test func focusedAskRetrievalNeverNeedsTheConversationalQuestion() throws {
        let anomaly = Block(content: "anomaly detection for time series")
        let outlier = Block(content: "outlier screening in telemetry")
        let filler = Block(content: "show me some cool notes about work")
        let cache = try CacheDB()
        try cache.indexPage(
            PageDocument(name: "Research", blocks: [anomaly, outlier, filler]), stamp: nil)
        for input in try cache.pendingEmbeddingInputs(modelID: model) {
            let vector: [Float] = input.blockID == anomaly.id ? [1, 0]
                : input.blockID == outlier.id ? [0.9, 0.1]
                : [0, 1]
            try cache.storeEmbedding(vector, for: input, modelID: model)
        }

        let hits = try cache.retrieveFocused(
            phrases: ["anomaly detection"],
            lexicalTerms: ["anomaly", "detection", "outlier"],
            semanticVector: [1, 0], modelID: model)

        expectEqual(hits.first?.blockID, anomaly.id)
        expectTrue(hits.contains { $0.blockID == outlier.id })
        expectTrue(!hits.contains { $0.blockID == filler.id })
    }

    @Test func evidenceContextReturnsSeparatelyCitableParentAndChildren() throws {
        let parent = Block(content: "Index decisions", children: [
            Block(content: "Use one file per page"),
            Block(content: "Keep the cache rebuildable"),
            Block(content: "A third child outside the default context limit"),
        ])
        let cache = try CacheDB()
        try cache.indexPage(PageDocument(name: "Design", blocks: [parent]), stamp: nil)
        let focus = parent.children[0]

        let aroundChild = try cache.contextBlocks(around: focus.id)
        expectEqual(aroundChild.map(\.blockID), [parent.id])
        let aroundParent = try cache.contextBlocks(around: parent.id)
        expectEqual(aroundParent.map(\.blockID), Array(parent.children.prefix(2).map(\.id)))
    }

    @Test func indexingQueuesOnlyProseAndRetainsUnchangedVectors() throws {
        let prose = Block(content: "A decision about the local index")
        let fence = Block(content: "```swift\nprint(1)\n```")
        let propertyOnly = Block(content: "", properties: [BlockProperty(key: "type", value: "note")])
        let cache = try CacheDB()
        try cache.indexPage(
            PageDocument(name: "Design", blocks: [prose, fence, propertyOnly]), stamp: nil)

        let pending = try cache.pendingEmbeddingInputs(modelID: model)
        expectEqual(pending.map(\.blockID), [prose.id])
        guard let input = pending.first else { return }
        try cache.storeEmbedding([1, 0, 0], for: input, modelID: model)
        expectTrue(try cache.pendingEmbeddingInputs(modelID: model).isEmpty)
        expectEqual(try cache.embeddingIndexStatus(modelID: model),
                    EmbeddingIndexStatus(completed: 1, total: 1))

        // Replacing all page index rows is the normal save path. The same id and
        // content must keep its vector instead of queuing expensive work again.
        try cache.indexPage(
            PageDocument(name: "Design", blocks: [prose, fence, propertyOnly]), stamp: nil)
        expectTrue(try cache.pendingEmbeddingInputs(modelID: model).isEmpty)

        // A later parse gives an unpersisted block a new transient UUID. Equal
        // text still carries the derived vector across the page replacement.
        let reparsed = Block(content: prose.content)
        try cache.indexPage(PageDocument(name: "Design", blocks: [reparsed]), stamp: nil)
        expectTrue(try cache.pendingEmbeddingInputs(modelID: model).isEmpty)
        expectEqual(
            try cache.semanticSearch(vector: [1, 0, 0], modelID: model).map(\.hit.blockID),
            [reparsed.id])

        var changed = reparsed
        changed.content = "A changed decision about the local index"
        try cache.indexPage(PageDocument(name: "Design", blocks: [changed]), stamp: nil)
        expectEqual(try cache.pendingEmbeddingInputs(modelID: model).map(\.blockID), [reparsed.id])
        expectTrue(try cache.semanticSearch(vector: [1, 0, 0], modelID: model).isEmpty)
    }

    @Test func semanticSearchDecodesVectorsAndExcludesCurrentPage() throws {
        let near = Block(content: "Vector storage decision")
        let far = Block(content: "Grocery list")
        let cache = try CacheDB()
        try cache.indexPage(PageDocument(name: "Architecture", blocks: [near]), stamp: nil)
        try cache.indexPage(PageDocument(name: "Personal", blocks: [far]), stamp: nil)
        for input in try cache.pendingEmbeddingInputs(modelID: model) {
            let vector: [Float] = input.blockID == near.id ? [1, 0] : [0, 1]
            try cache.storeEmbedding(vector, for: input, modelID: model)
        }

        let all = try cache.semanticSearch(vector: [1, 0], modelID: model, limit: 2)
        expectEqual(all.map(\.hit.blockID), [near.id, far.id])
        let excluded = try cache.semanticSearch(
            vector: [1, 0], modelID: model, limit: 2,
            excludingPageKey: PageName.key("Architecture"))
        expectEqual(excluded.map(\.hit.blockID), [far.id])
    }

    @Test func retrievalIncludesMeaningMatchWithoutSharedWords() throws {
        let lexical = Block(content: "database format details")
        let semantic = Block(content: "We chose one file per page")
        let cache = try CacheDB()
        try cache.indexPage(PageDocument(name: "Index", blocks: [lexical, semantic]), stamp: nil)
        for input in try cache.pendingEmbeddingInputs(modelID: model) {
            let vector: [Float] = input.blockID == semantic.id ? [1, 0] : [0, 1]
            try cache.storeEmbedding(vector, for: input, modelID: model)
        }

        let hits = try cache.retrieve(
            "database", semanticVector: [1, 0], modelID: model, limit: 2)
        expectEqual(Set(hits.map(\.blockID)), Set([lexical.id, semantic.id]))
    }

    @Test func lexicalMatchesStayFirstWhenSemanticResultsArrive() throws {
        let code = Block(content: "```swift\nlet uniqueSymbol = 42\n```")
        let prose = Block(content: "A variable in the listing")
        let cache = try CacheDB()
        try cache.indexPage(PageDocument(name: "Code", blocks: [code, prose]), stamp: nil)
        let input = try #require(cache.pendingEmbeddingInputs(modelID: model).first)
        try cache.storeEmbedding([1, 0], for: input, modelID: model)
        let hits = try cache.retrieve("uniqueSym", semanticVector: [1, 0], modelID: model)
        expectEqual(hits.first?.blockID, code.id)
        expectEqual(try cache.retrieve("uniqueSym", semanticVector: nil, modelID: nil).map(\.blockID), [code.id])
        expectEqual(try cache.retrieve("uniqueSym", semanticVector: [1, 0], modelID: model, limit: 1)
            .map(\.blockID), [code.id])
        expectTrue(try cache.retrieve("other", semanticVector: [0.75, 0.66], modelID: model).isEmpty)
    }

    @Test func commonVectorComponentDoesNotCountAsEvidence() throws {
        let cache = try CacheDB()
        let blocks = [Block(content: "Weather"), Block(content: "Traffic")]
        try cache.indexPage(PageDocument(name: "Today", blocks: blocks), stamp: nil)
        let inputs = try cache.pendingEmbeddingInputs(modelID: model)
        try cache.storeEmbedding([10, 1, 0], for: inputs[0], modelID: model)
        try cache.storeEmbedding([10, -1, 0], for: inputs[1], modelID: model)
        let query: [Float] = [10, 0, 1]
        expectTrue(try cache.scanEmbeddings(vector: query, modelID: model, forEvidence: true).hits.isEmpty)
        expectTrue(try cache.retrieveFocused(
            phrases: ["volcanoes"], lexicalTerms: ["volcanoes"],
            semanticVector: query, modelID: model).isEmpty)
        expectEqual(try cache.scanEmbeddings(vector: [10, 1, 0], modelID: model, forEvidence: true).hits
            .map(\.hit.blockID), [blocks[0].id])
    }

    @Test func editedBlockStopsMatchingBeforeBackfill() throws {
        let cache = try CacheDB()
        var block = Block(content: "Budget")
        try cache.indexPage(PageDocument(name: "A", blocks: [block]), stamp: nil)
        let input = try #require(cache.pendingEmbeddingInputs(modelID: model).first)
        try cache.storeEmbedding([1, 0], for: input, modelID: model)
        block.content = "```swift\nprint(0)\n```"
        try cache.indexPage(PageDocument(name: "A", blocks: [block]), stamp: nil)
        try cache.storeEmbedding([1, 0], for: input, modelID: model)
        expectTrue(try cache.semanticSearch(vector: [1, 0], modelID: model).isEmpty)
    }

    @Test func evidenceSkipsFencedRelativesBeforeApplyingLimit() throws {
        let note = Block(content: "Reason for the decision")
        let anchor = Block(content: "Budget", children: [Block(content: "~~~\ncode\n~~~"), note])
        let parent = Block(content: "```\ncode\n```", children: [anchor])
        let cache = try CacheDB()
        try cache.indexPage(PageDocument(name: "A", blocks: [parent]), stamp: nil)
        expectEqual(try cache.contextBlocks(around: anchor.id, childLimit: 1).map(\.blockID), [note.id])
    }

    @Test func isolatedTermCannotAnswerUnrelatedQuestion() throws {
        let cache = try CacheDB()
        let blocks = [Block(content: "Train tickets"), Block(content: "We chose SQLite")]
        try cache.indexPage(PageDocument(name: "A", blocks: blocks), stamp: nil)
        expectTrue(try cache.retrieveFocused(
            phrases: ["opera tickets"], lexicalTerms: ["opera", "tickets"],
            semanticVector: nil, modelID: nil).isEmpty)
        // FTS does not equate "choose" with "chose". A single shared name
        // cannot establish evidence for the opposite decision.
        expectTrue(try cache.retrieveFocused(
            phrases: ["not choose SQLite"], lexicalTerms: ["choose", "SQLite"],
            semanticVector: nil, modelID: nil).isEmpty)
    }

    @Test func exactMatchLeavesRoomForDistinctNeighbors() throws {
        let cache = try CacheDB()
        let blocks = ["Anomaly detection", "Outlier screening", "Outlier screening", "Weather", "Traffic"]
            .map { Block(content: $0) }
        try cache.indexPage(PageDocument(name: "A", blocks: blocks), stamp: nil)
        let vectors: [[Float]] = [[1, 0], [0.85, 0.53], [0.85, 0.53], [0.73, 0.68], [0.72, 0.69]]
        for (input, vector) in zip(try cache.pendingEmbeddingInputs(modelID: model), vectors) {
            try cache.storeEmbedding(vector, for: input, modelID: model)
        }
        let hits = try cache.retrieve("anomaly detection", semanticVector: vectors[0], modelID: model)
        expectEqual(hits.map(\.content), ["Anomaly detection", "Outlier screening"])
    }

    @Test func twoDistinctTermsCanSupplyEvidenceWithoutAModel() throws {
        let cache = try CacheDB()
        let note = Block(content: "Postgres migration planned for March")
        let other = Block(content: "Downtime last week")
        try cache.indexPage(PageDocument(name: "A", blocks: [note, other]), stamp: nil)
        let hits = try cache.retrieveFocused(
            phrases: ["postgres migration downtime"], lexicalTerms: ["postgres", "migration", "downtime"],
            semanticVector: nil, modelID: nil)
        expectEqual(hits.map(\.blockID), [note.id])
    }

    @Test func askFiltersJournalDatesBeforeRanking() throws {
        let cache = try CacheDB()
        let old = (0..<65).map { _ in Block(content: "Bird survey") }
        try cache.indexPage(PageDocument(name: "2025-01-01", blocks: old, isJournal: true), stamp: nil)
        try cache.indexPage(PageDocument(name: "Birds", blocks: [Block(content: "Bird survey")]), stamp: nil)
        let recent = Block(content: "Bird survey near the marsh at sunrise")
        try cache.indexPage(PageDocument(name: "2025-03-15", blocks: [recent], isJournal: true), stamp: nil)
        let day = try #require(JournalDate(pageName: "2025-03-15"))
        let hits = try cache.retrieveFocused(
            phrases: ["bird survey"], lexicalTerms: ["bird", "survey"], semanticVector: nil, modelID: nil,
            journalRange: day...day)
        expectEqual(hits.map(\.blockID), [recent.id])
    }

    @Test func taskPrioritiesUseOpenStateAndMarkersBeforeLimiting() throws {
        let cache = try CacheDB()
        let tagged = Block(content: "[ ] Seal the roof #Urgent")
        let marked = Block(content: "TODO Reserve a van", properties: [.init(key: "Priority", value: "High")])
        let letter = Block(content: "TODO [#A] Order tiles")
        let checkbox = Block(content: "[ ] [#A] Call the builder")
        let blocks = [Block(content: "TODO Water plants"), Block(content: "DONE Book hotel #urgent"),
                      Block(content: "[x] Pack bags #important"), Block(content: "CANCELLED Trip #urgent"),
                      Block(content: "Reminder #important"), tagged, marked, letter, checkbox]
        try cache.indexPage(PageDocument(name: "Repairs", blocks: blocks), stamp: nil)
        let result = try cache.openTasks(in: nil, limit: 4)
        expectTrue(result.marked)
        expectEqual(result.tasks.map(\.blockID), [tagged.id, marked.id, letter.id, checkbox.id])
    }

    @Test func taskPriorityWindowExcludesOtherPagesBeforeCheckingMarkers() throws {
        let cache = try CacheDB()
        let day = try #require(JournalDate(pageName: "2025-03-15"))
        let open = Block(content: "TODO Collect the keys")
        try cache.indexPage(PageDocument(name: day.pageName, blocks: [open], isJournal: true), stamp: nil)
        try cache.indexPage(PageDocument(name: "Trips", blocks: [Block(content: "TODO Pack #urgent")]), stamp: nil)
        let result = try cache.openTasks(in: day...day, limit: 6)
        expectFalse(result.marked)
        expectEqual(result.tasks.map(\.blockID), [open.id])
        let next = day.adding(days: 1)
        expectTrue(try cache.openTasks(in: next...next, limit: 6).tasks.isEmpty)
    }

    @Test func journalOverviewIncludesQuietDaysBeforeMoreFromBusyDays() throws {
        let cache = try CacheDB()
        let day = try #require(JournalDate(pageName: "2025-03-15"))
        let quiet = Block(content: "Photographed the lunar eclipse")
        let busy = [Block(content: "Repaired the lens"), Block(content: "Ordered a tripod")]
        try cache.indexPage(PageDocument(name: day.pageName, blocks: [quiet], isJournal: true), stamp: nil)
        try cache.indexPage(PageDocument(name: day.adding(days: 1).pageName,
                                         blocks: [Block(content: "```swift\nlet a = 0\n```")] + busy,
                                         isJournal: true), stamp: nil)
        try cache.indexPage(PageDocument(name: day.adding(days: -1).pageName,
                                         blocks: [Block(content: "Older entry")], isJournal: true), stamp: nil)
        try cache.indexPage(PageDocument(name: "Manual", blocks: [Block(content: "Undated")]), stamp: nil)
        let range = day...day.adding(days: 1)
        let hits = try cache.journalOverview(in: range, limit: 2)
        expectEqual(hits.map(\.blockID), [busy[0].id, quiet.id])
        expectEqual(try cache.journalOverview(in: range, limit: 10).count, 3)
    }

    @Test func journalOverviewSamplesBeyondTheStartOfABusyDay() throws {
        let cache = try CacheDB()
        let day = try #require(JournalDate(pageName: "2025-03-15"))
        let entries = (0..<16).map { Block(content: "Plot \($0)") }
        try cache.indexPage(PageDocument(name: day.pageName, blocks: entries, isJournal: true), stamp: nil)
        let hits = try cache.journalOverview(in: day...day, limit: 4)
        expectEqual(hits.map(\.content), ["Plot 0", "Plot 4", "Plot 8", "Plot 12"])
    }

    @Test func journalOverviewSpreadsExcerptsAcrossLongPeriods() throws {
        let cache = try CacheDB()
        let start = try #require(JournalDate(pageName: "2025-01-01"))
        for day in 0..<32 {
            let blocks = [Block(content: "Log"), Block(content: "Day \(day) " + String(repeating: "x", count: 1200))]
            try cache.indexPage(PageDocument(name: start.adding(days: day).pageName,
                                             blocks: blocks, isJournal: true), stamp: nil)
        }
        let hits = try cache.journalOverview(in: start...start.adding(days: 31), limit: 8)
        expectEqual(hits.count, 8)
        expectEqual(hits.filter { $0.content == "Log" }.count, 1)
        expectTrue(hits.contains { $0.pageKey <= start.adding(days: 7).pageName })
        expectTrue(hits.contains { $0.pageKey >= start.adding(days: 24).pageName })
        expectTrue(hits.allSatisfy { $0.content.count <= 1000 })
    }

    @Test func askDateRangeAlsoRestrictsSemanticMatches() throws {
        let cache = try CacheDB()
        let day = try #require(JournalDate(pageName: "2025-04-04"))
        for offset in -1...1 {
            let block = Block(content: "Observation \(offset)")
            try cache.indexPage(PageDocument(name: day.adding(days: offset).pageName,
                                             blocks: [block], isJournal: true), stamp: nil)
            let input = try #require(cache.pendingEmbeddingInputs(modelID: model).first)
            try cache.storeEmbedding(offset == 1 ? [10, -1] : [10, 1], for: input, modelID: model)
        }
        let hits = try cache.retrieveFocused(
            phrases: [], lexicalTerms: [], semanticVector: [10, 1], modelID: model, journalRange: day...day)
        expectEqual(hits.map(\.pageKey), [day.pageName])
    }

    @Test func fullReindexDropsVectorForEditedSurvivingID() throws {
        let cache = try CacheDB()
        var note = Block(content: "Old text")
        try cache.indexPage(PageDocument(name: "A", blocks: [note]), stamp: nil)
        let input = try #require(cache.pendingEmbeddingInputs(modelID: model).first)
        try cache.storeEmbedding([1, 0], for: input, modelID: model)
        note.content = "New text"
        note.children = [Block(content: "New child")]
        try cache.indexPage(PageDocument(name: "A", blocks: [note]), stamp: nil)
        expectTrue(try cache.semanticSearch(vector: [1, 0], modelID: model).isEmpty)
    }

    @Test func otherModelsCannotCrowdOutTheDirectionSample() throws {
        let cache = try CacheDB()
        var blocks = (0..<256).map { Block(content: "Old \($0)") }
        let first = Block(id: UUID(uuidString: "ffffffff-ffff-ffff-ffff-fffffffffffe")!, content: "Weather")
        let second = Block(id: UUID(uuidString: "ffffffff-ffff-ffff-ffff-ffffffffffff")!, content: "Traffic")
        blocks += [first, second]
        try cache.indexPage(PageDocument(name: "A", blocks: blocks), stamp: nil)
        let inputs = try cache.pendingEmbeddingInputs(modelID: model, limit: blocks.count)
        for input in inputs.prefix(256) {
            try cache.skipEmbedding(input, modelID: "old")
        }
        try cache.storeEmbedding([10, 1, 0], for: inputs[256], modelID: model)
        try cache.storeEmbedding([10, -1, 0], for: inputs[257], modelID: model)
        expectTrue(try cache.scanEmbeddings(vector: [10, 0, 1], modelID: model, forEvidence: true).hits.isEmpty)
    }

    @Test func relatedGroupsKeepBestPageFirstAndNestParentsBeforeChildren() throws {
        let cache = try CacheDB()
        let child = Block(content: "Closest")
        let parent = Block(content: "Context", children: [child])
        let other = Block(content: "Next closest")
        try cache.indexPage(PageDocument(name: "Travel", blocks: [parent]), stamp: nil)
        try cache.indexPage(PageDocument(name: "Agenda", blocks: [other]), stamp: nil)
        let vectors: [UUID: [Float]] = [child.id: [1, 0], other.id: [1, 0.1], parent.id: [1, 0.2]]
        for input in try cache.pendingEmbeddingInputs(modelID: model) {
            try cache.storeEmbedding(try #require(vectors[input.blockID]), for: input, modelID: model)
        }
        let hits = try cache.semanticSearch(vector: [1, 0], modelID: model)
        let groups = SemanticHit.referenceGroups(hits)
        expectEqual(groups.map(\.key), ["Travel", "Agenda"])
        expectEqual(groups.map { $0.value.map(\.blockID) }, [[parent.id, child.id], [other.id]])
    }

    @Test func relatedExcludesRepeatedSourceTextBeforeLimiting() throws {
        let cache = try CacheDB()
        let blocks = ["Template", "Template", "Neighbor", "Other"].map { Block(content: $0) }
        try cache.indexPage(PageDocument(name: "A", blocks: blocks), stamp: nil)
        let vectors: [[Float]] = [[10, 1, 0], [10, 1, 0], [10, 0.4, 0.9], [10, -1.4, -0.9]]
        for (input, vector) in zip(try cache.pendingEmbeddingInputs(modelID: model), vectors) {
            try cache.storeEmbedding(vector, for: input, modelID: model)
        }
        let hits = try cache.semanticSearch(
            vector: vectors[0], modelID: model, limit: 1, excludingContent: "Template", minimumScore: 0.83)
        expectEqual(hits.map(\.hit.blockID), [blocks[2].id])
    }

    @Test func fullTextResultsLeaveRoomForParaphrases() throws {
        let cache = try CacheDB()
        let literal = (0..<26).map { Block(content: "Bike \($0)") }
        let other = Block(content: "Replace the bicycle chain")
        try cache.indexPage(PageDocument(name: "Travel", blocks: literal + [other]), stamp: nil)
        for input in try cache.pendingEmbeddingInputs(modelID: model) {
            let vector: [Float] = input.blockID == other.id ? [0.85, 0.53] : [1, 0]
            try cache.storeEmbedding(vector, for: input, modelID: model)
        }
        let hits = try cache.retrieve("bike", semanticVector: [1, 0], modelID: model)
        expectEqual(Array(hits.prefix(20)), try cache.searchBlocks("bike", limit: 20))
        expectEqual(hits.filter(\.isSemantic).map(\.blockID), [other.id])
    }

    @Test func similarlyWeakNeighborsDoNotFillSearch() throws {
        let cache = try CacheDB()
        let blocks = (0..<5).map { Block(content: "Note \($0)") }
        try cache.indexPage(PageDocument(name: "Misc", blocks: blocks), stamp: nil)
        for input in try cache.pendingEmbeddingInputs(modelID: model) {
            try cache.storeEmbedding([0.8, 0.6], for: input, modelID: model)
        }
        expectTrue(try cache.retrieve("unknown", semanticVector: [1, 0], modelID: model).isEmpty)
    }

    @Test func marginalSimilarityNeedsMoreEvidenceInALargerGraph() throws {
        let cache = try CacheDB()
        let query: [Float] = [10, 0.26, 0.96]
        for i in 0..<32 {
            let block = Block(content: "Block \(i)")
            try cache.indexPage(PageDocument(name: "Page \(i)", blocks: [block]), stamp: nil)
            let input = try #require(cache.pendingEmbeddingInputs(modelID: model).first)
            try cache.storeEmbedding([10, i.isMultiple(of: 2) ? 1 : -1, 0], for: input, modelID: model)
            if i == 1 {
                expectEqual(try cache.scanEmbeddings(vector: query, modelID: model, forEvidence: true).hits.count, 1)
            }
        }
        expectTrue(try cache.scanEmbeddings(vector: query, modelID: model, forEvidence: true).hits.isEmpty)
    }
}
