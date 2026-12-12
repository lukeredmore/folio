import AppKit
import SwiftUI
import XCTest
@testable import FolioEditor
@testable import FolioEditorTestSupport
@testable import FolioModels
@testable import FolioWorkspace
@testable import FolioWorkspaceTestSupport

final class ExternalSyncAndConflictTests: XCTestCase {

    @MainActor
    func testLiveExternalFileAutoUpdateInPlaceAndAtomicWithVisualNoticeAndUndo() throws {
        let tempDir = try makeTemporaryDirectory("FolioExternalUpdateTest")

        let fileURL = tempDir.appendingPathComponent("LiveDoc.md")
        let initialText = "# Live Document\n\nParagraph one.\n\nParagraph two."
        try initialText.write(to: fileURL, atomically: true, encoding: .utf8)

        let vm = makeIsolatedViewModel()

        vm.autoSaveDelay = 0
        vm.openFile(at: fileURL)
        XCTAssertEqual(vm.markdownText, initialText)
        XCTAssertNil(vm.externalUpdateNotice)

        // Simulate an external atomic write (like vim/sed/git/Claude editing the file on disk)
        let externallyUpdatedText = "# Live Document\n\nParagraph one (updated externally!).\n\nParagraph two.\n\n### Added Section"
        try externallyUpdatedText.write(to: fileURL, atomically: true, encoding: .utf8)
        vm.checkForExternalFileChanges(for: fileURL)

        XCTAssertEqual(vm.markdownText, externallyUpdatedText)
        XCTAssertNotNil(vm.externalUpdateNotice, "Visual external update notice should be published")
        XCTAssertEqual(vm.externalUpdateNotice?.wasThreeWayMerged, false)
        XCTAssertGreaterThan(vm.externalUpdateNotice?.addedLines ?? 0, 0)
        XCTAssertFalse(vm.externalUpdateHighlightRanges.isEmpty, "Changed line ranges should be highlighted in the editor")

        // Verify the external update itself is undoable with Cmd+Z!
        XCTAssertTrue(vm.canUndo)
        XCTAssertEqual(vm.currentUndoStack.last?.origin, .externalUpdate)
        vm.undo()
        XCTAssertEqual(vm.markdownText, initialText)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), initialText)

        // And redoable with Cmd+Shift+Z!
        vm.redo()
        XCTAssertEqual(vm.markdownText, externallyUpdatedText)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), externallyUpdatedText)
    }

    @MainActor
    func testThreeWayAutoMergeAndInteractiveConflictResolution() throws {
        let tempDir = try makeTemporaryDirectory("FolioConflictMergeTest")

        let fileURL = tempDir.appendingPathComponent("Collab.md")
        let baseText = [
            "# Shared Spec",
            "",
            "Section Alpha: original",
            "",
            "Section Beta: unchanged middle",
            "",
            "Section Gamma: original"
        ].joined(separator: "\n")
        try baseText.write(to: fileURL, atomically: true, encoding: .utf8)

        let vm = makeIsolatedViewModel()

        vm.autoSaveDelay = 0
        vm.openFile(at: fileURL)

        // 1. Test clean 3-way auto-merge when local and external edit different sections concurrently:
        // External tool updates Section Gamma on disk BEFORE local edit flushes
        let externalDisjoint = [
            "# Shared Spec",
            "",
            "Section Alpha: original",
            "",
            "Section Beta: unchanged middle",
            "",
            "Section Gamma: updated by external agent"
        ].joined(separator: "\n")
        try externalDisjoint.write(to: fileURL, atomically: true, encoding: .utf8)

        // User edits Section Alpha locally in Folio — pre-write check detects disk changed and auto-merges!
        let localDisjoint = [
            "# Shared Spec",
            "",
            "Section Alpha: edited locally in Folio",
            "",
            "Section Beta: unchanged middle",
            "",
            "Section Gamma: original"
        ].joined(separator: "\n")
        vm.handleEditorTextEdited(localDisjoint, selectedRange: NSRange(location: 20, length: 0))

        let expectedMerged = [
            "# Shared Spec",
            "",
            "Section Alpha: edited locally in Folio",
            "",
            "Section Beta: unchanged middle",
            "",
            "Section Gamma: updated by external agent"
        ].joined(separator: "\n")
        XCTAssertNil(vm.activeConflict, "Disjoint concurrent edits should auto-merge cleanly without conflict")
        XCTAssertEqual(vm.markdownText, expectedMerged)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), expectedMerged)
        XCTAssertEqual(vm.externalUpdateNotice?.wasThreeWayMerged, true)

        // 2. Test overlapping conflict detection and resolution:
        // External process modifies Section Alpha on disk while user ALSO modifies Section Alpha locally
        let externalConflicting = [
            "# Shared Spec",
            "",
            "Section Alpha: EXTERNAL OVERRIDE",
            "",
            "Section Beta: unchanged middle",
            "",
            "Section Gamma: updated by external agent"
        ].joined(separator: "\n")
        try externalConflicting.write(to: fileURL, atomically: true, encoding: .utf8)

        let localConflicting = [
            "# Shared Spec",
            "",
            "Section Alpha: LOCAL OVERRIDE",
            "",
            "Section Beta: unchanged middle",
            "",
            "Section Gamma: updated by external agent"
        ].joined(separator: "\n")
        vm.handleEditorTextEdited(localConflicting, selectedRange: NSRange(location: 20, length: 0))

        XCTAssertNotNil(vm.activeConflict, "Overlapping concurrent edits must surface an active conflict")
        XCTAssertEqual(vm.activeConflict?.conflictHunks.count, 1)
        XCTAssertEqual(vm.activeConflict?.conflictHunks.first?.localLines, ["Section Alpha: LOCAL OVERRIDE"])
        XCTAssertEqual(vm.activeConflict?.conflictHunks.first?.externalLines, ["Section Alpha: EXTERNAL OVERRIDE"])

        // Resolve conflict using .keepBoth and verify result is auto-saved and undoable
        vm.resolveConflict(using: .keepBoth)
        XCTAssertNil(vm.activeConflict)
        let expectedKeepBoth = [
            "# Shared Spec",
            "",
            "Section Alpha: LOCAL OVERRIDE",
            "Section Alpha: EXTERNAL OVERRIDE",
            "",
            "Section Beta: unchanged middle",
            "",
            "Section Gamma: updated by external agent"
        ].joined(separator: "\n")
        XCTAssertEqual(vm.markdownText, expectedKeepBoth)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), expectedKeepBoth)

        // Undo the conflict resolution and verify it restores the pre-resolution local buffer
        vm.undo()
        XCTAssertEqual(vm.markdownText, localConflicting)
    }

    @MainActor
    func testEdgeCaseEmptyFileTruncationsNewlinesAndIdempotentConcurrentEdits() throws {
        let tempDir = try makeTemporaryDirectory("FolioEdgeCasesTest")

        // 1. Initially empty file ("") modified both externally and locally -> must detect conflict!
        let emptyFile = tempDir.appendingPathComponent("EmptyStart.md")
        try "".write(to: emptyFile, atomically: true, encoding: .utf8)

        let vm = makeIsolatedViewModel()

        vm.autoSaveDelay = 0
        vm.openFile(at: emptyFile)
        XCTAssertEqual(vm.markdownText, "")

        try "External first line".write(to: emptyFile, atomically: true, encoding: .utf8)
        vm.handleEditorTextEdited("Local first line", selectedRange: NSRange(location: 16, length: 0))
        XCTAssertNotNil(vm.activeConflict, "Concurrent edits starting from an empty file must detect conflict instead of overwriting")

        // Self-healing conflict: if the external file on disk is updated to match local, conflict auto-clears
        try "Local first line".write(to: emptyFile, atomically: true, encoding: .utf8)
        vm.checkForExternalFileChanges(for: emptyFile)
        XCTAssertNil(vm.activeConflict, "Conflict should self-heal when external file matches local buffer")
        XCTAssertFalse(vm.isDirty)

        // 2. External truncation to completely empty file ("") and undo back to previous text
        try "".write(to: emptyFile, atomically: true, encoding: .utf8)
        vm.checkForExternalFileChanges(for: emptyFile)
        XCTAssertEqual(vm.markdownText, "")
        XCTAssertNotNil(vm.externalUpdateNotice)
        vm.undo()
        XCTAssertEqual(vm.markdownText, "Local first line")
        XCTAssertEqual(try String(contentsOf: emptyFile, encoding: .utf8), "Local first line")

        // 3. Idempotent concurrent edits (local and external make the exact same edit to the same line)
        let idempotentBase = "Line 1\nLine 2\nLine 3\n"
        try idempotentBase.write(to: emptyFile, atomically: true, encoding: .utf8)
        vm.checkForExternalFileChanges(for: emptyFile)
        XCTAssertEqual(vm.markdownText, idempotentBase)

        let identicalModification = "Line 1\nLine 2 — modified identically by both!\nLine 3\n"
        try identicalModification.write(to: emptyFile, atomically: true, encoding: .utf8)
        vm.handleEditorTextEdited(identicalModification, selectedRange: NSRange(location: 10, length: 0))
        XCTAssertNil(vm.activeConflict, "Identical concurrent modifications to the same line must merge cleanly without false conflict")
        XCTAssertEqual(vm.markdownText, identicalModification)
    }

    @MainActor
    func testAutosaveWatcherEchoDuringContinuedTypingDoesNotRevertOrCorruptBase() throws {
        let tempDir = try makeTemporaryDirectory("FolioWatcherEchoTest")
        let fileURL = tempDir.appendingPathComponent("Chapter.tex")
        let initial = "% Header comment\nLine 1\nLine 2\nLine 3\n"
        try initial.write(to: fileURL, atomically: true, encoding: .utf8)

        let vm = makeIsolatedViewModel()
        vm.autoSaveDelay = 10.0
        vm.openFile(at: fileURL)

        let afterFirstEdit = "% Header comment\nLine 1\nLine 2 edited\nLine 3\n"
        vm.handleEditorTextEdited(afterFirstEdit, selectedRange: NSRange(location: 30, length: 0))
        vm.flushPendingAutoSave()
        XCTAssertEqual(vm.lastSavedDiskContent, afterFirstEdit)
        XCTAssertFalse(vm.isDirty)

        // User continues typing on Line 3 before the watcher echo from flushPendingAutoSave() is processed
        let afterSecondEdit = "% Header comment\nLine 1\nLine 2 edited\nLine 3 typing\n"
        vm.handleEditorTextEdited(afterSecondEdit, selectedRange: NSRange(location: 44, length: 0))
        XCTAssertTrue(vm.isDirty)

        // First asynchronous watcher echo arrives while disk still has `afterFirstEdit`
        vm.checkForExternalFileChanges(for: fileURL)
        XCTAssertEqual(vm.markdownText, afterSecondEdit)
        XCTAssertEqual(vm.lastSavedDiskContent, afterFirstEdit, "Watcher echo must not advance lastSavedDiskContent to unsaved local text")
        XCTAssertTrue(vm.isDirty)

        // User types on Line 1, then a second watcher echo arrives before the debounced autosave fires
        let afterThirdEdit = "% Header comment\nLine 1 typing\nLine 2 edited\nLine 3 typing\n"
        vm.handleEditorTextEdited(afterThirdEdit, selectedRange: NSRange(location: 24, length: 0))
        vm.checkForExternalFileChanges(for: fileURL)
        XCTAssertEqual(vm.markdownText, afterThirdEdit, "Subsequent watcher echo must not 3-way merge stale disk state and revert Line 3")
        XCTAssertEqual(vm.lastSavedDiskContent, afterFirstEdit)
        XCTAssertTrue(vm.isDirty)
    }

    @MainActor
    func testExternalUpdateHighlightRangesExpireAndClearOnUserEditOrConflictResolution() async throws {
        let tempDir = try makeTemporaryDirectory("FolioHighlightExpiryTest")
        let fileURL = tempDir.appendingPathComponent("Notes.md")
        let initial = "- grid\n  - pagination\n  - query taps\n"
        try initial.write(to: fileURL, atomically: true, encoding: .utf8)

        let vm = makeIsolatedViewModel()
        vm.autoSaveDelay = 0
        vm.externalHighlightDurationNanoseconds = 60_000_000 // 60 ms
        vm.openFile(at: fileURL)

        // 1. External update highlights changed lines and automatically clears after the timer expires
        let updated1 = "- grid\n  - pagination\n  - client-side exclusions from filter\n  - query taps\n"
        try updated1.write(to: fileURL, atomically: true, encoding: .utf8)
        vm.checkForExternalFileChanges(for: fileURL)
        XCTAssertFalse(vm.externalUpdateHighlightRanges.isEmpty)

        for _ in 0..<250 {
            if vm.externalUpdateHighlightRanges.isEmpty { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(vm.externalUpdateHighlightRanges.isEmpty, "External update highlight must clear after timer expires")

        // 2. User edit immediately clears any active external update highlight without waiting for timer
        vm.externalHighlightDurationNanoseconds = 60_000_000_000
        let updated2 = "- grid\n  - pagination\n  - client-side exclusions from filter\n  - filters spacing\n  - query taps\n"
        try updated2.write(to: fileURL, atomically: true, encoding: .utf8)
        vm.checkForExternalFileChanges(for: fileURL)
        XCTAssertFalse(vm.externalUpdateHighlightRanges.isEmpty)

        let userEdited = updated2.replacingOccurrences(of: "pagination", with: "~~pagination~~")
        vm.handleEditorTextEdited(userEdited, selectedRange: NSRange(location: 10, length: 0))
        XCTAssertTrue(vm.externalUpdateHighlightRanges.isEmpty, "Editing the document must immediately clear stale external update highlights")

        // 3. Conflict resolution highlights also expire automatically
        vm.externalHighlightDurationNanoseconds = 60_000_000
        let diskConflict = userEdited.replacingOccurrences(of: "query taps", with: "query taps (remote)")
        try diskConflict.write(to: fileURL, atomically: true, encoding: .utf8)
        let localConflict = userEdited.replacingOccurrences(of: "query taps", with: "query taps (local)")
        vm.handleEditorTextEdited(localConflict, selectedRange: NSRange(location: 10, length: 0))
        XCTAssertNotNil(vm.activeConflict)

        vm.resolveConflict(using: .keepBoth)
        XCTAssertFalse(vm.externalUpdateHighlightRanges.isEmpty)

        for _ in 0..<250 {
            if vm.externalUpdateHighlightRanges.isEmpty { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(vm.externalUpdateHighlightRanges.isEmpty, "Conflict resolution highlight must also clear after timer expires")
    }

    @MainActor
    func testGitCheckoutRevertToEarlierSelfWriteIsDetectedAndNotClobbered() throws {
        let dir = try makeTemporaryDirectory("folio-git-revert")
        let fileURL = dir.appendingPathComponent("notes.md")
        try "v1\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vm = makeIsolatedViewModel()
        vm.autoSaveEnabled = true
        vm.autoSaveDelay = 0
        vm.openFile(at: fileURL)

        vm.handleEditorTextEdited("v2\n", selectedRange: NSRange(location: 3, length: 0))
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "v2\n")

        // Simulate `git checkout notes.md` reverting disk back to "v1\n" (which is in recentSelfWrites).
        try "v1\n".write(to: fileURL, atomically: true, encoding: .utf8)
        vm.checkForExternalFileChanges(for: fileURL)
        XCTAssertEqual(vm.markdownText, "v1\n", "External revert to a prior saved version must not be ignored as a self-write echo")
    }

    @MainActor
    func testManualSaveCancelGuardAndDirtySessionRelaunchPreservesBaseForThreeWayMerge() throws {
        let dir = try makeTemporaryDirectory("folio-relaunch-merge")
        let fileA = dir.appendingPathComponent("a.md")
        let fileB = dir.appendingPathComponent("b.md")
        let base = "Alpha\nMiddle\nOmega\n"
        try base.write(to: fileA, atomically: true, encoding: .utf8)
        try "Other\n".write(to: fileB, atomically: true, encoding: .utf8)

        let defaults = isolatedDefaults()
        let vm = makeIsolatedViewModel(defaults: defaults)
        vm.openFile(at: fileA)
        vm.autoSaveEnabled = false
        vm.handleEditorTextEdited("Alpha local\nMiddle\nOmega\n", selectedRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(vm.isDirty)

        vm.confirmUnsavedFileSwitch = { _ in .cancel }
        vm.openFile(at: fileB)
        XCTAssertEqual(vm.currentFileURL?.standardizedFileURL, fileA.standardizedFileURL)
        XCTAssertEqual(vm.markdownText, "Alpha local\nMiddle\nOmega\n")

        // Simulate external `git pull` modifying line 3 on disk while Folio is closed.
        try "Alpha\nMiddle\nOmega remote\n".write(to: fileA, atomically: true, encoding: .utf8)

        let restored = makeIsolatedViewModel(defaults: defaults)
        XCTAssertEqual(restored.markdownText, "Alpha local\nMiddle\nOmega\n")
        XCTAssertEqual(restored.lastSavedDiskContent, base)
        restored.autoSaveEnabled = true
        restored.autoSaveDelay = 0
        restored.handleEditorTextEdited("Alpha local!\nMiddle\nOmega\n", selectedRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(restored.markdownText, "Alpha local!\nMiddle\nOmega remote\n")
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), "Alpha local!\nMiddle\nOmega remote\n")
    }

    func testCRLFThreeWayMergeAndInteractiveKeepBothNoExtraBlankLineAndStrictUTF8Snapshot() throws {
        let crlfBase = "Line 1\r\nLine 2\r\nLine 3\r\n"
        let lfLocal = "Line 1 local\nLine 2\nLine 3\n"
        let crlfExternal = "Line 1\r\nLine 2\r\nLine 3 external\r\n"
        let merged = ThreeWayDocumentMerger.merge(
            base: crlfBase,
            local: lfLocal,
            external: crlfExternal,
            fileURL: URL(fileURLWithPath: "/tmp/crlf.md")
        )
        if case .clean(let text, let wasAutoMerged) = merged {
            XCTAssertTrue(wasAutoMerged)
            XCTAssertEqual(text, "Line 1 local\nLine 2\nLine 3 external\n")
        } else {
            XCTFail("Expected clean 3-way merge across CRLF/LF")
        }

        let conflictRes = ThreeWayDocumentMerger.merge(
            base: "Orig\n",
            local: "A\n",
            external: "B\n",
            fileURL: URL(fileURLWithPath: "/tmp/conflict.md")
        )
        guard case .conflict(var conflict) = conflictRes, let hunkID = conflict.hunks.first?.id else {
            return XCTFail("Expected conflict")
        }
        conflict.setResolution(.keepBoth, forHunkID: hunkID)
        XCTAssertEqual(conflict.resolvedText(using: nil), "A\nB\n")

        let latin1B64 = Data([0x43, 0x61, 0x66, 0xE9]).base64EncodedString()
        let badStream = "===FOLIO_FILE===\tlegacy.tex\t1700000000\n\(latin1B64)\n===FOLIO_END===\n"
        XCTAssertThrowsError(try SSHRemoteTransport.parseSnapshotOutputStrict(badStream, host: "cluster.edu"))

        // CRLF diff ranges, cursor anchoring, and CRLF preservation when local uses CRLF:
        let oldCRLF = "A\r\nMid\r\nZ\r\n"
        let newCRLF = "AA\r\nMid\r\nZZ\r\n"
        let crlfDiff = DocumentLineDiff.computeDiff(from: oldCRLF, to: newCRLF)
        let nsNew = newCRLF as NSString
        XCTAssertEqual(crlfDiff.changedCharacterRanges.map(nsNew.substring(with:)), ["AA\r\n", "ZZ\r\n"])
        let anchored = DocumentLineDiff.adjustedSelection(
            for: NSRange(location: 3, length: 3),
            inOldText: oldCRLF,
            toNewText: newCRLF
        )
        XCTAssertEqual(nsNew.substring(with: anchored), "Mid")

        let crlfLocalMerged = ThreeWayDocumentMerger.merge(
            base: crlfBase,
            local: "Line 1 local\r\nLine 2\r\nLine 3\r\n",
            external: crlfExternal,
            fileURL: URL(fileURLWithPath: "/tmp/crlf2.md")
        )
        XCTAssertEqual(crlfLocalMerged, .clean(mergedText: "Line 1 local\r\nLine 2\r\nLine 3 external\r\n", wasAutoMerged: true))
    }

    @MainActor
    func testNonUTF8DiskGuardAndWindowCloseVsTerminationUnsavedLifecycle() throws {
        let dir = try makeTemporaryDirectory("folio-window-close")
        let binURL = dir.appendingPathComponent("binary.md")
        try "hello\n".write(to: binURL, atomically: true, encoding: .utf8)

        let defaults = isolatedDefaults()
        let registry = DocumentWindowRegistry(userDefaults: defaults)
        let vm = registry.makeViewModel(for: DocumentWindowValue(initialFileURL: binURL))
        vm.autoSaveEnabled = true
        vm.autoSaveDelay = 0

        // External write places invalid UTF-8 bytes on disk; autosave must refuse to clobber them.
        let rawNonUTF8 = Data([0xFF, 0xFE, 0x80, 0x00])
        try rawNonUTF8.write(to: binURL, options: .atomic)
        vm.handleEditorTextEdited("hello world\n", selectedRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(try Data(contentsOf: binURL), rawNonUTF8)
        XCTAssertTrue(vm.isDirty)

        // Window close (`windowShouldClose`) prompts and cancels, while termination does not prompt,
        // and choosing `.save` 3-way merges external edits instead of overwriting them.
        let mergeURL = dir.appendingPathComponent("manual.md")
        try "Top\nMid\nBot\n".write(to: mergeURL, atomically: true, encoding: .utf8)
        vm.autoSaveEnabled = false
        vm.confirmUnsavedFileSwitch = { _ in .discard }
        vm.openFile(at: mergeURL)
        XCTAssertEqual(vm.currentFileURL?.standardizedFileURL, mergeURL.standardizedFileURL)
        vm.handleEditorTextEdited("Top local\nMid\nBot\n", selectedRange: NSRange(location: 0, length: 0))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        registry.attach(window, to: vm)

        var promptCount = 0
        vm.confirmUnsavedFileSwitch = { _ in
            promptCount += 1
            return .cancel
        }
        XCTAssertEqual(window.delegate?.windowShouldClose?(window), false)
        XCTAssertEqual(promptCount, 1)

        // Termination (`Cmd+Q`) must NOT invoke the interactive prompt.
        vm.flushPendingAutoSaveForTermination()
        XCTAssertEqual(promptCount, 1)

        // External edit modifies line 3; choosing `.save` on window close must 3-way merge both edits.
        try "Top\nMid\nBot external\n".write(to: mergeURL, atomically: true, encoding: .utf8)
        vm.confirmUnsavedFileSwitch = { _ in
            promptCount += 1
            return .save
        }
        XCTAssertEqual(window.delegate?.windowShouldClose?(window), true)
        XCTAssertEqual(try String(contentsOf: mergeURL, encoding: .utf8), "Top local\nMid\nBot external\n")
    }
}
