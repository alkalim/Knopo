import AppKit
import CoreText
import KnopoCore

/// Measure with the same TextKit settings as a rendered row, without a text view.
final class TextMeasurement {
    private let storage = NSTextContentStorage()
    private let container = NSTextContainer(size: .zero)
    let layout = NSTextLayoutManager()

    init() {
        container.lineFragmentPadding = 0
        layout.textContainer = container
        storage.textStorage = NSTextStorage()
        storage.addTextLayoutManager(layout)
    }

    func measure(_ text: NSAttributedString, width: CGFloat) {
        container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        storage.textStorage?.setAttributedString(text)
        layout.ensureLayout(for: layout.documentRange)
    }
}

/// Renders a block's Markdown content as an NSAttributedString for unfocused
/// display (SPEC §5). Shared by the outline editor, reference lists, previews,
/// and the tag view.
enum BlockRenderer {

    struct Context {
        /// Resolves `((id))` to the referenced block's content (§7.2).
        /// A nil result marks a broken reference (§7.3).
        var resolveBlockRef: (UUID) -> String?
        /// Base directory for relative image paths.
        var assetsDir: URL?
        /// SwiftUI text uses a bar on each quoted line. Outline rows draw one
        /// continuous bar beside the indented text.
        var inlineQuoteBar = true
        /// Looks up the `title::` override for a non-date page. A nil result uses the literal page name.
        var pageDisplayTitle: ((String) -> String?)?
        /// Defaults to the app-wide journal title format.
        var journalDateFormat: JournalDateFormat
        /// Tests can supply a fixed locale for date formatting.
        var journalLocale: Locale = .current
        /// Shows faint `[[ ]]` around page references. Defaults to the user's preference.
        var pageRefBrackets: Bool = BlockRenderer.bracketsEnabled
        /// Renders a read-only `{{embed …}}` subtree (§7.6). A nil result displays a link to the target.
        var resolveEmbed: (EmbedTarget) -> NSAttributedString?
        /// Renders read-only `{{query …}}` results (§17). A nil result displays a muted query label.
        var resolveQuery: (QueryExpr) -> NSAttributedString?
        /// Set to false in snippets that display the table's pipe source (SPEC §5.2).
        var tables = true
        /// Available width for table columns. A nil width uses their natural sizes.
        var contentWidth: CGFloat?
        /// The block's `table-width::` setting applies when `contentWidth` is known (SPEC §5.2).
        var tableWidth: TableWidth = .max
        /// Identifies the source task when its checkbox appears in an embed or query result.
        /// Without an ID, the checkbox uses the row's `knopo://toggle-todo` link.
        var todoBlockID: UUID?
        /// Inline references show one line and do not expand nested transclusions.
        var inlineReference = false
        /// Reference lists show headings in bold at body size.
        var compactHeadings = false
        var generatedRegionOnNewLine = false

        init(resolveBlockRef: @escaping (UUID) -> String? = { _ in nil },
             assetsDir: URL? = nil,
             inlineQuoteBar: Bool = true,
             pageDisplayTitle: ((String) -> String?)? = nil,
             journalDateFormat: JournalDateFormat = BlockRenderer.journalDateFormat,
             journalLocale: Locale = .current,
             pageRefBrackets: Bool = BlockRenderer.bracketsEnabled,
             resolveEmbed: @escaping (EmbedTarget) -> NSAttributedString? = { _ in nil },
             resolveQuery: @escaping (QueryExpr) -> NSAttributedString? = { _ in nil },
             tables: Bool = true,
             contentWidth: CGFloat? = nil,
             tableWidth: TableWidth = .max,
             todoBlockID: UUID? = nil) {
            self.resolveBlockRef = resolveBlockRef
            self.assetsDir = assetsDir
            self.inlineQuoteBar = inlineQuoteBar
            self.pageDisplayTitle = pageDisplayTitle
            self.journalDateFormat = journalDateFormat
            self.journalLocale = journalLocale
            self.pageRefBrackets = pageRefBrackets
            self.resolveEmbed = resolveEmbed
            self.resolveQuery = resolveQuery
            self.tables = tables
            self.contentWidth = contentWidth
            self.tableWidth = tableWidth
            self.todoBlockID = todoBlockID
        }
    }

