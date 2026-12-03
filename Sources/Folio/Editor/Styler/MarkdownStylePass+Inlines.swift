import AppKit
import FolioEngineFFI
import Foundation
import os

extension MarkdownStylePass {

    // MARK: - Zero-Rescan Inline & Whitespace Painting

    static func inlinePriority(for kind: UInt32) -> Int {
        switch kind {
        case FFI.inlineCode: return 1
        case FFI.inlineMath: return 2
        case FFI.inlineEscape: return 3
        case FFI.inlineHtmlBr: return 4
        case FFI.inlineLink, FFI.inlineImage: return 5
        case FFI.inlineAngleAutolink, FFI.inlineBareAutolink: return 6
        case FFI.inlineHtmlMedia, FFI.inlineHtmlSvg: return 7
        case FFI.inlineHtmlPaired: return 8
        case FFI.inlineHtmlDetails: return 9
        case FFI.inlineStrongEmph: return 10
        case FFI.inlineStrong: return 11
        case FFI.inlineEmph: return 12
        case FFI.inlineStrikethrough: return 13
        case FFI.inlineHighlight: return 14
        default: return 15
        }
    }

    static func prioritizedInlines(_ records: [OTMarkdownInlineRecord]) -> [OTMarkdownInlineRecord] {
        guard records.count > 1 else { return records }
        return records.sorted { lhs, rhs in
            let lp = inlinePriority(for: lhs.kind)
            let rp = inlinePriority(for: rhs.kind)
            if lp != rp { return lp < rp }
            if lhs.full_range.loc != rhs.full_range.loc { return lhs.full_range.loc < rhs.full_range.loc }
            return lhs.full_range.len > rhs.full_range.len
        }
    }

    func paintInlinesAndWhitespace(in window: ClosedRange<Int>) {
        var deferredWhitespace: [OTMarkdownWhitespaceSpan] = []
        syntax.forEachWhitespace(in: window) { ws in
            let ln = Int(ws.line_number)
            guard let wIdx = windowIndex(for: ln) else { return }
            let state = windowLines[wIdx]
            guard !state.isOverMaxLen, !state.isTableLine else { return }
            if (ws.flags & FFI.wsFlagHtmlBlockFallback) != 0 && state.isRenderedHtmlBlock {
                return
            }
            if ws.kind == FFI.wsSoftLineBreak {
                if let range = MarkdownParsedDocument.nsRange(ws.range), range.length > 0 {
                    storage.addAttribute(Styler.softLineBreakAttributeKey, value: true, range: range)
                }
            } else if ws.kind == FFI.wsJoinedContinuationEdge || ws.kind == FFI.wsInactiveCollapse {
                deferredWhitespace.append(ws)
            }
        }

        var regionInlines: [OTMarkdownInlineRecord] = []
        syntax.forEachInline(in: window) { inl in
            guard (inl.flags & FFI.inlineFlagInTableCell) == 0 else { return }
            let startLn = Int(inl.start_line)
            let endLn = Int(inl.end_line)
            if endLn > startLn && (inl.flags & FFI.inlineFlagMultilineSoftJoined) == 0 {
                return
            }
            guard let sIdx = windowIndex(for: startLn), !windowLines[sIdx].isOverMaxLen else { return }
            if let eIdx = windowIndex(for: endLn), windowLines[eIdx].isOverMaxLen { return }
            if (inl.flags & FFI.inlineFlagHtmlBlockFallback) != 0 && windowLines[sIdx].isRenderedHtmlBlock {
                return
            }
            regionInlines.append(inl)
        }

        if !regionInlines.isEmpty {
            let ordered = Self.prioritizedInlines(regionInlines)
            for inl in ordered {
                let startLn = Int(inl.start_line)
                let endLn = Int(inl.end_line)
                guard let sIdx = windowIndex(for: startLn) else { continue }
                let startState = windowLines[sIdx]
                let isActive =
                    startLn == endLn
                    ? startState.effectiveActive
                    : (startLn...endLn).contains(where: { ln in
                        windowIndex(for: ln).map { windowLines[$0].effectiveActive } ?? isDocumentLineActive(ln)
                    })
                let dimFactor: CGFloat = (focusMode && !isActive) ? 0.30 : startState.effectiveDim
                paintSingleInline(
                    inl,
                    baseFont: startState.baseFont,
                    isActive: isActive,
                    dimFactor: dimFactor,
                    openingLineRange: startState.lineRange,
                    preserveAlignmentKern: false
                )
            }
        }

        for ws in deferredWhitespace {
            guard let range = MarkdownParsedDocument.nsRange(ws.range), range.length > 0,
                let wIdx = windowIndex(for: Int(ws.line_number))
            else { continue }
            if ws.kind == FFI.wsJoinedContinuationEdge {
                Styler.collapseWhitespaceRange(in: storage, range: range)
            } else if ws.kind == FFI.wsInactiveCollapse && !windowLines[wIdx].effectiveActive {
                Styler.collapseWhitespaceRange(in: storage, range: range)
            }
        }

        if decorations.deferredInline.count > 1 {
            decorations.deferredInline = Self.stableSortedByLocation(decorations.deferredInline)
        }
        if decorations.links.count > 1 {
            decorations.links = Self.stableSortedByLocation(decorations.links)
        }
    }

