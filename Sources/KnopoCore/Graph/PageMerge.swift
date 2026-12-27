import Foundation

/// Snapshots for a confirmed merge and its undo. The destination comes first
/// so undo releases the moved block IDs before restoring the source page.
public struct PageMerge {
    public let source: PageDocument
    fileprivate let changes: [(before: PageDocument, after: PageDocument)]
    public var before: [PageDocument] { changes.map(\.before) }
    public var after: [PageDocument] { changes.map(\.after) }
    fileprivate let sourceWasFavourite: Bool
    fileprivate let destinationWasFavourite: Bool
}

private extension Block {
    var isEmptyWritingRow: Bool {
        raw == nil && content.isEmpty && children.isEmpty && properties.isEmpty && !collapsed && !idPersisted
    }
}

private extension PageDocument {
    func matchesFile(_ bytes: Data) -> Bool {
        bytes.elementsEqual(PageSerializer.serialize(preamble: preamble, blocks: blocks).utf8)
    }

    /// Folds and copied block IDs follow their blocks through undo and redo.
    func keepingBlockState(from latest: [UUID: Block]) -> PageDocument {
        guard !latest.isEmpty else { return self }
        var result = self
        func update(_ blocks: inout [Block]) {
            for i in blocks.indices {
                if let live = latest[blocks[i].id] {
                    blocks[i].collapsed = live.collapsed
                    if live.idPersisted { blocks[i].idPersisted = true }
                    if live.raw == nil, blocks[i].content == live.content,
                       blocks[i].properties == live.properties { blocks[i].raw = nil }
                }
                update(&blocks[i].children)
            }
        }
        update(&result.blocks)
        return result
    }
}

extension GraphStore {
    public func mergePage(from name: String, into destination: String) throws -> PageMerge {
        let source = try mergeInput(named: name)
        guard source.nameKey == PageName.key(name) else { throw GraphError.pageChanged(name) }
        let target = try mergeInput(named: destination)
        guard target.fileExists, target.name == destination else {
            throw GraphError.pageNotFound(destination)
        }
        guard source.nameKey != target.nameKey else { throw GraphError.pageAlreadyExists(destination) }

        let regex = try InlineReferenceEditing.pagePattern(source.name)
        let replacement = "[[\(target.name)]]"
        var merged = target
        if !source.preamble.isEmpty {
            if !merged.preamble.isEmpty, merged.preamble.last?.isNewline == false { merged.preamble += "\n" }
            merged.preamble += source.preamble
        }
        if !target.blocks.isEmpty {
            // Moving the first block would otherwise turn its aliases into ordinary block properties.
            for property in source.pageProperties where property.key.lowercased() == "alias" {
                merged.insertPreambleProperty(property, at: merged.preambleProperties.count)
            }
        }
        if source.fileExists { merged.blocks += source.blocks }
        _ = rewriteBlocks(&merged.blocks, regex: regex, replacement: replacement)
        var changes = [(before: target, after: merged)]
        for key in try renameCandidates(cache.pagesReferencing(pageKey: source.nameKey))
            where key != source.nameKey && key != target.nameKey {
            guard let display = try cache.page(key: key)?.displayName else { continue }
            let original = try mergeInput(named: display)
            var rewritten = original
            if rewriteBlocks(&rewritten.blocks, regex: regex, replacement: replacement) {
                changes.append((before: original, after: rewritten))
            }
        }
        let merge = PageMerge(source: source, changes: changes,
                              sourceWasFavourite: config.isFavourite(source.name),
                              destinationWasFavourite: config.isFavourite(target.name))
        try apply(merge, undo: false)
        return merge
    }

