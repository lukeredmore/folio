import AppKit
import Combine
import Foundation
import SwiftUI

extension EditorWorkspaceViewModel {

    func restoreStateOnInit(
        resolvedDefaults: UserDefaults,
        manager: RemoteWorkspaceManager
    ) {
        sidebar.isRestoringState = true
        sidebar.restoreAppearanceDefaults()

        undoTimelineStore.loadIfNeeded(from: resolvedDefaults, defaultsKey: Self.undoTimelinesDefaultsKey)
        tableLayoutStore.loadIfNeeded(from: resolvedDefaults)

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
        let savedBufferBaseText = sessionKey(Self.unsavedBufferBaseTextDefaultsKey).flatMap { resolvedDefaults.string(forKey: $0) }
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
        if let initialFileURL {
            if initialIsDirty, let savedBufferBaseText {
                self.lastSavedDiskContent = savedBufferBaseText
            } else {
                self.lastSavedDiskContent = (try? String(contentsOf: initialFileURL, encoding: .utf8)) ?? initialContent
            }
        } else {
            self.lastSavedDiskContent = initialContent
        }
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
                self?.emitWillChangeIfLive()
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
        self.sidebar.isRestoringState = false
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