    private static func stableSortedByLocation(_ items: [LineDecoration]) -> [LineDecoration] {
        items.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.lineRange.location != rhs.element.lineRange.location {
                    return lhs.element.lineRange.location < rhs.element.lineRange.location
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    func paintSingleInline(
        _ inl: OTMarkdownInlineRecord,
        baseFont: NSFont,
        isActive: Bool,
        dimFactor: CGFloat,
        openingLineRange: NSRange,
        preserveAlignmentKern: Bool
    ) {
        guard let fullRange = MarkdownParsedDocument.nsRange(inl.full_range),
            fullRange.length > 0,
            NSMaxRange(fullRange) <= fullLength
        else { return }

        let fontSize = baseFont.pointSize
        let openRange = MarkdownParsedDocument.nsRange(inl.open_range)
        let innerRange = MarkdownParsedDocument.nsRange(inl.inner_range)
        let closeRange = MarkdownParsedDocument.nsRange(inl.close_range)

        switch inl.kind {
        case FFI.inlineCode:
            let codeFontSize = fontSize * 0.88
            let codeFont = theme.codeFont(size: codeFontSize)
            storage.addAttribute(Styler.noSpellCheckAttributeKey, value: true, range: fullRange)
            if let innerRange, innerRange.length > 0 {
                storage.addAttributes(
                    [
                        .font: codeFont,
                        .foregroundColor: theme.inlineCodeNSColor.withAlphaComponent(dimFactor),
                        Styler.inlineCodeFontAttributeKey: true,
                        Styler.noSpellCheckAttributeKey: true
                    ],
                    range: innerRange
                )
                decorations.deferredInline.append(
                    LineDecoration(
                        lineRange: innerRange,
                        kind: .inlineCode(range: innerRange, fontSize: codeFontSize, dimFactor: dimFactor)
                    )
                )
            }
            if let openRange, openRange.length > 0 {
                Styler.styleSyntaxToken(
                    in: storage,
                    range: openRange,
                    isActiveLine: isActive,
                    theme: theme,
                    dimFactor: dimFactor,
                    preserveAlignmentKern: preserveAlignmentKern
                )
            }
            if let closeRange, closeRange.length > 0 {
                Styler.styleSyntaxToken(
                    in: storage,
                    range: closeRange,
                    isActiveLine: isActive,
                    theme: theme,
                    dimFactor: dimFactor,
                    preserveAlignmentKern: preserveAlignmentKern
                )
            }

        case FFI.inlineMath:
            let latexStr = syntax.string(inl.primary_str)
            storage.addAttributes(
                [
                    Styler.noSpellCheckAttributeKey: true,
                    Styler.inlineMathLatexAttributeKey: true
                ],
                range: fullRange
            )
            if isActive {
                let mathMono = theme.codeFont(size: fontSize * 0.90)
                if let innerRange, innerRange.length > 0 {
                    storage.addAttributes(
                        [
                            .font: mathMono,
                            .foregroundColor: theme.textNSColor.withAlphaComponent(dimFactor),
                            .backgroundColor: theme.codeBackgroundNSColor.withAlphaComponent(0.55 * dimFactor),
                            Styler.noSpellCheckAttributeKey: true
                        ],
                        range: innerRange
                    )
                    Styler.highlightLaTeXSource(in: storage, range: innerRange, theme: theme, dimFactor: dimFactor)
                }
                if let openRange, openRange.length > 0 {
                    Styler.styleSyntaxToken(in: storage, range: openRange, isActiveLine: true, theme: theme, dimFactor: dimFactor)
                }
                if let closeRange, closeRange.length > 0 {
                    Styler.styleSyntaxToken(in: storage, range: closeRange, isActiveLine: true, theme: theme, dimFactor: dimFactor)
                }
            } else {
                let mathBox = LaTeXMathRenderer.layoutLatex(latexStr, baseFontSize: fontSize, isDisplayStyle: false)
                let targetWidth = max(4.0, mathBox.width + 2.0)
                let tinyFont = NSFont.monospacedSystemFont(ofSize: 0.01, weight: .regular)
                let rawSubstr = nsString.substring(with: fullRange) as NSString
                let baseWidth = rawSubstr.size(withAttributes: [.font: tinyFont]).width
                let firstCharKern = max(0.0, targetWidth - baseWidth)
                let spanInfo = Styler.InlineMathLayoutInfo(
                    range: fullRange,
                    width: targetWidth,
                    ascent: mathBox.ascent,
                    descent: mathBox.descent
                )
                storage.addAttributes(
                    [
                        .font: tinyFont,
                        .foregroundColor: NSColor.clear,
                        .kern: 0.0,
                        Styler.inlineMathSpanAttributeKey: spanInfo,
                        Styler.inlineMathLatexAttributeKey: true,
                        Styler.noSpellCheckAttributeKey: true
                    ],
                    range: fullRange
                )
                storage.addAttribute(
                    .kern,
                    value: firstCharKern,
                    range: NSRange(location: fullRange.location, length: 1)
                )
                decorations.deferredInline.append(
                    LineDecoration(
                        lineRange: fullRange,
                        kind: .inlineMathRendered(
                            latex: latexStr,
                            range: fullRange,
                            fontSize: fontSize,
                            dimFactor: dimFactor
                        )
                    )
                )
            }

        case FFI.inlineEscape:
            if let openRange, openRange.length > 0 {
                Styler.styleSyntaxToken(
                    in: storage,
                    range: openRange,
                    isActiveLine: isActive,
                    theme: theme,
                    dimFactor: dimFactor,
                    preserveAlignmentKern: preserveAlignmentKern
                )
            }

        case FFI.inlineHtmlBr:
            Styler.styleSyntaxToken(
                in: storage,
                range: fullRange,
                isActiveLine: isActive || !prettyMode,
                theme: theme,
                dimFactor: dimFactor,
                preserveAlignmentKern: preserveAlignmentKern
            )
            if !isActive && prettyMode {
                storage.addAttribute(.kern, value: 6.0, range: NSRange(location: fullRange.location, length: 1))
            }

        case FFI.inlineLink:
            if let innerRange, innerRange.length > 0 {
                Styler.applyAttributesToVisibleCharacters(
                    in: storage,
                    range: innerRange,
                    attributes: [
                        .foregroundColor: theme.linkNSColor.withAlphaComponent(dimFactor),
                        .underlineStyle: NSUnderlineStyle.single.rawValue
                    ]
                )
            }
            if let openRange, openRange.length > 0 {
                Styler.styleSyntaxToken(
                    in: storage,
                    range: openRange,
                    isActiveLine: isActive,
                    theme: theme,
                    dimFactor: dimFactor,
                    preserveAlignmentKern: preserveAlignmentKern
                )
            }
            if let closeRange, closeRange.length > 0 {
                Styler.styleSyntaxToken(
                    in: storage,
                    range: closeRange,
                    isActiveLine: isActive,
                    theme: theme,
                    dimFactor: dimFactor,
                    preserveAlignmentKern: preserveAlignmentKern
                )
            }

        case FFI.inlineImage:
            let url = syntax.string(inl.primary_str)
            let alt = syntax.string(inl.secondary_str)
            let isReference = (inl.flags & FFI.inlineFlagIsReference) != 0
            if prettyMode && !isActive && !url.isEmpty {
                let maxMediaW = maxMediaColumnWidth(for: openingLineRange)
                if isReference {
                    Styler.attachInlineMediaCard(
                        in: storage,
                        lineRange: openingLineRange,
                        fullRange: fullRange,
                        url: url,
                        alt: alt,
                        maxColumnWidth: maxMediaW,
                        baseDirectoryURL: baseDirectoryURL,
                        isDark: theme.isDark,
                        dimFactor: dimFactor,
                        preserveAlignmentKern: true,
                        decorations: &decorations.links
                    )
                } else {
                    Styler.attachInlineMediaCard(
                        in: storage,
                        lineRange: openingLineRange,
                        fullRange: fullRange,
                        url: url,
                        alt: alt,
                        maxColumnWidth: maxMediaW,
                        baseDirectoryURL: baseDirectoryURL,
                        isDark: theme.isDark,
                        dimFactor: dimFactor,
                        preserveAlignmentKern: preserveAlignmentKern,
                        decorations: &decorations.deferredInline
                    )
                }
            } else {
                let showTokens = isActive || !prettyMode
                if let innerRange, innerRange.length > 0 {
                    Styler.applyAttributesToVisibleCharacters(
                        in: storage,
                        range: innerRange,
                        attributes: [
                            .foregroundColor: theme.linkNSColor.withAlphaComponent(dimFactor),
                            .underlineStyle: NSUnderlineStyle.single.rawValue
                        ]
                    )
                }
                if let openRange, openRange.length > 0 {
                    Styler.styleSyntaxToken(
                        in: storage,
                        range: openRange,
                        isActiveLine: showTokens,
                        theme: theme,
                        dimFactor: dimFactor,
                        preserveAlignmentKern: preserveAlignmentKern || isReference
                    )
                }
                if let closeRange, closeRange.length > 0 {
                    Styler.styleSyntaxToken(
                        in: storage,
                        range: closeRange,
                        isActiveLine: showTokens,
                        theme: theme,
                        dimFactor: dimFactor,
                        preserveAlignmentKern: preserveAlignmentKern || isReference
                    )
                }
            }

        case FFI.inlineAngleAutolink:
            if let innerRange, innerRange.length > 0 {
                Styler.applyAttributesToVisibleCharacters(
                    in: storage,
                    range: innerRange,
                    attributes: [
                        .foregroundColor: theme.linkNSColor.withAlphaComponent(dimFactor),
                        .underlineStyle: NSUnderlineStyle.single.rawValue
                    ]
                )
            }
            if let openRange, openRange.length > 0 {
                Styler.styleSyntaxToken(
                    in: storage,
                    range: openRange,
                    isActiveLine: isActive,
                    theme: theme,
                    dimFactor: dimFactor,
                    preserveAlignmentKern: preserveAlignmentKern
                )
            }
            if let closeRange, closeRange.length > 0 {
                Styler.styleSyntaxToken(
                    in: storage,
                    range: closeRange,
                    isActiveLine: isActive,
                    theme: theme,
                    dimFactor: dimFactor,
                    preserveAlignmentKern: preserveAlignmentKern
                )
            }

        case FFI.inlineBareAutolink:
            Styler.applyAttributesToVisibleCharacters(
                in: storage,
                range: fullRange,
                attributes: [
                    .foregroundColor: theme.linkNSColor.withAlphaComponent(dimFactor),
                    .underlineStyle: NSUnderlineStyle.single.rawValue
                ]
            )

        case FFI.inlineHtmlMedia:
            let src = syntax.string(inl.primary_str)
            let alt = syntax.string(inl.secondary_str)
            if prettyMode && !isActive && !src.isEmpty {
                let explicitW: CGFloat? = inl.explicit_width > 0 ? CGFloat(inl.explicit_width) : nil
                let explicitH: CGFloat? = inl.explicit_height > 0 ? CGFloat(inl.explicit_height) : nil
                let isVideo = (inl.flags & FFI.inlineFlagIsVideo) != 0 || FolioMediaImageCache.isVideoURL(src)
                Styler.attachInlineMediaCard(
                    in: storage,
                    lineRange: openingLineRange,
                    fullRange: fullRange,
                    url: src,
                    alt: alt,
                    explicitWidth: explicitW,
                    explicitHeight: explicitH,
                    maxColumnWidth: maxMediaColumnWidth(for: openingLineRange),
                    placeholderHeight: isVideo ? 56.0 : 52.0,
                    baseDirectoryURL: baseDirectoryURL,
                    isDark: theme.isDark,
                    dimFactor: dimFactor,
                    preserveAlignmentKern: preserveAlignmentKern,
                    decorations: &decorations.deferredInline
                )
            } else {
                Styler.styleSyntaxToken(
                    in: storage,
                    range: fullRange,
                    isActiveLine: true,
                    theme: theme,
                    dimFactor: dimFactor,
                    preserveAlignmentKern: preserveAlignmentKern
                )
            }

        case FFI.inlineHtmlSvg:
            Styler.styleSyntaxToken(
                in: storage,
                range: fullRange,
                isActiveLine: true,
                theme: theme,
                dimFactor: dimFactor,
                preserveAlignmentKern: preserveAlignmentKern
            )

        case FFI.inlineHtmlPaired:
            paintPairedHtmlInline(
                inl,
                baseFont: baseFont,
                fontSize: fontSize,
                isActive: isActive,
                dimFactor: dimFactor,
                openRange: openRange,
                innerRange: innerRange,
                closeRange: closeRange,
                preserveAlignmentKern: preserveAlignmentKern
            )

        case FFI.inlineHtmlDetails:
            Styler.styleSyntaxToken(
                in: storage,
                range: fullRange,
                isActiveLine: isActive || !prettyMode,
                theme: theme,
                dimFactor: dimFactor,
                preserveAlignmentKern: preserveAlignmentKern
            )

        case FFI.inlineStrongEmph:
            if let innerRange, innerRange.length > 0 {
                Styler.applyFontTraitToVisibleCharacters(
                    in: storage,
                    range: innerRange,
                    trait: [.boldFontMask, .italicFontMask],
                    fallbackFont: baseFont
                )
            }
            styleInlineDelimiters(open: openRange, close: closeRange, isActive: isActive, dimFactor: dimFactor, preserveAlignmentKern: preserveAlignmentKern)

        case FFI.inlineStrong:
            if let innerRange, innerRange.length > 0 {
                Styler.applyFontTraitToVisibleCharacters(in: storage, range: innerRange, trait: .boldFontMask, fallbackFont: baseFont)
            }
            styleInlineDelimiters(open: openRange, close: closeRange, isActive: isActive, dimFactor: dimFactor, preserveAlignmentKern: preserveAlignmentKern)

        case FFI.inlineEmph:
            if let innerRange, innerRange.length > 0 {
                Styler.applyFontTraitToVisibleCharacters(in: storage, range: innerRange, trait: .italicFontMask, fallbackFont: baseFont)
            }
            styleInlineDelimiters(open: openRange, close: closeRange, isActive: isActive, dimFactor: dimFactor, preserveAlignmentKern: preserveAlignmentKern)

        case FFI.inlineStrikethrough:
            if let innerRange, innerRange.length > 0 {
                Styler.applyAttributesToVisibleCharacters(
                    in: storage,
                    range: innerRange,
                    attributes: [
                        .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                        .foregroundColor: theme.secondaryTextNSColor.withAlphaComponent(dimFactor)
                    ]
                )
            }
            styleInlineDelimiters(open: openRange, close: closeRange, isActive: isActive, dimFactor: dimFactor, preserveAlignmentKern: preserveAlignmentKern)

        case FFI.inlineHighlight:
            if let innerRange, innerRange.length > 0 {
                let highlightBg =
                    theme.isDark
                    ? NSColor(srgbRed: 0.55, green: 0.45, blue: 0.12, alpha: 0.55 * dimFactor)
                    : NSColor(srgbRed: 1.0, green: 0.93, blue: 0.45, alpha: 0.65 * dimFactor)
                Styler.applyAttributesToVisibleCharacters(
                    in: storage,
                    range: innerRange,
                    attributes: [.backgroundColor: highlightBg]
                )
            }
            styleInlineDelimiters(open: openRange, close: closeRange, isActive: isActive, dimFactor: dimFactor, preserveAlignmentKern: preserveAlignmentKern)

        default:
            break
        }
    }

    private func paintPairedHtmlInline(
        _ inl: OTMarkdownInlineRecord,
        baseFont: NSFont,
        fontSize: CGFloat,
        isActive: Bool,
        dimFactor: CGFloat,
        openRange: NSRange?,
        innerRange: NSRange?,
        closeRange: NSRange?,
        preserveAlignmentKern: Bool
    ) {
        let subtype = inl.flags & FFI.htmlSubtypeMask
        let showRawTag = isActive || !prettyMode

        if prettyMode, let innerRange, innerRange.length > 0 {
            switch subtype {
            case FFI.htmlTagKbd:
                let kbdFontSize = fontSize * 0.84
                let kbdFont = theme.codeFont(size: kbdFontSize)
                Styler.applyAttributesToVisibleCharacters(
                    in: storage,
                    range: innerRange,
                    attributes: [
                        .font: kbdFont,
                        .foregroundColor: theme.textNSColor.withAlphaComponent(dimFactor),
                        Styler.inlineCodeFontAttributeKey: true
                    ]
                )
                decorations.deferredInline.append(
                    LineDecoration(
                        lineRange: innerRange,
                        kind: .kbdPill(range: innerRange, fontSize: kbdFontSize, dimFactor: dimFactor)
                    )
                )
            case FFI.htmlTagUnderline:
                Styler.applyAttributesToVisibleCharacters(
                    in: storage,
                    range: innerRange,
                    attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue]
                )
            case FFI.htmlTagMark:
                let highlightBg =
                    theme.isDark
                    ? NSColor(srgbRed: 0.55, green: 0.45, blue: 0.12, alpha: 0.55 * dimFactor)
                    : NSColor(srgbRed: 1.0, green: 0.93, blue: 0.45, alpha: 0.65 * dimFactor)
                Styler.applyAttributesToVisibleCharacters(
                    in: storage,
                    range: innerRange,
                    attributes: [.backgroundColor: highlightBg]
                )
            case FFI.htmlTagSuperscript:
                let supFont = theme.bodyFont(size: fontSize * 0.74)
                Styler.applyAttributesToVisibleCharacters(
                    in: storage,
                    range: innerRange,
                    attributes: [
                        .font: supFont,
                        .baselineOffset: fontSize * 0.32
                    ]
                )
            case FFI.htmlTagSubscript:
                let subFont = theme.bodyFont(size: fontSize * 0.74)
                Styler.applyAttributesToVisibleCharacters(
                    in: storage,
                    range: innerRange,
                    attributes: [
                        .font: subFont,
                        .baselineOffset: -fontSize * 0.18
                    ]
                )
            case FFI.htmlTagBold, FFI.htmlTagSummary:
                Styler.applyFontTraitToVisibleCharacters(in: storage, range: innerRange, trait: .boldFontMask, fallbackFont: baseFont)
            case FFI.htmlTagItalic:
                Styler.applyFontTraitToVisibleCharacters(in: storage, range: innerRange, trait: .italicFontMask, fallbackFont: baseFont)
            case FFI.htmlTagStrikethrough:
                Styler.applyAttributesToVisibleCharacters(
                    in: storage,
                    range: innerRange,
                    attributes: [
                        .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                        .foregroundColor: theme.secondaryTextNSColor.withAlphaComponent(dimFactor)
                    ]
                )
            case FFI.htmlTagCode:
                let codeFontSize = fontSize * 0.88
                let codeFont = theme.codeFont(size: codeFontSize)
                Styler.applyAttributesToVisibleCharacters(
                    in: storage,
                    range: innerRange,
                    attributes: [
                        .font: codeFont,
                        .foregroundColor: theme.inlineCodeNSColor.withAlphaComponent(dimFactor),
                        Styler.inlineCodeFontAttributeKey: true
                    ]
                )
                decorations.deferredInline.append(
                    LineDecoration(
                        lineRange: innerRange,
                        kind: .inlineCode(range: innerRange, fontSize: codeFontSize, dimFactor: dimFactor)
                    )
                )
            default:
                break
            }
        }

        styleInlineDelimiters(
            open: openRange,
            close: closeRange,
            isActive: showRawTag,
            dimFactor: dimFactor,
            preserveAlignmentKern: preserveAlignmentKern
        )
    }

    private func styleInlineDelimiters(
        open: NSRange?,
        close: NSRange?,
        isActive: Bool,
        dimFactor: CGFloat,
        preserveAlignmentKern: Bool
    ) {
        if let open, open.length > 0 {
            Styler.styleSyntaxToken(
                in: storage,
                range: open,
                isActiveLine: isActive,
                theme: theme,
                dimFactor: dimFactor,
                preserveAlignmentKern: preserveAlignmentKern
            )
        }
        if let close, close.length > 0 {
            Styler.styleSyntaxToken(
                in: storage,
                range: close,
                isActiveLine: isActive,
                theme: theme,
                dimFactor: dimFactor,
                preserveAlignmentKern: preserveAlignmentKern
            )
        }
    }

    private func maxMediaColumnWidth(for lineRange: NSRange) -> CGFloat {
        guard lineRange.location < fullLength else { return typography.maxColumnWidth }
        let currentParaTail =
            (storage.attribute(.paragraphStyle, at: lineRange.location, effectiveRange: nil) as? NSParagraphStyle)?
            .tailIndent ?? 0.0
        return currentParaTail > 120.0 ? max(200.0, currentParaTail - 16.0) : typography.maxColumnWidth
    }
}

extension MarkdownLiveStyler {

