import AppKit
import Observation
import os
import XCTest
@testable import FolioEditor
@testable import FolioEditorTestSupport
@testable import FolioModels
@testable import FolioWorkspace
@testable import FolioWorkspaceTestSupport

/// Verifies that `EditorWorkspaceViewModel` is decomposed into three fine-grained `@Observable`
/// domain stores (`EditorPreferencesStore`, `DocumentSyncController`, `WorkspaceSidebarController`),
/// that `DocumentWindowRegistry` shares a single `EditorPreferencesStore` across open tabs/windows,
/// and that typing in a document buffer does not invalidate `SidebarView` or `EditorPreferencesStore`
/// observation scopes.
@MainActor
final class WorkspaceObservableStoresTests: XCTestCase {

    func testRegistryWindowsShareSinglePreferencesStoreAndIsolateDocumentAndSidebarStores() throws {
        let defaults = isolatedDefaults()
        let mirrorDir = try makeTemporaryDirectory("FolioObservableStoresMirror")
        let workspaceDir = try makeTemporaryDirectory("FolioObservableStoresWorkspace")
        let fileA = workspaceDir.appendingPathComponent("a.md")
        let fileB = workspaceDir.appendingPathComponent("b.md")
        try "# Doc A\n\nBody A.\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# Doc B\n\nBody B.\n".write(to: fileB, atomically: true, encoding: .utf8)

        let manager = RemoteWorkspaceManager(mirrorBaseDirectory: mirrorDir, userDefaults: defaults)
        let registry = DocumentWindowRegistry(userDefaults: defaults, remoteWorkspaceManager: manager)
        let first = registry.makeViewModel(
            for: DocumentWindowValue(initialFileURL: fileA, initialWorkspaceURL: workspaceDir)
        )
        let second = registry.makeViewModel(
            for: DocumentWindowValue(initialFileURL: fileB, initialWorkspaceURL: workspaceDir)
        )
        addTeardownBlock { @MainActor in
            for vm in [first, second] {
                vm.pendingAutoSaveWorkItem?.cancel()
                vm.pendingAutoSaveWorkItem = nil
                vm.stopWatchingCurrentFile()
                vm.stopWatchingWorkspaceFolders()
            }
        }

        XCTAssertTrue(
            first.preferences === registry.preferencesStore && second.preferences === registry.preferencesStore,
            "All windows in a DocumentWindowRegistry must share one EditorPreferencesStore instance"
        )
        XCTAssertFalse(
            first.document === second.document,
            "Each tab must own its own isolated DocumentSyncController"
        )
        XCTAssertFalse(
            first.sidebar === second.sidebar,
            "Each window/tab must own its own isolated WorkspaceSidebarController"
        )

        first.preferences.sourceCodeMode = true
        first.preferences.typewriterMode = true
        first.preferences.printOrientation = .landscape
        first.preferences.sourceLineWidth = 72
        XCTAssertTrue(second.sourceCodeMode)
        XCTAssertTrue(second.typewriterMode)
        XCTAssertEqual(second.printOrientation, .landscape)
        XCTAssertEqual(second.sourceLineWidth, 72)
        XCTAssertTrue(defaults.bool(forKey: EditorPreferencesStore.sourceCodeModeDefaultsKey))
        XCTAssertEqual(defaults.integer(forKey: EditorPreferencesStore.sourceLineWidthDefaultsKey), 72)

        first.showSidebar = false
        first.workspaceSearchQuery = "Body A"
        XCTAssertTrue(second.showSidebar, "Per-window sidebar visibility must remain isolated per window")
        XCTAssertEqual(second.workspaceSearchQuery, "", "Workspace search query must remain isolated per window")
    }

    func testTypingParagraphTextDoesNotInvalidateSidebarOrPreferencesObservationScopes() throws {
        let defaults = isolatedDefaults()
        let workspaceDir = try makeTemporaryDirectory("FolioObservationIsolation")
        let docURL = workspaceDir.appendingPathComponent("notes.md")
        try "# Architecture\n\nInitial paragraph.\n".write(to: docURL, atomically: true, encoding: .utf8)

        let vm = makeIsolatedViewModel(defaults: defaults)
        vm.autoSaveDelay = 60
        vm.loadWorkspaceFolder(workspaceDir)
        vm.openFile(at: docURL)
        addTeardownBlock { @MainActor in
            vm.pendingAutoSaveWorkItem?.cancel()
            vm.pendingAutoSaveWorkItem = nil
            vm.stopWatchingCurrentFile()
            vm.stopWatchingWorkspaceFolders()
        }

        let sidebarInvalidations = OSAllocatedUnfairLock(initialState: 0)
        let preferencesInvalidations = OSAllocatedUnfairLock(initialState: 0)
        let outlineInvalidations = OSAllocatedUnfairLock(initialState: 0)
        let documentTextInvalidations = OSAllocatedUnfairLock(initialState: 0)

        withObservationTracking {
            _ = vm.showSidebar
            _ = vm.activeSidebarTab
            _ = vm.rootFileNodes
            _ = vm.flatMarkdownFiles
            _ = vm.workspaceSearchQuery
            _ = vm.currentFileURL
        } onChange: {
            sidebarInvalidations.withLock { $0 += 1 }
        }

        withObservationTracking {
            _ = vm.theme
            _ = vm.typography
            _ = vm.sourceCodeMode
            _ = vm.prettyModeEnabled
            _ = vm.focusMode
        } onChange: {
            preferencesInvalidations.withLock { $0 += 1 }
        }

        withObservationTracking {
            _ = vm.headings
            _ = vm.activeHeadingID
        } onChange: {
            outlineInvalidations.withLock { $0 += 1 }
        }

        withObservationTracking {
            _ = vm.markdownText
        } onChange: {
            documentTextInvalidations.withLock { $0 += 1 }
        }

        let updatedProse = "# Architecture\n\nInitial paragraph with additional prose typed live.\n"
        vm.isLiveKeystrokeInProgress = true
        vm.handleEditorTextEdited(
            updatedProse,
            selectedRange: NSRange(location: (updatedProse as NSString).length - 1, length: 0)
        )
        vm.isLiveKeystrokeInProgress = false

        XCTAssertEqual(
            documentTextInvalidations.withLock { $0 },
            1,
            "Readers of document.markdownText must observe the buffer edit"
        )
        XCTAssertEqual(
            sidebarInvalidations.withLock { $0 },
            0,
            "Typing prose must not invalidate sidebar file-tree or search observers"
        )
        XCTAssertEqual(
            preferencesInvalidations.withLock { $0 },
            0,
            "Typing prose must not invalidate theme, typography, or mode observers"
        )
        XCTAssertEqual(
            outlineInvalidations.withLock { $0 },
            0,
            "Typing prose without changing headings must not invalidate outline heading observers"
        )

        // Now mutate a heading and a sidebar property and verify the original observers fire once.
        let updatedHeading = "# Architecture v2\n\nInitial paragraph with additional prose typed live.\n"
        vm.handleEditorTextEdited(
            updatedHeading,
            selectedRange: NSRange(location: 17, length: 0)
        )
        XCTAssertEqual(
            outlineInvalidations.withLock { $0 },
            1,
            "Changing a heading title must notify outline heading observers"
        )

        vm.workspaceSearchQuery = "prose"
        XCTAssertEqual(
            sidebarInvalidations.withLock { $0 },
            1,
            "Mutating sidebar search state must notify sidebar observers"
        )

        vm.sourceCodeMode.toggle()
        XCTAssertEqual(
            preferencesInvalidations.withLock { $0 },
            1,
            "Toggling an editor mode must notify preference observers"
        )
    }
}
