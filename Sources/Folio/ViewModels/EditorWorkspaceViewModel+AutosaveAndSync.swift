import AppKit
import Combine
import Foundation
import SwiftUI

extension EditorWorkspaceViewModel {

    // MARK: - Autosave, External Updates & Conflict Resolution

    func autoSaveOrStageCurrentDocument() {
        if let url = currentFileURL {
            if autoSaveEnabled && activeConflict == nil {
                _ = saveOrMergeCurrentFileToDisk(url: url)
                return
            }
            isDirty = (markdownText != lastSavedDiskContent)
        } else {
            isDirty = !autoSaveEnabled
        }
        persistDocumentSessionState()
    }

    @discardableResult
    func saveOrMergeCurrentFileToDisk(url: URL) -> Bool {
        let isRemoteUploadPending = remoteUploadsInFlight.contains(url.standardizedFileURL)
        if FileManager.default.fileExists(atPath: url.path) {
            guard let diskData = try? Data(contentsOf: url),
                let currentDiskText = String(data: diskData, encoding: .utf8)
            else {
                isDirty = true
                NSSound.beep()
                persistDocumentSessionState()
                return false
            }
            let isInFlightRemoteEcho = isRemoteUploadPending && recentSelfWrites.contains(currentDiskText)
            if currentDiskText != lastSavedDiskContent && !isInFlightRemoteEcho {
                let source = remoteWorkspaceManager.isRemoteURL(url) ? "SSH Remote" : "Disk"
                let mergeResult = ThreeWayDocumentMerger.merge(
                    base: lastSavedDiskContent,
                    local: markdownText,
                    external: currentDiskText,
                    fileURL: url,
                    sourceDescription: source
                )
                switch mergeResult {
                case .clean(let mergedText, let wasAutoMerged):
                    if mergedText != markdownText {
                        let localBeforeMerge = markdownText
                        let diff = DocumentLineDiff.computeDiff(from: localBeforeMerge, to: mergedText)
                        let adjustedSel = DocumentLineDiff.adjustedSelection(
                            for: currentSelectedRange,
                            inOldText: localBeforeMerge,
                            toNewText: mergedText
                        )
                        recordUndoStep(
                            from: localBeforeMerge,
                            to: mergedText,
                            previousSelection: currentSelectedRange,
                            newSelection: adjustedSel,
                            origin: .externalUpdate,
                            summary: wasAutoMerged ? "Auto-merged external changes" : "External file update",
                            allowCoalescing: false
                        )
                        applyProgrammaticBufferState(mergedText, selectedRange: adjustedSel)
                        publishExternalUpdateVisualNotice(
                            fileURL: url,
                            previousText: localBeforeMerge,
                            updatedText: mergedText,
                            diff: diff,
                            wasAutoMerged: wasAutoMerged,
                            sourceDescription: source
                        )
                    }
                    let wrote = performDiskWrite(mergedText, to: url)
                    isDirty = !wrote
                    persistDocumentSessionState()
                    return wrote
                case .conflict(let conflict):
                    activeConflict = conflict
                    isDirty = true
                    persistDocumentSessionState()
                    return false
                }
            }
        }
        let wrote = performDiskWrite(markdownText, to: url)
        isDirty = !wrote
        persistDocumentSessionState()
        return wrote
    }

    @discardableResult
    func flushPendingAutoSaveBeforeSwitchingFile(allowInteractivePrompt: Bool = true) -> Bool {
        let hadPendingTimer = hasPendingAutoSave
        flushPendingAutoSave()
        guard let url = currentFileURL else { return true }
        if activeConflict != nil {
            if allowInteractivePrompt {
                showConflictResolverModal = true
                return false
            }
            return true
        }
        guard markdownText != lastSavedDiskContent else { return true }
        if !autoSaveEnabled {
            guard allowInteractivePrompt else { return true }
            let decision = resolveUnsavedSwitchDecision(for: url)
            switch decision {
            case .save:
                let saved = saveOrMergeCurrentFileToDisk(url: url)
                if saved {
                    saveCompanionCommentsToDisk(for: url)
                } else if activeConflict != nil {
                    showConflictResolverModal = true
                }
                return saved
            case .discard:
                return true
            case .cancel:
                return false
            }
        }
        if hadPendingTimer {
            isDirty = true
            persistDocumentSessionState()
            return false
        }
        return saveOrMergeCurrentFileToDisk(url: url)
    }

