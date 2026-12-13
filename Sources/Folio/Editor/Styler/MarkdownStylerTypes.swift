import AppKit
import FolioEngineFFI
import FolioModels
import Foundation

public enum TableColumnAlignment: Equatable {
    case left
    case center
    case right

    public var nsAlignment: NSTextAlignment {
        switch self {
        case .left: return .left
        case .center: return .center
        case .right: return .right
        }
    }
}

/// Pre-laid-out multi-line cell drawn when a table column is narrower than its content.
public struct RenderedTableCell: Equatable {
    public let columnIndex: Int
    public let x: CGFloat
    public let width: CGFloat
    public let textHeight: CGFloat
    public let attributedText: NSAttributedString

    public init(columnIndex: Int, x: CGFloat, width: CGFloat, textHeight: CGFloat, attributedText: NSAttributedString) {
        self.columnIndex = columnIndex
        self.x = x
        self.width = width
        self.textHeight = textHeight
        self.attributedText = attributedText
    }
}

/// Per-table layout metadata carried on `.tableRow` decorations for drag-resize, mode toggle, and wrapped drawing.
public struct TableRowMetadata: Equatable {
    public let tableKey: String
    public let effectiveMode: TableLayoutMode
    public let hasCustomWidths: Bool
    public let columnWidths: [CGFloat]
    public let naturalColumnWidths: [CGFloat]
    public let wrappedCells: [RenderedTableCell]

    public init(
        tableKey: String,
        effectiveMode: TableLayoutMode,
        hasCustomWidths: Bool,
        columnWidths: [CGFloat],
        naturalColumnWidths: [CGFloat],
        wrappedCells: [RenderedTableCell] = []
    ) {
        self.tableKey = tableKey
        self.effectiveMode = effectiveMode
        self.hasCustomWidths = hasCustomWidths
        self.columnWidths = columnWidths
        self.naturalColumnWidths = naturalColumnWidths
        self.wrappedCells = wrappedCells
    }
}

public enum BlockDecorationKind: Equatable {
    case headingUnderline(level: Int)
    case blockquote(nestLevel: Int)
    case codeFenceStart(language: String)
    case codeFenceBody
    case codeFenceEnd
    case mathBlockStart(isActive: Bool)
    case mathBlockBody(isActive: Bool)
    case mathBlockEnd(isActive: Bool)
    case mathBlockRendered(latex: String, fullBlockRange: NSRange, dimFactor: CGFloat)
    case mermaidBlockRendered(mermaidSource: String, fullBlockRange: NSRange, dimFactor: CGFloat)
    case svgBlockRendered(svgSource: String, fullBlockRange: NSRange, dimFactor: CGFloat)
    case carouselBlockRendered(slides: [String], fullBlockRange: NSRange, baseDirectoryURL: URL?, dimFactor: CGFloat)
    case htmlBlockRendered(htmlSource: String, fullBlockRange: NSRange, layoutWidth: CGFloat, dimFactor: CGFloat)
    case imageRendered(
        url: String,
        alt: String,
        fullRange: NSRange,
        explicitWidth: CGFloat?,
        explicitHeight: CGFloat?,
        baseDirectoryURL: URL?,
        dimFactor: CGFloat
    )
    case inlineMathRendered(latex: String, range: NSRange, fontSize: CGFloat, dimFactor: CGFloat)
    case inlineCode(range: NSRange, fontSize: CGFloat, dimFactor: CGFloat)
    case kbdPill(range: NSRange, fontSize: CGFloat, dimFactor: CGFloat)
    case listBullet(range: NSRange, dimFactor: CGFloat)
    case horizontalRule
    case tableRow(
        isHeader: Bool,
        isSeparator: Bool,
        isFirstRow: Bool,
        isLastRow: Bool,
        bodyRowIndex: Int,
        tableOffsetX: CGFloat,
        tableWidth: CGFloat,
        columnDividers: [CGFloat],
        metadata: TableRowMetadata
    )
    case latexPreambleCard(
        title: String,
        subtitle: String,
        fullBlockRange: NSRange,
        dimFactor: CGFloat
    )
    case latexTheoremCard(
        header: String,
        isProof: Bool,
        showHeader: Bool,
        fullBlockRange: NSRange,
        dimFactor: CGFloat
    )
    case latexAbstractCard(
        showHeader: Bool,
        fullBlockRange: NSRange,
        dimFactor: CGFloat
    )
    case latexInputCard(
        path: String,
        resolvedURL: URL?,
        lineRange: NSRange,
        dimFactor: CGFloat
    )
    case latexEquationNumber(
        number: String,
        fullBlockRange: NSRange,
        dimFactor: CGFloat
    )
    case latexSectionBadge(
        number: String,
        level: Int,
        lineRange: NSRange,
        dimFactor: CGFloat
    )
    case latexInlinePill(
        label: String,
        tooltip: String?,
        targetLocation: Int?,
        targetURL: URL?,
        range: NSRange,
        fontSize: CGFloat,
        isCitation: Bool,
        dimFactor: CGFloat
    )
    case latexInlineText(
        text: String,
        font: NSFont,
        range: NSRange,
        dimFactor: CGFloat
    )
    /// An expanded user macro: lines of styled text and inline math, drawn over the hidden source.
    case latexInlineRichText(
        lines: [[LaTeXInlineRichRun]],
        range: NSRange,
        dimFactor: CGFloat
    )
}

