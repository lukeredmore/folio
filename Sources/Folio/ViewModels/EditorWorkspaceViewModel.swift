import AppKit
import Combine
@_exported import FolioEditor
@_exported import FolioModels
import Foundation
import Observation
import SwiftUI

/// Facade coordinating one document window/tab's three `@Observable` domain controllers:
/// - `preferences` (`EditorPreferencesStore`): shared app-wide across all open windows/tabs.
/// - `document` (`DocumentSyncController`): per-tab buffer, autosave, undo, external sync/conflict, and comments.
/// - `sidebar` (`WorkspaceSidebarController`): per-window sidebar folders, file tree, search, Quick Open, and modals.
///
/// Retains `ObservableObject` conformance with an explicit `objectWillChange` publisher so
/// menu-bar `@FocusedObject` routing and deterministic `EditorHarness` invalidation counters
/// observe mutations cleanly without 80 separate Combine `@Published` wrappers.
@MainActor
@Observable
public final class EditorWorkspaceViewModel: ObservableObject, HybridMarkdownWorkspaceDelegate {

    // MARK: - Domain Controllers

    public let preferences: EditorPreferencesStore
    public let document: DocumentSyncController
    public let sidebar: WorkspaceSidebarController

    // MARK: - Core Dependencies & Window Identity

    @ObservationIgnored public let remoteWorkspaceManager: RemoteWorkspaceManager
    @ObservationIgnored public let userDefaults: UserDefaults
    @ObservationIgnored public let documentWindow: DocumentWindowContext?
    @ObservationIgnored weak var windowRegistry: DocumentWindowRegistry?
    @ObservationIgnored public weak var hostWindow: NSWindow?
    @ObservationIgnored public weak var activeTextView: HybridMarkdownTextView?
    @ObservationIgnored let workspaceFileWatcher: POSIXWorkspaceFileWatcher
    @ObservationIgnored var cancellables: Set<AnyCancellable> = []
    @ObservationIgnored var isRestoringState: Bool = true

    func emitWillChangeIfLive() {
        if !isRestoringState {
            objectWillChange.send()
        }
    }

    // MARK: - Document & Editor State (`DocumentSyncController`)

    public var markdownText: String {
        get { document.markdownText }
        set {
            let oldValue = document.markdownText
            guard oldValue != newValue else {
                if !isRestoringState && !isApplyingInternalStateChange {
                    persistDocumentSessionState()
                }
                return
            }
            emitWillChangeIfLive()
            document.markdownText = newValue
            guard !isRestoringState else { return }
            if !isApplyingInternalStateChange {
                clearExternalUpdateHighlights()
                let allowCoalesce = isLiveKeystrokeInProgress && canCoalesceLiveTyping
                recordUndoStep(
                    from: oldValue,
                    to: newValue,
                    previousSelection: currentSelectedRange,
                    newSelection: currentSelectedRange,
                    origin: pendingEditOrigin,
                    summary: pendingEditSummary,
                    allowCoalescing: allowCoalesce
                )
                pendingEditOrigin = .userTyping
                pendingEditSummary = nil
                reconcileSelectionComments(from: oldValue, to: newValue)
                updateStatsWithoutRedundantPublish(for: newValue, selectedRange: currentSelectedRange)
                if activeTextView == nil {
                    let analysis = MarkdownLiveStyler.applyStyles(
                        to: NSTextStorage(string: newValue),
                        theme: theme,
                        typography: typography,
                        sourceCodeMode: sourceCodeMode,
                        focusMode: focusMode,
                        selectedRange: currentSelectedRange,
                        baseDirectoryURL: currentFileURL?.deletingLastPathComponent() ?? workspaceFolderURL,
                        fileURL: currentFileURL
                    )
                    document.headings = analysis.headings
                }
                scheduleAutoSave()
            } else {
                // `isApplyingInternalStateChange` suppresses duplicate undo/restyle side effects
                // when `handleEditorTextEdited` or `applyProgrammaticBufferState` writes the buffer.
            }
        }
    }

