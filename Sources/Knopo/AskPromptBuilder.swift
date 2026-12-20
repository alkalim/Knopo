import Foundation
import FoundationModels
import KnopoCore
import NaturalLanguage

/// A later summary pass cites claims from the previous pass. Their evidence
/// always points back to the original blocks and quotations.
struct AskExcerpt {
    enum Origin {
        case block(SearchHit)
        case summary([GroundedCitation])
    }

    let origin: Origin
    var sentences: ArraySlice<String>
    var journalDay: String?

    init?(block: SearchHit) {
        let text = block.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        origin = .block(block)
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var parts: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let sentence = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty { parts.append(sentence) }
            return true
        }
        sentences = parts.isEmpty ? [text] : parts[...]
    }

    init(task: SearchHit) {
        origin = .block(task)
        sentences = [String(task.content.prefix(300))]
    }

    init(claim: GroundedClaim) {
        origin = .summary(claim.citations)
        sentences = [claim.text]
    }
}

struct PreparedAnswerPrompt {
    let text: String
    let sources: [AskExcerpt]
    private let sentences: [(text: String, origin: AskExcerpt.Origin)]

    init(question: String, sources: [AskExcerpt]) {
        self.sources = sources
        var prompt = "QUESTION\n\(question)\n\n"
        if case .summary = sources.first?.origin {
            prompt += "FINDINGS"
        } else {
            prompt += "NOTES"
        }
        var numbered: [(String, AskExcerpt.Origin)] = []
        for (index, source) in sources.enumerated() {
            if index > 0 { prompt += "\n---" }
            if let day = source.journalDay, index == 0 || sources[index - 1].journalDay != day {
                prompt += "\nJournal \(day)"
            }
            for sentence in source.sentences {
                numbered.append((sentence, source.origin))
                prompt += "\n[\(numbered.count)] \(sentence)"
            }
        }
        text = prompt
        sentences = numbered
    }

    func citations(for reference: SentenceReference) -> [GroundedCitation] {
        let number = reference.sentenceNumber
        let cue = reference.cue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cue.isEmpty, number > 0, number <= sentences.count else { return [] }
        var sentence = sentences[number - 1]
        // The model sometimes miscounts in long prompts. Only correct the
        // number if the supplied quote identifies a unique sentence.
        func matchesCue(_ text: String) -> Bool {
            if text.localizedCaseInsensitiveContains(cue) { return true }
            return InlineParser.plainText(InlineParser.parse(text)).localizedCaseInsensitiveContains(cue)
        }
        if !matchesCue(sentence.text) {
            let matches = sentences.filter { matchesCue($0.text) }
            guard matches.count == 1 else { return [] }
            sentence = matches[0]
        }
        switch sentence.origin {
        case .block(let source): return [GroundedCitation(source: source, quote: sentence.text)]
        case .summary(let citations): return citations
        }
    }
}

struct AskPromptBuilder {
    var limit: Int
    var journalOverview = false
    let count: (String) async throws -> Int
    // Each day of a weekly recap gets its own generation.
    static let maximumDailyBatches = 7
    static let maximumClaims = 6

