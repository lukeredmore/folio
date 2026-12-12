import AppKit
import FolioEngineFFI
import Foundation

extension MarkdownStylePass {

    // MARK: - Source Code Mode & Block Dispatch

    func paintSourceCodeRegion(in window: ClosedRange<Int>) {
        syntax.forEachBlock(in: window) { block in
            switch block.kind {
            case FFI.blockFencedCode:
                let lo = max(Int(block.start_line), window.lowerBound)
                let hi = min(Int(block.end_line), window.upperBound)
                guard lo <= hi else { return }
                for ln in lo...hi {
                    let idx = ln - window.lowerBound
                    guard !windowLines[idx].isOverMaxLen else { continue }
                    windowLines[idx].isHandled = true
                    let cr = windowLines[idx].contentRange
                    let dim = windowLines[idx].effectiveDim
                    storage.addAttribute(Styler.noSpellCheckAttributeKey, value: true, range: cr)
                    if dim < 1.0 {
                        storage.addAttribute(.foregroundColor, value: baseColor.withAlphaComponent(dim), range: cr)
                    }
                }
            case FFI.blockAtxHeading:
                let ln = Int(block.start_line)
                guard let idx = windowIndex(for: ln), !windowLines[idx].isOverMaxLen else { return }
                windowLines[idx].isHandled = true
                let cr = windowLines[idx].contentRange
                let dim = windowLines[idx].effectiveDim
                let level = min(6, max(1, Int(block.level)))
                let title = syntax.string(block.primary_text)
                if !title.isEmpty {
                    headings.append(
                        OutlineHeading(
                            level: level,
                            title: title,
                            characterLocation: cr.location,
                            lineNumber: ln
                        )
                    )
                }
                storage.addAttribute(
                    .foregroundColor,
                    value: theme.headingNSColor.withAlphaComponent(dim),
                    range: cr
                )
                storage.addAttribute(
                    .font,
                    value: NSFont.monospacedSystemFont(ofSize: effectiveBaseSize, weight: .bold),
                    range: cr
                )
            default:
                break
            }
        }

        for i in windowLines.indices where !windowLines[i].isOverMaxLen && !windowLines[i].isHandled {
            let dim = windowLines[i].effectiveDim
            if dim < 1.0 {
                storage.addAttribute(
                    .foregroundColor,
                    value: baseColor.withAlphaComponent(dim),
                    range: windowLines[i].contentRange
                )
            }
        }
    }

    func paintBlocks(in window: ClosedRange<Int>) {
        syntax.forEachBlock(in: window) { block in
            let inBlockquote = (block.flags & FFI.blockFlagInBlockquote) != 0
            if inBlockquote {
                if block.kind == FFI.blockListItemLine,
                    (block.flags & FFI.blockFlagIsTask) != 0,
                    let boxRange = MarkdownParsedDocument.nsRange(block.range_d),
                    boxRange.length > 0
                {
                    let isChecked = (block.flags & FFI.blockFlagIsChecked) != 0
                    storage.addAttribute(
                        HybridMarkdownTextView.taskCheckboxStateAttributeKey,
                        value: isChecked,
                        range: boxRange
                    )
                }
                return
            }

            if (block.flags & FFI.blockFlagHtmlBlockFallback) != 0 {
                if let idx = windowIndex(for: Int(block.start_line)), windowLines[idx].isRenderedHtmlBlock {
                    return
                }
            }

            switch block.kind {
            case FFI.blockFencedCode:
                paintFencedCodeBlock(block, in: window)
            case FFI.blockIndentedCode:
                paintIndentedCodeBlock(block, in: window)
            case FFI.blockDisplayMath:
                paintDisplayMathBlock(block, in: window)
            case FFI.blockRawSvg:
                paintRawSvgBlock(block, in: window)
            case FFI.blockHtml:
                paintHtmlBlock(block, in: window)
            case FFI.blockThematicBreak:
                paintHorizontalRuleBlock(block)
            case FFI.blockAtxHeading:
                paintAtxHeadingBlock(block)
            case FFI.blockSetextHeading:
                paintSetextHeadingBlock(block, in: window)
            case FFI.blockBlockquoteLine:
                paintBlockquoteLineBlock(block)
            case FFI.blockListItemLine:
                paintListItemLineBlock(block)
            case FFI.blockLinkRefDef:
                paintLinkReferenceDefinitionBlock(block)
            case FFI.blockParagraphLine:
                paintParagraphLineBlock(block)
            case FFI.blockTable:
                paintTableBlock(block, in: window)
            default:
                break
            }
        }
    }

    func paintUnhandledLines() {
        for i in windowLines.indices where !windowLines[i].isOverMaxLen && !windowLines[i].isHandled {
            let state = windowLines[i]
            if state.isBlank {
                styleBlankLine(
                    lineRange: state.lineRange,
                    contentRange: state.contentRange,
                    isActiveLine: state.effectiveActive
                )
            } else if state.effectiveDim < 1.0 {
                storage.addAttribute(
                    .foregroundColor,
                    value: baseColor.withAlphaComponent(state.effectiveDim),
                    range: state.contentRange
                )
            }
            windowLines[i].isHandled = true
        }
    }

    // MARK: - Fenced & Indented Code Blocks

    static func listTextIndent(nestLevel: Int, isOrdered: Bool, isTask: Bool) -> CGFloat {
        let baseIndent: CGFloat = 10.0 + CGFloat(nestLevel) * 18.0
        if isTask {
            return baseIndent + 26.0
        }
        return baseIndent + (isOrdered ? 22.0 : 16.0)
    }