    public var currentFileURL: URL? {
        get { document.currentFileURL }
        set {
            let oldValue = document.currentFileURL
            if oldValue != newValue {
                emitWillChangeIfLive()
                document.currentFileURL = newValue
            }
            guard !isRestoringState else { return }
            persistCurrentFileBookmark()
            persistDocumentSessionState()
            refreshUndoRedoAvailability()
            if oldValue?.resolvingSymlinksInPath().standardizedFileURL
                != newValue?.resolvingSymlinksInPath().standardizedFileURL
            {
                windowRegistry?.viewModelDidChangeCurrentFile(self, to: newValue)
            }
        }
    }

    public var isDirty: Bool {
        get { document.isDirty }
        set {
            let oldValue = document.isDirty
            guard oldValue != newValue else { return }
            emitWillChangeIfLive()
            document.isDirty = newValue
            guard !isRestoringState else { return }
            if !isLiveKeystrokeInProgress || autoSaveDelay <= 0 {
                persistDocumentSessionState()
            }
        }
    }

    public var autoSaveEnabled: Bool {
        get { document.autoSaveEnabled }
        set {
            guard document.autoSaveEnabled != newValue else { return }
            emitWillChangeIfLive()
            document.autoSaveEnabled = newValue
        }
    }

    public var lastAutoSavedAt: Date? {
        get { document.lastAutoSavedAt }
        set {
            guard document.lastAutoSavedAt != newValue else { return }
            emitWillChangeIfLive()
            document.lastAutoSavedAt = newValue
        }
    }

    public var lastSavedDiskContent: String {
        get { document.lastSavedDiskContent }
        set {
            guard document.lastSavedDiskContent != newValue else { return }
            document.lastSavedDiskContent = newValue
        }
    }

    public var canUndo: Bool {
        get { document.canUndo }
        set {
            guard document.canUndo != newValue else { return }
            emitWillChangeIfLive()
            document.canUndo = newValue
        }
    }

    public var canRedo: Bool {
        get { document.canRedo }
        set {
            guard document.canRedo != newValue else { return }
            emitWillChangeIfLive()
            document.canRedo = newValue
        }
    }

    public var externalUpdateNotice: ExternalUpdateNotice? {
        get { document.externalUpdateNotice }
        set {
            guard document.externalUpdateNotice != newValue else { return }
            emitWillChangeIfLive()
            document.externalUpdateNotice = newValue
        }
    }

    public var externalUpdateHighlightRanges: [NSRange] {
        get { document.externalUpdateHighlightRanges }
        set {
            if document.externalUpdateHighlightRanges != newValue {
                emitWillChangeIfLive()
                document.externalUpdateHighlightRanges = newValue
            }
            if let tv = activeTextView, tv.externalUpdateHighlightRanges != newValue {
                tv.externalUpdateHighlightRanges = newValue
            }
        }
    }

    public enum UnsavedSwitchDecision: Equatable, Sendable {
        case save
        case discard
        case cancel
    }
    /// Optional hook to confirm leaving an unsaved file when `autoSaveEnabled` is false.
    @ObservationIgnored public var confirmUnsavedFileSwitch: ((URL) -> UnsavedSwitchDecision)?

    public var externalHighlightDurationNanoseconds: UInt64 {
        get { document.externalHighlightDurationNanoseconds }
        set { document.externalHighlightDurationNanoseconds = newValue }
    }

    public var showExternalUpdateDiffModal: Bool {
        get { document.showExternalUpdateDiffModal }
        set {
            guard document.showExternalUpdateDiffModal != newValue else { return }
            emitWillChangeIfLive()
            document.showExternalUpdateDiffModal = newValue
        }
    }

    public var activeConflict: DocumentConflict? {
        get { document.activeConflict }
        set {
            guard document.activeConflict != newValue else { return }
            emitWillChangeIfLive()
            document.activeConflict = newValue
        }
    }

