import Foundation
import FoundationModels

@available(macOS 26.0, *)
enum AskQueryPlanner {
    private enum Intent: String, CaseIterable {
        case listOriginalNotes, summary, decision, reasons, comparison, examples, answer, clarify
    }

    // Generate the topic first. An empty subject is useful even if the
    // model labels the request as a search or summary.
    static func schema() throws -> GenerationSchema {
        let plan = DynamicGenerationSchema(
            name: "SearchPlan", description: "Notebook search", properties: [
                .init(name: "topic", description: """
                    Specific searchable subject in the original language, including proper names. Omit dates and task. Empty if no subject.
                    """, schema: .init(type: String.self)),
                .init(name: "intent", description: "The result requested",
                      schema: .init(type: String.self, guides: [.anyOf(Intent.allCases.map(\.rawValue))])),
                .init(name: "related", description: """
                    Translate the specific search topic to English. If already English, return it unchanged.
                    """, schema: .init(type: String.self)),
            ])
        return try GenerationSchema(root: plan, dependencies: [])
    }

    enum Request: Equatable {
        case overview
        case taskPriorities
        case focused(AskSearchPlan)
        case clarify
    }

    /// Decide whether to read the period before generating any keywords.
    static func request(
        _ question: String, window: AskJournalWindow?, requestID: String,
        classify: (String, Bool) async throws -> GeneratedContent = classifyJournalRequest,
        search: (String, String) async throws -> AskSearchPlan? = { try await plan($0, requestID: $1) }
    ) async throws -> Request {
        try Task.checkCancellation()
        let subject = window?.question ?? question
        guard subject.contains(where: { $0.isLetter || $0.isNumber }) else { return .clarify }
        do {
            if try await AskTaskPriorities.matches(question, subject: subject) { return .taskPriorities }
        } catch {
            try propagateFailure(error)
        }
        var namedTopic: String?
        if window != nil {
            if subject.contains(#/(?i)^(?:\w+\s+)?(it|that|this|them|these|those)[\s\p{P}]*$/#) {
                return .clarify
            }
            do {
                // A proposed subject can be an invented example or the date itself.
                // Recheck ambiguous plans once before letting them restrict a search.
                for retry in [false, true] {
                    let response = try await classify(question, retry)
                    try Task.checkCancellation()
                    let scope = try response.value(String.self, forProperty: "request")
                    let topic = try response.value(String.self, forProperty: "subject")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if scope == "incomplete" { return .clarify }
                    if !topic.isEmpty, subject.localizedCaseInsensitiveContains(topic) {
                        // A recap label can conflict with a proposed topic.
                        if scope == "recap" && !retry { continue }
                        namedTopic = topic
                        break
                    }
                    if scope == "recap" { return .overview }
                }
            } catch {
                try propagateFailure(error)
            }
        }
        var focused = try await search(subject, requestID)
        if let namedTopic, focused.map({ subject.localizedCaseInsensitiveContains($0.topic) }) != true,
           let literal = AskSearchPlan(topic: namedTopic, responseMode: focused?.responseMode ?? .generatedAnswer) {
            focused = literal
        }
        guard let focused else { return .clarify }
        if window != nil, focused.topic.wholeMatch(of: #/(?i)(it|that|this|them|these|those)/#) != nil {
            return .clarify
        }
        return .focused(focused)
    }

    private static func classifyJournalRequest(_ question: String, retry: Bool) async throws -> GeneratedContent {
        let description = retry
            ? "Exact words naming a specific subject. Empty for the writer's activities in general."
            : "Copy the specific subject in the user's own words. Empty for general activity."
        let schema = try GenerationSchema(root: .init(name: "JournalQuestion", description: "Journal query", properties: [
            .init(name: "subject", description: description, schema: .init(type: String.self)),
            .init(name: "request", description: "Scope",
                  schema: .init(type: String.self, guides: [.anyOf(["specific", "recap", "incomplete"])]))
        ]), dependencies: [])
        let instructions = retry ? """
            Identify the scope of a journal request. When a specific topic, person, project or activity is named, \
            copy the subject and select specific. For an overall summary of the period, highlights, progress, \
            activities or how time was spent, leave the subject empty and select recap. For unresolved references \
            and missing information, choose incomplete.
            """ : """
            Extract only the specific subject that would restrict which journal entries are relevant. \
            Preserve named projects, people, concrete topics, locations and particular activities. \
            Copy those words literally. Choose specific for any such restriction. Otherwise leave subject empty. \
            General requests about the whole period, the user's activities, progress, accomplishments and use of time \
            are recaps. Choose incomplete for vague references, a bare date or a count without a subject.
            """
        let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
        return try await session.respond(to: question, schema: schema, options: options(70)).content
    }

    static func options(_ tokens: Int) -> GenerationOptions {
        #if compiler(>=6.4)
        GenerationOptions(samplingMode: .greedy, maximumResponseTokens: tokens)
        #else
        GenerationOptions(sampling: .greedy, maximumResponseTokens: tokens)
        #endif
    }

    private static func generate(_ question: String) async throws -> GeneratedContent {
        let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: """
            Plan a notebook search. Never answer the question. Select listOriginalNotes only to locate or list \
            original entries. If asked for information from notes, answer or summarize.
            For a broad request for information on a topic, keep the topic and use summary. \
            For a synthesis use summary. For a choice already made use decision. For causes use reasons.
            For contrasts use comparison. For illustrations use examples. For remaining factual questions use answer.
            Use clarify only when the subject is missing. Generic references to notes, a task or an unresolved pronoun are not a subject.
            Translate topics precisely.
            """)
        return try await session.respond(to: question, schema: schema(), options: options(160)).content
    }

    static func plan(
        _ question: String, requestID: String = "",
        generate: (String) async throws -> GeneratedContent = generate
    ) async throws -> AskSearchPlan? {
        try Task.checkCancellation()
        do {
            let response = try await generate(question)
            try Task.checkCancellation()
            let label = try response.value(String.self, forProperty: "intent")
            guard let intent = Intent(rawValue: label) else { throw OnDeviceAIError.queryAnalysisFailed }
            guard intent != .clarify else { return nil }
            let mode: AskResponseMode = intent == .listOriginalNotes ? .retrievedNotes : .generatedAnswer
            let topic = try response.value(String.self, forProperty: "topic")
            if topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return AskQueryAnalyzer.analyze(question, recoveringFor: mode)
            }
            let translation = try response.value(String.self, forProperty: "related")
            return AskSearchPlan(topic: topic, englishTopic: translation, responseMode: mode)
        } catch {
            try propagateFailure(error)
            AIPerformanceLog.emit(requestID: requestID, event: "query_analysis.fallback")
            return AskQueryAnalyzer.analyze(question)
        }
    }

    private static func propagateFailure(_ error: Error) throws {
        try Task.checkCancellation()
        if error is CancellationError { throw error }
        if let failure = error as? LanguageModelSession.GenerationError {
            switch failure {
            case .guardrailViolation, .refusal: throw error
            case .exceededContextWindowSize: throw OnDeviceAIError.questionTooLong
            default: break
            }
        }
        #if compiler(>=6.4)
        if #available(macOS 27.0, *), let failure = error as? LanguageModelError {
            switch failure {
            case .guardrailViolation, .refusal: throw error
            case .contextSizeExceeded: throw OnDeviceAIError.questionTooLong
            default: break
            }
        }
        #endif
    }
}