    // MARK: - Shared Attribute & Token Helpers (Markdown + LaTeX Stylers)

    static func applyFontTraitToVisibleCharacters(
        in storage: NSTextStorage,
        range: NSRange,
        trait: NSFontTraitMask,
        fallbackFont: NSFont
    ) {
        guard range.length > 0 else { return }
        storage.enumerateAttributes(in: range, options: .longestEffectiveRangeNotRequired) { attrs, subrange, _ in
            if attrs[collapsedTokenAttributeKey] != nil
                || attrs[inlineMathSpanAttributeKey] != nil
                || (attrs[.foregroundColor] as? NSColor) == NSColor.clear
            {
                return
            }
            let currentFont = (attrs[.font] as? NSFont) ?? fallbackFont
            let converted = FontGDEFSanitizer.convert(currentFont, toHaveTrait: trait)
            storage.addAttribute(.font, value: converted, range: subrange)
        }
    }

    static func applyAttributesToVisibleCharacters(
        in storage: NSTextStorage,
        range: NSRange,
        attributes: [NSAttributedString.Key: Any]
    ) {
        guard range.length > 0 else { return }
        storage.enumerateAttributes(in: range, options: .longestEffectiveRangeNotRequired) { attrs, subrange, _ in
            if attrs[collapsedTokenAttributeKey] != nil
                || attrs[inlineMathSpanAttributeKey] != nil
                || (attrs[.foregroundColor] as? NSColor) == NSColor.clear
            {
                return
            }
            storage.addAttributes(attributes, range: subrange)
        }
    }

