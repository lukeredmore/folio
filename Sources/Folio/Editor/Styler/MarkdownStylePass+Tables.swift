import AppKit
import FolioEngineFFI
import Foundation

extension MarkdownStylePass {

    // MARK: - Table Block Layout & Column Alignment

    func paintTableBlock(_ block: OTMarkdownBlockRecord, in window: ClosedRange<Int>) {
        let rows = syntax.tableRowsSlice(first: block.child_first, count: block.child_count)
        guard !rows.isEmpty else { return }

        let startLn = Int(block.start_line)
        let endLn = Int(block.end_line)
        let lo = max(startLn, window.lowerBound)
        let hi = min(endLn, window.upperBound)
        if lo <= hi {
            for ln in lo...hi {
                let idx = ln - window.lowerBound
                windowLines[idx].isHandled = true
                windowLines[idx].isTableLine = true
            }
        }

        let numCols = max(1, Int(block.level))
        let alignSpec = syntax.string(block.primary_text)
        var alignments = Array(repeating: TableColumnAlignment.left, count: numCols)
        for (cIdx, ch) in alignSpec.enumerated() where cIdx < numCols {
            switch ch {
            case "c": alignments[cIdx] = .center
            case "r": alignments[cIdx] = .right
            default: alignments[cIdx] = .left
            }
        }

        let tableWindow = max(1, startLn)...max(startLn, endLn)
        var inlinesByLine: [Int: [OTMarkdownInlineRecord]] = [:]
        syntax.forEachInline(in: tableWindow) { inl in
            guard (inl.flags & FFI.inlineFlagInTableCell) != 0 else { return }
            inlinesByLine[Int(inl.start_line), default: []].append(inl)
        }
        var whitespaceByLine: [Int: [OTMarkdownWhitespaceSpan]] = [:]
        syntax.forEachWhitespace(in: tableWindow) { ws in
            guard ws.kind == FFI.wsInactiveCollapse else { return }
            whitespaceByLine[Int(ws.line_number), default: []].append(ws)
        }

        var measuredWidths: [[CGFloat]] = Array(repeating: Array(repeating: 0, count: numCols), count: rows.count)
        var maxActiveRowWidth: CGFloat = 0

        for (rIdx, row) in rows.enumerated() {
            let rowLine = Int(row.line_number)
            guard let rowLineRange = MarkdownParsedDocument.nsRange(row.line_range),
                let rowContentRange = MarkdownParsedDocument.nsRange(row.content_range)
            else { continue }

            let rowIsActive = isDocumentLineActive(rowLine)
            let dimFactor: CGFloat = (focusMode && !rowIsActive) ? 0.30 : 1.0
            let isHeader = (row.flags & FFI.tableRowFlagHeader) != 0
            let isSeparator = (row.flags & FFI.tableRowFlagSeparator) != 0

            if isSeparator {
                if rowIsActive {
                    let activeMono = theme.codeFont(size: effectiveBaseSize * 0.88)
                    let activeRowHeight: CGFloat = 26.0
                    let activePara = NSMutableParagraphStyle()
                    activePara.lineSpacing = 0.0
                    activePara.paragraphSpacing = 0.0
                    activePara.minimumLineHeight = activeRowHeight
                    activePara.maximumLineHeight = activeRowHeight
                    activePara.lineBreakMode = .byClipping
                    activePara.tailIndent = 0.0
                    let naturalHeight = activeMono.ascender + abs(activeMono.descender)
                    let shift = max(0.0, floor((activeRowHeight - naturalHeight) * 0.5))
                    storage.addAttributes(
                        [
                            .font: activeMono,
                            .foregroundColor: theme.markdownTokenNSColor.withAlphaComponent(0.9 * dimFactor),
                            .paragraphStyle: activePara,
                            .baselineOffset: shift,
                            .kern: 0.0
                        ],
                        range: rowLineRange
                    )
                    let activeWidth = ceil(storage.attributedSubstring(from: rowContentRange).size().width) + 28.0
                    maxActiveRowWidth = max(maxActiveRowWidth, activeWidth)
                } else {
                    let collapsedPara = NSMutableParagraphStyle()
                    collapsedPara.minimumLineHeight = 2.0
                    collapsedPara.maximumLineHeight = 2.0
                    collapsedPara.lineSpacing = 0.0
                    collapsedPara.paragraphSpacing = 0.0
                    collapsedPara.lineBreakMode = .byClipping
                    collapsedPara.tailIndent = 0.0
                    storage.addAttributes(
                        [
                            .font: NSFont.systemFont(ofSize: 0.001),
                            .foregroundColor: NSColor.clear,
                            .paragraphStyle: collapsedPara,
                            .baselineOffset: 0.0,
                            .kern: 0.0,
                            Styler.collapsedTokenAttributeKey: true
                        ],
                        range: rowLineRange
                    )
                }
                continue
            }

            let cellFont: NSFont =
                rowIsActive
                ? theme.codeFont(size: effectiveBaseSize * 0.90)
                : theme.bodyFont(size: effectiveBaseSize * 0.93, bold: isHeader)

            let rowHeight: CGFloat = 32.0
            let rowPara = NSMutableParagraphStyle()
            rowPara.lineSpacing = 0.0
            rowPara.paragraphSpacing = (rIdx == rows.count - 1) ? max(4.0, typography.paragraphSpacing * 0.55) : 0.0
            rowPara.minimumLineHeight = rowHeight
            rowPara.maximumLineHeight = rowHeight
            rowPara.lineBreakMode = .byClipping
            rowPara.tailIndent = 0.0

            let naturalFontHeight = cellFont.ascender + abs(cellFont.descender)
            let baselineShift = max(0.0, floor((rowHeight - naturalFontHeight) * 0.5))

            storage.addAttributes(
                [
                    .font: cellFont,
                    .foregroundColor: (isHeader ? theme.headingNSColor : theme.textNSColor).withAlphaComponent(dimFactor),
                    .paragraphStyle: rowPara,
                    .baselineOffset: baselineShift,
                    .kern: 0.0
                ],
                range: rowLineRange
            )

            if let rowInlines = inlinesByLine[rowLine], !rowInlines.isEmpty {
                let ordered = Self.prioritizedInlines(rowInlines)
                for inl in ordered {
                    paintSingleInline(
                        inl,
                        baseFont: cellFont,
                        isActive: rowIsActive,
                        dimFactor: dimFactor,
                        openingLineRange: rowLineRange,
                        preserveAlignmentKern: true
                    )
                }
            }

            if !rowIsActive, let rowWS = whitespaceByLine[rowLine] {
                for ws in rowWS {
                    if let wsRange = MarkdownParsedDocument.nsRange(ws.range), wsRange.length > 0 {
                        Styler.collapseWhitespaceRange(in: storage, range: wsRange, preserveAlignmentKern: true)
                    }
                }
            }

            let cells = syntax.tableCellsSlice(first: row.cell_first, count: row.cell_count)
            for (cIdx, cell) in cells.enumerated() where cIdx < numCols {
                if let cellContent = MarkdownParsedDocument.nsRange(cell.content_range), cellContent.length > 0 {
                    let cellAttr = storage.attributedSubstring(from: cellContent)
                    measuredWidths[rIdx][cIdx] = ceil(cellAttr.size().width) + 4.0
                }
            }

            if rowIsActive {
                for cell in cells {
                    if let leadDelim = MarkdownParsedDocument.nsRange(cell.leading_delimiter_range), leadDelim.length > 0 {
                        if nsString.character(at: leadDelim.location) == 0x7C {
                            let pipeRange = NSRange(location: leadDelim.location, length: 1)
                            storage.addAttribute(
                                .foregroundColor,
                                value: theme.markdownTokenNSColor.withAlphaComponent(0.85),
                                range: pipeRange
                            )
                        }
                    }
                }
                if let closingPipe = MarkdownParsedDocument.nsRange(row.closing_pipe_range), closingPipe.length > 0 {
                    storage.addAttribute(
                        .foregroundColor,
                        value: theme.markdownTokenNSColor.withAlphaComponent(0.85),
                        range: closingPipe
                    )
                }
                let activeWidth = ceil(storage.attributedSubstring(from: rowContentRange).size().width) + 28.0
                maxActiveRowWidth = max(maxActiveRowWidth, activeWidth)
            }
        }

        let cellHorizontalPadding: CGFloat = 16.0
        var colWidths: [CGFloat] = (0..<numCols).map { cIdx in
            let maxCellWidth = (0..<rows.count).map({ measuredWidths[$0][cIdx] }).max() ?? 40.0
            return max(64.0, maxCellWidth + cellHorizontalPadding * 2.0)
        }

        let naturalSum = colWidths.reduce(0, +)
        if naturalSum > 0 && naturalSum < effectiveContainerWidth {
            let extra = effectiveContainerWidth - naturalSum
            let perCol = floor(extra / CGFloat(numCols))
            colWidths = colWidths.map { $0 + perCol }
            let expandedSum = colWidths.reduce(0, +)
            if numCols > 0 && expandedSum < effectiveContainerWidth {
                colWidths[numCols - 1] += (effectiveContainerWidth - expandedSum)
            }
        }

        var colStartX: [CGFloat] = Array(repeating: 0, count: numCols)
        var runningX: CGFloat = 0
        for cIdx in 0..<numCols {
            colStartX[cIdx] = runningX
            runningX += colWidths[cIdx]
        }
        let totalTableWidth = max(runningX, maxActiveRowWidth)
        let tableOffsetX: CGFloat = 0.0
        let columnDividerX = Array(colStartX.dropFirst())

        for (rIdx, row) in rows.enumerated() {
            guard let rowLineRange = MarkdownParsedDocument.nsRange(row.line_range) else { continue }
            let rowLine = Int(row.line_number)
            let rowIsActive = isDocumentLineActive(rowLine)
            let isHeader = (row.flags & FFI.tableRowFlagHeader) != 0
            let isSeparator = (row.flags & FFI.tableRowFlagSeparator) != 0

            decorations.lines.append(
                LineDecoration(
                    lineRange: rowLineRange,
                    kind: .tableRow(
                        isHeader: isHeader,
                        isSeparator: isSeparator,
                        isFirstRow: rIdx == 0,
                        isLastRow: rIdx == rows.count - 1,
                        bodyRowIndex: Int(row.body_row_index),
                        tableOffsetX: tableOffsetX,
                        tableWidth: totalTableWidth,
                        columnDividers: columnDividerX
                    )
                )
            )

            guard !rowIsActive, !isSeparator else { continue }

            if let closingPipe = MarkdownParsedDocument.nsRange(row.closing_pipe_range), closingPipe.length > 0 {
                Styler.collapseWhitespaceRange(in: storage, range: closingPipe)
            }

            var currentCursorX: CGFloat = 0.0
            let cells = syntax.tableCellsSlice(first: row.cell_first, count: row.cell_count)
            if let firstCell = cells.first {
                let firstAnchor =
                    MarkdownParsedDocument.nsRange(firstCell.leading_delimiter_range)
                    .flatMap { $0.length > 0 ? $0.location : nil }
                    ?? MarkdownParsedDocument.nsRange(firstCell.content_range)?.location
                if let firstAnchor, firstAnchor > rowLineRange.location {
                    let prefixRange = NSRange(location: rowLineRange.location, length: firstAnchor - rowLineRange.location)
                    if (block.flags & FFI.blockFlagInBlockquote) != 0 {
                        Styler.collapseWhitespaceRange(in: storage, range: prefixRange)
                    } else {
                        currentCursorX = ceil(storage.attributedSubstring(from: prefixRange).size().width)
                    }
                }
            }

            for (cIdx, cell) in cells.enumerated() where cIdx < numCols {
                let leadDelim = MarkdownParsedDocument.nsRange(cell.leading_delimiter_range) ?? NSRange(location: 0, length: 0)
                let cellContent = MarkdownParsedDocument.nsRange(cell.content_range) ?? NSRange(location: 0, length: 0)
                let trailSpaces = MarkdownParsedDocument.nsRange(cell.trailing_spaces_range) ?? NSRange(location: 0, length: 0)

                if leadDelim.length > 0 {
                    Styler.collapseWhitespaceRange(in: storage, range: leadDelim)
                }
                if trailSpaces.length > 0 {
                    Styler.collapseWhitespaceRange(in: storage, range: trailSpaces)
                }

                let actualCellWidth =
                    cellContent.length > 0
                    ? max(0.0, measuredWidths[rIdx][cIdx] - 4.0)
                    : 0.0
                let colWidth = colWidths[cIdx]
                let alignOffset: CGFloat
                switch alignments[cIdx] {
                case .left:
                    alignOffset = cellHorizontalPadding
                case .center:
                    alignOffset = max(cellHorizontalPadding, floor((colWidth - actualCellWidth) * 0.5))
                case .right:
                    alignOffset = max(cellHorizontalPadding, colWidth - actualCellWidth - cellHorizontalPadding)
                }

                let targetCellStartX = tableOffsetX + colStartX[cIdx] + alignOffset
                let deltaKern = max(1.0, targetCellStartX - currentCursorX)

                if leadDelim.length > 0 {
                    let anchorRange = NSRange(location: leadDelim.location, length: 1)
                    storage.addAttribute(.kern, value: deltaKern, range: anchorRange)
                    currentCursorX = targetCellStartX + actualCellWidth
                } else if cellContent.length > 0 {
                    let firstLineIndent = max(0.0, targetCellStartX)
                    if let existingPara = storage.attribute(.paragraphStyle, at: rowLineRange.location, effectiveRange: nil) as? NSParagraphStyle,
                        let mutablePara = existingPara.mutableCopy() as? NSMutableParagraphStyle
                    {
                        mutablePara.firstLineHeadIndent = firstLineIndent
                        mutablePara.headIndent = firstLineIndent
                        storage.addAttribute(.paragraphStyle, value: mutablePara, range: rowLineRange)
                    }
                    currentCursorX = targetCellStartX + actualCellWidth
                }
            }
        }
    }
}
