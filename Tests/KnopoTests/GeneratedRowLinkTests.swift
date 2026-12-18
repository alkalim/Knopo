import AppKit
import Testing
@testable import Knopo
import KnopoCore

/// Query results and embeds are one link to their source, laid over rendered
/// content. Links already in that content must survive, or a ref inside a
/// result leads somewhere it doesn't name.
@MainActor
@Suite struct GeneratedRowLinkTests {

    @Test func cancellingAQueryResultUpdatesItsSourceAndIndex() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)
        var source = store.page(named: "Tasks")
        source.blocks = [Block(content: "TODO call [[Supplier]]")]
        store.updatePage(source)
        try store.savePage(named: source.name)
        let app = AppState(store: store)
        defer { app.shutdown() }
        var host = store.page(named: "Dashboard")
        host.blocks = [Block(content: "{{query TODO}}")]
        store.updatePage(host)
        let controller = OutlineEditorController(app: app, nav: Navigator(app: app))
        controller.present(pageName: host.name, zoom: nil)

        let result = try #require(controller.renderQuery(.task([.todo])))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 150),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let view = RenderedTextView.create()
        window.contentView = view
        view.textStorage?.setAttributedString(result)
        window.layoutIfNeeded()
        let range = (result.string as NSString).range(of: "Supplier")
        let rect = window.convertFromScreen(view.firstRect(forCharacterRange: range, actualRange: nil))
        let point = view.convert(NSPoint(x: rect.midX, y: rect.midY), from: nil)
        let menu = controller.contextMenu(for: host.blocks[0].id, at: point, in: view)
        let item = try #require(menu.item(withTitle: L("Cancel Task")))
        #expect(item.representedObject as? UUID == source.blocks[0].id)
        menu.performActionForItem(at: menu.index(of: item))
        #expect(app.document(for: host.name).blocks[0].content == "{{query TODO}}")
        #expect(app.document(for: source.name).blocks[0].content == "CANCELLED call [[Supplier]]")
        #expect(try store.cache.runQuery(.task([.todo]), limit: 1).total == 0)
        #expect(try store.cache.runQuery(.task([.cancelled]), limit: 1).total == 1)
        app.undo()
        #expect(try store.cache.runQuery(.task([.todo]), limit: 1).total == 1)
    }

    @Test func refsInsideAResultKeepTheirOwnTarget() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-rowlink-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)
        var source = store.page(named: "Source")
        source.blocks = [Block(content: "see [[Elsewhere]] about it #later")]
        store.updatePage(source)
        try store.savePage(named: "Source")
        let app = AppState(store: store)
        defer { app.shutdown() }
        let controller = OutlineEditorController(app: app, nav: Navigator(app: app))
        let rendered = controller.renderGeneratedRow(
            content: "see [[Elsewhere]] about it #later",
            navigatingTo: KnopoURL.block(UUID(), onPage: "Source"))

        var targets: [String] = []
        rendered.enumerateAttribute(.link, in: NSRange(location: 0, length: rendered.length)) {
            value, _, _ in
            if let url = value as? URL { targets.append(url.absoluteString) }
        }
        #expect(targets.contains { $0 == KnopoURL.page("Elsewhere").absoluteString })
        #expect(targets.contains { $0 == KnopoURL.tag("later").absoluteString })
        // The plain words still carry the row's own link to the source block.
        #expect(targets.contains { $0.contains("block=") })
    }
}