    private func paintFencedCodeBlock(_ block: OTMarkdownBlockRecord, in window: ClosedRange<Int>) {
        guard let fullBlockRange = MarkdownParsedDocument.nsRange(block.full_range) else { return }
        let subs = syntax.subLinesSlice(first: block.child_first, count: block.child_count)
        guard !subs.isEmpty else { return }

        let lang = syntax.string(block.primary_text)
        let lowerLang = lang.lowercased()
        let hasClosing = (block.flags & FFI.blockFlagHasClosingDelim) != 0
        let hasListContainer = (block.flags & FFI.blockFlagHasListContainer) != 0

        if prettyMode && !hasListContainer && (lowerLang == "mermaid" || lowerLang == "svg") && hasClosing && subs.count >= 3 {
            let bodySource = syntax.string(block.secondary_text)
            let isDiagramActive =
                subs.contains(where: { isDocumentLineActive(Int($0.line_number)) })
                || NSIntersectionRange(fullBlockRange, selectedRange).length > 0
            if !isDiagramActive && !bodySource.isEmpty {
                markLinesHandled(Int(block.start_line), Int(block.end_line))
                let blockDim: CGFloat = focusMode ? 0.30 : 1.0
                storage.addAttribute(Styler.noSpellCheckAttributeKey, value: true, range: fullBlockRange)
                let diagramImg = DiagramImageRenderer.shared.image(
                    for: DiagramImageRenderer.Key(
                        kind: lowerLang == "mermaid" ? .mermaid(isDark: theme.isDark) : .svg,
                        source: bodySource
                    )
                )
                let availW = max(200.0, effectiveContainerWidth - 32.0)
                let totalCardHeight: CGFloat
                if let img = diagramImg, img.size.width > 0, img.size.height > 0 {
                    let scale = min(1.0, availW / img.size.width)
                    let naturalH = round(img.size.height * scale) + 28.0
                    totalCardHeight = min(640.0, max(96.0, naturalH))
                } else {
                    totalCardHeight = lowerLang == "mermaid" ? 220.0 : 190.0
                }
                let perLineHeight = max(6.0, round(totalCardHeight / CGFloat(subs.count)))
                let lineRanges = subs.compactMap { MarkdownParsedDocument.nsRange($0.line_range) }
                collapseCardSourceLines(
                    lineRanges: lineRanges,
                    lineHeights: Array(repeating: perLineHeight, count: lineRanges.count),
                    minFontSize: 4.0,
                    fontScale: 0.6,
                    centered: true,
                    clipLines: false,
                    trailingSpacing: max(6.0, typography.paragraphSpacing * 0.55)
                )
                let kind: BlockDecorationKind =
                    lowerLang == "mermaid"
                    ? .mermaidBlockRendered(mermaidSource: bodySource, fullBlockRange: fullBlockRange, dimFactor: blockDim)
                    : .svgBlockRendered(svgSource: bodySource, fullBlockRange: fullBlockRange, dimFactor: blockDim)
                decorations.lines.append(LineDecoration(lineRange: fullBlockRange, kind: kind))
                return
            }
        }

        if prettyMode && !hasListContainer && lowerLang == "carousel" && hasClosing && subs.count >= 3 {
            let bodySource = syntax.string(block.secondary_text)
            let isCarouselActive =
                subs.contains(where: { isDocumentLineActive(Int($0.line_number)) })
                || NSIntersectionRange(fullBlockRange, selectedRange).length > 0
            let slides = CarouselSlideParser.splitSlides(from: bodySource)
            if !isCarouselActive && !slides.isEmpty {
                markLinesHandled(Int(block.start_line), Int(block.end_line))
                let blockDim: CGFloat = focusMode ? 0.30 : 1.0
                storage.addAttribute(Styler.noSpellCheckAttributeKey, value: true, range: fullBlockRange)
                let availW = max(220.0, effectiveContainerWidth - 8.0)
                let totalCardHeight = CarouselSlideParser.estimateCardHeight(
                    slides: slides,
                    availableWidth: availW,
                    baseDirectoryURL: baseDirectoryURL,
                    isDark: theme.isDark,
                    baseFontSize: effectiveBaseSize
                )
                let perLineHeight = max(6.0, round(totalCardHeight / CGFloat(subs.count)))
                let lineRanges = subs.compactMap { MarkdownParsedDocument.nsRange($0.line_range) }
                collapseCardSourceLines(
                    lineRanges: lineRanges,
                    lineHeights: Array(repeating: perLineHeight, count: lineRanges.count),
                    minFontSize: 4.0,
                    fontScale: 0.6,
                    centered: true,
                    clipLines: false,
                    trailingSpacing: max(6.0, typography.paragraphSpacing * 0.55)
                )
                decorations.lines.append(
                    LineDecoration(
                        lineRange: fullBlockRange,
                        kind: .carouselBlockRendered(
                            slides: slides,
                            fullBlockRange: fullBlockRange,
                            baseDirectoryURL: baseDirectoryURL,
                            dimFactor: blockDim
                        )
                    ))
                return
            }
        }

        let listIndent: CGFloat =
            hasListContainer
            ? Self.listTextIndent(
                nestLevel: Int(block.level),
                isOrdered: (block.flags & FFI.blockFlagIsOrdered) != 0,
                isTask: (block.flags & FFI.blockFlagIsTask) != 0
            )
            : 0.0
        let container = Styler.CodeFenceContainer(
            strippedSpaces: Int(block.aux_u16),
            indent: listIndent
        )

        for sub in subs {
            let ln = Int(sub.line_number)
            guard let wIdx = windowIndex(for: ln), !windowLines[wIdx].isOverMaxLen else { continue }
            windowLines[wIdx].isHandled = true
            let lr = windowLines[wIdx].lineRange
            let cr = windowLines[wIdx].contentRange
            let active = windowLines[wIdx].effectiveActive
            let dim = windowLines[wIdx].effectiveDim
            let leadingSpaces = Int(sub.aux_u16)

            switch sub.role {
            case FFI.sublineFenceOpen:
                styleCodeFenceDelimiterLine(
                    lineRange: lr,
                    contentRange: cr,
                    leadingSpaces: leadingSpaces,
                    container: container,
                    isClosing: false,
                    isActiveLine: active,
                    dimFactor: dim
                )
                decorations.lines.append(LineDecoration(lineRange: lr, kind: .codeFenceStart(language: lang)))
            case FFI.sublineFenceClose:
                styleCodeFenceDelimiterLine(
                    lineRange: lr,
                    contentRange: cr,
                    leadingSpaces: leadingSpaces,
                    container: container,
                    isClosing: true,
                    isActiveLine: active,
                    dimFactor: dim
                )
                decorations.lines.append(LineDecoration(lineRange: lr, kind: .codeFenceEnd))
            default:
                styleCodeFenceBodyLine(
                    lineRange: lr,
                    contentRange: cr,
                    leadingSpaces: leadingSpaces,
                    container: container,
                    language: lowerLang,
                    dimFactor: dim
                )
            }
        }
    }

    private func paintIndentedCodeBlock(_ block: OTMarkdownBlockRecord, in window: ClosedRange<Int>) {
        let subs = syntax.subLinesSlice(first: block.child_first, count: block.child_count)
        for sub in subs {
            let ln = Int(sub.line_number)
            guard let wIdx = windowIndex(for: ln) else { continue }
            let state = windowLines[wIdx]
            guard !state.isOverMaxLen, !state.isBlank || state.hasCodeIndent else { continue }
            windowLines[wIdx].isHandled = true
            styleCodeFenceBodyLine(
                lineRange: state.lineRange,
                contentRange: state.contentRange,
                leadingSpaces: 0,
                language: nil,
                dimFactor: state.effectiveDim
            )
        }
    }

