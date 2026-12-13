import AppKit
import XCTest
@testable import FolioEditor
@testable import FolioEditorTestSupport
@testable import FolioModels
@testable import FolioWorkspace

@MainActor
final class TableResizableColumnsTests: XCTestCase {

    private let wideMarkdown = """
        # Architecture Comparison

        | Component | Status | Owner | Description | Migration Notes |
        | :--- | :---: | :--- | :--- | :--- |
        | Parser | Done | Core | Incremental UTF-16 syntax parser with zero-rescan line records and inline promotion | Ships in all builds; no config changes needed |
        | Tables | Beta | UI | Supports full-width horizontal scroll by default, drag-to-resize columns, and Page Width wrapping | Persist custom widths per document across quits |
        """

    private func makeTextView(
        _ markdown: String,
        columnWidth: CGFloat = 620,
        canvasWidth: CGFloat = 1100,
        mode: TableLayoutMode = .fullWidth,
        overrides: [String: TableLayoutOverride] = [:]
    ) -> HybridMarkdownTextView {
        let storage = NSTextStorage()
        let layoutManager = WideBlockLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = WideBlockTextContainer(containerSize: NSSize(width: columnWidth, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        layoutManager.addTextContainer(container)
        let textView = HybridMarkdownTextView(frame: NSRect(x: 0, y: 0, width: canvasWidth, height: 900), textContainer: container)
        textView.isHorizontallyResizable = false
        textView.proseColumnWidth = columnWidth
        textView.textContainerInset = NSSize(width: (canvasWidth - columnWidth) / 2, height: 20)
        textView.string = markdown
        let analysis = MarkdownLiveStyler.applyStyles(
            to: storage,
            theme: .daylight,
            sourceCodeMode: false,
            focusMode: false,
            selectedRange: NSRange(location: 0, length: 0),
            containerWidth: columnWidth,
            tableLayoutMode: mode,
            tableLayoutOverrides: overrides
        )
        textView.lineDecorations = analysis.decorations
        layoutManager.ensureLayout(for: container)
        return textView
    }

    func testPageWidthModeFitsWithoutHorizontalScrollAndPreservesShortColumns() {
        let natural: [CGFloat] = [90, 72, 84, 520, 440]
        let minWords: [CGFloat] = [80, 68, 72, 110, 108]
        let targetWidth: CGFloat = 680

        let widths = TableColumnLayout.computeColumnWidths(
            naturalWidths: natural,
            minWordWidths: minWords,
            containerWidth: targetWidth,
            mode: .pageWidth,
            customWidths: nil
        )

        XCTAssertEqual(widths.count, natural.count)
        XCTAssertLessThanOrEqual(widths.reduce(0, +), targetWidth + 1.0, "Page width mode should avoid horizontal scroll")
        XCTAssertGreaterThanOrEqual(widths.reduce(0, +), targetWidth - 4.0, "Page width mode should use available page width")
        // Short columns stay near their natural width while long prose columns shrink to wrap.
        XCTAssertGreaterThanOrEqual(widths[1], 70.0)
        XCTAssertLessThan(widths[3], natural[3])
        XCTAssertLessThan(widths[4], natural[4])
    }

    func testPageWidthModeFallsBackToMinimalScrollWhenTooManyColumns() {
        let natural = Array(repeating: CGFloat(140), count: 16)
        let minWords = Array(repeating: CGFloat(90), count: 16)
        let targetWidth: CGFloat = 600

        let widths = TableColumnLayout.computeColumnWidths(
            naturalWidths: natural,
            minWordWidths: minWords,
            containerWidth: targetWidth,
            mode: .pageWidth,
            customWidths: nil
        )

        XCTAssertEqual(widths.count, 16)
        for w in widths {
            XCTAssertGreaterThanOrEqual(w, TableColumnLayout.compactPageMinColumnWidth)
        }
        XCTAssertLessThan(widths.reduce(0, +), natural.reduce(0, +), "Even with minimal scroll, columns shrink from full natural width")
    }

    func testFullWidthModeIsDefaultAndPageWidthWrapsCellsWithTallerRows() throws {
        let fullWidthView = makeTextView(wideMarkdown, columnWidth: 620, mode: .fullWidth)
        let fullRows = fullWidthView.lineDecorations.compactMap { dec -> (CGFloat, TableRowMetadata)? in
            guard case let .tableRow(_, isSep, _, _, _, _, tableWidth, _, meta) = dec.kind, !isSep else { return nil }
            return (tableWidth, meta)
        }
        let firstFull = try XCTUnwrap(fullRows.first)
        XCTAssertGreaterThan(firstFull.0, 620.0, "Full width mode should render wider than the prose column")
        XCTAssertEqual(firstFull.1.effectiveMode, .fullWidth)
        XCTAssertTrue(fullRows.allSatisfy { $0.1.wrappedCells.isEmpty }, "Full width mode should keep single-line kerning")

        let pageWidthView = makeTextView(wideMarkdown, columnWidth: 620, mode: .pageWidth)
        let pageRows = pageWidthView.lineDecorations.compactMap { dec -> (NSRange, CGFloat, TableRowMetadata)? in
            guard case let .tableRow(_, isSep, _, _, _, _, tableWidth, _, meta) = dec.kind, !isSep else { return nil }
            return (dec.lineRange, tableWidth, meta)
        }
        let firstPage = try XCTUnwrap(pageRows.first)
        XCTAssertLessThanOrEqual(firstPage.1, 621.0, "Page width mode should fit within the 620pt prose column")
        XCTAssertEqual(firstPage.2.effectiveMode, .pageWidth)
        XCTAssertTrue(pageWidthView.overflowingTables.isEmpty, "Page width table should not horizontally overflow")

        let wrappedBodyRow = try XCTUnwrap(pageRows.first(where: { !$0.2.wrappedCells.isEmpty }))
        let para = try XCTUnwrap(
            pageWidthView.textStorage?.attribute(.paragraphStyle, at: wrappedBodyRow.0.location, effectiveRange: nil) as? NSParagraphStyle
        )
        XCTAssertGreaterThan(para.minimumLineHeight, 32.0, "Wrapped table rows must expand vertically to fit wrapped lines")
    }

    func testTableLayoutStorePersistsAcrossReopenAndNewStoreInstance() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("folio-table-layout-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("table_layouts.json")
        let suiteName = "folio.test.table.layout.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let docKey = "/tmp/example/spec.md"
        let tableKey = TableColumnLayout.tableKey(headerCells: ["Component", "Status", "Description"], occurrence: 0)
        let saved = TableLayoutOverride(mode: .pageWidth, columnWidths: [120, 88, 340])

        let store1 = TableLayoutStore(storageFileURL: fileURL)
        store1.setOverride(saved, forDocument: docKey, tableKey: tableKey, defaults: defaults)

        let store2 = TableLayoutStore(storageFileURL: fileURL)
        store2.loadIfNeeded(from: defaults)
        XCTAssertEqual(store2.overrides(forDocument: docKey)[tableKey], saved)
    }

    func testViewModelTableLayoutModeAndOverridesPersistAcrossReinit() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("folio-vm-table-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let docURL = tempDir.appendingPathComponent("notes.md")
        try wideMarkdown.write(to: docURL, atomically: true, encoding: .utf8)
        let storeURL = tempDir.appendingPathComponent("table_layouts.json")

        let suiteName = "folio.test.vm.table.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let vm1 = EditorWorkspaceViewModel(
            userDefaults: defaults,
            tableLayoutStore: TableLayoutStore(storageFileURL: storeURL)
        )
        XCTAssertEqual(vm1.tableLayoutMode, .fullWidth, "Default mode must be Full Width")
        vm1.openFile(at: docURL)
        vm1.tableLayoutMode = .pageWidth

        let key = TableColumnLayout.tableKey(headerCells: ["Component", "Status", "Owner", "Description", "Migration Notes"], occurrence: 0)
        let override = TableLayoutOverride(mode: .fullWidth, columnWidths: [110, 90, 90, 260, 210])
        vm1.updateTableLayoutOverride(override, forTableKey: key, persist: true)

        // Simulate app quit and reopen with fresh ViewModel & TableLayoutStore.
        let vm2 = EditorWorkspaceViewModel(
            userDefaults: defaults,
            tableLayoutStore: TableLayoutStore(storageFileURL: storeURL)
        )
        vm2.openFile(at: docURL)
        XCTAssertEqual(vm2.tableLayoutMode, .pageWidth)
        XCTAssertEqual(vm2.currentTableLayoutOverrides[key], override)
    }

    func testDragResizeUpdatesColumnWidth() throws {
        let textView = makeTextView(wideMarkdown, columnWidth: 620, mode: .fullWidth)
        let blocks = textView.tableVisualBlocks()
        let block = try XCTUnwrap(blocks.first)
        XCTAssertGreaterThanOrEqual(block.columnDividers.count, 1)

        var capturedOverrides: [(String, TableLayoutOverride, Bool)] = []
        textView.onUpdateTableLayoutOverride = { key, override, persist in
            capturedOverrides.append((key, override, persist))
        }

        let dividerX = block.startX + block.columnDividers[0]
        let midY = block.rect.midY
        let hit = try XCTUnwrap(textView.tableDividerHit(at: NSPoint(x: dividerX, y: midY), in: blocks))
        XCTAssertEqual(hit.columnIndex, 0)

        let initialWidth = block.metadata.columnWidths[0]
        textView.activeTableColumnDrag = TableColumnDragState(
            tableRange: block.range,
            tableKey: block.metadata.tableKey,
            effectiveMode: block.metadata.effectiveMode,
            columnIndex: 0,
            startMouseX: dividerX,
            lockedRegionX: block.startX - textView.textContainerOrigin.x,
            initialWidths: block.metadata.columnWidths,
            currentWidths: block.metadata.columnWidths
        )

        XCTAssertTrue(textView.handleTableMouseDragged(at: NSPoint(x: dividerX + 60, y: midY)))
        XCTAssertTrue(textView.handleTableMouseUp(at: NSPoint(x: dividerX + 60, y: midY)))

        let finalCommit = try XCTUnwrap(capturedOverrides.last)
        XCTAssertTrue(finalCommit.2, "Mouse up should persist the resized widths")
        XCTAssertEqual(finalCommit.1.columnWidths?.first ?? 0, ceil(initialWidth + 60), accuracy: 1.0)
    }

    func testRightmostColumnCanBeHitTestedAndResized() throws {
        let textView = makeTextView(wideMarkdown, columnWidth: 620, mode: .pageWidth)
        let blocks = textView.tableVisualBlocks()
        let block = try XCTUnwrap(blocks.first)
        let lastIndex = block.metadata.columnWidths.count - 1
        XCTAssertGreaterThan(lastIndex, 0)

        var capturedOverrides: [(String, TableLayoutOverride, Bool)] = []
        textView.onUpdateTableLayoutOverride = { key, override, persist in
            capturedOverrides.append((key, override, persist))
        }

        let rightEdgeX = block.startX + block.metadata.columnWidths.reduce(0, +)
        let midY = block.rect.midY
        // Slightly outside the right border should still hit-test the rightmost column.
        let hit = try XCTUnwrap(textView.tableDividerHit(at: NSPoint(x: rightEdgeX + 7, y: midY), in: blocks))
        XCTAssertEqual(hit.columnIndex, lastIndex)

        let initialLastWidth = block.metadata.columnWidths[lastIndex]
        textView.activeTableColumnDrag = TableColumnDragState(
            tableRange: block.range,
            tableKey: block.metadata.tableKey,
            effectiveMode: block.metadata.effectiveMode,
            columnIndex: lastIndex,
            startMouseX: rightEdgeX,
            lockedRegionX: block.startX - textView.textContainerOrigin.x,
            initialWidths: block.metadata.columnWidths,
            currentWidths: block.metadata.columnWidths
        )

        XCTAssertTrue(textView.handleTableMouseDragged(at: NSPoint(x: rightEdgeX - 40, y: midY)))
        XCTAssertTrue(textView.handleTableMouseUp(at: NSPoint(x: rightEdgeX - 40, y: midY)))

        let finalCommit = try XCTUnwrap(capturedOverrides.last)
        XCTAssertTrue(finalCommit.2)
        XCTAssertEqual(finalCommit.1.columnWidths?[lastIndex] ?? 0, max(TableColumnLayout.minDraggedColumnWidth, ceil(initialLastWidth - 40)), accuracy: 1.0)
    }

    func testHoveringAndClickingPageWidthPillStaysVisibleAndSwitchesMode() throws {
        // Tall 12-row wide table so a small hover probe around the pill would fail if grouping culled rows first.
        let bodyRows = (0..<12).map { i in
            "| Row \(i) | Active | Owner \(i) | Long description explaining incremental parsing and layout details for row \(i) | Extra notes for row \(i) |"
        }
        let tallWideMarkdown =
            """
            # Tall Wide Table

            | Component | Status | Owner | Description | Notes |
            | :--- | :---: | :--- | :--- | :--- |
            """ + "\n" + bodyRows.joined(separator: "\n")

        let textView = makeTextView(tallWideMarkdown, columnWidth: 620, canvasWidth: 900, mode: .fullWidth)
        var overrides: [String: TableLayoutOverride] = [:]
        textView.onUpdateTableLayoutOverride = { key, override, _ in
            overrides[key] = override
            guard let storage = textView.textStorage else { return }
            let analysis = MarkdownLiveStyler.applyStyles(
                to: storage,
                theme: .daylight,
                sourceCodeMode: false,
                focusMode: false,
                selectedRange: NSRange(location: 0, length: 0),
                containerWidth: 620,
                tableLayoutMode: .fullWidth,
                tableLayoutOverrides: overrides
            )
            textView.lineDecorations = analysis.decorations
            if let container = textView.textContainer {
                textView.layoutManager?.ensureLayout(for: container)
            }
        }

        let fullBlock = try XCTUnwrap(textView.tableVisualBlocks().first)
        XCTAssertGreaterThan(fullBlock.tableWidth, 620)
        let pillRect = textView.tableModePillRect(for: fullBlock)
        let pillCenter = NSPoint(x: pillRect.midX, y: pillRect.midY)

        // Hovering the pill must keep hoveredTableRange equal to the full table range used by drawTableInteractiveOverlays.
        XCTAssertTrue(textView.updateTableHoverState(at: pillCenter))
        XCTAssertTrue(textView.isHoveringTableModePill)
        XCTAssertEqual(textView.hoveredTableRange, fullBlock.range)

        let clickEvent = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: pillCenter,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1.0
            )
        )
        XCTAssertTrue(textView.handleTableMouseDown(at: pillCenter, event: clickEvent))

