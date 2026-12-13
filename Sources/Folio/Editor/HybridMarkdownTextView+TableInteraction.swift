import AppKit
import FolioModels

struct TableDividerHit: Equatable {
    let tableRange: NSRange
    let tableKey: String
    let columnIndex: Int
    let dividerX: CGFloat
    let minY: CGFloat
    let maxY: CGFloat
}

struct TableColumnDragState {
    let tableRange: NSRange
    let tableKey: String
    let effectiveMode: TableLayoutMode
    let columnIndex: Int
    let startMouseX: CGFloat
    let lockedRegionX: CGFloat
    let initialWidths: [CGFloat]
    var currentWidths: [CGFloat]
}

struct TableVisualBlock {
    let range: NSRange
    let rect: NSRect
    let visibleRect: NSRect
    let startX: CGFloat
    let tableWidth: CGFloat
    let columnDividers: [CGFloat]
    let metadata: TableRowMetadata
}

extension HybridMarkdownTextView {

    private static let tableDividerHitSlop: CGFloat = 5.0
    private static let tableRightEdgeOutsideHitSlop: CGFloat = 10.0
    private static let tablePillHeight: CGFloat = 20.0
    private static let tablePillGap: CGFloat = 4.0

    // MARK: - Table Geometry

    private func tableRowGeometry(
        for dec: LineDecoration,
        isSeparator: Bool,
        tableOffsetX: CGFloat,
        tableWidth: CGFloat,
        layoutManager: NSLayoutManager,
        origin: NSPoint,
        contentWidth: CGFloat
    ) -> (startX: CGFloat, effectiveWidth: CGFloat, rowRect: NSRect)? {
        let glyphRange = layoutManager.glyphRange(forCharacterRange: dec.lineRange, actualCharacterRange: nil)
        guard glyphRange.location != NSNotFound, glyphRange.length > 0 else { return nil }
        let effectiveWidth = max(tableWidth, 48.0)
        let rowFragment = layoutManager.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
        let startX = origin.x + rowFragment.minX + tableOffsetX
        let usedFrag = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
        let rowY = origin.y + usedFrag.minY
        let rowH = max(isSeparator ? 2.0 : 32.0, usedFrag.height)
        return (startX, effectiveWidth, NSRect(x: startX, y: rowY, width: effectiveWidth, height: rowH))
    }

