import AppKit
import FolioEngineFFI
import Foundation

/// A whitespace-only line outside multi-line leaf blocks. The line is styled on its own and leaves
/// no block state behind, so incremental styling can restart on the line after it.
struct MarkdownStyleCheckpoint: Equatable {
    let lineRange: NSRange
    let lineNumber: Int
}

/// Decorations grouped by the phase that emits them. Within each phase `location` is monotonically
/// non-decreasing so `MarkdownIncrementalRestyle` can splice regions in $O(D + R)$ time, and all
/// block backgrounds (`lines`) precede inline pills/math/media (`deferredInline`, `links`).
struct MarkdownDecorationPhases: Equatable {
    var lines: [LineDecoration] = []
    var deferredInline: [LineDecoration] = []
    var links: [LineDecoration] = []

    var all: [LineDecoration] { lines + deferredInline + links }
}

/// Pure TextKit painter over `MarkdownParsedDocument`'s zero-rescan UTF-16 FFI buffers.
final class MarkdownStylePass {
    typealias Styler = MarkdownLiveStyler
    typealias FFI = MarkdownSyntaxFFI

    struct WindowLineState {
        let lineNumber: Int
        let flags: UInt32
        let lineRange: NSRange
        let contentRange: NSRange
        let isDirectlyActive: Bool
        var effectiveActive: Bool
        var effectiveDim: CGFloat
        var baseFont: NSFont
        var isHandled: Bool
        var isRenderedHtmlBlock: Bool
        var isProseAligned: Bool
        var isTableLine: Bool

        var isBlank: Bool { (flags & FFI.lineFlagIsBlank) != 0 }
        var isOverMaxLen: Bool { (flags & FFI.lineFlagOverMaxLen) != 0 }
        var hasCodeIndent: Bool { (flags & FFI.lineFlagHasCodeIndent) != 0 }
    }

    let storage: NSTextStorage
    let string: String
    let nsString: NSString
    let fullLength: Int
    let parameters: MarkdownStyleParameters
    let selectedRange: NSRange
    let activeLineRange: NSRange
    let effectiveBaseSize: CGFloat
    let effectiveContainerWidth: CGFloat
    let baseFont: NSFont
    let baseColor: NSColor
    let baseAttributes: [NSAttributedString.Key: Any]
    let syntax: MarkdownParsedDocument
    let window: ClosedRange<Int>?

    var windowLines: [WindowLineState] = []
    var headings: [OutlineHeading] = []
    var decorations = MarkdownDecorationPhases()
    var checkpoints: [MarkdownStyleCheckpoint] = []

    var theme: EditorTheme { parameters.theme }
    var typography: EditorTypographySettings { parameters.typography }
    var focusMode: Bool { parameters.focusMode }
    var prettyMode: Bool { parameters.prettyMode }
    var baseDirectoryURL: URL? { parameters.baseDirectoryURL }

    var analysis: MarkdownDocumentAnalysis {
        MarkdownDocumentAnalysis(headings: headings, decorations: decorations.all)
    }

