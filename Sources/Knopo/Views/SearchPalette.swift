import SwiftUI
import KnopoCore

/// Cmd+K: page names, text matches and similar blocks.
/// Enter navigates, Cmd+Enter opens in the right sidebar (SPEC §12).
struct SearchPalette: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var nav: Navigator
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var selection = 0
    @State private var rankedHits: [SearchHit] = []
    @State private var rankedQuery = ""
    @FocusState private var fieldFocused: Bool

    private enum Result: Equatable {
        case page(String)
        case createPage(String)
        case block(SearchHit)
    }

    var body: some View {
        let results = computeResults()
        VStack(spacing: 0) {
            TextField("Search pages and blocks…", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 18))
                .padding(.horizontal, 10)
                .padding(.vertical, 12)
                .focused($fieldFocused)
                .onSubmit { activate(results, sidebar: false) }
                .onKeyPress(.downArrow) {
                    selection = min(selection + 1, max(results.count - 1, 0)); return .handled
                }
                .onKeyPress(.upArrow) {
                    selection = max(selection - 1, 0); return .handled
                }
                .onKeyPress(.return, phases: .down) { press in
                    guard press.modifiers.contains(.command) else { return .ignored }
                    activate(results, sidebar: true)
                    return .handled
                }
                .onKeyPress(.escape) { dismiss(); return .handled }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(results.enumerated()), id: \.offset) { (i, result) in
                            resultRow(result, selected: i == selection)
                                .id(i)
                                .onTapGesture {
                                    selection = i
                                    activate(results, sidebar: wantsSidebarClick())
                                }
                        }
                        if results.isEmpty {
                            Text(query.isEmpty ? "Type to search" : "No results")
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 40)
                        }
                    }
                }
                .onChange(of: selection) { _, newValue in
                    proxy.scrollTo(newValue)
                }
            }
            // Fixed height: the palette must not resize as results change.
            .frame(height: 380)
        }
        // Keep content clear of the sheet's large corner radius (macOS 26).
        .padding(10)
        .frame(width: 560)
        .onAppear { fieldFocused = true }
        .onChange(of: query) { _, _ in selection = 0 }
        .task(id: "\(query)#\(app.semanticIndexGeneration)") {
            let requested = query
            guard !requested.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                rankedHits = []
                rankedQuery = ""
                return
            }
            // Avoid running E5 for every intermediate
            // keystroke while the user is typing quickly.
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let hits = await app.retrieve(requested)
            guard !Task.isCancelled, query == requested else { return }
            let previous = selection > 0 ? computeResults() : []
            rankedHits = hits
            rankedQuery = requested
            if previous.indices.contains(selection),
               let index = computeResults().firstIndex(of: previous[selection]) {
                selection = index
            }
        }
    }

    private func computeResults() -> [Result] {
        guard !query.isEmpty else {
            return app.pageNames(matching: "").prefix(12).map { .page($0) }
        }
        let names = app.pageNames(matching: query)
        var results: [Result] = names.prefix(8).map { .page($0) }
        let exactExists = app.pageExists(named: query)
        if !exactExists, PageName.isValid(query) {
            results.append(.createPage(query))
        }
        // Show immediate FTS results while the on-device query vector is being
        // computed. Keep the first few text hits above similar blocks.
        let hits = rankedQuery == query
            ? rankedHits
            : ((try? app.store.cache.searchBlocks(query, limit: CacheDB.textMatchLimit)) ?? [])
        let text = hits.prefix { !$0.isSemantic }
        results += text.prefix(3).map { .block($0) }
        results += hits.dropFirst(text.count).map { .block($0) }
        results += text.dropFirst(3).map { .block($0) }
        return results
    }

    @ViewBuilder
    private func resultRow(_ result: Result, selected: Bool) -> some View {
        HStack(spacing: 8) {
            switch result {
            case .page(let name):
                let pageName = app.store.canonicalPageName(for: name)
                Image(systemName: JournalDate(pageName: pageName) != nil ? "calendar" : "doc.text")
                    .foregroundStyle(.secondary)
                Text(app.displayTitle(for: name))
            case .createPage(let name):
                Image(systemName: "plus.circle").foregroundStyle(.green)
                Text("Create page “\(name)”")
            case .block(let hit):
                Image(systemName: "text.alignleft")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: BlockRenderer.plainPreview(hit.content)).lineLimit(1)
                    HStack(spacing: 6) {
                        if hit.isSemantic {
                            Text("Similar").foregroundStyle(.tint)
                        }
                        Text(app.displayTitle(for: hit.pageDisplayName))
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(selected ? Color.accentColor.opacity(0.18) : .clear)
        )
        .contentShape(Rectangle())
    }

    private func activate(_ results: [Result], sidebar: Bool) {
        guard results.indices.contains(selection) else { return }
        dismiss()
        let target: NavTarget
        switch results[selection] {
        case .page(let name):
            target = .page(name: name)
        case .createPage(let name):
            _ = try? app.store.createPage(named: name)
            nav.focusFirstBlock = app.store.canonicalPageName(for: name)
            target = .page(name: name)
        case .block(let hit):
            nav.navigateToBlock(pageName: hit.pageDisplayName, blockID: hit.blockID,
                                content: hit.content, inSidebar: sidebar)
            return
        }
        sidebar ? nav.openInRightSidebar(target) : nav.navigate(to: target)
    }
}
