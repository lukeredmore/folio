import AppKit
@_exported import FolioEditor
@_exported import FolioModels
import Foundation
import Observation
import os

/// Per-window/tab document buffer, autosave, undo availability, external file sync/conflict state,
/// outline headings, document statistics, and companion selection comments.
///
/// SwiftUI views using Swift Observation only re-render when the specific property they read
/// mutates (e.g., `SidebarView` reads `headings` and `currentFileURL`, so typing characters inside
/// a paragraph does not re-evaluate the sidebar tree at all).
@MainActor
@Observable
public final class DocumentSyncController {

    // MARK: - Core Buffer & File State

    public var markdownText: String
    public var currentFileURL: URL?
    public var isDirty: Bool = false

    // MARK: - Autosave, Undo & External Sync / Conflict State

    public var autoSaveEnabled: Bool = true
    public var lastAutoSavedAt: Date?
    public var lastSavedDiskContent: String = ""
    public var canUndo: Bool = false
    public var canRedo: Bool = false
    public var externalUpdateNotice: ExternalUpdateNotice?
    public var externalUpdateHighlightRanges: [NSRange] = []
    public var showExternalUpdateDiffModal: Bool = false
    public var activeConflict: DocumentConflict?
    public var showConflictResolverModal: Bool = false

    // MARK: - Outline, Statistics & Navigation

    public var headings: [OutlineHeading] = []
    public var activeHeadingID: String?
    public var stats: DocumentStats = DocumentStats()
    public var pendingScrollToCharacterLocation: Int?

    // MARK: - Selection Tooltip & Companion Comments

    public var selectionComments: [SelectionComment] = []
    public var activeCommentID: UUID?
    public var showCommentsSidebar: Bool = true
    public var activeCommentDraftRange: NSRange?
    public var activeCommentDraftText: String = ""
    public var selectionTooltipAnchor: SelectionTooltipAnchor?

    // MARK: - Non-UI Bookkeeping (`@ObservationIgnored`)

    @ObservationIgnored public let undoTimelineStore: UndoTimelineStore
    @ObservationIgnored let workspaceFileWatcher: POSIXWorkspaceFileWatcher
    @ObservationIgnored public var externalHighlightDurationNanoseconds: UInt64 = 8_000_000_000
    @ObservationIgnored public var currentSelectedRange: NSRange = NSRange(location: 0, length: 0)
    @ObservationIgnored public var currentSelectionDirection: SelectionDirection = .forward
    @ObservationIgnored public var isLiveKeystrokeInProgress: Bool = false
    @ObservationIgnored public var autoSaveDelay: TimeInterval = 1.0

    @ObservationIgnored var untouchedNewFile: (url: URL, template: String)?
    @ObservationIgnored var hasUnpersistedUndoChanges: Bool = false
    @ObservationIgnored var isApplyingInternalStateChange: Bool = false
    @ObservationIgnored var pendingEditOrigin: UndoEntryOrigin = .userTyping
    @ObservationIgnored var pendingEditSummary: String?
    @ObservationIgnored var canCoalesceLiveTyping: Bool = false
    @ObservationIgnored var recentSelfWrites = SelfWriteHistory()
    @ObservationIgnored var pendingAutoSaveWorkItem: DispatchWorkItem?
    @ObservationIgnored var perfCounters = WorkspacePerfCounters()
    @ObservationIgnored var pendingRemoteUploads: [URL: String?] = [:]
    @ObservationIgnored var remoteUploadsInFlight: Set<URL> = []

    private struct CleanupHandles {
        var terminationObserver: NSObjectProtocol?
        var externalHighlightClearTask: Task<Void, Never>?
    }

    @ObservationIgnored private let cleanupHandles = OSAllocatedUnfairLock(uncheckedState: CleanupHandles())

    var terminationObserver: NSObjectProtocol? {
        get { cleanupHandles.withLockUnchecked { $0.terminationObserver } }
        set { cleanupHandles.withLockUnchecked { $0.terminationObserver = newValue } }
    }

    var externalHighlightClearTask: Task<Void, Never>? {
        get { cleanupHandles.withLockUnchecked { $0.externalHighlightClearTask } }
        set { cleanupHandles.withLockUnchecked { $0.externalHighlightClearTask = newValue } }
    }

    var parentDirWatchDescriptor: Int32 { workspaceFileWatcher.parentDirectoryDescriptor }
    var watchedFileInode: UInt64 { workspaceFileWatcher.watchedFileInode }

    init(
        initialText: String,
        undoTimelineStore: UndoTimelineStore,
        workspaceFileWatcher: POSIXWorkspaceFileWatcher
    ) {
        self.markdownText = initialText
        self.undoTimelineStore = undoTimelineStore
        self.workspaceFileWatcher = workspaceFileWatcher
    }

    deinit {
        let (observer, clearTask) = cleanupHandles.withLockUnchecked { state -> (NSObjectProtocol?, Task<Void, Never>?) in
            let obs = state.terminationObserver
            let task = state.externalHighlightClearTask
            state.terminationObserver = nil
            state.externalHighlightClearTask = nil
            return (obs, task)
        }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        clearTask?.cancel()
        workspaceFileWatcher.stopWatchingCurrentFile()
    }
}
