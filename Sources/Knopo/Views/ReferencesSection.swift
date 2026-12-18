import AppKit
import SwiftUI
import KnopoCore

/// References and related blocks below page content (SPEC §9, §19).
struct ReferencesSection: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var nav: Navigator
    let pageName: String
    var blockID: UUID? = nil

    @State private var linkedExpanded = true
    @State private var unlinkedExpanded = false

    var body: some View {
        let _ = app.dataVersion
        let backlinks = (try? app.store.cache.backlinks(of: PageName.key(pageName))) ?? []
        // Only the cheap existence probe runs per render; the full unlinked
        // scan (fetch + word-boundary regex) is deferred until the section is
        // expanded, so opening/editing a heavily-referenced page doesn't pay
        // for it on every keystroke's debounced save.
        let hasUnlinked = (try? app.store.cache.hasUnlinkedReferences(toPageNamed: pageName)) ?? false

        VStack(alignment: .leading, spacing: 18 * BlockRenderer.zoom) {
            if !backlinks.isEmpty {
                VStack(alignment: .leading, spacing: 8 * BlockRenderer.zoom) {
                    linkedSection(backlinks)
                }
            }
            if hasUnlinked {
                VStack(alignment: .leading, spacing: 8 * BlockRenderer.zoom) {
                    unlinkedSection()
                }
            }
            if let status = app.embeddingIndexStatus, status.completed > 0, app.semanticUnavailableReason == nil {
                RelatedSection(generation: app.semanticIndexGeneration) {
                    await app.related(toPageNamed: pageName, blockID: blockID)
                }
            }
        }
    }

    /// PageScreen resets this state on navigation and zoom. A completed
    /// index rebuild also invalidates the results, including empty ones.
    struct RelatedSection: View {
        let generation: Int
        let load: @MainActor () async -> [SemanticHit]

        @State private var expanded = false
        @State private var result: (generation: Int, hits: [SemanticHit])?

        var body: some View {
            let hits = result?.generation == generation ? result?.hits : nil
            VStack(alignment: .leading, spacing: 8 * BlockRenderer.zoom) {
                ReferencesSection.sectionHeader("Related", expanded: expanded,
                                                count: expanded ? hits?.count : nil) {
                    expanded.toggle()
                }
                if expanded {
                    contents(hits).padding(.leading, BlockResultList.levelIndent)
                }
            }
        }

        @ViewBuilder
        private func contents(_ hits: [SemanticHit]?) -> some View {
            if let hits, !hits.isEmpty {
                BlockResultList(groups: SemanticHit.referenceGroups(hits), editable: false)
            } else if hits != nil {
                Text("No related blocks.")
                    .font(.system(size: BlockRenderer.baseFontSize * 0.85))
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
                    .task(id: generation) {
                        let matches = await load()
                        guard !Task.isCancelled else { return }
                        result = (generation, matches)
                    }
            }
        }
    }

    /// Section titles and badges scale with content zoom, like the blocks.
    private static func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.system(size: BlockRenderer.baseFontSize * 1.08, weight: .semibold))
    }

    /// Section contents sit one level below their header.
    private static func sectionHeader(
        _ title: LocalizedStringKey, expanded: Bool, count: Int?,
        toggle: @escaping () -> Void
    ) -> some View {
        Button(action: toggle) {
            HStack(spacing: 4 * BlockRenderer.zoom) {
                ResultChevron(expanded: expanded)
                sectionTitle(title)
                if let count { countBadge(count).padding(.leading, 2) }
            }
        }
        .buttonStyle(.plain)
    }

    private static func countBadge(_ count: Int) -> some View {
        Text(verbatim: "\(count)")   // a number, not a key
            .font(.system(size: BlockRenderer.baseFontSize * 0.8))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(Color.secondary.opacity(0.15)))
    }

    // MARK: - Linked (SPEC §9.1)

    @ViewBuilder
    private func linkedSection(_ hits: [BacklinkHit]) -> some View {
        Self.sectionHeader("Linked References", expanded: linkedExpanded, count: hits.count) {
            linkedExpanded.toggle()
        }
        if linkedExpanded {
            BlockResultList(
                groups: PageGroupOrder.sorted(Dictionary(grouping: hits, by: \.pageDisplayName)),
                editable: true)
                .padding(.leading, BlockResultList.levelIndent)
        }
    }

    // MARK: - Unlinked (SPEC §9.2)

    @ViewBuilder
    private func unlinkedSection() -> some View {
        // The full word-boundary scan runs only while the section is open; the
        // collapsed header is driven by the cheap existence probe in `body`.
        let hits = unlinkedExpanded
            ? ((try? app.store.cache.unlinkedReferences(toPageNamed: pageName)) ?? [])
            : []

        Self.sectionHeader("Unlinked References", expanded: unlinkedExpanded,
                      count: unlinkedExpanded ? hits.count : nil) { unlinkedExpanded.toggle() }

        if unlinkedExpanded {
            if hits.isEmpty {
                Text("No unlinked references.")
                    .font(.system(size: BlockRenderer.baseFontSize * 0.85))
                    .foregroundStyle(.secondary)
                    .padding(.leading, BlockResultList.levelIndent)
            } else {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(hits, id: \.blockID) { hit in
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.displayTitle(for: hit.pageDisplayName))
                                    .font(.system(size: BlockRenderer.baseFontSize * 0.85))
                                    .foregroundStyle(.secondary)
                                ResultBlockText(
                                    text: BlockRenderer.render(
                                        content: hit.content,
                                        context: BlockResultList.renderContext(app)),
                                    onLink: { url, sidebar in nav.openURL(url, inSidebar: sidebar) },
                                    onImageResize: { index, width in
                                        BlockResultList.resizeImage(app, block: hit.blockID,
                                                                    imageIndex: index, width: width)
                                    })
                            }
                            Button("Link") { link(hit) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        .padding(.leading, BlockResultList.levelIndent)
                    }
                }
            }
        }
    }

    /// Wraps the matched text in `[[...]]` in the source block (SPEC §9.2).
    private func link(_ hit: SearchHit) {
        let match = InlineReferenceEditing.unlinkedMention(of: pageName)
        let linked = BlockResultList.updateSourceBlock(app, hit.blockID, undoLabel: "Link Reference") { content in
            guard let range = match(content), let r = Range(range, in: content) else { return nil }
            return content.replacingCharacters(in: r, with: "[[\(pageName)]]")
        }
        if linked { app.flushPendingSaves() }
    }
}
