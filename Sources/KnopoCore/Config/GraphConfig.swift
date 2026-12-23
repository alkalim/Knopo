import Foundation

public enum Favourite: Hashable, Sendable {
    case page(String)
    case tag(String)
}

/// `.knopo/config.json` — favourites and user settings (SPEC §4.1, §11.1).
/// Authoritative (not rebuildable), unlike `cache.db`.
public struct GraphConfig: Codable, Equatable, Sendable {
    /// Ordered list of favourite page display names.
    public private(set) var favourites: [String] = []
    /// Ordered list of favourite tag names (normalized lowercase). Tags are
    /// labels, not pages (§8), so they favourite into their own list.
    public private(set) var favouriteTags: [String] = []
    /// Tag offsets in the combined list. Older graphs put all pages first.
    private var favouriteTagPositions: [Int] = []
    /// Legacy per-graph journal date format. Decoded for the one-time migration
    /// to app preferences, but deliberately no longer encoded - the format is a
    /// viewing choice, so two windows must not render one date two ways.
    public var legacyDateFormat: JournalDateFormat = .default
    /// Legacy per-graph appearance value. Decoded for the one-time migration to
    /// app preferences, but deliberately no longer encoded.
    public var legacyTheme: String = "system"
    /// Right-sidebar layout (SPEC §12), persisted so a graph reopens as left.
    /// Encoded `NavTarget`s for the open panes (newest first); the app layer
    /// owns the encoding — the config just stores the opaque strings.
    public var rightPanes: [String] = []
    /// User-dragged right-sidebar width as a fraction (0–1) of the detail area,
    /// so it scales with the window and restores at any window size; nil →
    /// proportional default. (Replaces the old points-based `rightPaneWidth`.)
    public var rightPaneFraction: Double?
    /// Opaque app-layer identifiers for collapsed All Pages sections.
    public var allPagesCollapsedSections: [String] = []

    public init() {}

    enum CodingKeys: String, CodingKey, CaseIterable {
        case favourites, favouriteTags, favouriteTagPositions, rightPanes, rightPaneFraction
        case allPagesCollapsedSections
        case legacyTheme = "theme"
        case legacyDateFormat = "dateFormat"
    }

    static let legacyOnlyCodingKeys: Set<CodingKeys> = [.legacyTheme, .legacyDateFormat]

    // Decode field by field. A missing or wrongly typed field falls back to
    // its default and the rest of the file still loads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys) -> T? { try? c.decodeIfPresent(T.self, forKey: key) }
        favourites = value(.favourites) ?? []
        favouriteTags = value(.favouriteTags) ?? []
        favouriteTagPositions = value(.favouriteTagPositions) ?? []
        legacyDateFormat = (value(.legacyDateFormat) as String?)
            .flatMap(JournalDateFormat.init(validating:)) ?? .default
        legacyTheme = value(.legacyTheme) ?? "system"
        rightPanes = value(.rightPanes) ?? []
        rightPaneFraction = value(.rightPaneFraction)
        allPagesCollapsedSections = value(.allPagesCollapsedSections) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(favourites, forKey: .favourites)
        try c.encode(favouriteTags, forKey: .favouriteTags)
        try c.encode(favouriteTagPositions, forKey: .favouriteTagPositions)
        try c.encode(rightPanes, forKey: .rightPanes)
        try c.encodeIfPresent(rightPaneFraction, forKey: .rightPaneFraction)
        try c.encode(allPagesCollapsedSections, forKey: .allPagesCollapsedSections)
    }

    /// Defaults only when there is no file. A file that cannot be read or
    /// parsed is moved aside first, so the next save does not replace it.
    public static func load(from url: URL) -> GraphConfig {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return GraphConfig() }
        if let data = try? Data(contentsOf: url),
           let config = try? JSONDecoder().decode(GraphConfig.self, from: data) {
            return config
        }
        let name = "config-damaged-\(GraphStore.conflictStamp(for: Date())).json"
        try? fm.moveItem(at: url, to: url.deletingLastPathComponent().appendingPathComponent(name))
        return GraphConfig()
    }

    public func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    // MARK: Favourites

    public func orderedFavourites(limitPerKind limit: Int) -> [Favourite] {
        var pages = favourites.prefix(limit)
        var tags = favouriteTags.prefix(limit)
        let tagPositions = Set(favouriteTagPositions.prefix(limit))
        return (0..<(pages.count + tags.count)).map { index in
            if (pages.isEmpty || tagPositions.contains(index)), let tag = tags.popFirst() {
                return .tag(tag)
            }
            return .page(pages.removeFirst())
        }
    }

    public var orderedFavourites: [Favourite] {
        get { orderedFavourites(limitPerKind: .max) }
        set {
            favourites.removeAll(keepingCapacity: true)
            favouriteTags.removeAll(keepingCapacity: true)
            favouriteTagPositions.removeAll(keepingCapacity: true)
            for (index, item) in newValue.enumerated() {
                switch item {
                case .page(let name):
                    favourites.append(name)
                case .tag(let tag):
                    favouriteTagPositions.append(index)
                    favouriteTags.append(tag)
                }
            }
        }
    }

    public func isFavourite(_ pageName: String) -> Bool {
        let key = PageName.key(pageName)
        return favourites.contains { PageName.key($0) == key }
    }

    public mutating func toggleFavourite(_ pageName: String) {
        if isFavourite(pageName) {
            removeFavourite(pageName)
        } else {
            orderedFavourites.append(.page(pageName))
        }
    }

    public mutating func renameFavourite(from oldName: String, to newName: String) {
        let key = PageName.key(oldName)
        for i in favourites.indices where PageName.key(favourites[i]) == key {
            favourites[i] = newName
        }
    }

    public mutating func removeFavourite(_ pageName: String) {
        let key = PageName.key(pageName)
        orderedFavourites.removeAll { item in
            guard case .page(let name) = item else { return false }
            return PageName.key(name) == key
        }
    }

    // MARK: Favourite tags

    public func isFavouriteTag(_ tag: String) -> Bool {
        favouriteTags.contains(tag.lowercased())
    }

    public mutating func toggleFavouriteTag(_ tag: String) {
        let key = tag.lowercased()
        if isFavouriteTag(key) {
            orderedFavourites.removeAll { $0 == .tag(key) }
        } else {
            orderedFavourites.append(.tag(key))
        }
    }

    public mutating func renameFavouriteTag(from oldTag: String, to newTag: String) {
        let old = oldTag.lowercased()
        let new = newTag.lowercased()
        if old != new, isFavouriteTag(new) {
            orderedFavourites.removeAll { $0 == .tag(old) }
            return
        }
        for i in favouriteTags.indices where favouriteTags[i] == old {
            favouriteTags[i] = new
        }
    }
}