    public var showConflictResolverModal: Bool {
        get { document.showConflictResolverModal }
        set {
            guard document.showConflictResolverModal != newValue else { return }
            emitWillChangeIfLive()
            document.showConflictResolverModal = newValue
        }
    }

    var undoTimelineStore: UndoTimelineStore { document.undoTimelineStore }
    let tableLayoutStore: TableLayoutStore
    var perFileUndoTimelines: [String: DocumentUndoTimeline] {
        get { document.undoTimelineStore.timelines }
        _modify { yield &document.undoTimelineStore.timelines }
    }

    var untouchedNewFile: (url: URL, template: String)? {
        get { document.untouchedNewFile }
        set { document.untouchedNewFile = newValue }
    }

    var hasUnpersistedUndoChanges: Bool {
        get { document.hasUnpersistedUndoChanges }
        set { document.hasUnpersistedUndoChanges = newValue }
    }

    public var currentSelectedRange: NSRange {
        get { document.currentSelectedRange }
        set { document.currentSelectedRange = newValue }
    }

    public var currentSelectionDirection: SelectionDirection {
        get { document.currentSelectionDirection }
        set { document.currentSelectionDirection = newValue }
    }

    var isApplyingInternalStateChange: Bool {
        get { document.isApplyingInternalStateChange }
        set { document.isApplyingInternalStateChange = newValue }
    }

    var pendingEditOrigin: UndoEntryOrigin {
        get { document.pendingEditOrigin }
        set { document.pendingEditOrigin = newValue }
    }

    var pendingEditSummary: String? {
        get { document.pendingEditSummary }
        set { document.pendingEditSummary = newValue }
    }

    var canCoalesceLiveTyping: Bool {
        get { document.canCoalesceLiveTyping }
        set { document.canCoalesceLiveTyping = newValue }
    }

    public var isLiveKeystrokeInProgress: Bool {
        get { document.isLiveKeystrokeInProgress }
        set { document.isLiveKeystrokeInProgress = newValue }
    }

    var recentSelfWrites: SelfWriteHistory {
        get { document.recentSelfWrites }
        set { document.recentSelfWrites = newValue }
    }

    public var autoSaveDelay: TimeInterval {
        get { document.autoSaveDelay }
        set { document.autoSaveDelay = newValue }
    }

    var pendingAutoSaveWorkItem: DispatchWorkItem? {
        get { document.pendingAutoSaveWorkItem }
        set { document.pendingAutoSaveWorkItem = newValue }
    }

    var perfCounters: WorkspacePerfCounters {
        get { document.perfCounters }
        set { document.perfCounters = newValue }
    }

    var pendingRemoteUploads: [URL: String?] {
        get { document.pendingRemoteUploads }
        set { document.pendingRemoteUploads = newValue }
    }

    var remoteUploadsInFlight: Set<URL> {
        get { document.remoteUploadsInFlight }
        set { document.remoteUploadsInFlight = newValue }
    }

    var terminationObserver: NSObjectProtocol? {
        get { document.terminationObserver }
        set { document.terminationObserver = newValue }
    }

    var externalHighlightClearTask: Task<Void, Never>? {
        get { document.externalHighlightClearTask }
        set { document.externalHighlightClearTask = newValue }
    }

    var parentDirWatchDescriptor: Int32 { document.parentDirWatchDescriptor }
    var watchedFileInode: UInt64 { document.watchedFileInode }
    var folderWatchEntries: Set<String> { sidebar.folderWatchEntries }

    // MARK: - Outline, Statistics & Comments (`DocumentSyncController`)

    public var headings: [OutlineHeading] {
        get { document.headings }
        set {
            guard document.headings != newValue else { return }
            emitWillChangeIfLive()
            document.headings = newValue
        }
    }