    func styleCodeFenceDelimiterLine(
        lineRange: NSRange,
        contentRange: NSRange,
        leadingSpaces: Int,
        container: Styler.CodeFenceContainer,
        isClosing: Bool,
        isActiveLine: Bool,
        dimFactor: CGFloat
    ) {
        let codeMono = theme.codeFont(size: effectiveBaseSize * 0.88)
        let fenceRowHeight: CGFloat = 23.0
        let fencePara = NSMutableParagraphStyle()
        fencePara.lineSpacing = 0.0
        fencePara.paragraphSpacingBefore = 0.0
        fencePara.paragraphSpacing = isClosing ? max(4.0, typography.paragraphSpacing * 0.55) : 0.0
        let fenceIndent = codeFenceContainerLayout(
            contentRange: contentRange,
            leadingSpaces: leadingSpaces,
            container: container,
            font: codeMono
        )
        fencePara.firstLineHeadIndent = fenceIndent.first
        fencePara.headIndent = fenceIndent.wrapped
        fencePara.minimumLineHeight = fenceRowHeight
        fencePara.maximumLineHeight = fenceRowHeight
        fencePara.tailIndent = effectiveContainerWidth

        storage.addAttributes(
            [
                .font: codeMono,
                .foregroundColor: theme.markdownTokenNSColor.withAlphaComponent(isActiveLine ? 0.9 : 0.45 * dimFactor),
                .paragraphStyle: fencePara,
                .baselineOffset: 0.0,
                .kern: 0.0,
                Styler.noSpellCheckAttributeKey: true
            ],
            range: lineRange
        )
        Styler.collapseWhitespaceRange(in: storage, range: fenceIndent.collapsed)
    }

    func styleCodeFenceBodyLine(
        lineRange: NSRange,
        contentRange: NSRange,
        leadingSpaces: Int,
        container: Styler.CodeFenceContainer = Styler.CodeFenceContainer(),
        language: String?,
        dimFactor: CGFloat
    ) {
        decorations.lines.append(LineDecoration(lineRange: lineRange, kind: .codeFenceBody))
        let codeMono = theme.codeFont(size: effectiveBaseSize * 0.90)
        let bodyRowHeight: CGFloat = 22.0
        let codePara = NSMutableParagraphStyle()
        codePara.lineSpacing = 0.0
        codePara.paragraphSpacingBefore = 0.0
        codePara.paragraphSpacing = 0.0
        let bodyIndent = codeFenceContainerLayout(
            contentRange: contentRange,
            leadingSpaces: leadingSpaces,
            container: container,
            font: codeMono
        )
        codePara.firstLineHeadIndent = bodyIndent.first
        codePara.headIndent = bodyIndent.wrapped
        codePara.minimumLineHeight = bodyRowHeight
        codePara.maximumLineHeight = bodyRowHeight
        codePara.tailIndent = effectiveContainerWidth

        storage.addAttributes(
            [
                .font: codeMono,
                .foregroundColor: theme.textNSColor.withAlphaComponent(dimFactor),
                .paragraphStyle: codePara,
                .baselineOffset: 0.0,
                .kern: 0.0,
                Styler.noSpellCheckAttributeKey: true
            ],
            range: lineRange
        )

        if let language, !language.isEmpty {
            Styler.highlightCodeLine(
                in: storage,
                string: string,
                range: contentRange,
                language: language,
                theme: theme,
                dimFactor: dimFactor
            )
        }
        Styler.collapseWhitespaceRange(in: storage, range: bodyIndent.collapsed)
    }

    private func codeFenceContainerLayout(
        contentRange: NSRange,
        leadingSpaces: Int,
        container: Styler.CodeFenceContainer,
        font: NSFont
    ) -> (first: CGFloat, wrapped: CGFloat, collapsed: NSRange) {
        let clampedLeading = min(leadingSpaces, contentRange.length)
        let stripped = min(clampedLeading, container.strippedSpaces)
        let first = 14.0 + container.indent
        let spaceWidth = (" " as NSString).size(withAttributes: [.font: font]).width
        let wrapped = first + min(CGFloat(clampedLeading - stripped) * spaceWidth, 160.0)
        return (first, wrapped, NSRange(location: contentRange.location, length: stripped))
    }

    func styleBlankLine(
        lineRange: NSRange,
        contentRange: NSRange,
        isActiveLine: Bool
    ) {
        let blankPara = NSMutableParagraphStyle()
        let blankH = round(effectiveBaseSize * (isActiveLine ? 1.15 : 0.55))
        blankPara.minimumLineHeight = blankH
        blankPara.maximumLineHeight = blankH
        blankPara.lineSpacing = 0.0
        blankPara.paragraphSpacing = 0.0
        blankPara.paragraphSpacingBefore = 0.0
        blankPara.tailIndent = effectiveContainerWidth
        storage.addAttributes(
            [
                .paragraphStyle: blankPara,
                .kern: 0.0
            ],
            range: lineRange
        )
        if !isActiveLine && contentRange.length > 0 {
            Styler.collapseWhitespaceRange(in: storage, range: contentRange)
        }
    }

    // MARK: - Display Math, Raw SVG, and HTML Blocks

    private func paintDisplayMathBlock(_ block: OTMarkdownBlockRecord, in window: ClosedRange<Int>) {
        guard let fullBlockRange = MarkdownParsedDocument.nsRange(block.full_range) else { return }
        let subs = syntax.subLinesSlice(first: block.child_first, count: block.child_count)
        guard !subs.isEmpty else { return }
        markLinesHandled(Int(block.start_line), Int(block.end_line))

        let isMathBlockActive =
            subs.contains(where: { isDocumentLineActive(Int($0.line_number)) })
            || NSIntersectionRange(fullBlockRange, selectedRange).length > 0
        let blockDim: CGFloat = (focusMode && !isMathBlockActive) ? 0.30 : 1.0
        storage.addAttribute(Styler.noSpellCheckAttributeKey, value: true, range: fullBlockRange)

        for sub in subs {
            guard let lr = MarkdownParsedDocument.nsRange(sub.line_range) else { continue }
            let kind: BlockDecorationKind
            switch sub.role {
            case FFI.sublineMathOpen:
                kind = .mathBlockStart(isActive: isMathBlockActive)
            case FFI.sublineMathClose:
                kind = .mathBlockEnd(isActive: isMathBlockActive)
            default:
                kind = .mathBlockBody(isActive: isMathBlockActive)
            }
            decorations.lines.append(LineDecoration(lineRange: lr, kind: kind))
        }

        let combinedLatex = syntax.string(block.primary_text)
        if isMathBlockActive {
            let mathMono = theme.codeFont(size: effectiveBaseSize * 0.92)
            for sub in subs {
                guard let lr = MarkdownParsedDocument.nsRange(sub.line_range),
                    let cr = MarkdownParsedDocument.nsRange(sub.content_range)
                else { continue }
                let mathPara = NSMutableParagraphStyle()
                mathPara.lineSpacing = 3.5
                mathPara.paragraphSpacing = 2.0
                mathPara.firstLineHeadIndent = 14.0
                mathPara.headIndent = 14.0
                mathPara.tailIndent = effectiveContainerWidth
                storage.addAttributes(
                    [
                        .font: mathMono,
                        .foregroundColor: theme.textNSColor,
                        .paragraphStyle: mathPara,
                        .kern: 0.0
                    ],
                    range: lr
                )
                if sub.role == FFI.sublineMathSingle
                    || sub.role == FFI.sublineMathOpen
                    || sub.role == FFI.sublineMathClose
                {
                    storage.addAttribute(.foregroundColor, value: theme.linkNSColor.withAlphaComponent(0.9), range: cr)
                } else {
                    Styler.highlightLaTeXSource(in: storage, range: cr, theme: theme, dimFactor: 1.0)
                }
            }
        } else {
            let mathBox = LaTeXMathRenderer.layoutLatex(
                combinedLatex,
                baseFontSize: effectiveBaseSize,
                isDisplayStyle: true
            )
            let totalCardHeight: CGFloat
            if mathBox.width == 0 && LaTeXMacroExpander.isStandaloneMacroDefinitionBlock(combinedLatex) {
                totalCardHeight = 26.0
            } else {
                let naturalHeight = ceil(mathBox.totalHeight) + 20.0
                let minBlockHeight = max(effectiveBaseSize * 2.1, 36.0)
                totalCardHeight = max(minBlockHeight, naturalHeight)
            }
            let lineRanges = subs.compactMap { MarkdownParsedDocument.nsRange($0.line_range) }
            let perLineHeight = max(6.0, ceil(totalCardHeight / CGFloat(max(1, lineRanges.count))))
            collapseCardSourceLines(
                lineRanges: lineRanges,
                lineHeights: Array(repeating: perLineHeight, count: lineRanges.count),
                minFontSize: 4.0,
                fontScale: 0.55,
                centered: true,
                clipLines: true,
                trailingSpacing: 0.0
            )
            if !combinedLatex.isEmpty {
                decorations.lines.append(
                    LineDecoration(
                        lineRange: fullBlockRange,
                        kind: .mathBlockRendered(latex: combinedLatex, fullBlockRange: fullBlockRange, dimFactor: blockDim)
                    )
                )
            }
        }
    }