    static func dynamicColor(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        }
    }

    /// Muted violet for tag text in both appearances.
    static let tagColor = dynamicColor(
        light: NSColor(srgbRed: 0.42, green: 0.36, blue: 0.64, alpha: 1),
        dark: NSColor(srgbRed: 0.72, green: 0.66, blue: 0.88, alpha: 1))
    /// Uses the tag text's hue with a higher background opacity in dark mode.
    static let tagBackground = dynamicColor(
        light: NSColor(srgbRed: 0.42, green: 0.36, blue: 0.64, alpha: 0.10),
        dark: NSColor(srgbRed: 0.72, green: 0.66, blue: 0.88, alpha: 0.16))

    /// Hint for the only block on an empty page, including while editing (SPEC §5.4).
    /// Look up the localized string each time the hint is requested.
    static var emptyBlockHint: String {
        String(localized: "Start typing, or / for commands",
               comment: "Placeholder in the only, empty block of a page")
    }

    /// Draw the hint at the same baseline and weight in both focus states. It must stay out of
    /// text storage so it can't affect saving, indexing, search, or row height.
    static func drawEmptyHint(_ hint: String, in view: NSTextView) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        // Leave room for the caret before the first glyph.
        let x = view.textContainerOrigin.x + 2
        let width = max(0, view.bounds.width - x - 2)
        guard width > 0 else { return }
        let attributed = NSAttributedString(string: hint, attributes: [
            .font: baseFont(),
            .foregroundColor: NSColor.tertiaryLabelColor,
        ])
        var line = CTLineCreateWithAttributedString(attributed)
        // A CTLine never wraps. Truncate the hint when it exceeds the row width.
        if CTLineGetTypographicBounds(line, nil, nil, nil) > Double(width) {
            let ellipsis = CTLineCreateWithAttributedString(
                NSAttributedString(string: "\u{2026}",
                                   attributes: attributed.attributes(at: 0, effectiveRange: nil)))
            if let truncated = CTLineCreateTruncatedLine(line, Double(width), .end, ellipsis) {
                line = truncated
            }
        }
        context.saveGState()
        // Flip the text view's coordinates for Core Text.
        context.textMatrix = .identity
        context.translateBy(x: 0, y: view.bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.textPosition = CGPoint(x: x, y: view.bounds.height - baseline(in: view))
        CTLineDraw(line, context)
        context.restoreGState()
    }

    /// An empty view has no line fragment to measure. Use a one-line TextKit layout with
    /// the block's pinned height. On macOS 15, `NSAttributedString.draw` places the hint too high.
    private static func baseline(in view: NSTextView) -> CGFloat {
        view.textContainerOrigin.y + firstBaselineOffset()
    }

    /// Reuse the baseline when drawing empty rows with the same text settings.
    private static var cachedBaseline: (key: String, offset: CGFloat)?

    /// Distance from a block's line-box top to its first baseline, as TextKit
    /// lays it out with the app's font and pinned line height.
    static func firstBaselineOffset() -> CGFloat {
        let key = "\(baseFontSize)|\(contentWeight.rawValue)|\(density)"
        if let cached = cachedBaseline, cached.key == key { return cached.offset }
        let text = NSMutableAttributedString(string: " ", attributes: [.font: baseFont()])
        pinLineHeight(text, lineHeight(forSource: ""))
        let measurement = TextMeasurement()
        measurement.measure(text, width: 10_000)
        let layout = measurement.layout
        var offset = baseFont().ascender
        if let fragment = layout.textLayoutFragment(for: layout.documentRange.location),
           let line = fragment.textLineFragments.first {
            offset = fragment.layoutFragmentFrame.minY
                + line.typographicBounds.minY + line.glyphOrigin.y
        }
        cachedBaseline = (key, offset)
        return offset
    }

    static let tableHeaderFill = dynamicColor(
        light: NSColor(white: 0, alpha: 0.045),
        dark: NSColor(white: 1, alpha: 0.07))

    /// App-wide preference for showing `[[ ]]` around page references.
    static let pageRefBracketsKey = "showPageRefBrackets"
    static var bracketsEnabled = UserDefaults.standard.bool(forKey: pageRefBracketsKey)

    /// All graphs use the same journal date format. Keep the existing key for saved preferences.
    static let journalDateFormatKey = "defaultJournalDateFormat"
    static var journalDateFormat: JournalDateFormat = {
        UserDefaults.standard.string(forKey: journalDateFormatKey)
            .flatMap(JournalDateFormat.init(validating:)) ?? .default
    }()

    /// Date references show the formatted journal date. Other references use the page's
    /// `title::` override or its literal name. The link always targets the literal name.
    static func pageRefDisplay(_ name: String, context: Context) -> String {
        if let date = JournalDate(pageName: name) {
            return date.displayName(
                using: context.journalDateFormat, locale: context.journalLocale)
        }
        return context.pageDisplayTitle?(name) ?? name
    }

    /// Indent applied to quote text when the bar is drawn by the row view.
    static let quoteTextIndent: CGFloat = 13

    /// Unzoomed base text size.
    static let baseSize: CGFloat = 14
    static let minZoom: CGFloat = 0.6
    static let maxZoom: CGFloat = 2.6
    static let zoomKey = "contentZoom"
    /// App-wide content zoom (Cmd +/−/0) for the editor and rendered text in both panes.
    static var zoom: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: zoomKey)
        return saved <= 0 ? 1 : min(max(saved, minZoom), maxZoom)
    }()
    /// A journal title uses the same size in the feed and on its own page.
    static var pageTitleFontSize: CGFloat { 24 * zoom }

    /// Base text size at the current zoom.
    static var baseFontSize: CGFloat { baseSize * zoom }

    /// Marks inline code for `RenderedTextView` to draw a padded, rounded background.
    static let inlineCodeKey = NSAttributedString.Key("knopoInlineCode")
    /// Marks a tag for `RenderedTextView` to draw a background at the run's line height.
    static let tagKey = NSAttributedString.Key("knopoTag")

    static func tag(_ name: String, attributes: [NSAttributedString.Key: Any], padding: String = "") -> NSAttributedString {
        var attributes = attributes
        attributes[.link] = KnopoURL.tag(name)
        attributes[.foregroundColor] = tagColor
        attributes[tagKey] = true
        return NSAttributedString(string: "\(padding)#\(name)\(padding)", attributes: attributes)
    }

    /// Ordinal of an image token within one top-level block render. Attached to
    /// the object-replacement character so the row view can rewrite its source.
    static let imageIndexKey = NSAttributedString.Key("knopoImageIndex")
    /// The file a rendered image was loaded from, for its context menu.
    static let imageFileKey = NSAttributedString.Key("knopoImageFile")
    /// UTF-16 offset in the block source for placing the caret after a click.
    /// The editor clamps the clicked offset when a run has no source mapping.
    static let sourceOffsetKey = NSAttributedString.Key("knopoSourceOffset")
    /// Offsets within verbatim runs map character for character. For other runs,
    /// a click maps to the start of the source token, even if its display title differs.
    static let sourceVerbatimKey = NSAttributedString.Key("knopoSourceVerbatim")
    /// Stores the column geometry for `RenderedTextView` to draw the grid and header.
    /// TextKit 2 has no `NSTextTable`, so the renderer positions cells with tab stops.
    static let tableKey = NSAttributedString.Key("knopoTable")

    struct TableGeometry: Hashable {
        var columnEdges: [CGFloat]
        // A cell's lines can be separated by other columns. Find searches the cell as a whole.
        struct Cell: Hashable {
            let text: String
            var lines: [Line] = []
        }
        struct Line: Hashable {
            let source: NSRange
            let offset: Int
        }
        let cells: [Cell]
        /// The number of visual lines through the end of each row.
        let rowEnds: [Int]
        var rowCount: Int { rowEnds.count }

        // TextKit hashes this attribute for every run. Avoid scanning all the cells.
        func hash(into hasher: inout Hasher) {
            hasher.combine(columnEdges)
            hasher.combine(rowCount)
        }
    }

    /// Horizontal padding between cell text and grid lines.
    static var tableCellPad: CGFloat { (10 * zoom).rounded() }
    /// Use paragraph spacing for vertical padding so tag and inline-code backgrounds
    /// keep the height of the text inside a cell.
    static var tableRowPad: CGFloat { (4 * zoom).rounded() }
    /// Allows for differences between `size()` and TextKit 2 measurement.
    /// If text extends past the next tab stop, the following cell skips a column.
    static let tableColumnSlack: CGFloat = 2
    /// Caps each column's natural content width before the table is fitted to the row.
    static var tableMaxColumnWidth: CGFloat { (baseFontSize * 22).rounded() }
    /// Reserves room for a character when calculating cell padding.
    static var tableMinColumnWidth: CGFloat { baseFontSize }

    /// The block's `table-width:: max | min` setting (SPEC §5.2). Both modes shrink columns to fit the row.
    enum TableWidth: String, CaseIterable {
        /// Fill the row in proportion to the columns' natural widths. The default.
        case max
        /// Use the natural widths if they fit.
        case min

        static let propertyKey = "table-width"

        /// Unrecognized property values use the default width.
        init(propertyValue: String) {
            self = TableWidth(
                rawValue: propertyValue.trimmingCharacters(in: .whitespaces).lowercased()
            ) ?? .max
        }

    }

    static let codeTextColor: NSColor = NSColor(name: "knopoCode") { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.78, alpha: 1)
            : NSColor(white: 0.30, alpha: 1)
    }

    /// Use the same body text color for rendered rows and the focused editor.
    static let bodyColor: NSColor = NSColor(name: "knopoBody") { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.88, alpha: 1)   // soft off-white on dark
            : NSColor(white: 0.17, alpha: 1)   // ~#2b2b2b on light
    }

    static let minDensity: CGFloat = 0.5
    static let maxDensity: CGFloat = 2.0
    static let densityKey = "contentDensity"
    /// The View menu adjusts line and block spacing in 10% steps. The default is 1.0.
    static var density: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: densityKey)
        return saved <= 0 ? 1 : min(max(saved, minDensity), maxDensity)
    }()
    /// App-wide body weight for the editor and rendered rows. Medium uses the original
    /// regular weight. Headings use their own bold weight.
    enum ContentWeight: String, CaseIterable {
        case light, medium, heavy

        /// The SF `wght` axis supports weights between the fixed `NSFont.Weight` values.
        var wght: CGFloat {
            switch self {
            case .light: return 330    // ~10% above SF Light (≈300)
            case .medium: return 400   // SF Regular
            case .heavy: return 480    // Between Regular and Semibold (≈590)
            }
        }

        /// Keep the display labels separate from the stored raw values. The `FontWeight` table
        /// lets translators distinguish “Light” as a weight from “Light” as a theme. Its name
        /// must be a literal for `scripts/l10n-extract.sh` to find it.
        var title: String {
            switch self {
            case .light:
                return String(localized: "Light", table: "FontWeight", comment: "Body font weight")
            case .medium:
                return String(localized: "Medium", table: "FontWeight", comment: "Body font weight")
            case .heavy:
                return String(localized: "Heavy", table: "FontWeight", comment: "Body font weight")
            }
        }
    }

    /// The View menu observes this key with `@AppStorage` so its checkmark updates on change.
    static let contentWeightKey = "contentWeight"
    static var contentWeight: ContentWeight = {
        ContentWeight(rawValue: UserDefaults.standard.string(forKey: contentWeightKey) ?? "") ?? .medium
    }()

    /// SF `wght` OpenType variation axis identifier ('wght').
    private static let weightAxis = 0x77676874
    private static let variationKey =
        NSFontDescriptor.AttributeName(kCTFontVariationAttribute as String)
    /// Medium uses the regular system font. Light and heavy set the `wght` axis.
    static func weightedSystemFont(ofSize size: CGFloat) -> NSFont {
        applyingWeight(contentWeight.wght, to: NSFont.systemFont(ofSize: size),
                       skipIf: contentWeight == .medium)
    }

    /// Use a fixed weight increase so bold stays distinct even at the heavy body weight.
    /// At medium, this gives the usual change from 400 to 700.
    static var boldWght: CGFloat { min(contentWeight.wght + 300, 900) }

    /// An explicit `wght` can override the symbolic bold trait. Set the axis directly
    /// to keep bold visible and preserve other traits such as italic.
    static func bolder(_ font: NSFont) -> NSFont {
        applyingWeight(boldWght, to: font, skipIf: false)
    }

    private static func applyingWeight(
        _ wght: CGFloat, to font: NSFont, skipIf skip: Bool
    ) -> NSFont {
        guard !skip else { return font }
        let descriptor = font.fontDescriptor.addingAttributes([
            variationKey: [weightAxis: wght],
        ])
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }

    /// Scale the line height independently of the font size.
    static let lineHeightScale: CGFloat = 0.9
    /// Extra space between wrapped lines. No gap is added after the last line.
    static var lineSpacing: CGFloat { 7 * zoom * density }
    /// Emoji render this much smaller than surrounding text.
    static let emojiScale: CGFloat = 0.9
    // Reusing the attachment lets unchanged task references compare equal on refresh.
    private static let checkedBoxes = NSCache<NSFont, NSTextAttachment>()
    private static let uncheckedBoxes = NSCache<NSFont, NSTextAttachment>()
    private static let cancelledBoxes = NSCache<NSFont, NSTextAttachment>()

    private static func todoAttachment(state: TodoState, font: NSFont) -> NSTextAttachment {
        let cache = switch state {
        case .todo: uncheckedBoxes
        case .done: checkedBoxes
        case .cancelled: cancelledBoxes
        }
        if let attachment = cache.object(forKey: font) { return attachment }
        let side = (font.capHeight * 1.3).rounded()
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            let color: NSColor = state.isClosed ? .secondaryLabelColor : .controlAccentColor
            let box = NSBezierPath(
                roundedRect: NSRect(x: 0.75, y: 0.75, width: side - 1.5, height: side - 1.5),
                xRadius: 2.5, yRadius: 2.5
            )
            box.lineWidth = 1.4
            color.setStroke()
            box.stroke()
            let mark = NSBezierPath()
            switch state {
            case .todo:
                return true
            case .done:
                mark.move(to: NSPoint(x: side * 0.26, y: side * 0.52))
                mark.line(to: NSPoint(x: side * 0.43, y: side * 0.32))
                mark.line(to: NSPoint(x: side * 0.75, y: side * 0.70))
            case .cancelled:
                mark.move(to: NSPoint(x: side * 0.30, y: side * 0.30))
                mark.line(to: NSPoint(x: side * 0.70, y: side * 0.70))
                mark.move(to: NSPoint(x: side * 0.30, y: side * 0.70))
                mark.line(to: NSPoint(x: side * 0.70, y: side * 0.30))
            }
            mark.lineWidth = 1.5
            mark.lineCapStyle = .round
            mark.lineJoinStyle = .round
            mark.stroke()
            return true
        }
        let attachment = NSTextAttachment()
        attachment.image = image
        // Center the checkbox on the font's cap height so it fits the pinned line height.
        attachment.bounds = CGRect(
            x: 0, y: ((font.capHeight - side) / 2).rounded(), width: side, height: side
        )
        cache.setObject(attachment, forKey: font)
        return attachment
    }

    static func todoCheckbox(_ state: TodoState, blockID: UUID? = nil, font: NSFont = baseFont()) -> NSMutableAttributedString {
        let out = NSMutableAttributedString(attachment: todoAttachment(state: state, font: font))
        out.append(NSAttributedString(string: " ", attributes: [.font: font]))
        let link = blockID.map { "knopo://toggle-todo?block=\($0.uuidString.lowercased())" }
            ?? "knopo://toggle-todo"
        out.addAttribute(
            .link, value: URL(string: link)!,
            range: NSRange(location: 0, length: out.length)
        )
        return out
    }

    /// The editor and renderer share heading sizes to keep row height stable on focus.
    static func headingFont(level: Int) -> NSFont {
        let sizes: [CGFloat] = [26, 22, 19, 17, 15.5, 14.5]
        return NSFont.systemFont(ofSize: sizes[min(max(level, 1), 6) - 1] * zoom, weight: .bold)
    }

    /// Both views use this font to measure the block so focusing it preserves its height (SPEC §5.4).
    static func pinnedFont(forSource source: String) -> NSFont {
        if let level = BlockKind.headingLevel(source) {
            return headingFont(level: level)
        }
        return weightedSystemFont(ofSize: baseFontSize)
    }

    /// Pin line height to the block font so extra leading from an emoji font cannot change the row height.
    static func lineHeight(forSource source: String) -> CGFloat {
        lineHeight(for: pinnedFont(forSource: source))
    }

    /// A heading's first paragraph uses heading metrics. Its continuation
    /// paragraphs and property lines use normal body metrics.
    static func pinBlockLineHeights(
        _ string: NSMutableAttributedString, kind: BlockKind, lineSpacing: CGFloat
    ) {
        pinLineHeight(string, lineHeight(forSource: ""), lineSpacing: lineSpacing)
        if string.length > 0, case .heading(let level, _) = kind {
            let first = (string.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
            pinLineHeight(string, lineHeight(for: headingFont(level: level)), lineSpacing: lineSpacing, range: first)
        }
    }

    private static let lineHeights: NSCache<NSFont, NSNumber> = {
        let cache = NSCache<NSFont, NSNumber>()
        cache.countLimit = 64
        return cache
    }()

    static func lineHeight(for font: NSFont) -> CGFloat {
        if let height = lineHeights.object(forKey: font) { return CGFloat(truncating: height) }
        // Font metrics do not depend on width. Reuse them across rows and resizes.
        let height = (NSLayoutManager().defaultLineHeight(for: font) * lineHeightScale).rounded()
        lineHeights.setObject(NSNumber(value: Double(height)), forKey: font)
        return height
    }

    /// Set a fixed line height and keep other paragraph settings such as quote indentation.
    static func pinLineHeight(
        _ string: NSMutableAttributedString, _ lineHeight: CGFloat, lineSpacing: CGFloat = 0,
        range: NSRange? = nil
    ) {
        let full = range ?? NSRange(location: 0, length: string.length)
        guard full.length > 0 else { return }
        string.enumerateAttribute(.paragraphStyle, in: full) { value, range, _ in
            // Embeds and query results set their own paragraph heights. Forcing body height
            // here would clip embedded headings.
            if string.attribute(.embedRegion, at: range.location, effectiveRange: nil) != nil {
                return
            }
            let style = (value as? NSParagraphStyle)
                .flatMap { $0.mutableCopy() as? NSMutableParagraphStyle }
                ?? NSMutableParagraphStyle()
            style.minimumLineHeight = lineHeight
            style.maximumLineHeight = lineHeight
            if lineSpacing > 0 { style.lineSpacing = max(style.lineSpacing, lineSpacing) }
            string.addAttribute(.paragraphStyle, value: style, range: range)
        }
    }

    /// Size each paragraph for its tallest font so headings in embeds and query results fit.
    static func pinLineHeightPerParagraph(_ string: NSMutableAttributedString) {
        let ns = string.string as NSString
        var lineStart = 0
        while lineStart < ns.length {
            var start = lineStart, end = 0, contentsEnd = 0
            ns.getLineStart(&start, end: &end, contentsEnd: &contentsEnd,
                            for: NSRange(location: lineStart, length: 0))
            let para = NSRange(location: start, length: end - start)
            var maxSize = baseFontSize
            string.enumerateAttribute(.font, in: para) { value, _, _ in
                if let f = value as? NSFont, f.pointSize > maxSize { maxSize = f.pointSize }
            }
            let height = lineHeight(for: .systemFont(ofSize: maxSize))
            string.enumerateAttribute(.paragraphStyle, in: para) { value, range, _ in
                let style = (value as? NSParagraphStyle)
                    .flatMap { $0.mutableCopy() as? NSMutableParagraphStyle }
                    ?? NSMutableParagraphStyle()
                style.minimumLineHeight = height
                style.maximumLineHeight = height
                string.addAttribute(.paragraphStyle, value: style, range: range)
            }
            lineStart = end
        }
    }

    /// The first line for a compact preview, without a heading's source prefix.
    private static func previewSource(_ content: String) -> String {
        let firstLine = content.components(separatedBy: "\n").first ?? content
        if case .heading(_, let text) = BlockKind.classify(firstLine) { return text }
        return firstLine
    }

    /// Plain text for search results and autocomplete.
    static func plainPreview(_ content: String) -> String {
        InlineParser.plainText(InlineParser.parse(previewSource(content)))
    }

    static func breadcrumbTitle(_ content: String) -> String {
        let source = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let title: String
        if case .fence(let language, let code) = BlockKind.classify(source) {
            // Code can contain Markdown characters that must stay literal.
            let line = code.drop(while: \.isWhitespace).prefix { !$0.isNewline }
            title = line.isEmpty ? language : line.trimmingCharacters(in: .whitespaces)
        } else {
            title = plainPreview(source).trimmingCharacters(in: .whitespaces)
        }
        // Keep the breadcrumb clickable even when there's no preview text.
        return title.isEmpty ? "…" : title
    }

    static func render(content: String, context: Context) -> NSAttributedString {
        var imageIndex = 0
        let kind = BlockKind.classify(content)
        let body = renderBody(content: content, kind: kind, context: context, imageIndex: &imageIndex)
        guard let mutable = body.mutableCopy() as? NSMutableAttributedString else { return body }
        shrinkEmoji(mutable, scale: emojiScale)
        // Table rows must touch so the grid lines connect.
        let isTable = context.tables && kind.isTable
        pinBlockLineHeights(mutable, kind: context.compactHeadings ? .paragraph(text: "", todo: nil) : kind,
                           lineSpacing: isTable ? 0 : lineSpacing)
        return mutable
    }

    /// Scale emoji in both the editor and rendered text. At the surrounding font size they appear larger.
    static func shrinkEmoji(_ string: NSMutableAttributedString, scale: CGFloat) {
        // Most blocks have no emoji. Avoid enumerating composed characters
        // through Foundation unless a scalar actually needs this adjustment.
        guard string.string.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation })
        else { return }
        let ns = string.string as NSString
        var edits: [(NSRange, NSFont)] = []
        ns.enumerateSubstrings(
            in: NSRange(location: 0, length: ns.length),
            options: .byComposedCharacterSequences
        ) { sub, range, _, _ in
            guard let sub,
                  sub.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation })
            else { return }
            let size = (string.attribute(.font, at: range.location, effectiveRange: nil)
                as? NSFont)?.pointSize ?? baseFontSize
            edits.append((range, NSFont.systemFont(ofSize: size * scale)))
        }
        for (range, font) in edits { string.addAttribute(.font, value: font, range: range) }
    }

    private static func renderBody(
        content: String, kind: BlockKind, context: Context, imageIndex: inout Int
    ) -> NSAttributedString {
        var kind = kind
        // Snippet views show the table's pipe source (§5.2).
        if kind.isTable, !context.tables { kind = .paragraph(text: content, todo: nil) }
        switch kind {
        case .horizontalRule:
            return NSAttributedString(
                string: "────────────",
                attributes: [.foregroundColor: NSColor.separatorColor,
                             .font: baseFont()]
            )
        case .fence(let language, let code):
            let out = NSMutableAttributedString()
            // Keep the source offsets for clicks in the language and code runs.
            let firstLine = content.components(separatedBy: "\n").first ?? content
            let codeStart = (firstLine as NSString).length + 1
            if !language.isEmpty {
                out.append(NSAttributedString(string: language + "\n", attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: baseFontSize - 3, weight: .semibold),
                    .foregroundColor: NSColor.secondaryLabelColor,
                    sourceOffsetKey: (firstLine as NSString).range(of: language, options: .backwards).location,
                    sourceVerbatimKey: true,
                ]))
            }
            // The row draws one full-width code background so it continues across line breaks.
            out.append(NSAttributedString(string: code, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: baseFontSize - 1, weight: .regular),
                .foregroundColor: NSColor.textColor,
                sourceOffsetKey: codeStart,
                sourceVerbatimKey: true,
            ]))
            return out
        case .table(let header, let alignments, let rows):
            return renderTable(header: header, alignments: alignments, rows: rows,
                               context: context, imageIndex: &imageIndex)
        case .heading(let level, let text):
            let font = context.compactHeadings ? bolder(baseFont()) : headingFont(level: level)
            let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let heading = String(parts.first ?? "")
            let offset = sourceBase(of: text, in: content)
            let out = NSMutableAttributedString(attributedString: inline(
                heading, baseFont: font, sourceBase: offset, context: context, imageIndex: &imageIndex))
            if parts.count > 1 {
                out.append(NSAttributedString(string: "\n", attributes: [.font: font]))
                out.append(inline(String(parts[1]), baseFont: baseFont(),
                                  sourceBase: offset.map { $0 + (heading as NSString).length + 1 },
                                  context: context, imageIndex: &imageIndex))
            }
            return out
        case .quote(let text):
            // Continuation lines can start with `> ` or come from Shift+Enter without a marker.
            // A space with a background fill draws a bar the full height of each line fragment.
            let bar = NSMutableAttributedString(string: "\u{2005}", attributes: [
                .backgroundColor: NSColor.tertiaryLabelColor,
                .font: baseFont(),
            ])
            bar.append(NSAttributedString(string: "\u{2002}", attributes: [.font: baseFont()]))
            let out = NSMutableAttributedString()
            for (i, line) in BlockKind.quoteLines(text).enumerated() {
                if i > 0 { out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont()])) }
                if context.inlineQuoteBar { out.append(bar) }
                out.append(inline(
                    line,
                    baseFont: baseFont(italic: true),
                    baseColor: .secondaryLabelColor,
                    context: context,
                    imageIndex: &imageIndex
                ))
            }
            if !context.inlineQuoteBar {
                // Indent the text past the bar drawn by the row view.
                let style = NSMutableParagraphStyle()
                style.firstLineHeadIndent = quoteTextIndent
                style.headIndent = quoteTextIndent
                out.addAttribute(
                    .paragraphStyle, value: style,
                    range: NSRange(location: 0, length: out.length)
                )
            }
            return out
        case .paragraph(let text, let todo):
            let out = NSMutableAttributedString()
            if let todo {
                out.append(todoCheckbox(todo, blockID: context.todoBlockID))
            }
            let body = inline(
                text,
                baseFont: baseFont(),
                baseColor: todo?.isClosed == true ? .secondaryLabelColor : bodyColor,
                strikethrough: false,
                sourceBase: sourceBase(of: text, in: content),
                context: context,
                imageIndex: &imageIndex
            )
            out.append(body)
            return out
        }
    }

    // MARK: - Tables (SPEC §5.2)

    /// Wrap cells independently, then place each line on the column's tab stop.
    /// The grid spans all the lines of the tallest cell in each row.
    private static func renderTable(
        header: [String], alignments: [TableAlignment], rows: [[String]],
        context: Context, imageIndex: inout Int
    ) -> NSAttributedString {
        let columns = header.count
        guard columns > 0 else { return NSAttributedString() }
        // Keep embeds and queries as chips. Expanding them can add entire pages to a cell.
        var cellContext = context
        cellContext.resolveEmbed = { _ in nil }
        cellContext.resolveQuery = { _ in nil }
        // Process the header and rows in source order. Image indices must match their
        // source tokens when the row view resizes an image.
        let body = baseFont()
        var natural = [CGFloat](repeating: 0, count: columns)
        let renderedRows = ([header] + rows).enumerated().map { index, row in
            let font = index == 0 ? bolder(body) : body
            return row.enumerated().map { column, source in
                // Tabs in the content would advance to another column.
                let cell = inline(source.replacingOccurrences(of: "\t", with: " "),
                                  baseFont: font, baseColor: bodyColor,
                                  context: cellContext, imageIndex: &imageIndex)
                let width = ceil(cell.size().width)
                natural[column] = max(natural[column], min(width, tableMaxColumnWidth))
                return (text: cell, width: width)
            }
        }
        let pad = tableCellPad(columns: columns, available: context.contentWidth)
        let laidOut = fittedColumnWidths(
            natural: natural, available: context.contentWidth,
            mode: context.tableWidth, pad: pad)
        let contentWidths = laidOut.map { max(0, $0 - pad * 2 - tableColumnSlack) }
        var edges: [CGFloat] = [0]
        for width in laidOut { edges.append(edges.last! + width) }

        let out = NSMutableAttributedString()
        let tab = NSAttributedString(string: "\t", attributes: [.font: body])
        let newline = NSAttributedString(string: "\n", attributes: [.font: body])
        let leftStops = edges.dropLast().map { NSTextTab(textAlignment: .left, location: $0 + pad) }
        lazy var measurement = TextMeasurement()
        var rowEnds: [Int] = []
        var locations: [TableGeometry.Cell] = []
        for (index, row) in renderedRows.enumerated() {
            let rowStart = locations.count
            locations.append(contentsOf: row.map { TableGeometry.Cell(text: $0.text.string) })
            let cells = zip(row, contentWidths).map { cell, width in
                cell.width <= width ? [NSRange(location: 0, length: cell.text.length)]
                    : wrappedLines(cell.text, width: max(1, width), using: measurement)
            }
            let lineCount = cells.lazy.map(\.count).max() ?? 1
            rowEnds.append((rowEnds.last ?? 0) + lineCount)
            for line in 0..<lineCount {
                let start = out.length
                var stops = leftStops
                for column in 0..<columns {
                    out.append(tab)
                    guard line < cells[column].count else { continue }
                    let source = cells[column][line]
                    let (text, width) = row[column]
                    let whole = source.length == text.length
                    let cell = whole ? text : text.attributedSubstring(from: source)
                    if alignments[column] != .left {
                        let free = max(0, contentWidths[column] - (whole ? width : ceil(cell.size().width)))
                        let shift = alignments[column] == .center ? (free / 2).rounded() : free
                        stops[column] = NSTextTab(textAlignment: .left, location: edges[column] + pad + shift)
                    }
                    locations[rowStart + column].lines.append(.init(source: source, offset: out.length - source.location))
                    out.append(cell)
                }
                if line + 1 < lineCount || index + 1 < renderedRows.count { out.append(newline) }
                let style = NSMutableParagraphStyle()
                style.tabStops = stops
                style.lineBreakMode = .byClipping
                if line == 0 { style.paragraphSpacingBefore = tableRowPad }
                style.paragraphSpacing = line + 1 == lineCount ? tableRowPad : (2 * zoom).rounded()
                out.addAttribute(.paragraphStyle, value: style,
                                 range: NSRange(location: start, length: out.length - start))
            }
        }
        out.addAttribute(tableKey,
                         value: TableGeometry(columnEdges: edges, cells: locations, rowEnds: rowEnds),
                         range: NSRange(location: 0, length: out.length))
        return out
    }

    /// Reduce horizontal padding in narrow tables to leave room for cell text and column slack.
    static func tableCellPad(columns: Int, available: CGFloat?) -> CGFloat {
        let standard = tableCellPad
        guard let available, available > 0, columns > 0 else { return standard }
        let affordable = (available / CGFloat(columns) - tableColumnSlack
            - tableMinColumnWidth) / 2
        return max(1, min(standard, affordable.rounded(.down)))
    }

    /// Column widths include padding. In `.max` mode, extra space is distributed in
    /// proportion to each column's width. In either mode, shrink the widest columns
    /// first so short columns can keep their natural width.
    static func fittedColumnWidths(
        natural: [CGFloat], available: CGFloat?, mode: TableWidth, pad: CGFloat
    ) -> [CGFloat] {
        let widths = natural.map { $0 + pad * 2 + tableColumnSlack }
        guard let available, available > 0, !widths.isEmpty else { return widths }
        let total = widths.reduce(0, +)
        if total > available {
            let cap = widestColumnFitting(widths, available: available)
            return widths.map { min($0, cap) }
        }
        if mode == .max {
            let scale = available / total // ≥ 1 on this path
            return widths.map { $0 * scale }
        }
        return widths
    }

    /// Find the width cap that fits the table after narrower columns take their natural widths.
    private static func widestColumnFitting(
        _ widths: [CGFloat], available: CGFloat
    ) -> CGFloat {
        var remaining = available
        let ascending = widths.sorted()
        for (index, width) in ascending.enumerated() {
            let unresolved = CGFloat(ascending.count - index)
            // Reserve this column's natural width if the remaining columns can each get at least that much.
            if width * unresolved <= remaining {
                remaining -= width
            } else {
                return remaining / unresolved
            }
        }
        return ascending.last ?? 0
    }

    private static func wrappedLines(
        _ cell: NSAttributedString, width: CGFloat, using measurement: TextMeasurement
    ) -> [NSRange] {
        // Each rendered image has its own attachment. Fit it without changing its source size.
        if cell.containsAttachments {
            cell.enumerateAttribute(imageIndexKey, in: NSRange(location: 0, length: cell.length)) { index, range, _ in
                guard index != nil,
                      let image = cell.attribute(.attachment, at: range.location, effectiveRange: nil) as? NSTextAttachment,
                      image.bounds.width > width else { return }
                image.bounds.size = NSSize(width: width, height: image.bounds.height * width / image.bounds.width)
            }
        }
        measurement.measure(cell, width: width)
        var lines: [NSRange] = []
        let text = cell.string as NSString
        measurement.layout.enumerateTextLayoutFragments(from: nil, options: []) { fragment in
            for line in fragment.textLineFragments {
                var range = line.characterRange
                // A trailing space can push the next cell past its tab stop.
                while range.length > 0, text.character(at: NSMaxRange(range) - 1) == 32 {
                    range.length -= 1
                }
                lines.append(range)
            }
            return true
        }
        return lines.isEmpty ? [NSRange(location: 0, length: cell.length)] : lines
    }

    // MARK: - Inline rendering

    /// `sourceBase` is the UTF-16 offset of `text` in the block source (§5.4).
    /// Leave it nil for runs with no known offset, such as table cells and quote lines.
    static func inline(
        _ text: String,
        baseFont: NSFont,
        baseColor: NSColor = .textColor,
        strikethrough: Bool = false,
        sourceBase: Int? = nil,
        context: Context,
        imageIndex: inout Int
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for span in InlineParser.parseSpans(text) {
            appendNode(span.node, to: out, font: baseFont, color: baseColor,
                       strike: strikethrough, highlight: false,
                       sourceOffset: sourceBase.map { $0 + span.range.location }, sourceLength: span.range.length,
                       context: context, imageIndex: &imageIndex)
        }
        return out
    }

    /// Find the inline text's UTF-16 offset after any block marker, such as `## ` or `TODO `.
    static func sourceBase(of text: String, in content: String) -> Int? {
        guard !text.isEmpty else { return nil }
        let range = (content as NSString).range(of: text)
        return range.location == NSNotFound ? nil : range.location
    }

    /// The parser gives ranges only for top-level nodes. Children share the offset
    /// after the opening marker, which maps a single text child in `**bold**` exactly.
    private static func appendNodes(
        _ nodes: [InlineNode],
        to out: NSMutableAttributedString,
        font: NSFont,
        color: NSColor,
        strike: Bool,
        highlight: Bool,
        sourceOffset: Int?,
        context: Context,
        imageIndex: inout Int
    ) {
        for node in nodes {
            appendNode(node, to: out, font: font, color: color, strike: strike,
                       highlight: highlight, sourceOffset: sourceOffset,
                       context: context, imageIndex: &imageIndex)
        }
    }

    /// Source offset for the contents of an emphasis run, i.e. past its marker.
    private static func insideMarker(_ offset: Int?, _ marker: Int) -> Int? {
        offset.map { $0 + marker }
    }

    /// A click on the pill's trailing padding maps to the closing delimiter after `text`.
    private static func closingMarker(_ inner: Int?, after text: String) -> Int? {
        inner.map { $0 + (text as NSString).length }
    }

    /// Leave the source offset attribute unset when the offset is unknown.
    private static func marked(
        at offset: Int?, _ attributes: [NSAttributedString.Key: Any]
    ) -> [NSAttributedString.Key: Any] {
        guard let offset else { return attributes }
        var marked = attributes
        marked[sourceOffsetKey] = offset
        return marked
    }

    /// As `marked`, for a run whose rendered text is its source text.
    private static func verbatim(
        at offset: Int?, _ attributes: [NSAttributedString.Key: Any]
    ) -> [NSAttributedString.Key: Any] {
        guard let offset else { return attributes }
        var marked = marked(at: offset, attributes)
        marked[sourceVerbatimKey] = true
        return marked
    }

    private static func appendNode(
        _ node: InlineNode,
        to out: NSMutableAttributedString,
        font: NSFont,
        color: NSColor,
        strike: Bool,
        highlight: Bool,
        sourceOffset: Int?, sourceLength: Int? = nil,
        context: Context,
        imageIndex: inout Int
    ) {
        func attrs(_ extra: [NSAttributedString.Key: Any] = [:]) -> [NSAttributedString.Key: Any] {
            var a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            if let sourceOffset { a[sourceOffsetKey] = sourceOffset }
            if strike { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if highlight { a[.backgroundColor] = NSColor.systemYellow.withAlphaComponent(0.35) }
            for (k, v) in extra { a[k] = v }
            return a
        }

        switch node {
            case .text(let s):
                // Rendered verbatim, so an offset inside this run maps 1:1.
                out.append(NSAttributedString(
                    string: s, attributes: attrs([sourceVerbatimKey: true])))
            case .lineBreak:
                out.append(NSAttributedString(string: "\n", attributes: attrs()))
            case .bold(let inner):
                appendNodes(inner, to: out, font: bolder(font), color: color,
                            strike: strike, highlight: highlight,
                            sourceOffset: insideMarker(sourceOffset, 2),
                            context: context, imageIndex: &imageIndex)
            case .italic(let inner):
                appendNodes(inner, to: out, font: withTrait(font, .italic), color: color,
                            strike: strike, highlight: highlight,
                            sourceOffset: insideMarker(sourceOffset, 1),
                            context: context, imageIndex: &imageIndex)
            case .strike(let inner):
                appendNodes(inner, to: out, font: font, color: color,
                            strike: true, highlight: highlight,
                            sourceOffset: insideMarker(sourceOffset, 2),
                            context: context, imageIndex: &imageIndex)
            case .highlight(let inner):
                appendNodes(inner, to: out, font: font, color: color,
                            strike: strike, highlight: true,
                            sourceOffset: insideMarker(sourceOffset, 2),
                            context: context, imageIndex: &imageIndex)
            case .code(let s):
                // Thin spaces reserve padding in the layout and map clicks to the source backticks.
                // Use the surrounding font for the spaces. A monospaced font gives them a full character width.
                let padding = sourceLength.map { ($0 - s.utf16.count) / 2 } ?? 1
                let inner = insideMarker(sourceOffset, padding)
                out.append(NSAttributedString(string: "\u{2009}", attributes: attrs([
                    inlineCodeKey: true,
                ])))
                out.append(NSAttributedString(string: s, attributes: attrs(verbatim(
                    at: inner,
                    [.font: NSFont.monospacedSystemFont(
                        ofSize: font.pointSize - 1, weight: .regular),
                     .foregroundColor: codeTextColor,
                     inlineCodeKey: true]))))
                out.append(NSAttributedString(string: "\u{2009}", attributes: attrs(
                    marked(at: closingMarker(inner, after: s), [inlineCodeKey: true]))))
            case .math(let s):
                // Display the math source in monospace (SPEC §15).
                out.append(NSAttributedString(string: s, attributes: attrs(verbatim(
                    at: insideMarker(sourceOffset, 1),
                    [.font: NSFont.monospacedSystemFont(
                        ofSize: font.pointSize - 1, weight: .regular),
                     .foregroundColor: NSColor.systemTeal]))))
            case .link(let label, let url):
                if context.inlineReference {
                    out.append(NSAttributedString(string: label, attributes: attrs()))
                    break
                }
                let dest = URL(string: url) ?? KnopoURL.page(url)
                // Add an arrow to distinguish Markdown links from page references.
                out.append(NSAttributedString(string: label, attributes: attrs([
                    .link: dest,
                    .foregroundColor: NSColor.linkColor,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                ])))
                out.append(NSAttributedString(string: "\u{2009}\u{2197}", attributes: attrs([
                    .link: dest,
                    .foregroundColor: NSColor.linkColor,
                    .font: NSFont.systemFont(ofSize: font.pointSize - 2),
                ])))
            case .autolink(let label, let destination):
                if context.inlineReference {
                    out.append(NSAttributedString(string: label, attributes: attrs()))
                    break
                }
                let url = destination ?? label
                let dest = URL(string: url)
                    ?? url.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)
                        .flatMap(URL.init(string:))
                var linkAttrs: [NSAttributedString.Key: Any] = [
                    .foregroundColor: NSColor.linkColor,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                ]
                if let dest { linkAttrs[.link] = dest }
                out.append(NSAttributedString(string: label, attributes: attrs(linkAttrs)))
            case .image(let alt, let src, let size):
                if context.inlineReference {
                    let filename = (src.hasPrefix("http") ? URL(string: src)?.lastPathComponent : nil)
                        ?? (src as NSString).lastPathComponent
                    out.append(NSAttributedString(string: alt.isEmpty ? filename : alt, attributes: attrs()))
                    break
                }
                let index = imageIndex
                imageIndex += 1
                appendImage(alt: alt, src: src, size: size, imageIndex: index,
                            attrs: attrs(), to: out, context: context)
            case .pageRef(let name):
                // The label can show a title or a formatted date. The link keeps the page's literal name.
                let display = pageRefDisplay(name, context: context)
                if context.inlineReference {
                    let label = context.pageRefBrackets ? "[[\(display)]]" : display
                    out.append(NSAttributedString(string: label, attributes: attrs()))
                    break
                }
                let link = KnopoURL.page(name)
                let nameAttrs = attrs([.link: link, .foregroundColor: NSColor.linkColor])
                if context.pageRefBrackets {
                    let bracketAttrs = attrs([.link: link,
                                              .foregroundColor: NSColor.tertiaryLabelColor])
                    out.append(NSAttributedString(string: "[[", attributes: bracketAttrs))
                    out.append(NSAttributedString(string: display, attributes: nameAttrs))
                    out.append(NSAttributedString(string: "]]", attributes: bracketAttrs))
                } else {
                    out.append(NSAttributedString(string: display, attributes: nameAttrs))
                }
            case .blockRef(let id):
                if context.inlineReference {
                    out.append(NSAttributedString(string: "((\(id.uuidString.lowercased())))", attributes: attrs()))
                } else if let resolved = context.resolveBlockRef(id) {
                    // Transcluded live content, dotted underline (§7.2).
                    var inner = context
                    inner.inlineReference = true
                    inner.resolveEmbed = { _ in nil }
                    inner.resolveQuery = { _ in nil }
                    let preview = NSMutableAttributedString()
                    var text = previewSource(resolved)
                    let marker = TodoState.marker(in: resolved)
                    if let marker {
                        let checkbox = todoCheckbox(marker.state, blockID: id, font: font)
                        if let sourceOffset {
                            checkbox.addAttribute(sourceOffsetKey, value: sourceOffset,
                                                  range: NSRange(location: 0, length: checkbox.length))
                        }
                        out.append(checkbox)
                        text = String(text.dropFirst(marker.spelling.count)).trimmingCharacters(in: .whitespaces)
                    }
                    appendNodes(InlineParser.parse(text), to: preview,
                                font: font, color: marker?.state.isClosed == true ? .secondaryLabelColor : color,
                                strike: strike, highlight: highlight,
                                sourceOffset: nil, context: inner, imageIndex: &imageIndex)
                    let range = NSRange(location: 0, length: preview.length)
                    // Map the whole preview to the `((id))` token in the host block.
                    preview.removeAttribute(sourceVerbatimKey, range: range)
                    preview.addAttributes(marked(at: sourceOffset, [
                        .link: KnopoURL.block(id),
                        .underlineStyle: NSUnderlineStyle.single.rawValue
                            | NSUnderlineStyle.patternDot.rawValue,
                        .underlineColor: NSColor.linkColor,
                    ]), range: range)
                    out.append(preview)
                } else {
                    // Show the broken reference literally. Never rewrite its source (§7.3).
                    out.append(NSAttributedString(
                        string: "((\(id.uuidString.lowercased())))",
                        attributes: attrs([
                            .foregroundColor: NSColor.systemRed,
                            .font: NSFont.monospacedSystemFont(ofSize: font.pointSize - 2, weight: .regular),
                        ])
                    ))
                }
            case .tag(let name):
                if context.inlineReference {
                    out.append(NSAttributedString(string: "#\(name)", attributes: attrs()))
                    break
                }
                out.append(tag(name, attributes: attrs()))
            case .embed(let target):
                // Show the read-only embed while the host block is unfocused (§7.6).
                if let rendered = context.resolveEmbed(target) {
                    if out.length > 0 || context.generatedRegionOnNewLine {
                        out.append(NSAttributedString(string: "\n", attributes: attrs()))
                    }
                    out.append(rendered)
                } else {
                    // Keep the target clickable when the embed cannot be expanded.
                    let (label, link): (String, URL)
                    switch target {
                    case .block(let id): label = "⧉ embedded block"; link = KnopoURL.block(id)
                    case .page(let name): label = "⧉ \(name)"; link = KnopoURL.page(name)
                    }
                    out.append(NSAttributedString(string: label, attributes: attrs([
                        .link: link,
                        .foregroundColor: NSColor.secondaryLabelColor,
                    ])))
                }

            case .query(let expr):
                // Show query results while the host block is unfocused (§17).
                if let rendered = context.resolveQuery(expr) {
                    if out.length > 0 || context.generatedRegionOnNewLine {
                        out.append(NSAttributedString(string: "\n", attributes: attrs()))
                    }
                    out.append(rendered)
                } else {
                    let chip = String(localized: "⧉ query",
                                      comment: "Placeholder chip for a query that cannot run here")
                    out.append(NSAttributedString(string: chip, attributes: attrs([
                        .foregroundColor: NSColor.secondaryLabelColor,
                    ])))
                }
        }
    }

    /// Reconstruct the Markdown source for an embed target.
    private static func embedLiteral(_ target: EmbedTarget) -> String {
        switch target {
        case .block(let id): return "{{embed ((\(id.uuidString.lowercased())))}}"
        case .page(let name): return "{{embed [[\(name)]]}}"
        }
    }

    private static func appendImage(
        alt: String, src: String, size explicitSize: ImageSize?, imageIndex: Int,
        attrs: [NSAttributedString.Key: Any],
        to out: NSMutableAttributedString,
        context: Context
    ) {
        // Resolve local image paths against the graph's assets directory (SPEC §5.1).
        // Treat spaces and parentheses as filename characters. Standardize paths such
        // as Logseq's `../assets/x.png` to resolve `..`.
        let url: URL? = src.hasPrefix("http")
            ? URL(string: src)
            : context.assetsDir?.appendingPathComponent(src).standardized
        if let url, url.isFileURL, let image = ImageCache.image(at: url) {
            let attachment = NSTextAttachment()
            attachment.image = image
            let natural = NSSize(width: max(image.size.width, 1), height: max(image.size.height, 1))
            let boundsSize: NSSize
            switch (explicitSize?.width, explicitSize?.height) {
            case let (width?, height?):
                boundsSize = NSSize(width: max(CGFloat(width), 8),
                                    height: max(CGFloat(height), 8))
            case let (width?, nil):
                let targetWidth = max(CGFloat(width), 8)
                boundsSize = NSSize(width: targetWidth,
                                    height: max(targetWidth * natural.height / natural.width, 8))
            case let (nil, height?):
                let targetHeight = max(CGFloat(height), 8)
                boundsSize = NSSize(width: max(targetHeight * natural.width / natural.height, 8),
                                    height: targetHeight)
            case (nil, nil):
                let scale = natural.width > 420 ? 420 / natural.width : 1
                boundsSize = NSSize(width: natural.width * scale, height: natural.height * scale)
            }
            attachment.bounds = CGRect(origin: .zero, size: boundsSize)
            let rendered = NSMutableAttributedString(attachment: attachment)
            rendered.addAttributes(
                [imageIndexKey: imageIndex, imageFileKey: url],
                range: NSRange(location: 0, length: rendered.length)
            )
            out.append(rendered)
        } else {
            var linkAttrs = attrs
            linkAttrs[.foregroundColor] = NSColor.linkColor
            if let url { linkAttrs[.link] = url }
            out.append(NSAttributedString(string: "🖼 \(alt.isEmpty ? src : alt)", attributes: linkAttrs))
        }
    }

    // MARK: - Fonts

    static func baseFont(italic: Bool = false) -> NSFont {
        let font = weightedSystemFont(ofSize: baseFontSize)
        return italic ? withTrait(font, .italic) : font
    }

    static func withTrait(_ font: NSFont, _ trait: NSFontDescriptor.SymbolicTraits) -> NSFont {
        var descriptor = font.fontDescriptor.withSymbolicTraits(
            font.fontDescriptor.symbolicTraits.union(trait)
        )
        // `withSymbolicTraits` drops explicit weight and optical-size settings. Restore
        // the original variation so adding italic preserves the body weight.
        if let variation = font.fontDescriptor.fontAttributes[variationKey] {
            descriptor = descriptor.addingAttributes([variationKey: variation])
        }
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }
}