    public var activeHeadingID: String? {
        get { document.activeHeadingID }
        set {
            guard document.activeHeadingID != newValue else { return }
            emitWillChangeIfLive()
            document.activeHeadingID = newValue
        }
    }

    public var stats: DocumentStats {
        get { document.stats }
        set {
            guard document.stats != newValue else { return }
            emitWillChangeIfLive()
            document.stats = newValue
        }
    }

    func updateStatsWithoutRedundantPublish(for text: String, selectedRange: NSRange? = nil) {
        let computed = DocumentStats.compute(for: text, selectedRange: selectedRange)
        if document.stats != computed {
            document.stats = computed
        }
    }

    public var pendingScrollToCharacterLocation: Int? {
        get { document.pendingScrollToCharacterLocation }
        set {
            guard document.pendingScrollToCharacterLocation != newValue else { return }
            emitWillChangeIfLive()
            document.pendingScrollToCharacterLocation = newValue
        }
    }

    public var selectionComments: [SelectionComment] {
        get { document.selectionComments }
        set {
            guard document.selectionComments != newValue else { return }
            emitWillChangeIfLive()
            document.selectionComments = newValue
        }
    }

    public var activeCommentID: UUID? {
        get { document.activeCommentID }
        set {
            guard document.activeCommentID != newValue else { return }
            emitWillChangeIfLive()
            document.activeCommentID = newValue
        }
    }

    public var showCommentsSidebar: Bool {
        get { document.showCommentsSidebar }
        set {
            guard document.showCommentsSidebar != newValue else { return }
            emitWillChangeIfLive()
            document.showCommentsSidebar = newValue
        }
    }

    public var activeCommentDraftRange: NSRange? {
        get { document.activeCommentDraftRange }
        set {
            guard document.activeCommentDraftRange != newValue else { return }
            emitWillChangeIfLive()
            document.activeCommentDraftRange = newValue
        }
    }

    public var activeCommentDraftText: String {
        get { document.activeCommentDraftText }
        set {
            guard document.activeCommentDraftText != newValue else { return }
            emitWillChangeIfLive()
            document.activeCommentDraftText = newValue
        }
    }

    public var selectionTooltipAnchor: SelectionTooltipAnchor? {
        get { document.selectionTooltipAnchor }
        set {
            guard document.selectionTooltipAnchor != newValue else { return }
            emitWillChangeIfLive()
            document.selectionTooltipAnchor = newValue
        }
    }

    // MARK: - App-Wide Preferences (`EditorPreferencesStore`)

    public var appearanceMode: EditorAppearanceMode {
        get { preferences.appearanceMode }
        set { preferences.appearanceMode = newValue }
    }

    public var systemIsDark: Bool {
        get { preferences.systemIsDark }
        set { preferences.systemIsDark = newValue }
    }

    public var effectiveIsDark: Bool {
        preferences.effectiveIsDark
    }

    public var customThemes: [EditorTheme] {
        get { preferences.customThemes }
        set { preferences.customThemes = newValue }
    }

    public var theme: EditorTheme {
        get { preferences.theme }
        set { preferences.theme = newValue }
    }

    public var typography: EditorTypographySettings {
        get { preferences.typography }
        set { preferences.typography = newValue }
    }

    public var sourceCodeMode: Bool {
        get { preferences.sourceCodeMode }
        set { preferences.sourceCodeMode = newValue }
    }

    public var prettyModeEnabled: Bool {
        get { preferences.prettyModeEnabled }
        set { preferences.prettyModeEnabled = newValue }
    }

    public var focusMode: Bool {
        get { preferences.focusMode }
        set { preferences.focusMode = newValue }
    }

    public var typewriterMode: Bool {
        get { preferences.typewriterMode }
        set { preferences.typewriterMode = newValue }
    }

    public var spellCheckEnabled: Bool {
        get { preferences.spellCheckEnabled }
        set { preferences.spellCheckEnabled = newValue }
    }