    public func apply(_ merge: PageMerge, undo: Bool) throws {
        var latest: [UUID: Block] = [:]
        let writes = try merge.changes.map { change in
            let original = try validatedMergeInput(undo ? change.after : change.before, latest: &latest)
            return (original: original, replacement: undo ? change.before : change.after)
        }
        let sourceURL = fileURL(forPageNamed: merge.source.name)
        let source: PageDocument
        if !undo && merge.source.fileExists {
            source = try validatedMergeInput(merge.source, latest: &latest)
        } else {
            guard !FileManager.default.fileExists(atPath: sourceURL.path) else {
                throw GraphError.pageAlreadyExists(merge.source.name)
            }
            source = merge.source.keepingBlockState(from: latest)
        }
        let destination = writes[0].original.name
        let previousConfig = config
        var originalsToRestore: [PageDocument] = []
        do {
            if !undo { try cache.removePage(key: source.nameKey) }
            for write in writes {
                originalsToRestore.append(write.original)
                try writeMergeDocument(write.replacement.keepingBlockState(from: latest))
            }
            if merge.sourceWasFavourite {
                try updateConfig { config in
                    if undo {
                        if !merge.destinationWasFavourite { config.renameFavourite(from: destination, to: source.name) }
                        if !config.isFavourite(source.name) { config.toggleFavourite(source.name) }
                    } else if config.isFavourite(destination) {
                        config.removeFavourite(source.name)
                    } else {
                        config.renameFavourite(from: source.name, to: destination)
                    }
                }
            }
            if undo && source.fileExists {
                try writeMergeDocument(source)
            } else if !undo {
                if source.fileExists { try FileManager.default.trashItem(at: sourceURL, resultingItemURL: nil) }
                unloadPage(source.nameKey)
            }
        } catch {
            // The source file stays in place until the other writes succeed.
            // Release its indexed IDs before putting the two outlines back.
            try cache.removePage(key: source.nameKey)
            if undo && source.fileExists && FileManager.default.fileExists(atPath: sourceURL.path) {
                try FileManager.default.trashItem(at: sourceURL, resultingItemURL: nil)
                unloadPage(source.nameKey)
            }
            for original in originalsToRestore { try restorePage(original) }
            if !undo && source.fileExists {
                try cache.indexPage(source, stamp: Self.stamp(of: sourceURL))
            }
            if config != previousConfig { try updateConfig { $0 = previousConfig } }
            throw error
        }
    }

    /// Visiting an empty page or today's journal can add a writing row only in memory.
    private func mergeInput(named name: String) throws -> PageDocument {
        var doc = page(named: name)
        guard !doc.isUnreadable else { throw GraphError.pageUnreadable(doc.name) }
        if doc.isDirty, doc.fileExists, doc.blocks.last?.isEmptyWritingRow == true {
            var saved = doc
            saved.blocks.removeLast()
            if saved.matchesFile(try Data(contentsOf: fileURL(forPageNamed: doc.name))) { doc = saved }
        }
        return doc
    }

    private func validatedMergeInput(_ expected: PageDocument, latest: inout [UUID: Block]) throws -> PageDocument {
        let bytes: Data
        do {
            bytes = try Data(contentsOf: fileURL(forPageNamed: expected.name))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            throw GraphError.pageNotFound(expected.name)
        }
        if expected.matchesFile(bytes) { return expected }

        let current = page(named: expected.name)
        for root in current.blocks {
            root.forEachBlock { latest[$0.id] = $0 }
        }
        var adjusted = expected.keepingBlockState(from: latest)
        if adjusted.matchesFile(bytes) { return adjusted }
        // A later edit can save the editor's extra writing row with the page.
        if current.blocks.count == expected.blocks.count + 1,
           let tail = current.blocks.last, tail.isEmptyWritingRow {
            adjusted.blocks.append(tail)
            if adjusted.matchesFile(bytes) { return adjusted }
        }
        throw GraphError.pageChanged(expected.name)
    }

    /// Puts a page back after a failed change that spans several pages.
    func restorePage(_ original: PageDocument) throws {
        // A failed atomic write can leave a read-only original intact.
        // Restore its index and loaded state without writing it again.
        let url = fileURL(forPageNamed: original.name)
        if let bytes = try? Data(contentsOf: url), original.matchesFile(bytes) {
            updatePage(original)
            pagePersistence.forget(pageKey: original.nameKey)
            try cache.indexPage(original, stamp: Self.stamp(of: url))
            if let snapshot = pageSaveSnapshot(named: original.name) { finishPageSave(snapshot) }
        } else {
            try writeMergeDocument(original)
        }
    }

    private func writeMergeDocument(_ doc: PageDocument) throws {
        pagePersistence.forget(pageKey: doc.nameKey)
        updatePage(doc)
        try savePage(named: doc.name)
    }
}
