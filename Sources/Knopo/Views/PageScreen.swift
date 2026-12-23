import SwiftUI
import KnopoCore

/// A page: header, breadcrumbs (when zoomed), outline editor, linked and
/// unlinked references (SPEC §6, §9).
struct PageScreen: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var nav: Navigator
    let pageName: String
    var zoom: UUID? = nil
    var inPane = false
    var initialOutlineWidth: CGFloat? = nil
    static let contentInset: CGFloat = 20

    @State private var renameSheetShown = false
    @State private var renameText = ""
    var addPropertyRequest: UUID? = nil
    var onPropertyRequestHandled: () -> Void = {}
    @State private var localPropertyRequest: UUID?
    @StateObject private var propertySession = PagePropertyEditSession()

    var body: some View {
        let _ = app.dataVersion
        let doc = app.document(for: pageName)
        let content = VStack(alignment: .leading, spacing: 12) {
            // In a pane the card's own header shows the title (and stays visible
            // when collapsed), so the page header here would just duplicate it.
            if !inPane {
                header(doc)
            }
            if zoom != nil {
                BreadcrumbBar(pageName: pageName, zoom: zoom)
            }
            if doc.isUnreadable {
                UnreadablePageNotice(pageName: pageName)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    if zoom == nil {
                        PageMetadataView(pageName: pageName, session: propertySession, addRequest: localPropertyRequest ?? addPropertyRequest,
                                         onRequestHandled: {
                            localPropertyRequest = nil
                            onPropertyRequestHandled()
                        })
                    }
                    OutlineEditorView(pageName: pageName, zoom: zoom, inPane: inPane,
                                      initialWidth: initialOutlineWidth, pagePropertySession: zoom == nil ? propertySession : nil)
                }
            }
            if !inPane {
                Divider().padding(.vertical, 8)
                ReferencesSection(pageName: doc.name)
            }
        }
        .padding(Self.contentInset)
        .frame(maxWidth: .infinity, alignment: .leading)

        return Group {
            if inPane {
                // In a right-sidebar pane the surrounding RightSidebar scrolls;
                // a second ScrollView here would nest and double-scroll.
                content
            } else {
                ScrollView { content }
            }
        }
        .sheet(isPresented: $renameSheetShown) { renameSheet }
    }

    private func header(_ doc: PageDocument) -> some View {
        HStack(spacing: 8) {
            Text(app.displayTitle(for: doc))
                .font(.system(size: BlockRenderer.pageTitleFontSize, weight: .bold))
            if !doc.fileExists {
                Text("stub")
                    .font(.caption2)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            ActionsMenu {
                Button(app.store.config.isFavourite(doc.name)
                    ? "Remove from Favourites" : "Add to Favourites") {
                    app.toggleFavourite(doc.name)
                }
                Divider()
                Button("Rename Page…") {
                    renameText = doc.name
                    renameSheetShown = true
                }
                .disabled(doc.isJournal)
                Button("Add Page Property") { localPropertyRequest = UUID() }
                    .disabled(zoom != nil)
                Button("Open in Sidebar") {
                    nav.openInRightSidebar(.page(name: pageName, zoom: zoom))
                }
                OpenInNewWindow(target: .page(name: pageName, zoom: zoom))
                Button("Reveal in Finder") { PageActions.revealInFinder(pageName, app: app) }
                    .disabled(PageActions.file(of: pageName, app: app) == nil)
                Divider()
                Button("Delete Page…", role: .destructive) { confirmDelete(doc) }
            }
        }
    }

    private var renameSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename Page").font(.headline)
            TextField("New name", text: $renameText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 320)
                .onSubmit(performRename)
            HStack {
                Spacer()
                Button("Cancel") { renameSheetShown = false }
                Button("Rename", action: performRename)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!PageName.isValid(renameText))
            }
        }
        .padding(20)
    }

    private func performRename() {
        guard PageName.isValid(renameText), renameText != app.store.canonicalPageName(for: pageName) else {
            renameSheetShown = false
            return
        }
        do {
            if try nav.renamePage(from: pageName, to: renameText, confirmMerge: PageActions.confirmMerge) {
                renameSheetShown = false
            }
        } catch {
            NSAlert(for: error).runModal()
        }
    }

    private func confirmDelete(_ doc: PageDocument) {
        PageActions.confirmDelete(doc.name, app: app, nav: nav)
    }
}

/// `Page › parent › parent` when zoomed into a block (SPEC §12).
struct BreadcrumbBar: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var nav: Navigator
    let pageName: String
    let zoom: UUID?

    var body: some View {
        let doc = app.document(for: pageName)
        HStack(spacing: 4) {
            Button(app.displayTitle(for: doc)) {
                nav.navigate(to: .page(name: pageName))
            }
            .buttonStyle(.link)
            // Ancestors only: the zoomed block itself is the outline's first row.
            if let zoom, let path = doc.blocks.path(to: zoom), path.count > 1 {
                ForEach(1..<path.count, id: \.self) { i in
                    let ancestorPath = Array(path.prefix(i))
                    if let block = doc.blocks.block(at: ancestorPath) {
                        Text(verbatim: "›").foregroundStyle(.tertiary)   // separator glyph
                        Button {
                            nav.navigate(to: .page(name: pageName, zoom: block.id))
                        } label: {
                            Text(snippet(block.content))
                                .lineLimit(1)
                        }
                        .buttonStyle(.link)
                    }
                }
            }
        }
        .font(.caption)
    }

    private func snippet(_ content: String) -> String {
        let plain = BlockRenderer.breadcrumbTitle(content)
        return plain.count > 40 ? String(plain.prefix(40)) + "…" : plain
    }
}

/// Stands in for the outline when the page's file is not readable text.
/// There is no editor, so nothing can replace the file.
struct UnreadablePageNotice: View {
    @EnvironmentObject var app: AppState
    let pageName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("This page’s file can’t be read", systemImage: "exclamationmark.triangle")
            Text("Knopo reads pages as UTF-8 text. The file is left as it is.")
                .foregroundStyle(.secondary)
            Button("Reveal in Finder") { PageActions.revealInFinder(pageName, app: app) }
        }
    }
}