/// One run of a `latexInlineRichText` decoration. Offsets move the run's baseline up.
public enum LaTeXInlineRichRun: Equatable {
    case text(String, font: NSFont, color: NSColor? = nil, underline: Bool, baselineOffset: CGFloat)
    case math(latex: String, fontSize: CGFloat, baselineOffset: CGFloat)
}

public struct LineDecoration: Equatable {
    public let lineRange: NSRange
    public let kind: BlockDecorationKind
}

public struct MarkdownDocumentAnalysis {
    public let headings: [OutlineHeading]
    public let decorations: [LineDecoration]
}

enum MarkdownSyntaxFFI {
    static let utf16LocNone: UInt32 = .max

    static let lineFlagIsBlank: UInt32 = 1 << 0
    static let lineFlagOverMaxLen: UInt32 = 1 << 1
    static let lineFlagInIndentedCode: UInt32 = 1 << 2
    static let lineFlagHasCodeIndent: UInt32 = 1 << 3

    static let blockAtxHeading: UInt32 = 1
    static let blockSetextHeading: UInt32 = 2
    static let blockFencedCode: UInt32 = 3
    static let blockIndentedCode: UInt32 = 4
    static let blockDisplayMath: UInt32 = 5
    static let blockRawSvg: UInt32 = 6
    static let blockHtml: UInt32 = 7
    static let blockThematicBreak: UInt32 = 8
    static let blockBlockquoteLine: UInt32 = 9
    static let blockListItemLine: UInt32 = 10
    static let blockLinkRefDef: UInt32 = 11
    static let blockParagraphLine: UInt32 = 12
    static let blockTable: UInt32 = 13

    static let blockFlagHasClosingDelim: UInt32 = 1 << 0
    static let blockFlagIsSingleLine: UInt32 = 1 << 1
    static let blockFlagRendersInWebView: UInt32 = 1 << 2
    static let blockFlagIsOrdered: UInt32 = 1 << 3
    static let blockFlagIsTask: UInt32 = 1 << 4
    static let blockFlagIsChecked: UInt32 = 1 << 5
    static let blockFlagStarBullet: UInt32 = 1 << 6
    static let blockFlagHasListContainer: UInt32 = 1 << 7
    static let blockFlagInBlockquote: UInt32 = 1 << 8
    static let blockFlagHtmlBlockFallback: UInt32 = 1 << 10

    static let sublineSetextTitle: UInt16 = 1
    static let sublineFenceOpen: UInt16 = 2
    static let sublineFenceBody: UInt16 = 3
    static let sublineFenceClose: UInt16 = 4
    static let sublineIndentedCode: UInt16 = 5
    static let sublineMathSingle: UInt16 = 6
    static let sublineMathOpen: UInt16 = 7
    static let sublineMathBody: UInt16 = 8
    static let sublineMathClose: UInt16 = 9
    static let sublineSvgLine: UInt16 = 10
    static let sublineHtmlLine: UInt16 = 11

    static let tableRowFlagHeader: UInt32 = 1 << 0
    static let tableRowFlagSeparator: UInt32 = 1 << 1

