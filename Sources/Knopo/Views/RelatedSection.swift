import SwiftUI
import KnopoCore

/// Meaning-based neighbors for a page, backed entirely by Apple's on-device
/// contextual embedding model and the rebuildable cache index.
struct RelatedSection: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var nav: Navigator
    let pageName: String
    var blockID: UUID? = nil

    @State private var hits: [SemanticHit] = []

    var body: some View {
        // Deliberately *not* keyed on `app.dataVersion`: meaning-near blocks are
        // worth recomputing when you arrive at a page, not after every save of
        // any page in the graph — that made the heaviest query in the app run on
        // every keystroke's save, and flashed a spinner each time.
        let refreshID = "\(PageName.key(pageName))#\(blockID?.uuidString ?? "page")"
            + "#\(app.semanticIndexGeneration)"

        // Only ever related blocks. Backfill progress and "semantic search is
        // unavailable" are properties of the *graph*, not of this page, and
        // belong in one global place (the sidebar) rather than inventing a
        // "Related" heading on a page that has nothing related.
        Group {
            if !hits.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("Related").font(.headline)
                        Text("\(hits.count)")
                            .font(.caption).padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                    }
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(hits, id: \.hit.blockID) { semantic in
                            relatedRow(semantic.hit)
                        }
                    }
                }
            }
        }
        .task(id: refreshID) {
            // Previous results stay put while the new ones are computed, so
            // arriving results replace them in one step instead of blinking
            // through an empty or spinner state.
            let fresh = await app.related(toPageNamed: pageName, blockID: blockID)
            guard !Task.isCancelled else { return }
            hits = fresh
        }
    }

    private func relatedRow(_ hit: SearchHit) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Circle().fill(Color.secondary.opacity(0.5))
                .frame(width: 5, height: 5)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(pageDisplayTitle(hit.pageDisplayName))
                    .font(.caption).foregroundStyle(.secondary)
                Text(AttributedString(BlockRenderer.render(
                    content: hit.content,
                    context: BlockRenderer.Context(
                        resolveBlockRef: { [weak app] id in
                            app?.store.resolveBlock(id)?.block.content
                        },
                        assetsDir: app.store.assetsDir,
                        tables: false))))
                .lineLimit(3)
                .environment(\.openURL, OpenURLAction { url in
                    nav.openURL(url, inSidebar: wantsSidebarClick())
                    return .handled
                })
            }
            Spacer(minLength: 0)
            Button {
                nav.navigateToBlock(
                    pageName: hit.pageDisplayName, blockID: hit.blockID,
                    content: hit.content, inSidebar: wantsSidebarClick())
            } label: {
                Image(systemName: "arrow.up.forward.square")
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Go to related block")
        }
        .padding(.vertical, 2)
    }
}