        let updatedBlock = try XCTUnwrap(textView.tableVisualBlocks().first)
        XCTAssertEqual(updatedBlock.metadata.effectiveMode, .pageWidth)
        XCTAssertLessThanOrEqual(updatedBlock.tableWidth, 621.0)
        XCTAssertTrue(textView.overflowingTables.isEmpty)
    }

    func testDraggingRightmostColumnOfOverflowingTableTracksCursorOneToOne() throws {
        let textView = makeTextView(wideMarkdown, columnWidth: 620, canvasWidth: 900, mode: .fullWidth)
        var overrides: [String: TableLayoutOverride] = [:]
        textView.onUpdateTableLayoutOverride = { key, override, _ in
            overrides[key] = override
            guard let storage = textView.textStorage else { return }
            let analysis = MarkdownLiveStyler.applyStyles(
                to: storage,
                theme: .daylight,
                sourceCodeMode: false,
                focusMode: false,
                selectedRange: NSRange(location: 0, length: 0),
                containerWidth: 620,
                tableLayoutMode: .fullWidth,
                tableLayoutOverrides: overrides
            )
            textView.lineDecorations = analysis.decorations
            if let container = textView.textContainer {
                textView.layoutManager?.ensureLayout(for: container)
            }
        }

        // Scroll the overflowing table all the way to the right edge.
        let overflowing = try XCTUnwrap(textView.overflowingTables.first)
        textView.tableScrollOffsets[overflowing.range.location] = overflowing.maxScroll
        textView.refreshWideTableLayout()
        if let container = textView.textContainer {
            textView.layoutManager?.ensureLayout(for: container)
        }

        let startBlock = try XCTUnwrap(textView.tableVisualBlocks().first)
        let startRightEdgeX = startBlock.startX + startBlock.metadata.columnWidths.reduce(0, +)
        let midY = startBlock.rect.midY

        let downEvent = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: startRightEdgeX, y: midY),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1.0
            )
        )
        XCTAssertTrue(textView.handleTableMouseDown(at: NSPoint(x: startRightEdgeX, y: midY), event: downEvent))
        XCTAssertTrue(textView.handleTableMouseDragged(at: NSPoint(x: startRightEdgeX - 120, y: midY)))

        let draggedBlock = try XCTUnwrap(textView.tableVisualBlocks().first)
        let draggedRightEdgeX = draggedBlock.startX + draggedBlock.metadata.columnWidths.reduce(0, +)
        XCTAssertEqual(draggedRightEdgeX, startRightEdgeX - 120, accuracy: 2.0, "Rightmost border must track cursor 1:1 during drag")

        XCTAssertTrue(textView.handleTableMouseUp(at: NSPoint(x: startRightEdgeX - 120, y: midY)))
    }
}