    init(
        storage: NSTextStorage,
        string: String? = nil,
        nsString: NSString? = nil,
        parameters: MarkdownStyleParameters,
        selectedRange: NSRange,
        syntax: MarkdownParsedDocument,
        lineWindow: ClosedRange<Int>? = nil,
        isEmptyWindow: Bool = false
    ) {
        self.storage = storage
        self.parameters = parameters
        self.selectedRange = selectedRange
        self.syntax = syntax
        let resolvedString = string ?? storage.string
        let resolvedNS = nsString ?? (resolvedString as NSString)
        self.string = resolvedString
        self.nsString = resolvedNS
        fullLength = resolvedNS.length
        let clampedStart = max(0, min(selectedRange.location, fullLength))
        let clampedEnd = max(clampedStart, min(NSMaxRange(selectedRange), fullLength))
        let effectiveEnd =
            (clampedEnd > clampedStart && resolvedNS.character(at: clampedEnd - 1) == 0x0A)
            ? clampedEnd - 1
            : clampedEnd
        activeLineRange = resolvedNS.lineRange(
            for: NSRange(location: clampedStart, length: effectiveEnd - clampedStart)
        )

        let theme = parameters.theme
        let typography = parameters.typography
        let sourceCodeMode = parameters.sourceCodeMode
        effectiveBaseSize = theme.baseFontSize * typography.fontSizeScale
        effectiveContainerWidth = parameters.containerWidth > 200 ? parameters.containerWidth : typography.maxColumnWidth

        let baseParagraph = NSMutableParagraphStyle()
        baseParagraph.lineHeightMultiple = typography.lineHeightMultiple
        baseParagraph.lineSpacing = typography.lineSpacing
        baseParagraph.paragraphSpacing = max(4.0, typography.paragraphSpacing * 0.65)
        if !sourceCodeMode { baseParagraph.tailIndent = effectiveContainerWidth }

        let resolvedBaseFont =
            sourceCodeMode
            ? theme.codeFont(size: effectiveBaseSize)
            : theme.bodyFont(size: effectiveBaseSize)
        baseFont = resolvedBaseFont
        baseColor = theme.textNSColor
        var attributes: [NSAttributedString.Key: Any] = [
            .font: resolvedBaseFont,
            .foregroundColor: baseColor,
            .paragraphStyle: baseParagraph,
            .kern: sourceCodeMode ? 0.0 : typography.characterSpacing
        ]
        if sourceCodeMode {
            attributes[LaTeXBlockStyleCache.sourceModePassAttributeKey] = true
        }
        baseAttributes = attributes

        let totalLines = syntax.lineCount
        if isEmptyWindow || totalLines == 0 {
            self.window = nil
            return
        }
        let clampedLower = max(1, lineWindow?.lowerBound ?? 1)
        let clampedUpper = min(totalLines, lineWindow?.upperBound ?? totalLines)
        guard clampedLower <= clampedUpper else {
            self.window = nil
            return
        }
        let resolvedWindow = clampedLower...clampedUpper
        self.window = resolvedWindow

        let allLines = syntax.lines
        let count = resolvedWindow.count
        var states: [WindowLineState] = []
        states.reserveCapacity(count)
        for lineNum in resolvedWindow {
            let record = allLines[lineNum - 1]
            let lr = NSRange(location: Int(record.line_range.loc), length: Int(record.line_range.len))
            let cr = NSRange(location: Int(record.content_range.loc), length: Int(record.content_range.len))
            let active = Styler.isLineActive(
                lineRange: lr,
                activeLineRange: activeLineRange,
                selectedRange: selectedRange
            )
            let dim: CGFloat = (parameters.focusMode && !active) ? 0.30 : 1.0
            states.append(
                WindowLineState(
                    lineNumber: lineNum,
                    flags: record.flags,
                    lineRange: lr,
                    contentRange: cr,
                    isDirectlyActive: active,
                    effectiveActive: active,
                    effectiveDim: dim,
                    baseFont: resolvedBaseFont,
                    isHandled: false,
                    isRenderedHtmlBlock: false,
                    isProseAligned: false,
                    isTableLine: false
                )
            )
        }
        self.windowLines = states
    }

    func windowIndex(for lineNumber: Int) -> Int? {
        guard let window, window.contains(lineNumber) else { return nil }
        return lineNumber - window.lowerBound
    }

    func isDocumentLineActive(_ lineNumber: Int) -> Bool {
        if let idx = windowIndex(for: lineNumber) {
            return windowLines[idx].isDirectlyActive
        }
        guard let rec = syntax.line(lineNumber) else { return false }
        let lr = NSRange(location: Int(rec.line_range.loc), length: Int(rec.line_range.len))
        return Styler.isLineActive(
            lineRange: lr,
            activeLineRange: activeLineRange,
            selectedRange: selectedRange
        )
    }

    func markLinesHandled(_ startLine: Int, _ endLine: Int) {
        guard let window else { return }
        let lo = max(startLine, window.lowerBound)
        let hi = min(endLine, window.upperBound)
        guard lo <= hi else { return }
        for ln in lo...hi {
            windowLines[ln - window.lowerBound].isHandled = true
        }
    }

    func paintRegion() {
        guard let window, !windowLines.isEmpty else { return }
        if parameters.sourceCodeMode {
            paintSourceCodeRegion(in: window)
            return
        }

        checkpoints = syntax.checkpoints(in: window)
        paintBlocks(in: window)
        paintUnhandledLines()
        paintInlinesAndWhitespace(in: window)
        applyProseAlignment()
    }
}
