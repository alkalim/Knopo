import Foundation
import FoundationModels
import Testing
@testable import Knopo
@testable import KnopoCore

@Suite struct OnDeviceAITests {
    @Test func taskPrioritiesDoNotBroadenNamedFilters() async throws {
        guard #available(macOS 26.0, *) else { return }
        let all = try await AskTaskPriorities.matches("Rank pending tasks", subject: "Rank pending tasks") { _ in
            try GeneratedContent(json: #"{"action":"prioritize","scope":"pending"}"#)
        }
        let scoped = try await AskTaskPriorities.matches("Rank museum tasks", subject: "Rank museum tasks") { _ in
            try GeneratedContent(json: #"{"action":"prioritize","scope":"museum"}"#)
        }
        let dated = try await AskTaskPriorities.matches("Rank yesterday's tasks", subject: "Rank tasks") { _ in
            try GeneratedContent(json: #"{"action":"prioritize","scope":"yesterday"}"#)
        }
        let count = try await AskTaskPriorities.matches("Count tasks", subject: "Count tasks") { _ in
            try GeneratedContent(json: #"{"action":"count","scope":""}"#)
        }
        #expect(all && dated)
        #expect(!scoped && !count)
    }

    @Test func suggestedPrioritiesOnlyLinkToSelectedOpenTasks() throws {
        guard #available(macOS 26.0, *) else { return }
        let tasks = [note("TODO Sort photographs"), note("[ ] Return the rental van by noon")]
        let prompt = PreparedAnswerPrompt(question: "Priorities", sources: tasks.map(AskExcerpt.init(task:)))
        let valid = try GeneratedContent(json: #"{"number":2,"cue":"by noon","reason":"deadline"}"#)
        let choices = try [
            GeneratedContent(json: #"{"number":1,"cue":"tomorrow","reason":"deadline"}"#),
            GeneratedContent(json: #"{"number":1,"cue":"photographs","reason":"routine"}"#),
            GeneratedContent(json: #"{"number":3,"cue":"by noon","reason":"deadline"}"#)
        ]
        let answer = try AskTaskPriorities.selection(choices + [valid, valid], from: prompt)
        #expect(answer.presentation == .suggestedTasks)
        #expect(answer.claims.map(\.text) == [tasks[1].content])
        #expect(answer.claims.flatMap(\.citations).map(\.source.blockID) == [tasks[1].blockID])
        let fallback = try AskTaskPriorities.selection(choices, from: prompt)
        #expect(fallback.presentation == .openTasks)
        #expect(fallback.claims.map(\.text) == tasks.map(\.content))
    }

    @Test func explicitWindowsUseCalendarDatesAndLeaveTheSubjectIntact() throws {
        let calendar = Calendar(identifier: .gregorian)
        let now = try #require(calendar.date(from: DateComponents(year: 2028, month: 5, day: 31)))
        let window = try #require(AskJournalWindow.parse("Summarize bird sightings over the past three months.",
                                                         now: now, calendar: calendar))
        #expect(window.range.lowerBound.pageName == "2028-02-29")
        #expect(window.range.upperBound.pageName == "2028-05-31")
        #expect(window.question == "Summarize bird sightings.")
        let weeks = try #require(AskJournalWindow.parse("Which trails were open in last 3 week?",
                                                        now: now, calendar: calendar))
        #expect(weeks.range.lowerBound.pageName == "2028-05-11")
        #expect(weeks.question == "Which trails were open?")
        let last = try #require(AskJournalWindow.parse("Last month, find entries about pottery.",
                                                       now: now, calendar: calendar))
        #expect(last.range.lowerBound.pageName == "2028-04-01")
        #expect(last.range.upperBound.pageName == "2028-04-30")
        #expect(last.question == "find entries about pottery.")
        let day = try #require(AskJournalWindow.parse("Summarize yesterday’s observations.",
                                                      now: now, calendar: calendar))
        #expect(day.range.lowerBound.pageName == "2028-05-30")
        #expect(day.range.lowerBound == day.range.upperBound)
        #expect(day.question == "Summarize observations.")
        #expect(AskJournalWindow.parse("Compare this month with last month.") == nil)
        #expect(AskJournalWindow.parse("How long do these hiking boots last?") == nil)
        #expect(AskJournalWindow.parse("What is the monthly fee for two adults?") == nil)
    }