    static let inlineCode: UInt32 = 1
    static let inlineMath: UInt32 = 2
    static let inlineEscape: UInt32 = 3
    static let inlineLink: UInt32 = 4
    static let inlineImage: UInt32 = 5
    static let inlineAngleAutolink: UInt32 = 6
    static let inlineBareAutolink: UInt32 = 7
    static let inlineHtmlBr: UInt32 = 8
    static let inlineHtmlMedia: UInt32 = 9
    static let inlineHtmlPaired: UInt32 = 10
    static let inlineHtmlDetails: UInt32 = 11
    static let inlineEmph: UInt32 = 12
    static let inlineStrong: UInt32 = 13
    static let inlineStrongEmph: UInt32 = 14
    static let inlineStrikethrough: UInt32 = 15
    static let inlineHighlight: UInt32 = 16
    static let inlineHtmlSvg: UInt32 = 17

    static let htmlSubtypeMask: UInt32 = 0xFF
    static let htmlTagKbd: UInt32 = 1
    static let htmlTagUnderline: UInt32 = 2
    static let htmlTagStrikethrough: UInt32 = 3
    static let htmlTagMark: UInt32 = 4
    static let htmlTagSuperscript: UInt32 = 5
    static let htmlTagSubscript: UInt32 = 6
    static let htmlTagBold: UInt32 = 7
    static let htmlTagItalic: UInt32 = 8
    static let htmlTagCode: UInt32 = 9
    static let htmlTagDetails: UInt32 = 10
    static let htmlTagSummary: UInt32 = 11
    static let htmlTagSpan: UInt32 = 12

    static let inlineFlagIsVideo: UInt32 = 1 << 8
    static let inlineFlagIsReference: UInt32 = 1 << 9
    static let inlineFlagIsAnchorImage: UInt32 = 1 << 10
    static let inlineFlagSpaceStripped: UInt32 = 1 << 11
    static let inlineFlagInTableCell: UInt32 = 1 << 12
    static let inlineFlagMultilineSoftJoined: UInt32 = 1 << 13
    static let inlineFlagHtmlBlockFallback: UInt32 = 1 << 14

    static let wsSoftLineBreak: UInt32 = 1
    static let wsJoinedContinuationEdge: UInt32 = 2
    static let wsInactiveCollapse: UInt32 = 3
    static let wsHardLineBreak: UInt32 = 4
    static let wsFlagHtmlBlockFallback: UInt32 = 1 << 0
}