    private func paintRawSvgBlock(_ block: OTMarkdownBlockRecord, in window: ClosedRange<Int>) {
        guard let fullBlockRange = MarkdownParsedDocument.nsRange(block.full_range) else { return }
        let subs = syntax.subLinesSlice(first: block.child_first, count: block.child_count)
        guard !subs.isEmpty else { return }
        markLinesHandled(Int(block.start_line), Int(block.end_line))

        storage.addAttribute(Styler.noSpellCheckAttributeKey, value: true, range: fullBlockRange)
        let isSVGBlockActive =
            subs.contains(where: { isDocumentLineActive(Int($0.line_number)) })
            || NSIntersectionRange(fullBlockRange, selectedRange).length > 0
        let blockDim: CGFloat = (focusMode && !isSVGBlockActive) ? 0.30 : 1.0
        let combinedSVG = syntax.string(block.primary_text)

        if prettyMode && !isSVGBlockActive && !combinedSVG.isEmpty {
            let svgImg = DiagramImageRenderer.shared.image(for: DiagramImageRenderer.Key(kind: .svg, source: combinedSVG))
            let availW = max(200.0, effectiveContainerWidth - 32.0)
            let totalCardHeight: CGFloat
            if let img = svgImg, img.size.width > 0, img.size.height > 0 {
                let scale = min(1.0, availW / img.size.width)
                let naturalH = round(img.size.height * scale) + 28.0
                totalCardHeight = min(640.0, max(96.0, naturalH))
            } else {
                totalCardHeight = 190.0
            }
            let lineRanges = subs.compactMap { MarkdownParsedDocument.nsRange($0.line_range) }
            let perLineHeight = max(6.0, round(totalCardHeight / CGFloat(max(1, lineRanges.count))))
            collapseCardSourceLines(
                lineRanges: lineRanges,
                lineHeights: Array(repeating: perLineHeight, count: lineRanges.count),
                minFontSize: 4.0,
                fontScale: 0.6,
                centered: true,
                clipLines: false,
                trailingSpacing: max(6.0, typography.paragraphSpacing * 0.55)
            )
            decorations.lines.append(
                LineDecoration(
                    lineRange: fullBlockRange,
                    kind: .svgBlockRendered(svgSource: combinedSVG, fullBlockRange: fullBlockRange, dimFactor: blockDim)
                )
            )
        } else {
            let markupLines = subs.compactMap { sub -> (lineRange: NSRange, contentRange: NSRange)? in
                guard let lr = MarkdownParsedDocument.nsRange(sub.line_range),
                    let cr = MarkdownParsedDocument.nsRange(sub.content_range)
                else { return nil }
                return (lr, cr)
            }
            styleActiveMarkupLines(markupLines, language: "svg", dimFactor: blockDim)
        }
    }

    private func paintHtmlBlock(_ block: OTMarkdownBlockRecord, in window: ClosedRange<Int>) {
        guard prettyMode,
            (block.flags & FFI.blockFlagRendersInWebView) != 0,
            let fullBlockRange = MarkdownParsedDocument.nsRange(block.full_range),
            let sourceRange = MarkdownParsedDocument.nsRange(block.content_range)
        else {
            return
        }
        let subs = syntax.subLinesSlice(first: block.child_first, count: block.child_count)
        guard !subs.isEmpty else { return }

        let lo = max(Int(block.start_line), window.lowerBound)
        let hi = min(Int(block.end_line), window.upperBound)
        if lo <= hi {
            for ln in lo...hi {
                let idx = ln - window.lowerBound
                windowLines[idx].isHandled = true
                windowLines[idx].isRenderedHtmlBlock = true
            }
        }

        storage.addAttribute(Styler.noSpellCheckAttributeKey, value: true, range: fullBlockRange)
        let isBlockActive =
            subs.contains(where: { isDocumentLineActive(Int($0.line_number)) })
            || NSIntersectionRange(fullBlockRange, selectedRange).length > 0
        let blockDim: CGFloat = (focusMode && !isBlockActive) ? 0.30 : 1.0

        if isBlockActive {
            let markupLines = subs.compactMap { sub -> (lineRange: NSRange, contentRange: NSRange)? in
                guard let lr = MarkdownParsedDocument.nsRange(sub.line_range),
                    let cr = MarkdownParsedDocument.nsRange(sub.content_range)
                else { return nil }
                return (lr, cr)
            }
            styleActiveMarkupLines(markupLines, language: "html", dimFactor: 1.0)
            return
        }

        let source = nsString.substring(with: sourceRange)
        let lineRanges = subs.compactMap { MarkdownParsedDocument.nsRange($0.line_range) }
        let style = HTMLBlockPageStyle(theme: theme, typography: typography)
        let key = HTMLBlockLayoutCache.key(source: source, width: effectiveContainerWidth, style: style)
        let blockHeight =
            HTMLBlockLayoutCache.shared.height(for: key)
            ?? HTMLBlockLayoutCache.estimatedHeight(
                lineCount: lineRanges.count,
                fontSize: effectiveBaseSize,
                lineHeight: style.lineHeight
            )
        let lineHeights = Styler.hiddenLineHeights(totalHeight: blockHeight, lineCount: lineRanges.count)
        collapseCardSourceLines(
            lineRanges: lineRanges,
            lineHeights: lineHeights,
            minFontSize: 1.0,
            fontScale: 0.5,
            centered: false,
            clipLines: true,
            trailingSpacing: max(6.0, typography.paragraphSpacing * 0.65)
        )
        decorations.lines.append(
            LineDecoration(
                lineRange: fullBlockRange,
                kind: .htmlBlockRendered(
                    htmlSource: source,
                    fullBlockRange: fullBlockRange,
                    layoutWidth: effectiveContainerWidth,
                    dimFactor: blockDim
                )
            )
        )
    }