    public var sourceLineWidth: Int {
        get { preferences.sourceLineWidth }
        set { preferences.sourceLineWidth = newValue }
    }

    public var textAlignment: EditorTextAlignment {
        get { preferences.textAlignment }
        set { preferences.textAlignment = newValue }
    }

    /// Default layout mode for Markdown tables (Full Width with scroll, or Page Width).
    public var tableLayoutMode: TableLayoutMode {
        get { preferences.tableLayoutMode }
        set { preferences.tableLayoutMode = newValue }
    }

    /// Bumped whenever per-table overrides change so open editor views restyle immediately.
    public var tableLayoutRevision: UInt64 = 0

    public var currentTableLayoutOverrides: [String: TableLayoutOverride] {
        tableLayoutStore.loadIfNeeded(from: userDefaults)
        return tableLayoutStore.overrides(forDocument: undoTimelineKey(for: currentFileURL))
    }

    public func updateTableLayoutOverride(
        _ override: TableLayoutOverride,
        forTableKey tableKey: String,
        persist: Bool = true
    ) {
        let docKey = undoTimelineKey(for: currentFileURL)
        tableLayoutStore.loadIfNeeded(from: userDefaults)
        if persist {
            tableLayoutStore.setOverride(override, forDocument: docKey, tableKey: tableKey, defaults: userDefaults)
        } else {
            var docOverrides = tableLayoutStore.layoutsByDocument[docKey] ?? [:]
            if override.isEmpty {
                docOverrides.removeValue(forKey: tableKey)
            } else {
                docOverrides[tableKey] = override
            }
            tableLayoutStore.layoutsByDocument[docKey] = docOverrides
        }
        emitWillChangeIfLive()
        tableLayoutRevision &+= 1
    }

    public var printPaperSize: PrintPaperSize {
        get { preferences.printPaperSize }
        set { preferences.printPaperSize = newValue }
    }

    public var printOrientation: PrintOrientation {
        get { preferences.printOrientation }
        set { preferences.printOrientation = newValue }
    }

    public var printMargins: PrintPageMargins {
        get { preferences.printMargins }
        set { preferences.printMargins = newValue }
    }

    public var mediaCurlCommandPrefix: String {
        get { preferences.mediaCurlCommandPrefix }
        set { preferences.mediaCurlCommandPrefix = newValue }
    }

    public var useSSHAuthForMedia: Bool {
        get { preferences.useSSHAuthForMedia }
        set { preferences.useSSHAuthForMedia = newValue }
    }

    public var mediaSSHIdentityFile: String {
        get { preferences.mediaSSHIdentityFile }
        set { preferences.mediaSSHIdentityFile = newValue }
    }

    public var mediaSSHUser: String {
        get { preferences.mediaSSHUser }
        set { preferences.mediaSSHUser = newValue }
    }

    public var webSessionCookieFile: String {
        get { preferences.webSessionCookieFile }
        set { preferences.webSessionCookieFile = newValue }
    }

    public var trustedEmbedDomains: String {
        get { preferences.trustedEmbedDomains }
        set { preferences.trustedEmbedDomains = newValue }
    }

    public var wikiBaseURL: String {
        get { preferences.wikiBaseURL }
        set { preferences.wikiBaseURL = newValue }
    }

    public var wikiEmbedTemplates: String {
        get { preferences.wikiEmbedTemplates }
        set { preferences.wikiEmbedTemplates = newValue }
    }

    public var recentFileURLs: [URL] {
        get { preferences.recentFileURLs }
        set { preferences.recentFileURLs = newValue }
    }

    // MARK: - Sidebar, Workspace Files, Search & Modals (`WorkspaceSidebarController`)

    public var showSidebar: Bool {
        get { sidebar.showSidebar }
        set { sidebar.showSidebar = newValue }
    }

    public var activeSidebarTab: SidebarTab {
        get { sidebar.activeSidebarTab }
        set { sidebar.activeSidebarTab = newValue }
    }

