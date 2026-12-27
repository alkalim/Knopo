import AppKit
import SwiftUI
import Testing
@testable import Knopo
import KnopoCore

/// One page can be open in two views. Each view caches its rows until the next
/// refresh, so an editor opened on a cached row used to start from old text and
/// write it back over the other view's edit.
@MainActor
@Suite struct SharedBlockEditingTests {
    @MainActor private struct Outline {
        let window: NSWindow
        let controller: OutlineEditorController
        var editor: BlockEditorTextView? {
            descendants(window.contentView!, of: BlockEditorTextView.self).first
        }
    }

    private static func descendants<T: NSView>(_ view: NSView, of type: T.Type) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { descendants($0, of: type) }
    }

    private final class KeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    private func withTwoViews(
        firstIsKey: Bool = false, _ body: (AppState, UUID, Outline, Outline) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("knopo-shared-block-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GraphStore(root: root)
        var page = try store.createPage(named: "Menu")
        page.blocks = [Block(content: "Tea"), Block(content: "Coffee")]
        store.updatePage(page)
        let app = AppState(store: store)
        defer { app.shutdown() }
        var outlines: [Outline] = []
        for index in 0..<2 {
            let host = NSHostingView(rootView: ScrollView {
                OutlineEditorView(pageName: "Menu", zoom: nil)
                    .environmentObject(app).environmentObject(Navigator(app: app))
            })
            let window = (firstIsKey && index == 0 ? KeyWindow.self : NSWindow.self).init(
                contentRect: NSRect(x: 0, y: 0, width: 420, height: 300),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            for _ in 0..<8 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            let table = try #require(Self.descendants(host, of: OutlineTableView.self).first)
            outlines.append(Outline(window: window,
                                    controller: try #require(table.delegate as? OutlineEditorController)))
        }
        defer { outlines.forEach { $0.controller.endEditing(); $0.window.contentView = nil } }
        try await body(app, page.blocks[0].id, outlines[0], outlines[1])
    }

    @Test func editorStartsFromTextTypedInAnotherView() async throws {
        try await withTwoViews { app, id, first, second in
            first.controller.focusBlock(id, selection: NSRange(location: 3, length: 0))
            first.controller.editorTextDidChange("Tea with lemon")
            // No refresh has reached the second view yet.
            second.controller.focusBlock(id, selection: NSRange(location: 0, length: 0))
            #expect(second.editor?.string == "Tea with lemon")
        }
    }

    @Test func focusedEditorTakesAnotherWindowsEditWhenItsWindowBecomesKey() async throws {
        try await withTwoViews { app, id, first, second in
            second.controller.focusBlock(id, selection: NSRange(location: 0, length: 0))
            first.controller.focusBlock(id, selection: NSRange(location: 3, length: 0))
            first.controller.editorTextDidChange("Tea with honey")
            #expect(second.editor?.string == "Tea")
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: second.window)
            #expect(second.editor?.string == "Tea with honey")
            second.controller.editorTextDidChange("Tea with honey and mint")
            #expect(app.document(for: "Menu").blocks[0].content == "Tea with honey and mint")
        }
    }

    @Test func typingInTwoWindowsUndoesInTheOrderItWasTyped() async throws {
        try await withTwoViews { app, id, first, second in
            let center = NotificationCenter.default
            first.controller.focusBlock(id, selection: NSRange(location: 3, length: 0))
            first.controller.editorTextDidChange("Tea with honey")
            center.post(name: NSWindow.didResignKeyNotification, object: first.window)
            second.controller.focusBlock(id, selection: NSRange(location: 14, length: 0))
            second.controller.editorTextDidChange("Tea with honey and mint")
            center.post(name: NSWindow.didResignKeyNotification, object: second.window)
            center.post(name: NSWindow.didBecomeKeyNotification, object: first.window)
            app.undo()
            #expect(app.document(for: "Menu").blocks[0].content == "Tea with honey")
            app.undo()
            #expect(app.document(for: "Menu").blocks[0].content == "Tea")
        }
    }

    @Test func backgroundEditorDoesNotTakeUndoFromTheKeyWindow() async throws {
        try await withTwoViews(firstIsKey: true) { app, id, first, second in
            let other = app.document(for: "Menu").blocks[1].id
            first.controller.focusBlock(id, selection: NSRange(location: 3, length: 0))
            first.controller.editorTextDidChange("Tea with honey")
            // A refresh reattaches the editor of the window in the background.
            second.controller.focusBlock(other, selection: NSRange(location: 0, length: 0))
            app.undo()
            #expect(app.document(for: "Menu").blocks[0].content == "Tea")
        }
    }

    @Test func blockDeletedInAnotherViewDoesNotOpenAnEditor() async throws {
        try await withTwoViews { app, id, first, second in
            var doc = app.document(for: "Menu")
            doc.blocks.removeFirst()
            app.commit(doc)
            second.controller.focusBlock(id, selection: NSRange(location: 0, length: 0))
            #expect(second.editor == nil)
            let table = try #require(Self.descendants(second.window.contentView!, of: OutlineTableView.self).first)
            #expect(table.numberOfRows == 1)
        }
    }
}