    private func collapseCardSourceLines(
        lineRanges: [NSRange],
        lineHeights: [CGFloat],
        minFontSize: CGFloat,
        fontScale: CGFloat,
        centered: Bool,
        clipLines: Bool,
        trailingSpacing: CGFloat
    ) {
        for (index, lineRange) in lineRanges.enumerated() {
            let lineHeight = lineHeights[index]
            let para = NSMutableParagraphStyle()
            if centered { para.alignment = .center }
            para.lineSpacing = 0.0
            para.paragraphSpacingBefore = 0.0
            para.paragraphSpacing = index == lineRanges.count - 1 ? trailingSpacing : 0.0
            para.minimumLineHeight = lineHeight
            para.maximumLineHeight = lineHeight
            if clipLines { para.lineBreakMode = .byClipping }
            para.tailIndent = effectiveContainerWidth
            storage.addAttributes(
                [
                    .font: theme.bodyFont(size: min(effectiveBaseSize, max(minFontSize, lineHeight * fontScale))),
                    .foregroundColor: NSColor.clear,
                    .paragraphStyle: para,
                    .kern: 0.0
                ],
                range: lineRange
            )
        }
    }

    private func styleActiveMarkupLines(
        _ lines: [(lineRange: NSRange, contentRange: NSRange)],
        language: String,
        dimFactor: CGFloat
    ) {
        let codeMono = theme.codeFont(size: effectiveBaseSize * 0.90)
        for line in lines {
            decorations.lines.append(LineDecoration(lineRange: line.lineRange, kind: .codeFenceBody))
            let codePara = NSMutableParagraphStyle()
            codePara.lineSpacing = 2.0
            codePara.paragraphSpacing = 1.0
            codePara.firstLineHeadIndent = 14.0
            codePara.headIndent = 14.0
            codePara.tailIndent = effectiveContainerWidth
            storage.addAttributes(
                [
                    .font: codeMono,
                    .foregroundColor: theme.textNSColor.withAlphaComponent(dimFactor),
                    .paragraphStyle: codePara,
                    .kern: 0.0
                ],
                range: line.lineRange
            )
            guard line.contentRange.length <= MarkdownLiveStyler.maxStyledLineLength else { continue }
            Styler.highlightCodeLine(
                in: storage,
                string: string,
                range: line.contentRange,
                language: language,
                theme: theme,
                dimFactor: dimFactor
            )
        }
    }

    // MARK: - Headings, Rules, Blockquotes, Lists, Link Refs, and Paragraphs

    private func paintHorizontalRuleBlock(_ block: OTMarkdownBlockRecord) {
        let ln = Int(block.start_line)
        guard let idx = windowIndex(for: ln), !windowLines[idx].isOverMaxLen else { return }
        windowLines[idx].isHandled = true
        let state = windowLines[idx]

        decorations.lines.append(LineDecoration(lineRange: state.lineRange, kind: .horizontalRule))
        let hrPara = NSMutableParagraphStyle()
        hrPara.minimumLineHeight = 28.0
        hrPara.maximumLineHeight = 28.0
        hrPara.paragraphSpacingBefore = 6.0 * typography.headingSpacingScale
        hrPara.paragraphSpacing = 6.0 * typography.headingSpacingScale
        hrPara.tailIndent = effectiveContainerWidth
        storage.addAttribute(.paragraphStyle, value: hrPara, range: state.lineRange)
        Styler.styleSyntaxToken(
            in: storage,
            range: state.contentRange,
            isActiveLine: state.effectiveActive,
            theme: theme,
            dimFactor: state.effectiveDim
        )
    }

    private func paintAtxHeadingBlock(_ block: OTMarkdownBlockRecord) {
        let ln = Int(block.start_line)
        guard let idx = windowIndex(for: ln), !windowLines[idx].isOverMaxLen else { return }
        let state = windowLines[idx]
        let level = min(6, max(1, Int(block.level)))
        let titleText = syntax.string(block.primary_text)

        if !titleText.isEmpty {
            headings.append(
                OutlineHeading(
                    level: level,
                    title: titleText,
                    characterLocation: state.contentRange.location,
                    lineNumber: ln
                )
            )
        }

        let hFont = theme.headingFont(level: level, scale: typography.fontSizeScale)
        windowLines[idx].isHandled = true
        windowLines[idx].baseFont = hFont

        let hScale = typography.headingSpacingScale
        let hPara = NSMutableParagraphStyle()
        hPara.lineHeightMultiple = max(1.10, typography.lineHeightMultiple * 0.90)
        hPara.lineSpacing = max(1.5, typography.lineSpacing * 0.5)
        hPara.tailIndent = effectiveContainerWidth
        switch level {
        case 1:
            hPara.paragraphSpacingBefore = 12.0 * hScale
            hPara.paragraphSpacing = (typography.showHeadingUnderlines ? 14.0 : 8.0) * hScale
        case 2:
            hPara.paragraphSpacingBefore = 10.0 * hScale
            hPara.paragraphSpacing = (typography.showHeadingUnderlines ? 12.0 : 7.0) * hScale
        case 3:
            hPara.paragraphSpacingBefore = 8.0 * hScale
            hPara.paragraphSpacing = 6.0 * hScale
        default:
            hPara.paragraphSpacingBefore = 6.0 * hScale
            hPara.paragraphSpacing = 4.0 * hScale
        }

        storage.addAttributes(
            [
                .font: hFont,
                .foregroundColor: theme.headingNSColor.withAlphaComponent(state.effectiveDim),
                .paragraphStyle: hPara,
                .kern: typography.headingCharacterSpacing
            ],
            range: state.lineRange
        )

        if let prefixRange = MarkdownParsedDocument.nsRange(block.range_a), prefixRange.length > 0 {
            Styler.styleSyntaxToken(
                in: storage,
                range: prefixRange,
                isActiveLine: state.effectiveActive,
                theme: theme,
                dimFactor: state.effectiveDim
            )
        }
        if let closingRange = MarkdownParsedDocument.nsRange(block.range_c), closingRange.length > 0 {
            Styler.styleSyntaxToken(
                in: storage,
                range: closingRange,
                isActiveLine: state.effectiveActive,
                theme: theme,
                dimFactor: state.effectiveDim
            )
        }
        if level <= 2 && typography.showHeadingUnderlines {
            decorations.lines.append(LineDecoration(lineRange: state.lineRange, kind: .headingUnderline(level: level)))
        }
    }

