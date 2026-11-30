import Foundation
import os

extension LaTeXDocumentIndexer {
    private struct CacheKey: Equatable {
        let string: String
        let project: LaTeXProjectContext.Key
        let projectVersion: UInt64
        let sourceCodeMode: Bool
    }

    private struct PreambleCacheKey: Hashable {
        let project: LaTeXProjectContext.Key
        let projectVersion: UInt64
        let sourceCodeMode: Bool
    }

    private struct CacheState {
        var lastKey: CacheKey?
        var lastIndex = LaTeXDocumentIndex()
        var lastMacros: [String: LaTeXMacroDefinition] = [:]
        var preambleCheckpoints: [PreambleCacheKey: PreambleScanCheckpoint] = [:]
    }

    private static let cacheState = OSAllocatedUnfairLock(uncheckedState: CacheState())

    static func invalidateCache() {
        cacheState.withLockUnchecked { state in
            state.lastKey = nil
            state.preambleCheckpoints.removeAll()
        }
    }

    /// The document index and every macro the document can use. Macros come, in falling
    /// priority, from the document, from its preamble inputs, and from its master file.
    ///
    /// Project files come from `LaTeXProjectContext`. Only the first styling of a document
    /// resolves them on this thread; after that this reads the stored snapshot, and when the
    /// document's inputs, bibliography, or master comment change it queues a background refresh,
    /// which posts `LaTeXProjectContext.didUpdateNotification` so the editor restyles.
    static func cachedIndexAndMacros(
        string: String,
        nsString: NSString,
        baseDirectoryURL: URL?,
        fileURL: URL?,
        sourceCodeMode: Bool
    ) -> (index: LaTeXDocumentIndex, macros: [String: LaTeXMacroDefinition]) {
        let projectKey = LaTeXProjectContext.Key(fileURL: fileURL, baseDirectoryURL: baseDirectoryURL)
        let hasProject = fileURL != nil || baseDirectoryURL != nil
        let stored = hasProject ? LaTeXProjectContext.snapshot(for: projectKey) : nil
        var project = stored ?? .empty
        let key = CacheKey(string: string, project: projectKey, projectVersion: project.version, sourceCodeMode: sourceCodeMode)
        var preambleKey = PreambleCacheKey(project: projectKey, projectVersion: project.version, sourceCodeMode: sourceCodeMode)
        let lookup: (hit: (LaTeXDocumentIndex, [String: LaTeXMacroDefinition])?, checkpoint: PreambleScanCheckpoint?) =
            cacheState.withLockUnchecked { state in
                if state.lastKey == key {
                    return ((state.lastIndex, state.lastMacros), nil)
                }
                return (nil, state.preambleCheckpoints[preambleKey])
            }
        if let cached = lookup.hit {
            return cached
        }
        let existingCheckpoint = lookup.checkpoint

        var built = buildIndexWithCheckpoint(
            string: string,
            nsString: nsString,
            project: project,
            sourceCodeMode: sourceCodeMode,
            reusableCheckpoint: existingCheckpoint
        )
        var docIndex = built.index
        if hasProject && (stored == nil || docIndex.projectSignature != project.signature) {
            if stored == nil {
                project = LaTeXProjectContext.refresh(projectKey, signature: docIndex.projectSignature)
                preambleKey = PreambleCacheKey(project: projectKey, projectVersion: project.version, sourceCodeMode: sourceCodeMode)
                built = buildIndexWithCheckpoint(
                    string: string,
                    nsString: nsString,
                    project: project,
                    sourceCodeMode: sourceCodeMode,
                    reusableCheckpoint: nil
                )
                docIndex = built.index
            } else {
                LaTeXProjectContext.scheduleRefresh(projectKey, signature: docIndex.projectSignature)
            }
        }

        var docMacros: [String: LaTeXMacroDefinition]
        if sourceCodeMode {
            docMacros = [:]
        } else if let cp = built.checkpoint {
            docMacros = cp.preambleMacros
            if nsString.length > cp.prefixUTF16Length {
                let bodyText = nsString.substring(from: cp.prefixUTF16Length)
                if bodyText.contains("\\") {
                    for (name, def) in LaTeXMacroExpander.extractDocumentMacros(from: bodyText) {
                        docMacros[name] = def
                    }
                }
            }
        } else {
            docMacros = string.contains("\\") ? LaTeXMacroExpander.extractDocumentMacros(from: string) : [:]
        }
        docMacros.merge(docIndex.extraMacros) { current, _ in current }
        if !sourceCodeMode {
            docMacros.merge(project.inheritedMacros) { current, _ in current }
            docMacros.merge(project.classAndPackageMacros) { current, _ in current }
        }
        docIndex.documentMacros = docMacros

        let updatedKey = CacheKey(
            string: string,
            project: projectKey,
            projectVersion: project.version,
            sourceCodeMode: sourceCodeMode
        )
        cacheState.withLockUnchecked { state in
            state.lastKey = updatedKey
            state.lastIndex = docIndex
            state.lastMacros = docMacros
            if let cp = built.checkpoint {
                if state.preambleCheckpoints.count >= 8 && state.preambleCheckpoints[preambleKey] == nil {
                    state.preambleCheckpoints.removeAll(keepingCapacity: true)
                }
                state.preambleCheckpoints[preambleKey] = cp
            }
        }
        return (docIndex, docMacros)
    }
}
