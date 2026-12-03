import AppKit
import Combine
import Foundation
import SwiftUI

extension EditorWorkspaceViewModel {

    func restoreStateOnInit(
        resolvedDefaults: UserDefaults,
        manager: RemoteWorkspaceManager
    ) {
        if resolvedDefaults === UserDefaults.standard {
            self.systemIsDark = EditorAppearanceMode.currentSystemIsDark
            if let app = NSApp {
                app.publisher(for: \.effectiveAppearance)
                    .receive(on: RunLoop.main)
                    .sink { [weak self] appearance in
                        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                        self?.systemIsDark = isDark
                    }
                    .store(in: &cancellables)
            }
        } else {
            self.systemIsDark = false
        }

        let loadedCustomThemes: [EditorTheme]
        if let customData = resolvedDefaults.data(forKey: Self.customThemesDefaultsKey),
            let decodedCustom = try? JSONDecoder().decode([EditorTheme].self, from: customData)
        {
            loadedCustomThemes = decodedCustom
        } else {
            loadedCustomThemes = []
        }
        self.customThemes = loadedCustomThemes

        let allAvailable = Self.mergeAvailableThemes(customThemes: loadedCustomThemes)
        var restoredTheme: EditorTheme
        if let activeData = resolvedDefaults.data(forKey: Self.activeThemeDataDefaultsKey),
            let decodedActive = try? JSONDecoder().decode(EditorTheme.self, from: activeData)
        {
            restoredTheme = decodedActive
        } else if let rawTheme = resolvedDefaults.string(forKey: Self.themeDefaultsKey) {
            if let matched = allAvailable.first(where: {
                $0.id.caseInsensitiveCompare(rawTheme) == .orderedSame || $0.name.caseInsensitiveCompare(rawTheme) == .orderedSame
            }) ?? EditorTheme(rawValue: rawTheme) {
                restoredTheme = matched
            } else {
                restoredTheme = .daylight
            }
            if let data = resolvedDefaults.data(forKey: Self.typographyDefaultsKey),
                let decodedTypo = try? JSONDecoder().decode(EditorTypographySettings.self, from: data)
            {
                restoredTheme.typography = decodedTypo
            }
        } else {
            restoredTheme = .daylight
            if let data = resolvedDefaults.data(forKey: Self.typographyDefaultsKey),
                let decodedTypo = try? JSONDecoder().decode(EditorTypographySettings.self, from: data)
            {
                restoredTheme.typography = decodedTypo
            }
        }

        if let rawAppearance = resolvedDefaults.string(forKey: Self.appearanceModeDefaultsKey),
            let decodedAppearance = EditorAppearanceMode(rawValue: rawAppearance)
        {
            self.appearanceMode = decodedAppearance
        } else {
            self.appearanceMode = .system
        }

        restoredTheme.isDark = self.effectiveIsDark
        self.theme = restoredTheme
        self.typography = restoredTheme.typography

        self.sourceCodeMode = resolvedDefaults.bool(forKey: Self.sourceCodeModeDefaultsKey)
        self.focusMode = resolvedDefaults.bool(forKey: Self.focusModeDefaultsKey)
        self.typewriterMode = resolvedDefaults.bool(forKey: Self.typewriterModeDefaultsKey)
        self.spellCheckEnabled = resolvedDefaults.bool(forKey: Self.spellCheckEnabledDefaultsKey)
        restorePageLayoutSettings(from: resolvedDefaults)
        if resolvedDefaults.object(forKey: Self.sourceLineWidthDefaultsKey) != nil {
            self.sourceLineWidth = max(0, resolvedDefaults.integer(forKey: Self.sourceLineWidthDefaultsKey))
        } else {
            self.sourceLineWidth = MarkdownSourceReflow.defaultWidth
        }

        if let savedCurlPrefix = resolvedDefaults.string(forKey: Self.mediaCurlCommandPrefixDefaultsKey) {
            let trimmed = savedCurlPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
            self.mediaCurlCommandPrefix = trimmed.isEmpty ? FolioMediaImageCache.defaultCurlCommandPrefix : savedCurlPrefix
        } else {
            self.mediaCurlCommandPrefix = FolioMediaImageCache.defaultCurlCommandPrefix
        }
        self.useSSHAuthForMedia = resolvedDefaults.bool(forKey: Self.mediaUseSSHAuthDefaultsKey)
        self.mediaSSHIdentityFile = resolvedDefaults.string(forKey: Self.mediaSSHIdentityFileDefaultsKey) ?? ""
        self.mediaSSHUser = resolvedDefaults.string(forKey: Self.mediaSSHUserDefaultsKey) ?? ""
        self.webSessionCookieFile = resolvedDefaults.string(forKey: Self.webSessionCookieFileDefaultsKey) ?? ""
        self.trustedEmbedDomains = resolvedDefaults.string(forKey: Self.trustedEmbedDomainsDefaultsKey) ?? ""
        self.wikiBaseURL = resolvedDefaults.string(forKey: Self.wikiBaseURLDefaultsKey) ?? ""
        self.wikiEmbedTemplates = resolvedDefaults.string(forKey: Self.wikiEmbedTemplatesDefaultsKey) ?? ""
        self.syncWebSession()
        FolioMediaImageCache.shared.curlCommandPrefix = self.mediaCurlCommandPrefix
        self.syncMediaSSHAuthConfig()

        if resolvedDefaults.object(forKey: Self.showSidebarDefaultsKey) != nil {
            self.showSidebar = resolvedDefaults.bool(forKey: Self.showSidebarDefaultsKey)
        } else {
            self.showSidebar = true
        }

        if let rawTab = resolvedDefaults.string(forKey: Self.activeSidebarTabDefaultsKey),
            let decodedTab = SidebarTab(rawValue: rawTab)
        {
            self.activeSidebarTab = decodedTab
        } else {
            self.activeSidebarTab = .outline
        }

        if let rawStyle = resolvedDefaults.string(forKey: Self.fileDisplayStyleDefaultsKey),
            let decodedStyle = FileDisplayStyle(rawValue: rawStyle)
        {
            self.fileDisplayStyle = decodedStyle
        } else {
            self.fileDisplayStyle = .tree
        }

        if let rawOrder = resolvedDefaults.string(forKey: Self.fileSortOrderDefaultsKey),
            let decodedOrder = FileSortOrder(rawValue: rawOrder)
        {
            self.fileSortOrder = decodedOrder
        } else {
            self.fileSortOrder = .name
        }

        if let savedCollapsed = resolvedDefaults.stringArray(forKey: Self.collapsedDirectoryPathsDefaultsKey) {
            self.collapsedDirectoryPaths = Set(savedCollapsed)
        } else {
            self.collapsedDirectoryPaths = []
        }

        if let filterData = resolvedDefaults.data(forKey: Self.localSidebarFiltersDefaultsKey),
            let filters = try? JSONDecoder().decode([String: SidebarRootFilter].self, from: filterData)
        {
            self.localSidebarFilters = filters
        } else {
            self.localSidebarFilters = [:]
        }

        undoTimelineStore.loadIfNeeded(from: resolvedDefaults, defaultsKey: Self.undoTimelinesDefaultsKey)

        if let savedRecentPaths = resolvedDefaults.stringArray(forKey: Self.recentFilePathsDefaultsKey) {
            let fm = FileManager.default
            self.recentFileURLs = savedRecentPaths.compactMap { path in
                var isDir: ObjCBool = false
                guard !path.isEmpty,
                    fm.fileExists(atPath: path, isDirectory: &isDir),
                    !isDir.boolValue
                else {
                    return nil
                }
                return URL(fileURLWithPath: path)
            }
        } else {
            self.recentFileURLs = []
        }

        // Restore open file / buffer session if available
        let sessionSource = resolveDocumentSessionSource(in: resolvedDefaults)
        func sessionKey(_ base: String) -> String? { sessionReadKey(base, source: sessionSource) }
        let restoredFileURL: URL?
        if let pathKey = sessionKey(Self.currentFilePathDefaultsKey),
            let bookmarkKey = sessionKey(Self.currentFileBookmarkDefaultsKey)
        {
            restoredFileURL = Self.resolvePersistedURL(
                from: resolvedDefaults,
                pathKey: pathKey,
                bookmarkKey: bookmarkKey,
                requireDirectory: false
            )
        } else {
            restoredFileURL = documentWindow?.initialFileURL
        }
        let hasSavedSession = sessionKey(Self.hasSavedDocumentSessionDefaultsKey).map { resolvedDefaults.bool(forKey: $0) } ?? false
        let savedIsDirty = sessionKey(Self.unsavedBufferIsDirtyDefaultsKey).map { resolvedDefaults.bool(forKey: $0) } ?? false
        let savedBufferText = sessionKey(Self.unsavedBufferTextDefaultsKey).flatMap { resolvedDefaults.string(forKey: $0) }
        let hadSavedFilePath = sessionKey(Self.currentFilePathDefaultsKey).flatMap { resolvedDefaults.string(forKey: $0) } != nil
        let emptyDocument = sessionSource == .none ? Self.untitledDocumentTemplate : Self.defaultWelcomeDocument

        let initialContent: String
        let initialFileURL: URL?
        let initialIsDirty: Bool

        if let fileURL = restoredFileURL {
            if savedIsDirty, let unsavedText = savedBufferText {
                initialFileURL = fileURL
                initialContent = unsavedText
                initialIsDirty = true
            } else if let diskContent = try? String(contentsOf: fileURL, encoding: .utf8) {
                initialFileURL = fileURL
                initialContent = diskContent
                initialIsDirty = false
            } else {
                initialFileURL = nil
                initialContent = emptyDocument
                initialIsDirty = false
            }
        } else if savedIsDirty, let unsavedText = savedBufferText {
            initialFileURL = nil
            initialContent = unsavedText
            initialIsDirty = true
        } else if hasSavedSession, !hadSavedFilePath, let untitledText = savedBufferText {
            initialFileURL = nil
            initialContent = untitledText
            initialIsDirty = false
        } else {
            initialFileURL = nil
            initialContent = emptyDocument
            initialIsDirty = false
        }

        self.currentFileURL = initialFileURL
        self.markdownText = initialContent
        self.lastSavedDiskContent = initialFileURL != nil ? ((try? String(contentsOf: initialFileURL!, encoding: .utf8)) ?? initialContent) : initialContent
        self.isDirty = initialIsDirty
        self.stats = DocumentStats.compute(for: initialContent)

        let analysis = MarkdownLiveStyler.applyStyles(
            to: NSTextStorage(string: initialContent),
            theme: self.theme,
            typography: self.typography,
            sourceCodeMode: self.sourceCodeMode,
            focusMode: self.focusMode,
            selectedRange: NSRange(location: 0, length: 0)
        )
        self.headings = analysis.headings

        if (initialFileURL != nil || initialIsDirty || (hasSavedSession && !hadSavedFilePath)),
            let cursorKey = sessionKey(Self.selectedCursorLocationDefaultsKey),
            resolvedDefaults.object(forKey: cursorKey) != nil
        {
            let savedLoc = resolvedDefaults.integer(forKey: cursorKey)
            let maxLen = (initialContent as NSString).length
            if savedLoc >= 0 && savedLoc <= maxLen {
                self.currentSelectedRange = NSRange(location: savedLoc, length: 0)
                if savedLoc > 0 {
                    self.pendingScrollToCharacterLocation = savedLoc
                }
            }
        }

        let savedWorkspaceURL = restoredWorkspaceFolderURL(from: resolvedDefaults, source: sessionSource)
            .flatMap { Self.isSystemTemporaryRootDirectory($0) ? nil : $0 }
        let savedLocalFolders = restoredLocalFolderURLs(from: resolvedDefaults, source: sessionSource)
        let initialLocalFolders = savedLocalFolders ?? (savedWorkspaceURL.map { [$0] } ?? [])
        let initialWorkspaceURL =
            savedWorkspaceURL ?? initialLocalFolders.last ?? Self.defaultFallbackWorkspaceFolderURL()

        manager.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
                Task { @MainActor [weak self] in
                    self?.syncMediaSSHAuthConfig()
                }
            }
            .store(in: &cancellables)