    private func paintSetextHeadingBlock(_ block: OTMarkdownBlockRecord, in window: ClosedRange<Int>) {
        let titleSubs = syntax.subLinesSlice(first: block.child_first, count: block.child_count)
        guard !titleSubs.isEmpty,
            let underlineLR = MarkdownParsedDocument.nsRange(block.range_a),
            let underlineCR = MarkdownParsedDocument.nsRange(block.range_b)
        else { return }

        let underlineLn = Int(block.end_line)
        let level = min(2, max(1, Int(block.level)))
        let combinedActive =
            titleSubs.contains(where: { isDocumentLineActive(Int($0.line_number)) })
            || isDocumentLineActive(underlineLn)
        let setextDim: CGFloat = (focusMode && !combinedActive) ? 0.30 : 1.0

        let titleText = syntax.string(block.primary_text)
        if !titleText.isEmpty, let firstCR = MarkdownParsedDocument.nsRange(titleSubs[0].content_range) {
            headings.append(
                OutlineHeading(
                    level: level,
                    title: titleText,
                    characterLocation: firstCR.location,
                    lineNumber: Int(block.start_line)
                )
            )
        }

        let hFont = theme.headingFont(level: level, scale: typography.fontSizeScale)
        let hScale = typography.headingSpacingScale

        for (subIdx, sub) in titleSubs.enumerated() {
            let ln = Int(sub.line_number)
            guard let wIdx = windowIndex(for: ln), !windowLines[wIdx].isOverMaxLen else { continue }
            windowLines[wIdx].isHandled = true
            windowLines[wIdx].baseFont = hFont
            windowLines[wIdx].effectiveActive = combinedActive
            windowLines[wIdx].effectiveDim = setextDim

            let isFirst = subIdx == 0
            let isLast = subIdx == titleSubs.count - 1
            let hPara = NSMutableParagraphStyle()
            hPara.lineHeightMultiple = max(1.10, typography.lineHeightMultiple * 0.90)
            hPara.lineSpacing = max(1.5, typography.lineSpacing * 0.5)
            hPara.paragraphSpacingBefore = isFirst ? (level == 1 ? 12.0 : 10.0) * hScale : 0.0
            hPara.paragraphSpacing =
                isLast
                ? (typography.showHeadingUnderlines ? (level == 1 ? 14.0 : 12.0) : 8.0) * hScale
                : 0.0
            hPara.tailIndent = effectiveContainerWidth

            let lr = windowLines[wIdx].lineRange
            storage.addAttributes(
                [
                    .font: hFont,
                    .foregroundColor: theme.headingNSColor.withAlphaComponent(setextDim),
                    .paragraphStyle: hPara,
                    .kern: typography.headingCharacterSpacing
                ],
                range: lr
            )
            if isLast && typography.showHeadingUnderlines {
                decorations.lines.append(LineDecoration(lineRange: lr, kind: .headingUnderline(level: level)))
            }
        }

        if let uIdx = windowIndex(for: underlineLn), !windowLines[uIdx].isOverMaxLen {
            windowLines[uIdx].isHandled = true
            windowLines[uIdx].effectiveActive = combinedActive
            windowLines[uIdx].effectiveDim = setextDim

            let underlinePara = NSMutableParagraphStyle()
            underlinePara.lineSpacing = 0.0
            underlinePara.paragraphSpacing = 0.0
            underlinePara.paragraphSpacingBefore = 0.0
            underlinePara.minimumLineHeight = combinedActive ? 20.0 : 1.0
            underlinePara.maximumLineHeight = combinedActive ? 20.0 : 1.0
            underlinePara.tailIndent = effectiveContainerWidth
            storage.addAttribute(.paragraphStyle, value: underlinePara, range: underlineLR)
            Styler.styleSyntaxToken(
                in: storage,
                range: underlineCR,
                isActiveLine: combinedActive,
                theme: theme,
                dimFactor: setextDim
            )
        }
    }

    private func paintBlockquoteLineBlock(_ block: OTMarkdownBlockRecord) {
        let ln = Int(block.start_line)
        guard let idx = windowIndex(for: ln), !windowLines[idx].isOverMaxLen else { return }
        windowLines[idx].isHandled = true
        let state = windowLines[idx]
        let nestLevel = max(1, Int(block.level))

        decorations.lines.append(LineDecoration(lineRange: state.lineRange, kind: .blockquote(nestLevel: nestLevel)))

        let bqPara = NSMutableParagraphStyle()
        bqPara.firstLineHeadIndent = CGFloat(nestLevel) * 16.0
        bqPara.headIndent = CGFloat(nestLevel) * 16.0
        bqPara.lineHeightMultiple = typography.lineHeightMultiple
        bqPara.lineSpacing = max(1.0, typography.lineSpacing * 0.75)
        bqPara.paragraphSpacing = max(3.0, typography.paragraphSpacing * 0.45)
        bqPara.tailIndent = effectiveContainerWidth

        if block.aux_u16 > 0 {
            let hLevel = min(6, max(1, Int(block.aux_u16)))
            let bqFont = theme.headingFont(level: hLevel, scale: typography.fontSizeScale)
            let bqColor = theme.headingNSColor.withAlphaComponent(state.effectiveDim)
            windowLines[idx].baseFont = bqFont
            storage.addAttributes(
                [
                    .font: bqFont,
                    .foregroundColor: bqColor,
                    .paragraphStyle: bqPara,
                    .kern: typography.headingCharacterSpacing
                ],
                range: state.lineRange
            )
            if let innerPrefix = MarkdownParsedDocument.nsRange(block.range_c), innerPrefix.length > 0 {
                Styler.styleSyntaxToken(
                    in: storage,
                    range: innerPrefix,
                    isActiveLine: state.effectiveActive,
                    theme: theme,
                    dimFactor: state.effectiveDim
                )
            }
            if let innerClosing = MarkdownParsedDocument.nsRange(block.range_d), innerClosing.length > 0 {
                Styler.styleSyntaxToken(
                    in: storage,
                    range: innerClosing,
                    isActiveLine: state.effectiveActive,
                    theme: theme,
                    dimFactor: state.effectiveDim
                )
            }
        } else {
            let bqFont = theme.bodyFont(size: effectiveBaseSize, italic: theme.italicBlockquotes)
            let bqColor = theme.blockquoteTextNSColor.withAlphaComponent(state.effectiveDim)
            windowLines[idx].baseFont = bqFont
            windowLines[idx].isProseAligned = true
            storage.addAttributes(
                [
                    .font: bqFont,
                    .foregroundColor: bqColor,
                    .paragraphStyle: bqPara,
                    .kern: typography.characterSpacing
                ],
                range: state.lineRange
            )
        }

        if let markerRange = MarkdownParsedDocument.nsRange(block.range_a), markerRange.length > 0 {
            Styler.styleSyntaxToken(
                in: storage,
                range: markerRange,
                isActiveLine: state.effectiveActive,
                theme: theme,
                dimFactor: state.effectiveDim
            )
        }
    }