    public var fileDisplayStyle: FileDisplayStyle {
        get { sidebar.fileDisplayStyle }
        set { sidebar.fileDisplayStyle = newValue }
    }

    public var fileSortOrder: FileSortOrder {
        get { sidebar.fileSortOrder }
        set { sidebar.fileSortOrder = newValue }
    }

    public var collapsedDirectoryPaths: Set<String> {
        get { sidebar.collapsedDirectoryPaths }
        set { sidebar.collapsedDirectoryPaths = newValue }
    }

    public var localSidebarFilters: [String: SidebarRootFilter] {
        get { sidebar.localSidebarFilters }
        set { sidebar.localSidebarFilters = newValue }
    }

    public var outlineFilterText: String {
        get { sidebar.outlineFilterText }
        set {
            guard sidebar.outlineFilterText != newValue else { return }
            emitWillChangeIfLive()
            sidebar.outlineFilterText = newValue
        }
    }

    public var showQuickOpen: Bool {
        get { sidebar.showQuickOpen }
        set {
            guard sidebar.showQuickOpen != newValue else { return }
            emitWillChangeIfLive()
            sidebar.showQuickOpen = newValue
        }
    }

    public var quickOpenQuery: String {
        get { sidebar.quickOpenQuery }
        set {
            guard sidebar.quickOpenQuery != newValue else { return }
            emitWillChangeIfLive()
            sidebar.quickOpenQuery = newValue
        }
    }

    public var quickOpenSelectedIndex: Int {
        get { sidebar.quickOpenSelectedIndex }
        set {
            guard sidebar.quickOpenSelectedIndex != newValue else { return }
            emitWillChangeIfLive()
            sidebar.quickOpenSelectedIndex = newValue
        }
    }

    public var showWordCountPopover: Bool {
        get { sidebar.showWordCountPopover }
        set {
            guard sidebar.showWordCountPopover != newValue else { return }
            emitWillChangeIfLive()
            sidebar.showWordCountPopover = newValue
        }
    }

    public var showInsertTableSheet: Bool {
        get { sidebar.showInsertTableSheet }
        set {
            guard sidebar.showInsertTableSheet != newValue else { return }
            emitWillChangeIfLive()
            sidebar.showInsertTableSheet = newValue
        }
    }

    public var showSettingsModal: Bool {
        get { sidebar.showSettingsModal }
        set {
            guard sidebar.showSettingsModal != newValue else { return }
            emitWillChangeIfLive()
            sidebar.showSettingsModal = newValue
        }
    }

    public var showFindReplaceBar: Bool {
        get { sidebar.showFindReplaceBar }
        set {
            guard sidebar.showFindReplaceBar != newValue else { return }
            emitWillChangeIfLive()
            sidebar.showFindReplaceBar = newValue
        }
    }

    public var showDocumentReplaceControls: Bool {
        get { sidebar.showDocumentReplaceControls }
        set {
            guard sidebar.showDocumentReplaceControls != newValue else { return }
            emitWillChangeIfLive()
            sidebar.showDocumentReplaceControls = newValue
        }
    }

    public var findBarFocusRequestID: Int {
        get { sidebar.findBarFocusRequestID }
        set {
            guard sidebar.findBarFocusRequestID != newValue else { return }
            emitWillChangeIfLive()
            sidebar.findBarFocusRequestID = newValue
        }
    }

    public var showAddRemoteModal: Bool {
        get { sidebar.showAddRemoteModal }
        set {
            guard sidebar.showAddRemoteModal != newValue else { return }
            emitWillChangeIfLive()
            sidebar.showAddRemoteModal = newValue
        }
    }

    public var findQuery: String {
        get { sidebar.findQuery }
        set {
            guard sidebar.findQuery != newValue else { return }
            emitWillChangeIfLive()
            sidebar.findQuery = newValue
        }
    }