        manager.observeMirrorUpdates(owner: self) { [weak self] _, updatedURLs in
            guard let self = self else { return }
            self.reloadWorkspaceTree()
            if let currentURL = self.currentFileURL?.standardizedFileURL,
                updatedURLs.contains(currentURL)
            {
                self.checkForExternalFileChanges(sourceDescription: "SSH Remote")
            }
        }

        self.localFolderURLs = initialLocalFolders
        self.workspaceFolderURL = initialWorkspaceURL
        self.reloadWorkspaceTree()
        if let fileURL = initialFileURL {
            self.loadCompanionComments(for: fileURL, documentText: initialContent)
            self.watchCurrentFile(fileURL)
        }
        self.refreshUndoRedoAvailability()
        self.isRestoringState = false
    }

    /// This window's own folder, else the folder its opener passed, else the last folder in use.
    func restoredWorkspaceFolderURL(from defaults: UserDefaults, source: DocumentSessionSource) -> URL? {
        func resolve(pathKey: String, bookmarkKey: String) -> URL? {
            Self.resolvePersistedURL(from: defaults, pathKey: pathKey, bookmarkKey: bookmarkKey, requireDirectory: true)
        }
        if source == .window, documentWindow != nil,
            let own = resolve(
                pathKey: windowSessionKey(Self.workspaceFolderPathDefaultsKey),
                bookmarkKey: windowSessionKey(Self.workspaceFolderBookmarkDefaultsKey)
            )
        {
            return own
        }
        if let opener = documentWindow?.initialWorkspaceURL { return opener }
        return resolve(pathKey: Self.workspaceFolderPathDefaultsKey, bookmarkKey: Self.workspaceFolderBookmarkDefaultsKey)
    }

    static func defaultFallbackWorkspaceFolderURL() -> URL {
        let cwdPath = FolioCLIManager.effectiveWorkingDirectoryPath()
        if cwdPath == "/" || cwdPath.isEmpty {
            let bundleURL = Bundle.main.bundleURL
            if bundleURL.pathExtension == "app" {
                let parentDir = bundleURL.deletingLastPathComponent()
                if parentDir.path != "/" && parentDir.path != "/Applications" {
                    return parentDir
                } else {
                    return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                        ?? FileManager.default.homeDirectoryForCurrentUser
                }
            } else {
                return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                    ?? FileManager.default.homeDirectoryForCurrentUser
            }
        } else {
            return URL(fileURLWithPath: cwdPath, isDirectory: true)
        }
    }
}