    private func paintListItemLineBlock(_ block: OTMarkdownBlockRecord) {
        let ln = Int(block.start_line)
        guard let idx = windowIndex(for: ln), !windowLines[idx].isOverMaxLen else { return }
        windowLines[idx].isHandled = true
        windowLines[idx].isProseAligned = true
        let state = windowLines[idx]

        guard let leadingWSRange = MarkdownParsedDocument.nsRange(block.range_a),
            let markerSymbolRange = MarkdownParsedDocument.nsRange(block.range_b),
            let postMarkerWSRange = MarkdownParsedDocument.nsRange(block.range_c),
            let bodyRange = MarkdownParsedDocument.nsRange(block.body_range)
        else { return }

        let nestLevel = Int(block.level)
        let isOrdered = (block.flags & FFI.blockFlagIsOrdered) != 0
        let isTask = (block.flags & FFI.blockFlagIsTask) != 0
        let isChecked = (block.flags & FFI.blockFlagIsChecked) != 0
        let isStarBullet = (block.flags & FFI.blockFlagStarBullet) != 0
        let isActiveLine = state.effectiveActive
        let dimFactor = state.effectiveDim

        if isTask, let boxRange = MarkdownParsedDocument.nsRange(block.range_d), boxRange.length > 0 {
            let spaceAfterBoxRange =
                MarkdownParsedDocument.nsRange(block.range_e)
                ?? NSRange(location: NSMaxRange(boxRange), length: 0)
            let baseIndent: CGFloat = 10.0 + CGFloat(nestLevel) * 18.0
            let textIndent: CGFloat = baseIndent + 26.0
            let bulletPrefixRange = NSRange(
                location: leadingWSRange.location,
                length: NSMaxRange(postMarkerWSRange) - leadingWSRange.location
            )
            Styler.styleSyntaxToken(
                in: storage,
                range: bulletPrefixRange,
                isActiveLine: isActiveLine,
                theme: theme,
                dimFactor: dimFactor
            )

            let boxFont = NSFont.monospacedSystemFont(ofSize: effectiveBaseSize * 0.92, weight: .bold)
            storage.addAttributes(
                [
                    .font: boxFont,
                    .foregroundColor: (isChecked ? theme.linkNSColor : theme.secondaryTextNSColor).withAlphaComponent(dimFactor),
                    .kern: 0.0,
                    HybridMarkdownTextView.taskCheckboxStateAttributeKey: isChecked
                ],
                range: boxRange
            )

            let syntaxFont = NSFont.monospacedSystemFont(ofSize: max(11.0, theme.baseFontSize * 0.85), weight: .regular)
            let activePrefixW =
                isActiveLine
                ? (nsString.substring(with: bulletPrefixRange) as NSString).size(withAttributes: [.font: syntaxFont]).width
                : 0.0

            let listPara = NSMutableParagraphStyle()
            listPara.firstLineHeadIndent = isActiveLine ? max(0.0, baseIndent - activePrefixW) : baseIndent
            listPara.headIndent = textIndent
            listPara.lineHeightMultiple = typography.lineHeightMultiple
            listPara.lineSpacing = max(1.0, typography.lineSpacing * 0.70)
            listPara.paragraphSpacing = max(2.5, typography.paragraphSpacing * 0.35)
            listPara.tailIndent = effectiveContainerWidth
            storage.addAttribute(.paragraphStyle, value: listPara, range: state.lineRange)

            let boxW = (nsString.substring(with: boxRange) as NSString).size(withAttributes: [.font: boxFont]).width
            if !isActiveLine && spaceAfterBoxRange.length > 0 {
                let desiredGap = max(4.0, (textIndent - baseIndent) - boxW)
                Styler.collapseWhitespaceRange(in: storage, range: spaceAfterBoxRange)
                storage.addAttribute(.kern, value: desiredGap, range: NSRange(location: spaceAfterBoxRange.location, length: 1))
            } else if isActiveLine && spaceAfterBoxRange.length > 0 {
                let spaceW = (nsString.substring(with: spaceAfterBoxRange) as NSString).size(withAttributes: [.font: baseFont]).width
                let extraKern = max(0.0, (textIndent - baseIndent) - boxW - spaceW)
                storage.addAttribute(.kern, value: extraKern, range: NSRange(location: NSMaxRange(spaceAfterBoxRange) - 1, length: 1))
            }

            if isChecked {
                storage.addAttributes(
                    [
                        .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                        .foregroundColor: theme.secondaryTextNSColor.withAlphaComponent(0.75 * dimFactor)
                    ],
                    range: bodyRange
                )
            } else if dimFactor < 1.0 {
                storage.addAttribute(.foregroundColor, value: baseColor.withAlphaComponent(dimFactor), range: bodyRange)
            }
            return
        }

        let baseIndent: CGFloat = 10.0 + CGFloat(nestLevel) * 18.0
        let markerAdvance: CGFloat = isOrdered ? 22.0 : 16.0
        let textIndent: CGFloat = baseIndent + markerAdvance

        let markerFont = theme.bodyFont(size: effectiveBaseSize, bold: true)
        let markerStr = nsString.substring(with: markerSymbolRange) as NSString
        let markerW = markerStr.size(withAttributes: [.font: markerFont]).width
        let leadW =
            isActiveLine && leadingWSRange.length > 0
            ? (nsString.substring(with: leadingWSRange) as NSString).size(withAttributes: [.font: markerFont]).width
            : 0.0

        let listPara = NSMutableParagraphStyle()
        listPara.firstLineHeadIndent = isActiveLine ? max(0.0, baseIndent - leadW) : baseIndent
        listPara.headIndent = textIndent
        listPara.lineHeightMultiple = typography.lineHeightMultiple
        listPara.lineSpacing = max(1.0, typography.lineSpacing * 0.70)
        listPara.paragraphSpacing = max(2.5, typography.paragraphSpacing * 0.35)
        listPara.tailIndent = effectiveContainerWidth
        storage.addAttribute(.paragraphStyle, value: listPara, range: state.lineRange)

        storage.addAttributes(
            [
                .font: markerFont,
                .foregroundColor: (!isActiveLine && !isOrdered)
                    ? NSColor.clear
                    : theme.linkNSColor.withAlphaComponent(dimFactor),
                .kern: 0.0
            ],
            range: markerSymbolRange
        )

        if !isActiveLine {
            if !isOrdered {
                decorations.lines.append(
                    LineDecoration(
                        lineRange: state.lineRange,
                        kind: .listBullet(range: markerSymbolRange, dimFactor: dimFactor)
                    )
                )
            }
            if leadingWSRange.length > 0 {
                Styler.collapseWhitespaceRange(in: storage, range: leadingWSRange)
            }
            if postMarkerWSRange.length > 0 {
                let desiredGap = max(4.0, markerAdvance - markerW)
                Styler.collapseWhitespaceRange(in: storage, range: postMarkerWSRange)
                storage.addAttribute(.kern, value: desiredGap, range: NSRange(location: postMarkerWSRange.location, length: 1))
            }
        } else {
            storage.addAttributes(
                [
                    .font: markerFont,
                    .foregroundColor: theme.linkNSColor.withAlphaComponent(dimFactor)
                ],
                range: NSRange(
                    location: leadingWSRange.location,
                    length: NSMaxRange(postMarkerWSRange) - leadingWSRange.location
                )
            )
            if !isOrdered && isStarBullet {
                storage.addAttribute(.baselineOffset, value: -effectiveBaseSize * 0.14, range: markerSymbolRange)
            }
            if postMarkerWSRange.length > 0 {
                let postW = (nsString.substring(with: postMarkerWSRange) as NSString).size(withAttributes: [.font: markerFont]).width
                let extraKern = max(0.0, markerAdvance - markerW - postW)
                storage.addAttribute(.kern, value: extraKern, range: NSRange(location: NSMaxRange(postMarkerWSRange) - 1, length: 1))
            }
        }

        if dimFactor < 1.0 {
            storage.addAttribute(.foregroundColor, value: baseColor.withAlphaComponent(dimFactor), range: bodyRange)
        }
    }