    func tableVisualBlocks(intersecting probeRect: NSRect? = nil) -> [TableVisualBlock] {
        guard !isSourceCodeMode, let layoutManager = self.layoutManager else { return [] }
        let origin = self.textContainerOrigin
        let fullContentWidth = self.bounds.width - origin.x * 2
        let contentWidth = proseColumnWidth > 0 ? proseColumnWidth : fullContentWidth
        let visibleChars = probeRect.flatMap { visibleDecorationCharacterRange(for: $0, margin: 200.0) }
        let margin = Self.wideTableCanvasMargin

        // Always group consecutive .tableRow decorations into complete table spans BEFORE culling,
        // so hover/click/draw always see the exact same full table range and top minY.
        struct RawTableSpan {
            var range: NSRange
            var firstDec: LineDecoration
            var firstIsSeparator: Bool
            var firstOffsetX: CGFloat
            var lastDec: LineDecoration
            var lastIsSeparator: Bool
            var lastOffsetX: CGFloat
            var tableWidth: CGFloat
            var columnDividers: [CGFloat]
            var metadata: TableRowMetadata
        }

        var spans: [RawTableSpan] = []
        for dec in lineDecorations {
            guard case let .tableRow(_, isSeparator, _, _, _, tableOffsetX, tableWidth, columnDividers, metadata) = dec.kind else {
                continue
            }
            if let last = spans.last, NSMaxRange(last.range) == dec.lineRange.location {
                var updated = last
                updated.range = NSUnionRange(last.range, dec.lineRange)
                updated.lastDec = dec
                updated.lastIsSeparator = isSeparator
                updated.lastOffsetX = tableOffsetX
                updated.tableWidth = max(last.tableWidth, tableWidth)
                spans[spans.count - 1] = updated
            } else {
                spans.append(
                    RawTableSpan(
                        range: dec.lineRange,
                        firstDec: dec,
                        firstIsSeparator: isSeparator,
                        firstOffsetX: tableOffsetX,
                        lastDec: dec,
                        lastIsSeparator: isSeparator,
                        lastOffsetX: tableOffsetX,
                        tableWidth: tableWidth,
                        columnDividers: columnDividers,
                        metadata: metadata
                    )
                )
            }
        }

        var blocks: [TableVisualBlock] = []
        blocks.reserveCapacity(spans.count)
        for span in spans {
            if let visibleChars, !Self.decorationSpan(span.range, touches: visibleChars) {
                continue
            }
            guard
                let firstGeom = tableRowGeometry(
                    for: span.firstDec,
                    isSeparator: span.firstIsSeparator,
                    tableOffsetX: span.firstOffsetX,
                    tableWidth: span.tableWidth,
                    layoutManager: layoutManager,
                    origin: origin,
                    contentWidth: contentWidth
                ),
                let lastGeom = tableRowGeometry(
                    for: span.lastDec,
                    isSeparator: span.lastIsSeparator,
                    tableOffsetX: span.lastOffsetX,
                    tableWidth: span.tableWidth,
                    layoutManager: layoutManager,
                    origin: origin,
                    contentWidth: contentWidth
                )
            else { continue }

            let minY = min(firstGeom.rowRect.minY, lastGeom.rowRect.minY)
            let maxY = max(firstGeom.rowRect.maxY, lastGeom.rowRect.maxY)
            guard maxY > minY else { continue }
            let effectiveWidth = max(firstGeom.effectiveWidth, lastGeom.effectiveWidth)
            let rect = NSRect(x: firstGeom.startX, y: minY, width: effectiveWidth, height: maxY - minY)
            let visMinX = max(margin, rect.minX)
            let visMaxX = min(bounds.width - margin, rect.maxX)
            let visibleRect = NSRect(x: visMinX, y: rect.minY, width: max(0, visMaxX - visMinX), height: rect.height)
            blocks.append(
                TableVisualBlock(
                    range: span.range,
                    rect: rect,
                    visibleRect: visibleRect,
                    startX: firstGeom.startX,
                    tableWidth: effectiveWidth,
                    columnDividers: span.columnDividers,
                    metadata: span.metadata
                )
            )
        }
        return blocks
    }

    func tableModePillRect(for block: TableVisualBlock) -> NSRect {
        let label = tableModePillTitle(for: block.metadata)
        let font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        let textWidth = ceil((label as NSString).size(withAttributes: [.font: font]).width)
        let pillWidth = textWidth + 16.0
        let pillHeight = Self.tablePillHeight
        let x = max(Self.wideTableCanvasMargin, block.visibleRect.maxX - pillWidth - 2.0)
        let y: CGFloat =
            block.rect.minY >= pillHeight + Self.tablePillGap + 2.0
            ? block.rect.minY - pillHeight - Self.tablePillGap
            : block.rect.minY + 4.0
        return NSRect(x: x, y: y, width: pillWidth, height: pillHeight)
    }

    private func tableModePillTitle(for metadata: TableRowMetadata) -> String {
        if metadata.effectiveMode == .pageWidth && !metadata.hasCustomWidths {
            return "Full Width"
        }
        return "Page Width"
    }

    func tableDividerHit(at point: NSPoint, in blocks: [TableVisualBlock]) -> TableDividerHit? {
        for block in blocks {
            guard point.y >= block.rect.minY && point.y <= block.rect.maxY else { continue }
            let numCols = block.metadata.columnWidths.count
            guard numCols > 0 else { continue }

            // Hit-test internal column dividers (between column i and i+1) and the right outer border (last column).
            for (idx, divX) in block.columnDividers.enumerated() where idx < numCols {
                let viewX = block.startX + divX
                if abs(point.x - viewX) <= Self.tableDividerHitSlop {
                    return TableDividerHit(
                        tableRange: block.range,
                        tableKey: block.metadata.tableKey,
                        columnIndex: idx,
                        dividerX: viewX,
                        minY: block.rect.minY,
                        maxY: block.rect.maxY
                    )
                }
            }
            let columnsTotalWidth = block.metadata.columnWidths.reduce(0, +)
            let rightEdgeX = block.startX + (columnsTotalWidth > 0 ? columnsTotalWidth : block.tableWidth)
            if point.x >= rightEdgeX - Self.tableDividerHitSlop && point.x <= rightEdgeX + Self.tableRightEdgeOutsideHitSlop {
                return TableDividerHit(
                    tableRange: block.range,
                    tableKey: block.metadata.tableKey,
                    columnIndex: numCols - 1,
                    dividerX: rightEdgeX,
                    minY: block.rect.minY,
                    maxY: block.rect.maxY
                )
            }
        }
        return nil
    }

