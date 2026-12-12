import AppKit
@_exported import FolioEditor
@_exported import FolioModels
import Foundation
import Observation

/// Per-window sidebar layout, local/remote folder roots, file tree, root filters, workspace search,
/// Quick Open modal state, and window-scoped modals/sheets.
@MainActor
@Observable
public final class WorkspaceSidebarController {

    // MARK: - UserDefaults Keys

    public nonisolated static let showSidebarDefaultsKey = "Folio.ShowSidebar.v1"
    public nonisolated static let activeSidebarTabDefaultsKey = "Folio.ActiveSidebarTab.v1"
    public nonisolated static let fileDisplayStyleDefaultsKey = "Folio.FileDisplayStyle.v1"
    public nonisolated static let fileSortOrderDefaultsKey = "Folio.FileSortOrder.v1"
    public nonisolated static let collapsedDirectoryPathsDefaultsKey = "Folio.CollapsedDirectoryPaths.v1"
    public nonisolated static let localSidebarFiltersDefaultsKey = "Folio.LocalSidebarFilters.v1"

    // MARK: - Dependencies

    @ObservationIgnored public let userDefaults: UserDefaults
    @ObservationIgnored let workspaceFileWatcher: POSIXWorkspaceFileWatcher
    @ObservationIgnored var isRestoringState: Bool = true
    @ObservationIgnored var onSidebarPersistedMutation: (() -> Void)?

    // MARK: - Sidebar Presentation & Filters

    public var showSidebar: Bool = true {
        didSet {
            guard !isRestoringState, showSidebar != oldValue else { return }
            userDefaults.set(showSidebar, forKey: Self.showSidebarDefaultsKey)
            onSidebarPersistedMutation?()
        }
    }

    public var activeSidebarTab: SidebarTab = .outline {
        didSet {
            guard !isRestoringState, activeSidebarTab != oldValue else { return }
            userDefaults.set(activeSidebarTab.rawValue, forKey: Self.activeSidebarTabDefaultsKey)
            onSidebarPersistedMutation?()
        }
    }

    public var fileDisplayStyle: FileDisplayStyle = .tree {
        didSet {
            guard !isRestoringState, fileDisplayStyle != oldValue else { return }
            userDefaults.set(fileDisplayStyle.rawValue, forKey: Self.fileDisplayStyleDefaultsKey)
            onSidebarPersistedMutation?()
        }
    }

    public var fileSortOrder: FileSortOrder = .name {
        didSet {
            guard !isRestoringState, fileSortOrder != oldValue else { return }
            userDefaults.set(fileSortOrder.rawValue, forKey: Self.fileSortOrderDefaultsKey)
            onSidebarPersistedMutation?()
        }
    }

    public var collapsedDirectoryPaths: Set<String> = [] {
        didSet {
            guard !isRestoringState, collapsedDirectoryPaths != oldValue else { return }
            userDefaults.set(Array(collapsedDirectoryPaths).sorted(), forKey: Self.collapsedDirectoryPathsDefaultsKey)
            onSidebarPersistedMutation?()
        }
    }

    public var localSidebarFilters: [String: SidebarRootFilter] = [:] {
        didSet {
            guard !isRestoringState, localSidebarFilters != oldValue else { return }
            if let data = try? JSONEncoder().encode(localSidebarFilters) {
                userDefaults.set(data, forKey: Self.localSidebarFiltersDefaultsKey)
            }
            onSidebarPersistedMutation?()
        }
    }

    public var outlineFilterText: String = ""

    // MARK: - Local Folder Roots & Scanned File Tree

    public var workspaceFolderURL: URL?
    public var localFolderURLs: [URL] = []
    public var rootFileNodes: [WorkspaceFileNode] = []
    public var flatMarkdownFiles: [WorkspaceFileNode] = []
    public var remoteConnectionBannerDismissed: Bool = false

    // MARK: - Workspace Search & Replace

    public var workspaceSearchQuery: String = ""
    public var workspaceReplaceQuery: String = ""
    public var showWorkspaceReplace: Bool = false
    public var workspaceSearchFocusRequestID: Int = 0
    public var searchCaseSensitive: Bool = false
    public var searchWholeWord: Bool = false
    public var searchUseRegex: Bool = false
    public var workspaceSearchMatches: [WorkspaceSearchMatch] = []

    // MARK: - Quick Open, Document Find & Window Modals

    public var showQuickOpen: Bool = false
    public var quickOpenQuery: String = "" {
        didSet {
            if quickOpenQuery != oldValue {
                quickOpenSelectedIndex = 0
            }
        }
    }
    public var quickOpenSelectedIndex: Int = 0
    public var showWordCountPopover: Bool = false
    public var showInsertTableSheet: Bool = false
    public var showSettingsModal: Bool = false
    public var showFindReplaceBar: Bool = false
    public var showDocumentReplaceControls: Bool = false
    public var findBarFocusRequestID: Int = 0
    public var showAddRemoteModal: Bool = false
    public var findQuery: String = ""
    public var replaceQuery: String = ""
    public var expandedDiagram: ExpandedDiagram?
    public var isActiveDocumentWindow: Bool = false

    var folderWatchEntries: Set<String> { workspaceFileWatcher.watchedDirectoryKeys }

    init(
        userDefaults: UserDefaults,
        workspaceFileWatcher: POSIXWorkspaceFileWatcher
    ) {
        self.userDefaults = userDefaults
        self.workspaceFileWatcher = workspaceFileWatcher
    }

    func restoreAppearanceDefaults() {
        if userDefaults.object(forKey: Self.showSidebarDefaultsKey) != nil {
            showSidebar = userDefaults.bool(forKey: Self.showSidebarDefaultsKey)
        } else {
            showSidebar = true
        }

        if let rawTab = userDefaults.string(forKey: Self.activeSidebarTabDefaultsKey),
            let decodedTab = SidebarTab(rawValue: rawTab)
        {
            activeSidebarTab = decodedTab
        } else {
            activeSidebarTab = .outline
        }

        if let rawStyle = userDefaults.string(forKey: Self.fileDisplayStyleDefaultsKey),
            let decodedStyle = FileDisplayStyle(rawValue: rawStyle)
        {
            fileDisplayStyle = decodedStyle
        } else {
            fileDisplayStyle = .tree
        }

        if let rawOrder = userDefaults.string(forKey: Self.fileSortOrderDefaultsKey),
            let decodedOrder = FileSortOrder(rawValue: rawOrder)
        {
            fileSortOrder = decodedOrder
        } else {
            fileSortOrder = .name
        }

        if let savedCollapsed = userDefaults.stringArray(forKey: Self.collapsedDirectoryPathsDefaultsKey) {
            collapsedDirectoryPaths = Set(savedCollapsed)
        } else {
            collapsedDirectoryPaths = []
        }

        if let filterData = userDefaults.data(forKey: Self.localSidebarFiltersDefaultsKey),
            let filters = try? JSONDecoder().decode([String: SidebarRootFilter].self, from: filterData)
        {
            localSidebarFilters = filters
        } else {
            localSidebarFilters = [:]
        }
    }

    deinit {
        workspaceFileWatcher.stopWatchingWorkspaceFolders()
    }
}