    public var replaceQuery: String {
        get { sidebar.replaceQuery }
        set {
            guard sidebar.replaceQuery != newValue else { return }
            emitWillChangeIfLive()
            sidebar.replaceQuery = newValue
        }
    }

    public var expandedDiagram: ExpandedDiagram? {
        get { sidebar.expandedDiagram }
        set {
            guard sidebar.expandedDiagram?.id != newValue?.id else { return }
            emitWillChangeIfLive()
            sidebar.expandedDiagram = newValue
        }
    }

    public var workspaceFolderURL: URL? {
        get { sidebar.workspaceFolderURL }
        set {
            if sidebar.workspaceFolderURL != newValue {
                emitWillChangeIfLive()
                sidebar.workspaceFolderURL = newValue
            }
            guard !isRestoringState else { return }
            persistWorkspaceFolder(newValue)
        }
    }

    public var localFolderURLs: [URL] {
        get { sidebar.localFolderURLs }
        set {
            if sidebar.localFolderURLs != newValue {
                emitWillChangeIfLive()
                sidebar.localFolderURLs = newValue
            }
            persistLocalFolders()
        }
    }

    public var rootFileNodes: [WorkspaceFileNode] {
        get { sidebar.rootFileNodes }
        set {
            guard sidebar.rootFileNodes != newValue else { return }
            emitWillChangeIfLive()
            sidebar.rootFileNodes = newValue
        }
    }

    public var flatMarkdownFiles: [WorkspaceFileNode] {
        get { sidebar.flatMarkdownFiles }
        set {
            guard sidebar.flatMarkdownFiles != newValue else { return }
            emitWillChangeIfLive()
            sidebar.flatMarkdownFiles = newValue
        }
    }

    public var remoteConnectionBannerDismissed: Bool {
        get { sidebar.remoteConnectionBannerDismissed }
        set {
            guard sidebar.remoteConnectionBannerDismissed != newValue else { return }
            emitWillChangeIfLive()
            sidebar.remoteConnectionBannerDismissed = newValue
        }
    }

    public var workspaceSearchQuery: String {
        get { sidebar.workspaceSearchQuery }
        set {
            guard sidebar.workspaceSearchQuery != newValue else { return }
            emitWillChangeIfLive()
            sidebar.workspaceSearchQuery = newValue
        }
    }

    public var workspaceReplaceQuery: String {
        get { sidebar.workspaceReplaceQuery }
        set {
            guard sidebar.workspaceReplaceQuery != newValue else { return }
            emitWillChangeIfLive()
            sidebar.workspaceReplaceQuery = newValue
        }
    }

    public var showWorkspaceReplace: Bool {
        get { sidebar.showWorkspaceReplace }
        set {
            guard sidebar.showWorkspaceReplace != newValue else { return }
            emitWillChangeIfLive()
            sidebar.showWorkspaceReplace = newValue
        }
    }

    public var workspaceSearchFocusRequestID: Int {
        get { sidebar.workspaceSearchFocusRequestID }
        set {
            guard sidebar.workspaceSearchFocusRequestID != newValue else { return }
            emitWillChangeIfLive()
            sidebar.workspaceSearchFocusRequestID = newValue
        }
    }

    public var searchCaseSensitive: Bool {
        get { sidebar.searchCaseSensitive }
        set {
            guard sidebar.searchCaseSensitive != newValue else { return }
            emitWillChangeIfLive()
            sidebar.searchCaseSensitive = newValue
        }
    }

    public var searchWholeWord: Bool {
        get { sidebar.searchWholeWord }
        set {
            guard sidebar.searchWholeWord != newValue else { return }
            emitWillChangeIfLive()
            sidebar.searchWholeWord = newValue
        }
    }

    public var searchUseRegex: Bool {
        get { sidebar.searchUseRegex }
        set {
            guard sidebar.searchUseRegex != newValue else { return }
            emitWillChangeIfLive()
            sidebar.searchUseRegex = newValue
        }
    }