    private func resolveUnsavedSwitchDecision(for url: URL) -> UnsavedSwitchDecision {
        if let hook = confirmUnsavedFileSwitch {
            return hook(url)
        }
        let env = ProcessInfo.processInfo.environment
        if NSApp == nil || env["TEST_TMPDIR"] != nil || env["XCTestConfigurationFilePath"] != nil {
            return .discard
        }
        let alert = NSAlert()
        alert.messageText = "Do you want to save the changes made to “\(url.lastPathComponent)”?"
        alert.informativeText = "Your changes will be lost if you don’t save them."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Don’t Save")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .save
        case .alertSecondButtonReturn:
            return .cancel
        default:
            return .discard
        }
    }

    /// Checks whether the currently open file on disk has been modified by an external process,
    /// and either auto-updates, 3-way auto-merges, or triggers conflict resolution.
    public func checkForExternalFileChanges(for targetURL: URL? = nil, sourceDescription: String? = nil) {
        guard let currentURL = targetURL ?? currentFileURL else { return }
        guard currentFileURL?.standardizedFileURL == currentURL.standardizedFileURL else { return }
        guard let diskContent = try? String(contentsOf: currentURL, encoding: .utf8) else { return }

        let currentInode = Self.fileInode(for: currentURL)
        if currentInode != 0 && currentInode != watchedFileInode {
            watchFileDescriptorOnly(currentURL)
        }

        // Ignore self-writes when no conflict is active and disk matches our buffer
        if activeConflict == nil,
            diskContent == markdownText,
            (diskContent == lastSavedDiskContent || recentSelfWrites.contains(diskContent))
        {
            lastSavedDiskContent = diskContent
            return
        }

        // Ignore watcher echoes when no conflict is active and disk has not changed since our last save,
        // even if the user has typed additional unsaved characters in the meantime.
        if activeConflict == nil,
            diskContent == lastSavedDiskContent
        {
            return
        }

        // Also ignore asynchronous watcher echo from an older self-write while a remote upload is still in flight
        if activeConflict == nil,
            remoteUploadsInFlight.contains(currentURL.standardizedFileURL),
            diskContent != markdownText,
            recentSelfWrites.contains(diskContent),
            (markdownText == lastSavedDiskContent || recentSelfWrites.contains(lastSavedDiskContent))
        {
            return
        }

        let effectiveSource = sourceDescription ?? (remoteWorkspaceManager.isRemoteURL(currentURL) ? "SSH Remote" : "Disk")
        handleExternalFileUpdate(diskContent: diskContent, for: currentURL, sourceDescription: effectiveSource)
    }

    public func handleExternalFileUpdate(
        diskContent: String,
        for url: URL,
        sourceDescription: String = "Disk"
    ) {
        guard currentFileURL?.standardizedFileURL == url.standardizedFileURL else { return }

        let baseText = lastSavedDiskContent
        let localText = markdownText

        let mergeResult = ThreeWayDocumentMerger.merge(
            base: baseText,
            local: localText,
            external: diskContent,
            fileURL: url,
            sourceDescription: sourceDescription
        )

        switch mergeResult {
        case .clean(let mergedText, let wasAutoMerged):
            activeConflict = nil
            showConflictResolverModal = false

            if mergedText != localText {
                let diff = DocumentLineDiff.computeDiff(from: localText, to: mergedText)
                let adjustedSel = DocumentLineDiff.adjustedSelection(
                    for: currentSelectedRange,
                    inOldText: localText,
                    toNewText: mergedText
                )

                recordUndoStep(
                    from: localText,
                    to: mergedText,
                    previousSelection: currentSelectedRange,
                    newSelection: adjustedSel,
                    origin: .externalUpdate,
                    summary: wasAutoMerged ? "Auto-merged external changes" : "External file update",
                    allowCoalescing: false
                )

                applyProgrammaticBufferState(mergedText, selectedRange: adjustedSel)

                publishExternalUpdateVisualNotice(
                    fileURL: url,
                    previousText: localText,
                    updatedText: mergedText,
                    diff: diff,
                    wasAutoMerged: wasAutoMerged,
                    sourceDescription: sourceDescription
                )
            }

            if wasAutoMerged && mergedText != diskContent {
                if !performDiskWrite(mergedText, to: url) {
                    lastSavedDiskContent = diskContent
                    isDirty = true
                }
            } else {
                lastSavedDiskContent = diskContent
                isDirty = (mergedText != diskContent)
            }
            persistDocumentSessionState()

        case .conflict(let conflict):
            activeConflict = conflict
            isDirty = true
            persistDocumentSessionState()
        }
    }

    func publishExternalUpdateVisualNotice(
        fileURL: URL,
        previousText: String,
        updatedText: String,
        diff: DocumentLineDiffResult,
        wasAutoMerged: Bool,
        sourceDescription: String
    ) {
        externalUpdateNotice = ExternalUpdateNotice(
            fileURL: fileURL,
            previousText: previousText,
            updatedText: updatedText,
            addedLinesCount: diff.addedLinesCount,
            removedLinesCount: diff.removedLinesCount,
            changedLineNumbers: diff.changedLineNumbers,
            changedCharacterRanges: diff.changedCharacterRanges,
            diffHunks: diff.hunks,
            wasAutoMerged: wasAutoMerged,
            sourceDescription: sourceDescription
        )
        scheduleExternalUpdateHighlights(diff.changedCharacterRanges)
    }

    func scheduleExternalUpdateHighlights(_ ranges: [NSRange]) {
        externalHighlightClearTask?.cancel()
        externalUpdateHighlightRanges = ranges
        guard !ranges.isEmpty else { return }
        let duration = externalHighlightDurationNanoseconds
        externalHighlightClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: duration)
            guard !Task.isCancelled, let self = self else { return }
            self.externalUpdateHighlightRanges = []
        }
    }

    func clearExternalUpdateHighlights() {
        externalHighlightClearTask?.cancel()
        externalHighlightClearTask = nil
        if !externalUpdateHighlightRanges.isEmpty {
            externalUpdateHighlightRanges = []
        }
    }

    public func dismissExternalUpdateNotice() {
        clearExternalUpdateHighlights()
        externalUpdateNotice = nil
        showExternalUpdateDiffModal = false
    }

    public func resolveConflict(using strategy: ConflictResolutionStrategy) {
        guard let conflict = activeConflict else { return }
        let resolved = conflict.resolvedText(using: strategy)
        applyResolvedConflictText(
            resolved,
            for: conflict,
            summary: "Resolved conflict (\(strategy.rawValue))"
        )
    }

    public func setConflictHunkResolution(_ strategy: ConflictResolutionStrategy, forHunkID hunkID: UUID) {
        activeConflict?.setResolution(strategy, forHunkID: hunkID)
    }

    public func applyInteractiveConflictResolution() {
        guard let conflict = activeConflict else { return }
        let resolved = conflict.resolvedText(using: nil)
        applyResolvedConflictText(
            resolved,
            for: conflict,
            summary: "Resolved conflict (Custom Merge)"
        )
    }

    func applyResolvedConflictText(
        _ resolved: String,
        for conflict: DocumentConflict,
        summary: String
    ) {
        let previousLocal = markdownText
        let baselineForUndo = (previousLocal != resolved) ? previousLocal : conflict.externalText
        let adjustedSel = DocumentLineDiff.adjustedSelection(
            for: currentSelectedRange,
            inOldText: previousLocal,
            toNewText: resolved
        )

        recordUndoStep(
            from: baselineForUndo,
            to: resolved,
            previousSelection: currentSelectedRange,
            newSelection: adjustedSel,
            origin: .conflictResolution,
            summary: summary,
            allowCoalescing: false
        )

        activeConflict = nil
        showConflictResolverModal = false

        applyProgrammaticBufferState(resolved, selectedRange: adjustedSel)
        isDirty = !performDiskWrite(resolved, to: conflict.fileURL)
        let diff = DocumentLineDiff.computeDiff(from: baselineForUndo, to: resolved)
        scheduleExternalUpdateHighlights(diff.changedCharacterRanges)
        persistDocumentSessionState()
    }
}
