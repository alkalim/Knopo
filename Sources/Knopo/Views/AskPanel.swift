import KnopoCore
import SwiftUI

/// A single-turn, retrieval-grounded question surface. There is deliberately
/// no chat transcript or action/tool affordance.
struct AskPanel: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var nav: Navigator
    @Environment(\.dismiss) private var dismiss

    @State private var question = ""
    @State private var answeredQuestion: String?
    @State private var availability: AskAvailability?
    @State private var answer: GroundedAnswer?
    @State private var errorMessage: String?
    @State private var asking = false
    @State private var phase = AskPhase.planning
    @State private var journalRange: ClosedRange<JournalDate>?
    @State private var answerTask: Task<Void, Never>?
    @FocusState private var questionFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Ask Your Notes")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .fixedSize()
                if let answeredQuestion, answeredQuestion != trimmedQuestion {
                    Spacer()
                    Text("Response to “\(answeredQuestion)”")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(Text(verbatim: answeredQuestion))
                }
            }

            TextField("Ask a question about your notes", text: $question)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($questionFocused)
                .onSubmit(ask)
                .disabled(availability != .available || asking)

            if let availability, case .unavailable(let reason) = availability {
                Label(reason, systemImage: "apple.intelligence")
                    .font(.callout).foregroundStyle(.secondary)
            } else if answer?.usesSearchIndex != false,
                      let status = app.embeddingIndexStatus, !status.isComplete,
                      status.total > 0 {
                // Worth saying here, unlike in a page's Related section: an
                // unfinished index changes which notes an answer can draw on.
                Text("Still preparing your notes — an answer may miss some of them.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if let journalRange {
                let start = app.displayTitle(for: journalRange.lowerBound.pageName)
                let end = app.displayTitle(for: journalRange.upperBound.pageName)
                let dates = journalRange.lowerBound == journalRange.upperBound ? start : "\(start) – \(end)"
                Group {
                    if answer?.presentation == .journalOverview || answer?.presentation == .journalEntries {
                        Text("Selected journal entries · \(dates)")
                    } else {
                        Text("Journals only · \(dates)")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }

            if let errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let answer {
                Divider()
                ViewThatFits(in: .vertical) {
                    results(answer).fixedSize(horizontal: false, vertical: true)
                    ScrollView { results(answer) }.id(answer.claims.first?.id)
                }
                .frame(maxHeight: 320)
            }

            HStack(spacing: 8) {
                // Progress shares the footer so it never displaces the results.
                Group {
                    if availability == nil {
                        ProgressView().controlSize(.small)
                        Text("Checking Apple Intelligence…")
                    } else if asking {
                        ProgressView().controlSize(.small)
                        switch phase {
                        case .planning: Text("Understanding your question…")
                        case .retrieving: Text("Reading relevant notes…")
                        case .writing, .batch: Text("Writing an answer…")
                        }
                        if case .batch(let index, let total) = phase {
                            Text(verbatim: "\(index)/\(total)").monospacedDigit()
                        }
                    } else {
                        Text("Processed on this Mac")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Ask", action: ask)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canAsk)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(width: 540)
        .fixedSize(horizontal: false, vertical: true)
        .task {
            availability = await app.askAvailability()
            if availability == .available { questionFocused = true }
        }
        .onDisappear {
            answerTask?.cancel()
            answerTask = nil
        }
    }

    private var trimmedQuestion: String {
        question.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canAsk: Bool {
        availability == .available && !asking && !trimmedQuestion.isEmpty
    }

    private func ask() {
        guard canAsk else { return }
        let submitted = trimmedQuestion
        answerTask?.cancel()
        asking = true
        phase = .planning
        answerTask = Task { @MainActor in
            // The displayed dates belong to the previous response until this one finishes.
            var newRange: ClosedRange<JournalDate>?
            do {
                let result = try await app.answerNotesQuestion(submitted) { update in
                    phase = update
                    if case .retrieving(let range) = update { newRange = range }
                }
                guard !Task.isCancelled else { return }
                answer = result
                errorMessage = nil
            } catch {
                guard !Task.isCancelled else { return }
                answer = nil
                errorMessage = error.localizedDescription
            }
            answeredQuestion = submitted
            journalRange = newRange
            asking = false
        }
    }

    private func results(_ answer: GroundedAnswer) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            switch answer.presentation {
            case .markedTasks:
                Text("Open tasks marked as high priority")
            case .suggestedTasks:
                Text("Suggested priorities based on selected open tasks")
            case .openTasks:
                Text("No clear priorities found. Here are some open tasks.")
            case .journalEntries:
                Text("I couldn’t verify a summary. Here are selected journal entries.")
            case .matchingNotes:
                Text("I couldn’t verify an answer. These notes matched your search.")
            case .generated, .retrievedNotes, .journalOverview:
                EmptyView()
            }

            ForEach(answer.claims) { claim in
                switch answer.presentation {
                case .retrievedNotes, .matchingNotes, .journalEntries, .markedTasks, .suggestedTasks, .openTasks:
                    if let source = claim.citations.first?.source {
                        Button { open(source) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: app.displayTitle(for: source.pageDisplayName))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text(verbatim: claim.text).lineLimit(3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .multilineTextAlignment(.leading)
                        .help("Go to note")
                    }
                case .generated, .journalOverview:
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: claim.text).textSelection(.enabled)
                        ForEach(claim.citations) { citation in
                            Button { open(citation.source) } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(verbatim: app.displayTitle(for: citation.source.pageDisplayName))
                                        .foregroundStyle(.tint)
                                        .lineLimit(1)
                                    if citation.quote != claim.text {
                                        Text(verbatim: citation.quote)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .layoutPriority(-1)
                                    }
                                }
                                .font(.caption)
                            }
                            .buttonStyle(.plain)
                            .help(Text(verbatim: citation.quote))
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func open(_ source: SearchHit) {
        nav.openURL(KnopoURL.block(source.blockID), inSidebar: wantsSidebarClick())
        dismiss()
    }
}

private extension GroundedAnswer {
    var usesSearchIndex: Bool {
        switch presentation {
        case .generated, .matchingNotes, .retrievedNotes: true
        case .journalOverview, .journalEntries, .markedTasks, .suggestedTasks, .openTasks: false
        }
    }
}