    // MARK: - Wrapped Cell & Interactive Overlay Drawing

    func drawWrappedTableCells(in dirtyRect: NSRect) {
        guard !isSourceCodeMode, let layoutManager = self.layoutManager else { return }
        let origin = self.textContainerOrigin
        let fullContentWidth = self.bounds.width - origin.x * 2
        let contentWidth = proseColumnWidth > 0 ? proseColumnWidth : fullContentWidth
        let visibleChars = visibleDecorationCharacterRange(for: dirtyRect, margin: 64.0)

        for dec in lineDecorations {
            guard case let .tableRow(_, isSeparator, _, _, _, tableOffsetX, tableWidth, _, metadata) = dec.kind,
                !isSeparator,
                !metadata.wrappedCells.isEmpty
            else {
                continue
            }
            if let visibleChars, !Self.decorationSpan(dec.lineRange, touches: visibleChars) {
                continue
            }
            guard
                let geom = tableRowGeometry(
                    for: dec,
                    isSeparator: false,
                    tableOffsetX: tableOffsetX,
                    tableWidth: tableWidth,
                    layoutManager: layoutManager,
                    origin: origin,
                    contentWidth: contentWidth
                )
            else { continue }
            guard geom.rowRect.intersects(dirtyRect) else { continue }

            for cell in metadata.wrappedCells {
                let verticalOffset = max(6.0, floor((geom.rowRect.height - cell.textHeight) * 0.5))
                let drawRect = NSRect(
                    x: geom.startX + cell.x,
                    y: geom.rowRect.minY + verticalOffset,
                    width: cell.width,
                    height: max(16.0, geom.rowRect.height - verticalOffset - 4.0)
                )
                guard drawRect.intersects(dirtyRect) else { continue }
                let clipRect = NSRect(
                    x: geom.startX + cell.x - 2.0,
                    y: geom.rowRect.minY + 2.0,
                    width: cell.width + 4.0,
                    height: max(0, geom.rowRect.height - 4.0)
                )
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: clipRect).addClip()
                cell.attributedText.draw(with: drawRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
                NSGraphicsContext.restoreGraphicsState()
            }
        }
    }

    func drawTableInteractiveOverlays(in dirtyRect: NSRect) {
        guard !isSourceCodeMode else { return }

        if let drag = activeTableColumnDrag {
            let blocks = tableVisualBlocks(intersecting: dirtyRect)
            if let block = blocks.first(where: { $0.metadata.tableKey == drag.tableKey }) {
                let columnsTotalWidth = block.metadata.columnWidths.reduce(0, +)
                let x: CGFloat =
                    drag.columnIndex < block.columnDividers.count
                    ? block.startX + block.columnDividers[drag.columnIndex]
                    : block.startX + (columnsTotalWidth > 0 ? columnsTotalWidth : block.tableWidth)
                let lineRect = NSRect(x: x - 1.0, y: block.rect.minY, width: 2.0, height: block.rect.height)
                if lineRect.intersects(dirtyRect) {
                    NSColor.controlAccentColor.withAlphaComponent(0.75).setFill()
                    lineRect.fill()
                }
            }
            return
        }

        if let hit = hoveredTableDivider {
            let lineRect = NSRect(x: hit.dividerX - 1.0, y: hit.minY, width: 2.0, height: hit.maxY - hit.minY)
            if lineRect.intersects(dirtyRect) {
                NSColor.controlAccentColor.withAlphaComponent(0.55).setFill()
                lineRect.fill()
            }
        }

        guard let hoveredRange = hoveredTableRange else { return }
        let blocks = tableVisualBlocks(intersecting: dirtyRect)
        guard let block = blocks.first(where: { $0.range == hoveredRange }) else { return }
        let pillRect = tableModePillRect(for: block)
        guard pillRect.intersects(dirtyRect) else { return }

        let bgColor: NSColor =
            isHoveringTableModePill
            ? (currentTheme.isDark ? NSColor.white.withAlphaComponent(0.16) : NSColor.black.withAlphaComponent(0.10))
            : (currentTheme.isDark ? NSColor.white.withAlphaComponent(0.09) : NSColor.black.withAlphaComponent(0.055))
        let borderColor: NSColor =
            currentTheme.isDark ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.13)
        let textColor: NSColor = currentTheme.secondaryTextNSColor.withAlphaComponent(isHoveringTableModePill ? 1.0 : 0.85)