    private static let collapsedTokenAttributesStorage = OSAllocatedUnfairLock<
        [NSAttributedString.Key: Any]
    >(
        uncheckedState: [
            .foregroundColor: NSColor.clear,
            .backgroundColor: NSColor.clear,
            .font: NSFont.systemFont(ofSize: 0.001),
            .kern: 0.0,
            .underlineStyle: 0,
            .strikethroughStyle: 0,
            collapsedTokenAttributeKey: true,
            noSpellCheckAttributeKey: true
        ]
    )

    static var collapsedTokenAttributes: [NSAttributedString.Key: Any] {
        collapsedTokenAttributesStorage.withLockUnchecked { $0 }
    }

    static func collapseWhitespaceRange(
        in storage: NSTextStorage,
        range: NSRange,
        preserveAlignmentKern: Bool = false
    ) {
        guard range.length > 0 else { return }
        if !preserveAlignmentKern {
            storage.addAttributes(collapsedTokenAttributes, range: range)
            return
        }
        var preservedKerns: [(NSRange, CGFloat)] = []
        storage.enumerateAttributes(in: range, options: .longestEffectiveRangeNotRequired) { attrs, subrange, _ in
            if attrs[collapsedTokenAttributeKey] != nil,
                let existingKern = attrs[.kern] as? CGFloat,
                existingKern != 0
            {
                preservedKerns.append((subrange, existingKern))
            }
        }
        storage.addAttributes(collapsedTokenAttributes, range: range)
        for (subrange, kern) in preservedKerns {
            storage.addAttribute(.kern, value: kern, range: subrange)
        }
    }