    @available(macOS 26.0, *)
    static func forModel(
        _ model: SystemLanguageModel, instructions: Instructions, schema: GenerationSchema,
        responseTokens: Int
    ) async throws -> Self {
        #if compiler(>=6.3)
        if #available(macOS 26.4, *) {
            let instructionTokens = try await model.tokenCount(for: instructions)
            let schemaTokens = try await model.tokenCount(for: schema)
            // Allow room for the system's session formatting.
            let available = model.contextSize - instructionTokens - schemaTokens - responseTokens - 128
            return Self(limit: available) { text in
                try await model.tokenCount(for: Prompt(text))
            }
        }
        #endif
        // Older systems have a 4096-token window and no token counter.
        // Reserve space for instructions and the schema, then budget by byte.
        return Self(limit: 4096 - responseTokens - 1024) { $0.utf8.count }
    }

    /// Keep whole sources together. Split a block only if it cannot fit
    /// alone, and split a sentence only if that sentence alone is too long.
    func prompts(
        question: String, sources: [AskExcerpt], maximumBatches: Int = 4
    ) async throws -> [PreparedAnswerPrompt] {
        // A question that consumes almost the entire window would force a
        // separate generation for every few words of evidence.
        if question.utf8.count > limit / 2 {
            let header = PreparedAnswerPrompt(question: question, sources: [])
            guard try await count(header.text) <= limit * 3 / 4 else {
                throw OnDeviceAIError.questionTooLong
            }
        }

        var pending = sources[...]
        var prompts: [PreparedAnswerPrompt] = []
        while prompts.count < maximumBatches, let first = pending.first {
            try Task.checkCancellation()
            let whole = try await fittingPrefix(pending.count) { n in
                PreparedAnswerPrompt(question: question, sources: Array(pending.prefix(n)))
            }
            if let whole {
                prompts.append(whole)
                pending = pending.dropFirst(whole.sources.count)
            } else {
                let (prompt, rest) = try await split(first, question: question)
                prompts.append(prompt)
                if rest.sentences.isEmpty { pending = pending.dropFirst() }
                else { pending[pending.startIndex] = rest }
            }
        }
        return prompts
    }

    private func split(
        _ source: AskExcerpt, question: String
    ) async throws -> (PreparedAnswerPrompt, AskExcerpt) {
        var rest = source
        let sentences = try await fittingPrefix(source.sentences.count - 1) { n in
            var part = source
            part.sentences = source.sentences.prefix(n)
            return PreparedAnswerPrompt(question: question, sources: [part])
        }
        if let sentences {
            rest.sentences = source.sentences.dropFirst(sentences.sources[0].sentences.count)
            return (sentences, rest)
        }

        let line = source.sentences[source.sentences.startIndex]
        let fragment = try await fittingPrefix(line.count) { n in
            var part = source
            part.sentences = [String(line.prefix(n))]
            return PreparedAnswerPrompt(question: question, sources: [part])
        }
        guard let fragment, let prefix = fragment.sources[0].sentences.first else {
            throw OnDeviceAIError.contextTooLarge
        }
        if prefix == line {
            rest.sentences = source.sentences.dropFirst()
        } else {
            rest.sentences[rest.sentences.startIndex] = String(line.dropFirst(prefix.count))
        }
        return (fragment, rest)
    }

    /// Probe progressively larger prefixes, then bisect the last interval.
    /// Always measure the exact question, labels and excerpts together.
    private func fittingPrefix(
        _ length: Int, _ make: (Int) -> PreparedAnswerPrompt
    ) async throws -> PreparedAnswerPrompt? {
        var low = 1, high = length
        var n = min(8, length)
        var best: PreparedAnswerPrompt?
        while low <= high {
            try Task.checkCancellation()
            let candidate = make(n)
            if try await count(candidate.text) <= limit {
                best = candidate
                low = n + 1
                n = high == length ? min(length, n * 2) : (low + high) / 2
            } else {
                high = n - 1
                n = (low + high) / 2
            }
        }
        return best
    }

    func answer(
        question: String, sources: [SearchHit],
        progress: (Int, Int) async -> Void = { _, _ in },
        generate: (PreparedAnswerPrompt) async throws -> [SentenceReferencedClaim]
    ) async throws -> GroundedAnswer {
        let notes = sources.compactMap { source -> AskExcerpt? in
            var excerpt = AskExcerpt(block: source)
            if journalOverview { excerpt?.journalDay = source.pageKey }
            return excerpt
        }
        // A single prompt can fit a whole week but still answer for only one day.
        var batches: [PreparedAnswerPrompt] = []
        let days = journalOverview ? Dictionary(grouping: notes, by: { $0.journalDay ?? "" }) : [:]
        if (2...Self.maximumDailyBatches).contains(days.count) {
            for (_, entries) in days.sorted(by: { $0.key < $1.key }) {
                batches += try await prompts(question: question, sources: entries, maximumBatches: 1)
            }
        } else {
            batches = try await prompts(question: question, sources: notes)
        }
        guard !batches.isEmpty else { throw OnDeviceAIError.noSources }
        var groups: [[GroundedClaim]] = []
        func read(_ prompt: PreparedAnswerPrompt) async throws -> [GroundedClaim] {
            try Task.checkCancellation()
            do {
                let generated = try await generate(prompt)
                try Task.checkCancellation()
                return GroundedAnswer.validate(generated, prompt: prompt).claims
            } catch {
                try Task.checkCancellation()
                guard !groups.isEmpty, Self.canKeepFindings(after: error) else { throw error }
                return []
            }
        }
        for (index, batch) in batches.enumerated() {
            await progress(index + 1, batches.count)
            let claims = try await read(batch)
            if !claims.isEmpty { groups.append(claims) }
        }
        guard let first = groups.first else { throw OnDeviceAIError.uncitedAnswer }
        // Synthesizing the recap again can erase whole days and their citations.
        if journalOverview {
            let limit = batches.count > 1 ? 3 : Self.maximumClaims
            let highlights = groups.flatMap { group in
                var seen = Set<String>()
                return group.filter { seen.insert($0.text.lowercased()).inserted }.prefix(limit)
            }
            return GroundedAnswer(claims: highlights)
        }
        guard groups.count > 1 else { return GroundedAnswer(claims: first) }

        // Give every batch a place near the start of the final prompt.
        let findings = (0..<Self.maximumClaims).flatMap { index in
            groups.compactMap { index < $0.count ? $0[index] : nil }
        }
        let excerpts = findings.map(AskExcerpt.init(claim:))
        await progress(1, 1)
        let combined = try await fittingPrefix(excerpts.count) { n in
            PreparedAnswerPrompt(question: question, sources: Array(excerpts.prefix(n)))
        }
        if let combined, combined.sources.count >= groups.count {
            let claims = try await read(combined)
            if !claims.isEmpty { return GroundedAnswer(claims: claims) }
        }
        return GroundedAnswer(claims: Array(findings.prefix(Self.maximumClaims)))
    }

    static func canKeepFindings(after error: Error) -> Bool {
        if error is DecodingError { return true }
        guard #available(macOS 26.0, *), let error = error as? LanguageModelSession.GenerationError else {
            return false
        }
        switch error {
        case .decodingFailure, .exceededContextWindowSize, .unsupportedLanguageOrLocale, .rateLimited:
            return true
        default:
            return false
        }
    }
}