    @Test func journalWindowRespectsTimeQualifiers() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.firstWeekday = 2
        let now = try #require(calendar.date(from: DateComponents(year: 2028, month: 5, day: 31)))
        func window(_ query: String) -> AskJournalWindow? {
            AskJournalWindow.parse(query, now: now, calendar: calendar)
        }
        #expect(window("Review rainfall before last month") == nil)
        #expect(window("Review the past four days of rainfall")?.question == "Review rainfall")
        #expect(window("Review the past week of rainfall")?.question == "Review rainfall")
        #expect(window("Review rainfall on the last day of the expedition") == nil)
        #expect(window("Update on repairs since last week")?.range.lowerBound.pageName == "2028-05-22")
        #expect(window("Update on repairs since last week")?.range.upperBound.pageName == "2028-05-31")
        #expect(window("Show this past week’s rehearsal notes")?.range.lowerBound.pageName == "2028-05-25")
        #expect(window("Find the expenses this month")?.range.lowerBound.pageName == "2028-05-01")
    }

    @Test func structuredPlannerPreservesBothLanguagesAndUsesModelRouting() async throws {
        guard #available(macOS 26.0, *) else { return }
        _ = try AskQueryPlanner.schema()
        let plan = try await AskQueryPlanner.plan("Retrouve les pages sur les jardins suspendus.") { _ in
            try GeneratedContent(json: """
                {"topic":"jardins suspendus","intent":"listOriginalNotes","related":"hanging gardens"}
                """)
        }
        #expect(plan?.responseMode == .retrievedNotes)
        #expect(plan?.translation?.topic == "hanging gardens")
        #expect(plan?.semanticQuery == "jardins suspendus")
        #expect(plan?.lexicalTerms == ["jardins", "suspendus"])
        #expect(plan?.translation?.lexicalTerms == ["hanging", "gardens"])
    }

    @Test func bilingualRetrievalKeepsBothLanguagesWithoutEmbeddings() async throws {
        let cache = try CacheDB()
        let originals = (1...7).map { Block(content: "Jardins suspendus \($0)") }
        let translated = Block(content: "Hanging gardens")
        try cache.indexPage(PageDocument(name: "Garden", blocks: originals + [translated]), stamp: nil)
        let plan = try #require(AskSearchPlan(
            topic: "jardins suspendus", englishTopic: "hanging gardens", responseMode: .retrievedNotes))
        let hits = try await OnDeviceAIService(cache: cache).retrieveEvidence(using: plan, requestID: "test")
        #expect(hits.count == 6)
        #expect(hits.first?.content.hasPrefix("Jardins") == true)
        #expect(hits.dropFirst().first?.blockID == translated.id)
    }

    @Test func generatedSummaryTakesPrecedenceOverListVerb() async throws {
        guard #available(macOS 26.0, *) else { return }
        let plan = try await AskQueryPlanner.plan("List the main findings from the soil survey.") { _ in
            try GeneratedContent(json: """
                {"topic":"soil survey","intent":"summary","related":"Soil survey"}
                """)
        }
        #expect(plan?.responseMode == .generatedAnswer)
        #expect(plan?.translation == nil)
    }

    @Test func commonWordsCannotSupplyBothKeywordMatches() async throws {
        let cache = try CacheDB()
        let match = Block(content: "A garden with a long history")
        let other = Block(content: "Review of the schedule")
        try cache.indexPage(PageDocument(name: "Reading", blocks: [match, other]), stamp: nil)
        let plan = try #require(AskSearchPlan(topic: "history of the garden", responseMode: .retrievedNotes))
        let hits = try await OnDeviceAIService(cache: cache).retrieveEvidence(using: plan, requestID: "test")
        #expect(hits.map(\.blockID) == [match.id])
    }

    @Test func plannerDoesNotRetryRejectedQuestionsWithRules() async throws {
        guard #available(macOS 26.0, *) else { return }
        typealias Failure = LanguageModelSession.GenerationError
        let context = Failure.Context(debugDescription: "Synthetic failure")
        for error in [Failure.guardrailViolation(context), .refusal(.init(transcriptEntries: []), context)] {
            await #expect(throws: Failure.self) {
                try await AskQueryPlanner.plan("Find notes on compost") { _ in throw error }
            }
        }
        do {
            _ = try await AskQueryPlanner.plan("Find notes on compost") { _ in
                throw Failure.exceededContextWindowSize(context)
            }
            Issue.record("Expected an oversized question error.")
        } catch OnDeviceAIError.questionTooLong {}
    }

    @Test func missingSubjectStopsBeforeFallbackOrRetrieval() async throws {
        guard #available(macOS 26.0, *) else { return }
        for reply in [
            #"{"topic":" ","intent":"listOriginalNotes","related":"notes"}"#,
            #"{"topic":"that","intent":"clarify","related":"that"}"#
        ] {
            let plan = try await AskQueryPlanner.plan("Could you explain that?") { _ in
                try GeneratedContent(json: reply)
            }
            #expect(plan == nil)
        }
        let pronoun = try await AskQueryPlanner.plan("Give me some context about that.") { _ in
            try GeneratedContent(json: #"{"topic":"","intent":"answer","related":""}"#)
        }
        #expect(pronoun == nil)
    }

    @Test func journalRecapsBypassTopicSearch() async throws {
        guard #available(macOS 26.0, *) else { return }
        let question = "Give me yesterday’s highlights."
        let request = try await AskQueryPlanner.request(
            question, window: AskJournalWindow.parse(question), requestID: "test",
            classify: { input, _ in
                #expect(input == question)
                return try GeneratedContent(json: #"{"request":"recap","subject":""}"#)
            }, search: { _, _ in
                Issue.record("A recap must not run a keyword search")
                return nil
            })
        #expect(request == .overview)
    }

    @Test func namedJournalTopicWinsOverSummaryLabel() async throws {
        guard #available(macOS 26.0, *) else { return }
        let question = "Review the pottery exhibition yesterday."
        let result = try await AskQueryPlanner.request(
            question, window: AskJournalWindow.parse(question), requestID: "test",
            classify: { _, _ in try GeneratedContent(json: #"{"request":"recap","subject":"pottery exhibition"}"#) },
            search: { _, _ in nil })
        let plan = try #require(AskSearchPlan(topic: "pottery exhibition", responseMode: .generatedAnswer))
        #expect(result == .focused(plan))
    }

    @Test func inventedJournalTopicCannotTurnQuestionIntoSearchTerms() async throws {
        guard #available(macOS 26.0, *) else { return }
        let question = "Prepare a progress report for yesterday."
        let result = try await AskQueryPlanner.request(
            question, window: AskJournalWindow.parse(question), requestID: "test",
            classify: { _, retry in
                try GeneratedContent(json: retry
                    ? #"{"request":"recap","subject":""}"#
                    : #"{"request":"specific","subject":"Unicorn"}"#)
            }, search: { subject, _ in AskSearchPlan(topic: subject, responseMode: .generatedAnswer) })
        #expect(result == .overview)
    }

    @Test func missingJournalSubjectsStillNeedClarification() async throws {
        guard #available(macOS 26.0, *) else { return }
        for question in ["Yesterday?", "Explain those today.", "How many yesterday?"] {
            let result = try await AskQueryPlanner.request(
                question, window: AskJournalWindow.parse(question), requestID: "test",
                classify: { _, _ in try GeneratedContent(json: #"{"request":"incomplete","subject":""}"#) },
                search: { _, _ in nil })
            #expect(result == .clarify)
        }
    }

    @Test func ambiguousJournalSubjectGetsOneScopeCheck() async throws {
        guard #available(macOS 26.0, *) else { return }
        let question = "Give me the highlights from yesterday."
        let result = try await AskQueryPlanner.request(
            question, window: AskJournalWindow.parse(question), requestID: "test",
            classify: { _, retry in
                try GeneratedContent(json: retry
                    ? #"{"request":"recap","subject":""}"#
                    : #"{"request":"recap","subject":"highlights"}"#)
            }, search: { _, _ in nil })
        #expect(result == .overview)
    }

    @Test func journalScopePreservesLiteralTermsAndListMode() async throws {
        guard #available(macOS 26.0, *) else { return }
        let question = "Find yesterday’s pottery sketches."
        let result = try await AskQueryPlanner.request(
            question, window: AskJournalWindow.parse(question), requestID: "test",
            classify: { _, _ in try GeneratedContent(json: #"{"request":"specific","subject":"pottery"}"#) },
            search: { _, _ in AskSearchPlan(topic: "ceramics", englishTopic: "porcelain", responseMode: .retrievedNotes) })
        let plan = try #require(AskSearchPlan(topic: "pottery", responseMode: .retrievedNotes))
        #expect(result == .focused(plan))
    }

    @Test func journalRecheckCanRequestClarification() async throws {
        guard #available(macOS 26.0, *) else { return }
        let question = "Which ones yesterday?"
        let result = try await AskQueryPlanner.request(
            question, window: AskJournalWindow.parse(question), requestID: "test",
            classify: { _, retry in
                try GeneratedContent(json: retry
                    ? #"{"request":"incomplete","subject":""}"#
                    : #"{"request":"specific","subject":"boats"}"#)
            }, search: { _, _ in
                Issue.record("Incomplete requests should stop before search")
                return nil
            })
        #expect(result == .clarify)
    }

    @Test func journalQuestionCanReferBackToItsSubject() async throws {
        guard #available(macOS 26.0, *) else { return }
        let question = "Did we test the kiln or replace it yesterday?"
        let plan = try #require(AskSearchPlan(topic: "kiln", responseMode: .generatedAnswer))
        let result = try await AskQueryPlanner.request(
            question, window: AskJournalWindow.parse(question), requestID: "test",
            classify: { _, _ in try GeneratedContent(json: #"{"request":"specific","subject":"kiln"}"#) },
            search: { _, _ in plan })
        #expect(result == .focused(plan))
    }

    @Test func unresolvedPronounCannotBecomeAJournalSearch() async throws {
        guard #available(macOS 26.0, *) else { return }
        let question = "Did we test it yesterday?"
        let result = try await AskQueryPlanner.request(
            question, window: AskJournalWindow.parse(question), requestID: "test",
            classify: { _, _ in try GeneratedContent(json: #"{"request":"specific","subject":"it"}"#) },
            search: { _, _ in AskSearchPlan(topic: "It", responseMode: .generatedAnswer) })
        #expect(result == .clarify)
    }

    @Test func journalClassifierFailureRespectsModelRefusals() async throws {
        guard #available(macOS 26.0, *) else { return }
        let question = "Find yesterday’s receipts."
        let window = AskJournalWindow.parse(question)
        let plan = try #require(AskSearchPlan(topic: "receipts", responseMode: .retrievedNotes))
        let result = try await AskQueryPlanner.request(
            question, window: window, requestID: "test",
            classify: { _, _ in throw URLError(.timedOut) }, search: { _, _ in plan })
        #expect(result == .focused(plan))
        typealias Failure = LanguageModelSession.GenerationError
        await #expect(throws: Failure.self) {
            try await AskQueryPlanner.request(
                question, window: window, requestID: "test",
                classify: { _, _ in throw Failure.guardrailViolation(.init(debugDescription: "Synthetic refusal")) },
                search: { _, _ in plan })
        }
    }

    @Test func journalDayLabelsStayOutsideCitedText() async throws {
        let hit = SearchHit(blockID: UUID(), pageKey: "2028-03-20", pageDisplayName: "2028-03-20",
                            content: "Repaired the lens.")
        let builder = AskPromptBuilder(limit: 500, journalOverview: true) { $0.utf8.count }
        let other = SearchHit(blockID: UUID(), pageKey: hit.pageKey, pageDisplayName: hit.pageDisplayName,
                              content: "Cleaned the filter.")
        let answer = try await builder.answer(question: "Daily highlights", sources: [hit, other]) { prompt in
            #expect(prompt.text.components(separatedBy: "Journal ").count == 2)
            #expect(prompt.text.contains("Journal 2028-03-20\n[1] Repaired the lens."))
            return [SentenceReferencedClaim(text: "Lens repaired.",
                                            citations: [.init(sentenceNumber: 1, cue: "the lens")])]
        }
        let citation = try #require(answer.claims.first?.citations.first)
        #expect(citation.source.blockID == hit.blockID)
        #expect(citation.quote == hit.content)
    }

    @Test func journalRecapKeepsEachDaysFindingsEvenWhenAllDaysFitOnePrompt() async throws {
        let notes = ["Painted the shed.", "Planted roses.", "Fixed the roof."].enumerated().map { index, text in
            let day = "2028-03-2\(index)"
            return SearchHit(blockID: UUID(), pageKey: day, pageDisplayName: index == 0 ? "2028_03_20" : day,
                             content: text)
        }
        let builder = AskPromptBuilder(limit: 500, journalOverview: true) { $0.utf8.count }
        let answer = try await builder.answer(question: "Highlights", sources: notes.reversed()) { prompt in
            let text = try #require(prompt.sources.first?.sentences.first)
            return [SentenceReferencedClaim(text: text, citations: [.init(sentenceNumber: 1, cue: text)])]
        }
        #expect(answer.claims.flatMap(\.citations).map(\.source.blockID) == notes.map(\.blockID))
    }

    @Test func weeklyRecapHasRoomForEveryDayAndRejectsBadCitations() async throws {
        let days = (1...7).map { "2028-04-0\($0)" }
        let notes = days.map { day in
            SearchHit(blockID: UUID(), pageKey: day, pageDisplayName: day, content: "Logged sample \(day).")
        }
        let builder = AskPromptBuilder(limit: 100, journalOverview: true) { $0.utf8.count }
        var calls = 0
        let answer = try await builder.answer(question: "Field report", sources: notes) { prompt in
            calls += 1
            let day = try #require(prompt.sources.first?.journalDay)
            return [
                SentenceReferencedClaim(text: "Unverified", citations: [.init(sentenceNumber: 1, cue: "Rain")]),
                SentenceReferencedClaim(text: "Sample \(day)", citations: [.init(sentenceNumber: 1, cue: day)])
            ]
        }
        #expect(calls == 7)
        #expect(answer.claims.map(\.text) == days.map { "Sample \($0)" })
        #expect(answer.claims.flatMap(\.citations).map(\.source.blockID) == notes.map(\.blockID))
    }

    @Test func emptyModelTopicCanRecoverAnExplicitSubject() async throws {
        guard #available(macOS 26.0, *) else { return }
        let plan = try await AskQueryPlanner.plan("List the main ideas about soil erosion") { _ in
            try GeneratedContent(json: #"{"topic":"","intent":"answer","related":""}"#)
        }
        #expect(plan?.topic == "soil erosion")
        #expect(plan?.responseMode == .generatedAnswer)
    }

    @Test func failedPlannerUsesRulesUnlessCancelled() async throws {
        guard #available(macOS 26.0, *) else { return }
        let question = "Find notes on compost"
        let plan = try await AskQueryPlanner.plan(question) { _ in throw URLError(.timedOut) }
        #expect(plan == AskQueryAnalyzer.analyze(question))
        #expect(plan?.responseMode == .retrievedNotes)
        await #expect(throws: CancellationError.self) {
            try await AskQueryPlanner.plan(question) { _ in throw CancellationError() }
        }
    }

    @Test func mentioningNotesDoesNotRequestAList() throws {
        let plan = try #require(AskQueryAnalyzer.analyze("Summarize my notes about the garden"))
        #expect(plan.responseMode == .generatedAnswer)
        #expect(AskQueryAnalyzer.analyze("What notes do I have about the garden?")?.responseMode == .retrievedNotes)
        #expect(AskQueryAnalyzer.analyze("Notes regarding trees")?.responseMode == .retrievedNotes)
    }

    @Test func completeBlockFitsBeyondOldExcerptLimit() async throws {
        let content = String(repeating: "Another observation. ", count: 30) + "The final decision was to wait."
        let source = SearchHit(blockID: UUID(), pageKey: "a", pageDisplayName: "A", content: content)
        let builder = AskPromptBuilder(limit: 1000) { $0.utf8.count }
        let batches = try await builder.prompts(
            question: "What happened?", sources: [try #require(AskExcerpt(block: source))])
        let prepared = try #require(batches.first)
        #expect(prepared.text.contains("The final decision was to wait."))
    }

    @Test func structuredAnswerDecodesNumberedCitations() throws {
        guard #available(macOS 26.0, *) else { return }
        _ = try NotesAnswerSchema.make()
        let response = try GeneratedContent(json: """
            {"claims":[{"text":"Rebuildable.","citations":[{"sentenceNumber":3,"cue":"Rebuildable"}]}]}
            """)
        #expect(try NotesAnswerSchema.claims(from: response) == [
            SentenceReferencedClaim(text: "Rebuildable.", citations: [
                SentenceReference(sentenceNumber: 3, cue: "Rebuildable")
            ])
        ])
    }

    @Test func groundedAnswerRequiresValidSourceAndSentenceNumbers() throws {
        let source = SearchHit(
            blockID: UUID(), pageKey: "design", pageDisplayName: "Design",
            content: "The index is rebuildable. The cache is derived.")
        let prompt = PreparedAnswerPrompt(
            question: "How is the index stored?", sources: [try #require(AskExcerpt(block: source))])
        let generated = [
            SentenceReferencedClaim(
                text: "The index is rebuildable.",
                citations: [SentenceReference(sentenceNumber: 1, cue: "index")]),
            SentenceReferencedClaim(text: "No citation.", citations: []),
            SentenceReferencedClaim(
                text: "Invented source.",
                citations: [SentenceReference(sentenceNumber: 0, cue: "index")]),
            SentenceReferencedClaim(
                text: "Invented evidence.",
                citations: [SentenceReference(sentenceNumber: 9, cue: "index")]),
        ]

        let answer = GroundedAnswer.validate(generated, prompt: prompt)
        #expect(answer.claims.count == 1)
        #expect(answer.claims.first?.text == "The index is rebuildable.")
        #expect(answer.claims.first?.citations.map(\.source.blockID) == [source.blockID])
        #expect(answer.claims.first?.citations.first?.quote == "The index is rebuildable.")
    }

    @Test func citationCueMustIdentifyTheQuotedSentence() throws {
        let block = note("We discussed the budget. The garden needs more light. We discussed the schedule.")
        let prompt = PreparedAnswerPrompt(question: "What?", sources: [try #require(AskExcerpt(block: block))])
        func quotes(_ number: Int, _ cue: String) -> [String] {
            prompt.citations(for: .init(sentenceNumber: number, cue: cue)).map(\.quote)
        }
        #expect(quotes(1, "needs more light") == ["The garden needs more light."])
        #expect(quotes(2, "We discussed").isEmpty)
        #expect(quotes(2, "invented phrase").isEmpty)
        #expect(quotes(2, " ").isEmpty)
    }

    @Test func plainTextCueResolvesToOriginalMarkup() throws {
        let block = note("Visit [[North Garden]] on **Friday**.")
        let prompt = PreparedAnswerPrompt(question: "When?", sources: [try #require(AskExcerpt(block: block))])
        let citations = prompt.citations(for: .init(sentenceNumber: 1, cue: "North Garden on Friday"))
        #expect(citations.first?.quote == block.content)
    }

    @Test func groundedAnswerDeduplicatesRepeatedSentenceReferences() throws {
        let source = SearchHit(
            blockID: UUID(), pageKey: "notes", pageDisplayName: "Notes",
            content: "A supporting\n  fact lives here.")
        let prompt = PreparedAnswerPrompt(
            question: "Where is the fact?", sources: [try #require(AskExcerpt(block: source))])
        let answer = GroundedAnswer.validate(
            [SentenceReferencedClaim(text: "A fact.", citations: [
                SentenceReference(sentenceNumber: 1, cue: "fact lives here"),
                SentenceReference(sentenceNumber: 1, cue: "fact lives here"),
            ])], prompt: prompt)

        #expect(answer.claims.count == 1)
        #expect(answer.claims.first?.citations.count == 1)
    }

    @Test func queryAnalysisRemovesConversationalAndSubjectiveFraming() throws {
        let plan = try #require(AskQueryAnalyzer.analyze(
            "Show me cool notes about anomaly detection"))
        #expect(plan.topic == "anomaly detection")
        #expect(plan.semanticQuery == "anomaly detection")
        #expect(plan.lexicalTerms == ["anomaly", "detection"])
        #expect(plan.responseMode == .retrievedNotes)
    }

    @Test func queryAnalysisKeepsDecisionIntentWithoutQuestionWords() throws {
        let aboutPlan = try #require(AskQueryAnalyzer.analyze(
            "What did I decide about the index format?"))
        #expect(aboutPlan.topic == "index format")
        #expect(aboutPlan.semanticQuery == "decision about index format")
        #expect(aboutPlan.lexicalTerms == ["index", "format"])
        #expect(aboutPlan.responseMode == .generatedAnswer)

        let reorderedPlan = try #require(AskQueryAnalyzer.analyze(
            "Which index format did I choose?"))
        #expect(reorderedPlan.topic == "index format")
        #expect(reorderedPlan.semanticQuery == "decision about index format")
    }

    @Test func queryAnalysisPreservesMeaningfulNegation() throws {
        let plan = try #require(AskQueryAnalyzer.analyze(
            "Why did we not choose SQLite?"))
        #expect(plan.topic == "not choose SQLite")
        #expect(plan.semanticQuery == "reasons for not choose SQLite")
        #expect(plan.lexicalTerms == ["choose", "SQLite"])
    }

    @Test func queryAnalysisDoesNotDiscardSubjectWordsThatAreAlsoAppVocabulary() throws {
        let plan = try #require(AskQueryAnalyzer.analyze("Find page cache behavior"))
        #expect(plan.topic == "page cache behavior")
        #expect(plan.lexicalTerms == ["page", "cache", "behavior"])
    }

    @Test func queryAnalysisDoesNotMistakeSubjectWordsForSearchCommands() throws {
        let crops = try #require(AskQueryAnalyzer.analyze("cover crops"))
        #expect(crops.topic == "cover crops")
        let references = try #require(AskQueryAnalyzer.analyze("reference counting"))
        #expect(references.topic == "reference counting")
        let impact = try #require(AskQueryAnalyzer.analyze("Show impact on latency"))
        #expect(impact.topic == "impact on latency")
    }

    @Test func queryAnalysisRecognizesExplicitNotesSearchFrames() throws {
        let plan = try #require(AskQueryAnalyzer.analyze(
            "Find notes on anomaly detection"))
        #expect(plan.topic == "anomaly detection")
        #expect(plan.responseMode == .retrievedNotes)
    }

    /// A search verb only means "give me the notes" when the question opens with
    /// it. Anywhere else it belongs to the subject, and answering "how do I find
    /// the index format?" with a bare list of notes is not what was asked.
    @Test func aSearchVerbInsideAQuestionStillWantsAnAnswer() throws {
        let mid = try #require(AskQueryAnalyzer.analyze("How do I find the index format?"))
        #expect(mid.responseMode == .generatedAnswer)
        let listed = try #require(AskQueryAnalyzer.analyze("Where do I look for the cache path?"))
        #expect(listed.responseMode == .generatedAnswer)

        // Opening with the command still asks for the notes themselves…
        let command = try #require(AskQueryAnalyzer.analyze("Find the index format"))
        #expect(command.responseMode == .retrievedNotes)
        // …including past ordinary politeness.
        let polite = try #require(AskQueryAnalyzer.analyze("Please list the index formats"))
        #expect(polite.responseMode == .retrievedNotes)
    }

    @Test func queryAnalysisRejectsQuestionsWithoutASearchableTopic() {
        #expect(AskQueryAnalyzer.analyze("show me notes") == nil)
    }

    @Test func evidenceSelectionPrefersDifferentPagesAndRemovesDuplicateText() {
        func hit(_ page: String, _ content: String) -> SearchHit {
            SearchHit(
                blockID: UUID(), pageKey: page.lowercased(),
                pageDisplayName: page, content: content)
        }
        let ranked = [
            hit("A", "first"), hit("A", "second"), hit("A", "third"),
            hit("B", "third"), hit("B", "fourth"), hit("C", "fifth"),
        ]

        let selected = AskEvidenceSelector.select(ranked, limit: 4)
        #expect(selected.map(\.content) == ["first", "second", "fourth", "fifth"])
    }

    @Test func retrievedNotesAnswerReturnsSourcesWithoutGeneratedClaims() {
        let sources = [
            SearchHit(
                blockID: UUID(), pageKey: "research", pageDisplayName: "Research",
                content: "Outlier detection example"),
        ]
        let answer = GroundedAnswer.retrievedNotes(sources)
        #expect(answer.presentation == .retrievedNotes)
        #expect(answer.claims.map(\.text) == ["Outlier detection example"])
        #expect(answer.claims.first?.citations.first?.source.blockID == sources[0].blockID)
    }

    @Test func answerPromptNumbersSentencesAndKeepsTheirLocalMapping() throws {
        let source = SearchHit(
            blockID: UUID(), pageKey: "research", pageDisplayName: "Research",
            content: "First observation. Second observation.")
        let prepared = PreparedAnswerPrompt(
            question: "What happened?", sources: [try #require(AskExcerpt(block: source))])
        #expect(prepared.text.contains("[1] First observation."))
        #expect(prepared.text.contains("[2] Second observation."))
        #expect(prepared.sources.first?.sentences == ["First observation.", "Second observation."])
    }

    private func note(_ text: String) -> SearchHit {
        SearchHit(blockID: UUID(), pageKey: "a", pageDisplayName: "A", content: text)
    }

    @Test func measuredBudgetAllowsMoreThanEightSourcesAndLongQuestions() async throws {
        let sources = (1...12).map { note("Observation \($0).") }
        let question = String(repeating: "長い質問", count: 100)
        let builder = AskPromptBuilder(limit: 500) { $0.utf8.count / 4 }
        let prompts = try await builder.prompts(
            question: question, sources: sources.compactMap(AskExcerpt.init(block:)))
        #expect(prompts.count == 1)
        let prompt = try #require(prompts.first)
        #expect(prompt.text.contains("NOTES\n[1] "))
        #expect(prompt.text.contains("[12] Observation 12."))
        let answer = GroundedAnswer.validate([
            SentenceReferencedClaim(text: "Last.", citations: [.init(sentenceNumber: 12, cue: "Observation 12")])
        ], prompt: prompt)
        #expect(answer.claims.first?.citations.first?.source == sources.last)
    }

    @Test func oversizedSentencePreservesEveryCharacterInFallbackBatches() async throws {
        let text = String(repeating: "異常検知🧠", count: 50)
        let source = try #require(AskExcerpt(block: note(text)))
        let builder = AskPromptBuilder(limit: 300) { $0.utf8.count }
        let prompts = try await builder.prompts(question: "例", sources: [source])
        #expect(prompts.count > 1)
        #expect(prompts.allSatisfy { $0.text.utf8.count <= builder.limit })
        #expect(prompts.flatMap(\.sources).flatMap(\.sentences).joined() == text)
    }

    @Test func largeInputsHaveABoundedNumberOfPasses() async throws {
        let builder = AskPromptBuilder(limit: 100) { $0.utf8.count }
        let source = try #require(AskExcerpt(block: note(String(repeating: "x", count: 1000))))
        let prompts = try await builder.prompts(question: "What?", sources: [source])
        #expect(prompts.count == 4)
    }

    @Test func failedSynthesisPreservesVerifiedFindings() async throws {
        let builder = AskPromptBuilder(limit: 100) { $0.utf8.count }
        let sources = [note("The group voted for an outdoor concert in June."), note("The next concert was planned for July.")]
        var calls = 0
        let answer = try await builder.answer(question: "When?", sources: sources) { _ in
            calls += 1
            if calls == 3 { throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "")) }
            let month = calls == 1 ? "June" : "July"
            return [.init(text: month, citations: [.init(sentenceNumber: 1, cue: month)])]
        }
        #expect(calls == 3)
        #expect(answer.claims.flatMap(\.citations).map(\.source) == sources)
    }

    @Test func summaryCitationsResolveToOriginalSentencesAcrossBatches() async throws {
        let text = "The first group proposed a detailed status dashboard. The second group preferred a daily digest."
        let source = note(text)
        let builder = AskPromptBuilder(limit: 100) { $0.utf8.count }
        var prompts = [String]()
        let answer = try await builder.answer(question: "Ideas?", sources: [source]) { prompt in
            prompts.append(prompt.text)
            if prompts.count <= 2 {
                return [SentenceReferencedClaim(
                    text: prompts.count == 1 ? "Dashboard." : "Digest.",
                    citations: [.init(sentenceNumber: 1,
                                      cue: prompts.count == 1 ? "dashboard" : "digest")])]
            }
            return [SentenceReferencedClaim(text: "Two proposals.", citations: [
                .init(sentenceNumber: 1, cue: "Dashboard"),
                .init(sentenceNumber: 2, cue: "Digest")
            ])]
        }
        #expect(prompts.count == 3)
        #expect(prompts.last?.contains("[2] Digest.") == true)
        let citations = try #require(answer.claims.first?.citations)
        #expect(citations.map(\.source.blockID) == [source.blockID, source.blockID])
        #expect(citations.map(\.quote).joined(separator: " ") == text)
    }

    @Test func oversizedQuestionCannotReachGeneration() async throws {
        let builder = AskPromptBuilder(limit: 50) { $0.utf8.count }
        do {
            _ = try await builder.answer(
                question: String(repeating: "x", count: 60), sources: [note("Example.")]
            ) { _ in
                Issue.record("The request exceeds the available context.")
                return []
            }
            Issue.record("Expected an oversized question error.")
        } catch OnDeviceAIError.questionTooLong {}
    }

    @Test func languageFilterRejectsMixedUnsupportedSentencesOnStrictRetry() {
        #expect(AskTextLanguage.dominant(
            in: "Anomaly detection identifies unusual observations in a time series.") == .english)
        #expect(AskTextLanguage.isStrictlyCompatible(
            "Anomaly detection identifies unusual observations.", with: .english))
        #expect(!AskTextLanguage.isStrictlyCompatible(
            "Anomaly detection identifies unusual observations. Это русское предложение.",
            with: .english))
    }
}