    static func styleSyntaxToken(
        in storage: NSTextStorage,
        range: NSRange,
        isActiveLine: Bool,
        theme: EditorTheme,
        dimFactor: CGFloat,
        preserveAlignmentKern: Bool = false
    ) {
        guard range.length > 0 else { return }
        if isActiveLine {
            storage.addAttributes(
                [
                    .foregroundColor: theme.markdownTokenNSColor.withAlphaComponent(0.85 * dimFactor),
                    .font: theme.codeFont(size: max(11.0, theme.baseFontSize * 0.85)),
                    noSpellCheckAttributeKey: true
                ],
                range: range
            )
        } else {
            collapseWhitespaceRange(in: storage, range: range, preserveAlignmentKern: preserveAlignmentKern)
        }
    }

    static func highlightLaTeXSource(
        in storage: NSTextStorage,
        range: NSRange,
        theme: EditorTheme,
        dimFactor: CGFloat
    ) {
        guard range.length > 0 else { return }
        storage.addAttribute(noSpellCheckAttributeKey, value: true, range: range)
        let string = storage.string
        latexCommandRegex.enumerateMatches(in: string, options: [], range: range) { match, _, _ in
            if let matchRange = match?.range {
                storage.addAttribute(.foregroundColor, value: theme.linkNSColor.withAlphaComponent(dimFactor), range: matchRange)
            }
        }
        latexBracesRegex.enumerateMatches(in: string, options: [], range: range) { match, _, _ in
            if let matchRange = match?.range {
                storage.addAttribute(.foregroundColor, value: theme.inlineCodeNSColor.withAlphaComponent(dimFactor), range: matchRange)
            }
        }
    }