    private func paintLinkReferenceDefinitionBlock(_ block: OTMarkdownBlockRecord) {
        let startLn = Int(block.start_line)
        let endLn = Int(block.end_line)
        markLinesHandled(startLn, endLn)
        let isActive = (startLn...endLn).contains(where: { isDocumentLineActive($0) })
        let dimFactor: CGFloat = (focusMode && !isActive) ? 0.30 : 1.0
        let refFont = theme.codeFont(size: max(11.0, effectiveBaseSize * 0.86))

        if let prefixRange = MarkdownParsedDocument.nsRange(block.range_a), prefixRange.length > 0 {
            storage.addAttributes(
                [
                    .font: refFont,
                    .foregroundColor: theme.markdownTokenNSColor.withAlphaComponent((isActive ? 0.90 : 0.65) * dimFactor),
                    Styler.noSpellCheckAttributeKey: true
                ],
                range: prefixRange
            )
        }
        if let destRange = MarkdownParsedDocument.nsRange(block.range_b), destRange.length > 0 {
            storage.addAttributes(
                [
                    .font: refFont,
                    .foregroundColor: theme.linkNSColor.withAlphaComponent((isActive ? 0.95 : 0.75) * dimFactor),
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    Styler.noSpellCheckAttributeKey: true
                ],
                range: destRange
            )
        }
        if let titleRange = MarkdownParsedDocument.nsRange(block.range_c), titleRange.length > 0 {
            storage.addAttributes(
                [
                    .font: refFont,
                    .foregroundColor: theme.secondaryTextNSColor.withAlphaComponent((isActive ? 0.90 : 0.70) * dimFactor)
                ],
                range: titleRange
            )
        }
    }

    private func paintParagraphLineBlock(_ block: OTMarkdownBlockRecord) {
        let ln = Int(block.start_line)
        guard let idx = windowIndex(for: ln), !windowLines[idx].isOverMaxLen else { return }
        windowLines[idx].isHandled = true
        windowLines[idx].isProseAligned = true
        let state = windowLines[idx]
        let isActiveLine = state.effectiveActive
        let dimFactor = state.effectiveDim

        if (block.flags & FFI.blockFlagHasListContainer) != 0,
            block.aux_u16 >= 2,
            let leadRange = MarkdownParsedDocument.nsRange(block.range_a)
        {
            let listIndent = Self.listTextIndent(
                nestLevel: Int(block.level),
                isOrdered: (block.flags & FFI.blockFlagIsOrdered) != 0,
                isTask: (block.flags & FFI.blockFlagIsTask) != 0
            )
            let leadW =
                isActiveLine && leadRange.length > 0
                ? (nsString.substring(with: leadRange) as NSString).size(withAttributes: [.font: baseFont]).width
                : 0.0
            if !isActiveLine && leadRange.length > 0 {
                Styler.collapseWhitespaceRange(in: storage, range: leadRange)
            }
            let contPara = NSMutableParagraphStyle()
            contPara.firstLineHeadIndent = isActiveLine ? max(0.0, listIndent - leadW) : listIndent
            contPara.headIndent = listIndent
            contPara.lineHeightMultiple = typography.lineHeightMultiple
            contPara.lineSpacing = max(1.0, typography.lineSpacing * 0.70)
            contPara.paragraphSpacing = max(2.5, typography.paragraphSpacing * 0.35)
            contPara.tailIndent = effectiveContainerWidth
            storage.addAttribute(.paragraphStyle, value: contPara, range: state.lineRange)
        }

        if dimFactor < 1.0 {
            storage.addAttribute(
                .foregroundColor,
                value: baseColor.withAlphaComponent(dimFactor),
                range: state.contentRange
            )
        }
    }

    func applyProseAlignment() {
        let alignment = parameters.textAlignment
        guard alignment != .natural && alignment != .left else { return }
        for state in windowLines where state.isProseAligned && state.lineRange.length > 0 {
            guard let style = storage.attribute(.paragraphStyle, at: state.lineRange.location, effectiveRange: nil) as? NSParagraphStyle,
                let mutable = style.mutableCopy() as? NSMutableParagraphStyle
            else { continue }
            mutable.alignment = alignment
            storage.addAttribute(.paragraphStyle, value: mutable, range: state.lineRange)
        }
    }
}

extension MarkdownLiveStyler {

    /// The end tag that closes a CommonMark type 1 HTML block (`<pre>`, `<script>`, `<style>`,
    /// `<textarea>`), which ends on the line with that tag rather than at a blank line.
    static func rawTextBlockClosingTag(firstLine: String) -> String? {
        let lower = firstLine.trimmingCharacters(in: .whitespaces).lowercased()
        for tag in ["pre", "script", "style", "textarea"] where lower.hasPrefix("<\(tag)") {
            let next = lower.dropFirst(tag.count + 1).first
            if next == nil || next == ">" || next?.isWhitespace == true {
                return "</\(tag)"
            }
        }
        return nil
    }

    /// Heights of the hidden source lines, which add up to `totalHeight` (each line is at
    /// least 2 points, so a short block with many source lines can come out taller).
    static func hiddenLineHeights(totalHeight: CGFloat, lineCount: Int) -> [CGFloat] {
        guard lineCount > 0 else { return [] }
        let minimum: CGFloat = 2.0
        let total = max(totalHeight, minimum * CGFloat(lineCount))
        let perLine = floor(total / CGFloat(lineCount))
        var heights = Array(repeating: perLine, count: lineCount)
        heights[lineCount - 1] = total - perLine * CGFloat(lineCount - 1)
        return heights
    }
}
