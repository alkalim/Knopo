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
        #if compiler(>=6.4)
        let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 160)
        #else
        let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: 160)
        #endif
        return try await session.respond(to: question, schema: schema(), options: options).content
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
            AIPerformanceLog.emit(requestID: requestID, event: "query_analysis.fallback")
            return AskQueryAnalyzer.analyze(question)
        }
    }
}