    public var workspaceSearchMatches: [WorkspaceSearchMatch] {
        get { sidebar.workspaceSearchMatches }
        set {
            guard sidebar.workspaceSearchMatches != newValue else { return }
            emitWillChangeIfLive()
            sidebar.workspaceSearchMatches = newValue
        }
    }

    public internal(set) var isActiveDocumentWindow: Bool {
        get { sidebar.isActiveDocumentWindow }
        set {
            guard sidebar.isActiveDocumentWindow != newValue else { return }
            emitWillChangeIfLive()
            sidebar.isActiveDocumentWindow = newValue
        }
    }

    // MARK: - Initialization

    public convenience init(
        remoteWorkspaceManager: RemoteWorkspaceManager? = nil,
        userDefaults: UserDefaults? = nil,
        documentWindow: DocumentWindowContext? = nil,
        windowRegistry: DocumentWindowRegistry? = nil,
        undoTimelineStore: UndoTimelineStore? = nil,
        tableLayoutStore: TableLayoutStore? = nil,
        preferencesStore: EditorPreferencesStore? = nil
    ) {
        self.init(
            remoteWorkspaceManager: remoteWorkspaceManager,
            userDefaults: userDefaults,
            documentWindow: documentWindow,
            windowRegistry: windowRegistry,
            workspaceFileWatcher: POSIXWorkspaceFileWatcher(),
            undoTimelineStore: undoTimelineStore,
            tableLayoutStore: tableLayoutStore,
            preferencesStore: preferencesStore
        )
    }

    init(
        remoteWorkspaceManager: RemoteWorkspaceManager? = nil,
        userDefaults: UserDefaults? = nil,
        documentWindow: DocumentWindowContext? = nil,
        windowRegistry: DocumentWindowRegistry? = nil,
        workspaceFileWatcher: POSIXWorkspaceFileWatcher,
        undoTimelineStore: UndoTimelineStore? = nil,
        tableLayoutStore: TableLayoutStore? = nil,
        preferencesStore: EditorPreferencesStore? = nil
    ) {
        let resolvedDefaults = userDefaults ?? remoteWorkspaceManager?.userDefaults ?? windowRegistry?.userDefaults ?? .standard
        let manager = remoteWorkspaceManager ?? windowRegistry?.remoteWorkspaceManager ?? RemoteWorkspaceManager(userDefaults: resolvedDefaults)
        let resolvedUndoStore = undoTimelineStore ?? windowRegistry?.undoTimelineStore ?? UndoTimelineStore()
        let resolvedPreferences =
            preferencesStore
            ?? windowRegistry?.preferencesStore
            ?? EditorPreferencesStore(userDefaults: resolvedDefaults, remoteWorkspaceManager: manager)

        self.userDefaults = resolvedDefaults
        self.remoteWorkspaceManager = manager
        self.documentWindow = documentWindow
        self.windowRegistry = windowRegistry
        self.tableLayoutStore = tableLayoutStore ?? windowRegistry?.tableLayoutStore ?? TableLayoutStore()
        self.workspaceFileWatcher = workspaceFileWatcher
        self.preferences = resolvedPreferences
        self.document = DocumentSyncController(
            initialText: Self.defaultWelcomeDocument,
            undoTimelineStore: resolvedUndoStore,
            workspaceFileWatcher: workspaceFileWatcher
        )
        self.sidebar = WorkspaceSidebarController(
            userDefaults: resolvedDefaults,
            workspaceFileWatcher: workspaceFileWatcher
        )

        self.sidebar.onSidebarPersistedMutation = { [weak self] in
            self?.emitWillChangeIfLive()
        }
        resolvedPreferences.addObserver(owner: self) { [weak self] in
            self?.emitWillChangeIfLive()
        }

        restoreStateOnInit(resolvedDefaults: resolvedDefaults, manager: manager)
        observeTerminationForPendingAutoSave()
    }

    deinit {
        workspaceFileWatcher.stopAll()
    }
}