    static func reserveMediaCardHeight(in storage: NSTextStorage, lineRange: NSRange, targetHeight: CGFloat) {
        guard lineRange.length > 0, lineRange.location < storage.length else { return }
        let currentPara = storage.attribute(.paragraphStyle, at: lineRange.location, effectiveRange: nil) as? NSParagraphStyle
        let mutablePara = (currentPara?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        mutablePara.minimumLineHeight = max(mutablePara.minimumLineHeight, targetHeight)
        mutablePara.maximumLineHeight = max(mutablePara.maximumLineHeight, targetHeight)
        storage.addAttribute(.paragraphStyle, value: mutablePara, range: lineRange)
    }

    static func attachInlineMediaCard(
        in storage: NSTextStorage,
        lineRange: NSRange,
        fullRange: NSRange,
        url: String,
        alt: String,
        explicitWidth: CGFloat? = nil,
        explicitHeight: CGFloat? = nil,
        maxColumnWidth: CGFloat,
        placeholderHeight: CGFloat = 52.0,
        baseDirectoryURL: URL?,
        isDark: Bool,
        dimFactor: CGFloat,
        preserveAlignmentKern: Bool = false,
        decorations: inout [LineDecoration]
    ) {
        let display = FolioMediaImageCache.shared.displaySize(
            for: url,
            explicitWidth: explicitWidth,
            explicitHeight: explicitHeight,
            maxColumnWidth: maxColumnWidth,
            baseDirectoryURL: baseDirectoryURL,
            isDark: isDark
        )
        let targetHeight = display.isLoaded ? max(26.0, display.size.height + 10.0) : placeholderHeight
        reserveMediaCardHeight(in: storage, lineRange: lineRange, targetHeight: targetHeight)
        keepHardLineBreaks(around: lineRange, in: storage)
        collapseWhitespaceRange(in: storage, range: fullRange, preserveAlignmentKern: preserveAlignmentKern)
        decorations.append(
            LineDecoration(
                lineRange: lineRange,
                kind: .imageRendered(
                    url: url,
                    alt: alt,
                    fullRange: fullRange,
                    explicitWidth: explicitWidth,
                    explicitHeight: explicitHeight,
                    baseDirectoryURL: baseDirectoryURL,
                    dimFactor: dimFactor
                )
            )
        )
    }

    /// A media card fills its own line, so the soft line breaks before and after that line stay
    /// newlines. Joined, consecutive image lines of one paragraph would draw their cards on top
    /// of each other.
    static func keepHardLineBreaks(around lineRange: NSRange, in storage: NSTextStorage) {
        let text = storage.string as NSString
        for index in [lineRange.location - 1, NSMaxRange(lineRange) - 1, NSMaxRange(lineRange)] where index >= 0 && index < text.length {
            let unit = text.character(at: index)
            if unit == 10 || unit == 13 {
                storage.removeAttribute(softLineBreakAttributeKey, range: NSRange(location: index, length: 1))
            }
        }
    }

    static func strippedLineContentRange(nsString: NSString, lineRange: NSRange) -> NSRange {
        var contentRange = lineRange
        while contentRange.length > 0 {
            let lastChar = nsString.character(at: contentRange.location + contentRange.length - 1)
            if lastChar == 10 || lastChar == 13 {
                contentRange.length -= 1
            } else {
                break
            }
        }
        return contentRange
    }

    static func isLineActive(lineRange: NSRange, activeLineRange: NSRange, selectedRange: NSRange) -> Bool {
        NSIntersectionRange(lineRange, activeLineRange).length > 0
            || (selectedRange.location == lineRange.location + lineRange.length && lineRange.location == activeLineRange.location)
    }
}