/// ARC-managed wrapper over `OTMarkdownSyntaxResult` flat UTF-16 buffers produced by `folio_engine`.
final class MarkdownParsedDocument: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<OTMarkdownSyntaxResult>?

    private init(pointer: UnsafeMutablePointer<OTMarkdownSyntaxResult>?) {
        self.pointer = pointer
    }

    deinit {
        if let pointer {
            ot_engine_free_markdown_syntax(pointer)
        }
    }

    static func parse(
        _ markdown: String,
        sourceCodeMode: Bool = false,
        maxStyledLineLength: Int = MarkdownLiveStyler.maxStyledLineLength
    ) -> MarkdownParsedDocument {
        EditorPerfScope.recorder?.increment(.parse)
        let span = EditorPerfPhase.parse.begin()
        defer { span.end() }
        let ptr = markdown.withCString { cStr in
            ot_engine_parse_markdown_syntax(cStr, sourceCodeMode, UInt32(clamping: max(0, maxStyledLineLength)))
        }
        return MarkdownParsedDocument(pointer: ptr)
    }

    static func hasBlockContextSyntax(_ slice: String, startsDocument: Bool) -> Bool {
        slice.withCString { cStr in
            ot_engine_has_markdown_block_context_syntax(cStr, startsDocument)
        }
    }

    static func nsRange(_ range: OTUtf16Range) -> NSRange? {
        guard range.loc != MarkdownSyntaxFFI.utf16LocNone else { return nil }
        return NSRange(location: Int(range.loc), length: Int(range.len))
    }

    var lineCount: Int {
        pointer?.pointee.line_count ?? 0
    }

    var lines: UnsafeBufferPointer<OTMarkdownLineRecord> {
        guard let pointer, let base = pointer.pointee.lines, pointer.pointee.line_count > 0 else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: base, count: pointer.pointee.line_count)
    }

    var checkpointsBuffer: UnsafeBufferPointer<OTMarkdownCheckpoint> {
        guard let pointer, let base = pointer.pointee.checkpoints, pointer.pointee.checkpoint_count > 0 else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: base, count: pointer.pointee.checkpoint_count)
    }

    var paragraphs: UnsafeBufferPointer<OTMarkdownParagraphSpan> {
        guard let pointer, let base = pointer.pointee.paragraphs, pointer.pointee.paragraph_count > 0 else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: base, count: pointer.pointee.paragraph_count)
    }

    var blocks: UnsafeBufferPointer<OTMarkdownBlockRecord> {
        guard let pointer, let base = pointer.pointee.blocks, pointer.pointee.block_count > 0 else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: base, count: pointer.pointee.block_count)
    }

    var subLines: UnsafeBufferPointer<OTMarkdownSubLine> {
        guard let pointer, let base = pointer.pointee.sub_lines, pointer.pointee.sub_line_count > 0 else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: base, count: pointer.pointee.sub_line_count)
    }

    var tableRows: UnsafeBufferPointer<OTMarkdownTableRow> {
        guard let pointer, let base = pointer.pointee.table_rows, pointer.pointee.table_row_count > 0 else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: base, count: pointer.pointee.table_row_count)
    }

    var tableCells: UnsafeBufferPointer<OTMarkdownTableCell> {
        guard let pointer, let base = pointer.pointee.table_cells, pointer.pointee.table_cell_count > 0 else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: base, count: pointer.pointee.table_cell_count)
    }

    var inlines: UnsafeBufferPointer<OTMarkdownInlineRecord> {
        guard let pointer, let base = pointer.pointee.inlines, pointer.pointee.inline_count > 0 else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: base, count: pointer.pointee.inline_count)
    }

    var whitespace: UnsafeBufferPointer<OTMarkdownWhitespaceSpan> {
        guard let pointer, let base = pointer.pointee.whitespace, pointer.pointee.whitespace_count > 0 else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: base, count: pointer.pointee.whitespace_count)
    }

    func line(_ oneBasedLine: Int) -> OTMarkdownLineRecord? {
        let buf = lines
        guard oneBasedLine >= 1, oneBasedLine <= buf.count else { return nil }
        return buf[oneBasedLine - 1]
    }

    func string(_ slice: OTStringSlice) -> String {
        guard slice.len > 0, let pointer, let arena = pointer.pointee.string_arena else {
            return ""
        }
        let start = Int(slice.offset)
        let length = Int(slice.len)
        guard start >= 0, start + length <= pointer.pointee.string_arena_len else {
            return ""
        }
        let rawPtr = UnsafeRawPointer(arena).advanced(by: start).assumingMemoryBound(to: UInt8.self)
        return String(decoding: UnsafeBufferPointer(start: rawPtr, count: length), as: UTF8.self)
    }

    func subLinesSlice(first: UInt32, count: UInt32) -> UnsafeBufferPointer<OTMarkdownSubLine> {
        let buf = subLines
        let start = Int(first)
        let len = Int(count)
        guard len > 0, start >= 0, start + len <= buf.count, let base = buf.baseAddress else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: base.advanced(by: start), count: len)
    }

    func tableRowsSlice(first: UInt32, count: UInt32) -> UnsafeBufferPointer<OTMarkdownTableRow> {
        let buf = tableRows
        let start = Int(first)
        let len = Int(count)
        guard len > 0, start >= 0, start + len <= buf.count, let base = buf.baseAddress else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: base.advanced(by: start), count: len)
    }

    func tableCellsSlice(first: UInt32, count: UInt32) -> UnsafeBufferPointer<OTMarkdownTableCell> {
        let buf = tableCells
        let start = Int(first)
        let len = Int(count)
        guard len > 0, start >= 0, start + len <= buf.count, let base = buf.baseAddress else {
            return UnsafeBufferPointer(start: nil, count: 0)
        }
        return UnsafeBufferPointer(start: base.advanced(by: start), count: len)
    }

    func forEachBlock(in window: ClosedRange<Int>, _ body: (OTMarkdownBlockRecord) -> Void) {
        let buf = blocks
        guard !buf.isEmpty, window.lowerBound <= window.upperBound else { return }
        let minLine = UInt32(max(1, window.lowerBound))
        let maxLine = UInt32(max(1, window.upperBound))
        var low = 0
        var high = buf.count
        while low < high {
            let mid = (low + high) >> 1
            if buf[mid].prefix_max_end_line < minLine {
                low = mid + 1
            } else {
                high = mid
            }
        }
        var idx = low
        while idx < buf.count && buf[idx].start_line <= maxLine {
            let record = buf[idx]
            if record.end_line >= minLine {
                body(record)
            }
            idx += 1
        }
    }

    func forEachInline(in window: ClosedRange<Int>, _ body: (OTMarkdownInlineRecord) -> Void) {
        let buf = inlines
        guard !buf.isEmpty, window.lowerBound <= window.upperBound else { return }
        let minLine = UInt32(max(1, window.lowerBound))
        let maxLine = UInt32(max(1, window.upperBound))
        var low = 0
        var high = buf.count
        while low < high {
            let mid = (low + high) >> 1
            if buf[mid].prefix_max_end_line < minLine {
                low = mid + 1
            } else {
                high = mid
            }
        }
        var idx = low
        while idx < buf.count && buf[idx].start_line <= maxLine {
            let record = buf[idx]
            if record.end_line >= minLine {
                body(record)
            }
            idx += 1
        }
    }

    func forEachWhitespace(in window: ClosedRange<Int>, _ body: (OTMarkdownWhitespaceSpan) -> Void) {
        let buf = whitespace
        guard !buf.isEmpty, window.lowerBound <= window.upperBound else { return }
        let minLine = UInt32(max(1, window.lowerBound))
        let maxLine = UInt32(max(1, window.upperBound))
        var low = 0
        var high = buf.count
        while low < high {
            let mid = (low + high) >> 1
            if buf[mid].line_number < minLine {
                low = mid + 1
            } else {
                high = mid
            }
        }
        var idx = low
        while idx < buf.count && buf[idx].line_number <= maxLine {
            body(buf[idx])
            idx += 1
        }
    }

    func checkpoints(in window: ClosedRange<Int>? = nil) -> [MarkdownStyleCheckpoint] {
        let buf = checkpointsBuffer
        guard !buf.isEmpty else { return [] }
        guard let window else {
            var all: [MarkdownStyleCheckpoint] = []
            all.reserveCapacity(buf.count)
            for cp in buf {
                if let range = Self.nsRange(cp.line_range) {
                    all.append(MarkdownStyleCheckpoint(lineRange: range, lineNumber: Int(cp.line_number)))
                }
            }
            return all
        }
        guard window.lowerBound <= window.upperBound else { return [] }
        let minLine = UInt32(max(1, window.lowerBound))
        let maxLine = UInt32(max(1, window.upperBound))
        var low = 0
        var high = buf.count
        while low < high {
            let mid = (low + high) >> 1
            if buf[mid].line_number < minLine {
                low = mid + 1
            } else {
                high = mid
            }
        }
        var sliced: [MarkdownStyleCheckpoint] = []
        var idx = low
        while idx < buf.count && buf[idx].line_number <= maxLine {
            let cp = buf[idx]
            if let range = Self.nsRange(cp.line_range) {
                sliced.append(MarkdownStyleCheckpoint(lineRange: range, lineNumber: Int(cp.line_number)))
            }
            idx += 1
        }
        return sliced
    }

    func hasCheckpoint(atLine lineNumber: Int, location: Int) -> Bool {
        let buf = checkpointsBuffer
        guard !buf.isEmpty, lineNumber >= 1 else { return false }
        let target = UInt32(lineNumber)
        var low = 0
        var high = buf.count
        while low < high {
            let mid = (low + high) >> 1
            if buf[mid].line_number < target {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low < buf.count, buf[low].line_number == target else { return false }
        return Int(buf[low].line_range.loc) == location
    }

    func matchesOutsideRegions(newSyntax: MarkdownParsedDocument, plan: MarkdownRestylePlan) -> Bool {
        guard let oldPtr = pointer, let newPtr = newSyntax.pointer else { return false }
        let cRegions = plan.regions.map { region in
            OTMarkdownLineRegion(
                old_start_line: UInt32(max(1, region.oldStartLine)),
                old_end_line: region.oldEndLine.map { UInt32(max(1, $0)) } ?? MarkdownSyntaxFFI.utf16LocNone,
                new_start_line: UInt32(max(1, region.newStartLine)),
                new_end_line: region.newEndLine.map { UInt32(max(1, $0)) } ?? MarkdownSyntaxFFI.utf16LocNone
            )
        }
        let shift = plan.shift
        let utf16Delta = Int32(clamping: shift?.delta ?? 0)
        let lineDelta = Int32(clamping: shift?.lineDelta ?? 0)
        let oldBoundaryUTF16 = UInt32(max(0, shift?.oldBoundary ?? 0))
        let oldBoundaryLine = UInt32(max(0, shift?.oldBoundaryLine ?? 0))
        return cRegions.withUnsafeBufferPointer { regBuf in
            ot_engine_markdown_matches_outside_regions(
                oldPtr,
                newPtr,
                regBuf.baseAddress,
                regBuf.count,
                utf16Delta,
                lineDelta,
                oldBoundaryUTF16,
                oldBoundaryLine
            )
        }
    }
}

extension MarkdownLiveStyler {
    /// Container context of a fenced code block nested in a list item.
    struct CodeFenceContainer {
        /// Leading spaces of the opening fence; stripped from each delimiter and body line.
        var strippedSpaces = 0
        /// Text indent (points) of the enclosing list item.
        var indent: CGFloat = 0
    }

    struct LanguageSyntaxProfile: @unchecked Sendable {
        let keywords: NSRegularExpression?
        let typesAndBuiltins: NSRegularExpression?
        let attributesOrMacros: NSRegularExpression?
        let comments: NSRegularExpression?
        let strings: NSRegularExpression
        let numbers: NSRegularExpression
        let functions: NSRegularExpression
        let keywordColorLight: NSColor
        let keywordColorDark: NSColor
    }

    /// Renders a Mermaid diagram source block (`flowchart`/`graph`, `sequenceDiagram`, `classDiagram`, `stateDiagram`, `pie`)
    /// into a self-contained SVG string via `folio_engine`.
    public static func renderMermaidSVG(_ source: String, isDark: Bool = false) -> String {
        return source.withCString { srcPtr in
            guard let resPtr = ot_engine_render_mermaid_svg(srcPtr, isDark) else { return "" }
            defer { ot_engine_free_mermaid_result(resPtr) }
            guard let svgPtr = resPtr.pointee.svg else { return "" }
            return String(cString: svgPtr)
        }
    }

    /// Sanitizes and normalizes an SVG markup snippet (adding `xmlns` and `viewBox` if missing) via `folio_engine`.
    public static func normalizeSVG(_ rawSVG: String) -> String {
        return rawSVG.withCString { svgPtr in
            guard let resPtr = ot_engine_normalize_svg(svgPtr) else { return "" }
            defer { ot_engine_free_mermaid_result(resPtr) }
            guard let outPtr = resPtr.pointee.svg else { return "" }
            return String(cString: outPtr)
        }
    }

    /// Renders Markdown to specification-compliant HTML using the upstream `cmark-gfm` parser in `folio_engine`.
    /// Pass `nil` for `extensions` to enable the default GitHub Flavored Markdown extensions
    /// (`table`, `strikethrough`, `autolink`, `tagfilter`, `tasklist`), or pass a custom list (e.g. `[]` for pure CommonMark).
    public static func renderHTML(_ markdown: String, extensions: [String]? = nil) -> String {
        return markdown.withCString { mdPtr in
            let htmlPtr: UnsafeMutablePointer<CChar>?
            if let extensions = extensions {
                let joined = extensions.joined(separator: " ")
                htmlPtr = joined.withCString { extPtr in
                    ot_engine_render_markdown_html(mdPtr, extPtr)
                }
            } else {
                htmlPtr = ot_engine_render_markdown_html(mdPtr, nil)
            }
            guard let validPtr = htmlPtr else { return "" }
            defer { ot_engine_free_string(validPtr) }
            return String(cString: validPtr)
        }
    }
}