        bgColor.setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: 5.0, yRadius: 5.0).fill()
        borderColor.setStroke()
        let borderPath = NSBezierPath(roundedRect: pillRect.insetBy(dx: 0.5, dy: 0.5), xRadius: 5.0, yRadius: 5.0)
        borderPath.lineWidth = 0.75
        borderPath.stroke()

        let title = tableModePillTitle(for: block.metadata)
        let font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor]
        let size = (title as NSString).size(withAttributes: attrs)
        let textPoint = NSPoint(
            x: pillRect.minX + floor((pillRect.width - size.width) * 0.5),
            y: pillRect.minY + floor((pillRect.height - size.height) * 0.5)
        )
        (title as NSString).draw(at: textPoint, withAttributes: attrs)
    }

    // MARK: - Mouse Hover, Click, & Drag Handling

    @discardableResult
    func updateTableHoverState(at point: NSPoint) -> Bool {
        guard !isSourceCodeMode, activeTableColumnDrag == nil else { return false }
        let probe = NSRect(x: point.x - 40, y: point.y - 40, width: 80, height: 80)
        let blocks = tableVisualBlocks(intersecting: probe)

        let prevRange = hoveredTableRange
        let prevDivider = hoveredTableDivider
        let prevPill = isHoveringTableModePill

        // 1. Check mode pill on any nearby table (including a bridge strip above the table so mouse can move cleanly onto the pill).
        for block in blocks {
            let pillRect = tableModePillRect(for: block)
            if pillRect.insetBy(dx: -3.0, dy: -3.0).contains(point) {
                hoveredTableRange = block.range
                hoveredTableDivider = nil
                isHoveringTableModePill = true
                if prevRange != hoveredTableRange || prevDivider != hoveredTableDivider || prevPill != isHoveringTableModePill {
                    needsDisplay = true
                }
                let tip =
                    (block.metadata.effectiveMode == .pageWidth && !block.metadata.hasCustomWidths)
                    ? "Switch table to Full Width with horizontal scroll"
                    : "Fit table columns to Page Width"
                if self.toolTip != tip { self.toolTip = tip }
                NSCursor.pointingHand.set()
                return true
            }
        }

        // 2. Check column dividers.
        if let hit = tableDividerHit(at: point, in: blocks) {
            hoveredTableRange = hit.tableRange
            hoveredTableDivider = hit
            isHoveringTableModePill = false
            if prevRange != hoveredTableRange || prevDivider != hoveredTableDivider || prevPill != isHoveringTableModePill {
                needsDisplay = true
            }
            let tip = "Drag to resize column • Double-click to auto-fit"
            if self.toolTip != tip { self.toolTip = tip }
            NSCursor.resizeLeftRight.set()
            return true
        }

        // 3. Check table body (including top pill hover bridge).
        let hoveredBlock = blocks.first { block in
            let hoverZone = NSRect(
                x: block.visibleRect.minX - 6.0,
                y: block.rect.minY - Self.tablePillHeight - Self.tablePillGap - 4.0,
                width: block.visibleRect.width + 12.0,
                height: block.rect.height + Self.tablePillHeight + Self.tablePillGap + 8.0
            )
            return hoverZone.contains(point)
        }

        hoveredTableRange = hoveredBlock?.range
        hoveredTableDivider = nil
        isHoveringTableModePill = false
        if prevRange != hoveredTableRange || prevDivider != hoveredTableDivider || prevPill != isHoveringTableModePill {
            needsDisplay = true
        }
        return false
    }

    func clearTableHoverState() {
        if hoveredTableRange != nil || hoveredTableDivider != nil || isHoveringTableModePill {
            hoveredTableRange = nil
            hoveredTableDivider = nil
            isHoveringTableModePill = false
            needsDisplay = true
        }
    }

    func handleTableMouseDown(at point: NSPoint, event: NSEvent) -> Bool {
        guard !isSourceCodeMode else { return false }
        let probe = NSRect(x: point.x - 40, y: point.y - 40, width: 80, height: 80)
        let blocks = tableVisualBlocks(intersecting: probe)

        for block in blocks {
            let pillRect = tableModePillRect(for: block)
            if pillRect.insetBy(dx: -3.0, dy: -3.0).contains(point) {
                let nextMode: TableLayoutMode =
                    (block.metadata.effectiveMode == .pageWidth && !block.metadata.hasCustomWidths)
                    ? .fullWidth
                    : .pageWidth
                onUpdateTableLayoutOverride?(block.metadata.tableKey, TableLayoutOverride(mode: nextMode, columnWidths: nil), true)
                return true
            }
        }

        if let hit = tableDividerHit(at: point, in: blocks),
            let block = blocks.first(where: { $0.range == hit.tableRange })
        {
            if event.clickCount == 2 {
                var updatedWidths = block.metadata.columnWidths
                if hit.columnIndex < updatedWidths.count && hit.columnIndex < block.metadata.naturalColumnWidths.count {
                    updatedWidths[hit.columnIndex] = block.metadata.naturalColumnWidths[hit.columnIndex]
                    let allNatural = zip(updatedWidths, block.metadata.naturalColumnWidths).allSatisfy { abs($0 - $1) < 1.0 }
                    let override = TableLayoutOverride(
                        mode: block.metadata.effectiveMode,
                        columnWidths: allNatural ? nil : updatedWidths
                    )
                    onUpdateTableLayoutOverride?(block.metadata.tableKey, override, true)
                }
                return true
            }

            let lockedRegionX = block.startX - textContainerOrigin.x
            activeTableColumnDrag = TableColumnDragState(
                tableRange: hit.tableRange,
                tableKey: hit.tableKey,
                effectiveMode: block.metadata.effectiveMode,
                columnIndex: hit.columnIndex,
                startMouseX: point.x,
                lockedRegionX: lockedRegionX,
                initialWidths: block.metadata.columnWidths,
                currentWidths: block.metadata.columnWidths
            )
            hoveredTableDivider = hit
            NSCursor.resizeLeftRight.set()
            needsDisplay = true
            return true
        }

        return false
    }

    func handleTableMouseDragged(at point: NSPoint) -> Bool {
        guard var drag = activeTableColumnDrag, drag.columnIndex < drag.initialWidths.count else { return false }
        let deltaX = point.x - drag.startMouseX
        let newWidth = max(TableColumnLayout.minDraggedColumnWidth, ceil(drag.initialWidths[drag.columnIndex] + deltaX))
        if abs(newWidth - drag.currentWidths[drag.columnIndex]) >= 1.0 {
            drag.currentWidths[drag.columnIndex] = newWidth
            activeTableColumnDrag = drag
            onUpdateTableLayoutOverride?(
                drag.tableKey,
                TableLayoutOverride(mode: drag.effectiveMode, columnWidths: drag.currentWidths),
                false
            )
        }
        NSCursor.resizeLeftRight.set()
        needsDisplay = true
        return true
    }

    func handleTableMouseUp(at point: NSPoint) -> Bool {
        guard let drag = activeTableColumnDrag else { return false }
        activeTableColumnDrag = nil
        onUpdateTableLayoutOverride?(
            drag.tableKey,
            TableLayoutOverride(mode: drag.effectiveMode, columnWidths: drag.currentWidths),
            true
        )
        refreshWideTableLayout()
        _ = updateTableHoverState(at: point)
        needsDisplay = true
        return true
    }
}
