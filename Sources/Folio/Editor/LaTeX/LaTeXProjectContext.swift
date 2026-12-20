import Foundation
import os

/// The project files one open LaTeX document uses, read from disk ahead of styling. The restyle
/// path only reads a snapshot; it never touches the file system.
struct LaTeXProjectSnapshot: Sendable {
    /// Changes whenever the content below changes, so styling caches can key on it.
    var version: UInt64 = 0
    var signature = LaTeXProjectSignature()
    var master: LaTeXMasterResolution?
    /// Macros from the master file and its preamble inputs.
    var inheritedMacros: [String: LaTeXMacroDefinition] = [:]
    /// Macros from local `.cls` and `.sty` files referenced by this document or its master.
    var classAndPackageMacros: [String: LaTeXMacroDefinition] = [:]
    /// Preamble/style text from loaded `.cls`, `.sty`, or master files applied before this file's preamble.
    var inheritedStylePreamble: String = ""
    /// Resolved files of the document's own `\input` paths.
    var inputURLs: [String: URL] = [:]
    /// Macros of each of the document's own `\input` paths.
    var inputMacros: [String: [String: LaTeXMacroDefinition]] = [:]
    var bibEntries: [String: BibTeXEntry] = [:]
    var dependencyPaths: Set<String> = []
    var watchedDirectories: Set<String> = []

    static let empty = LaTeXProjectSnapshot()

    func hasSameContent(as other: LaTeXProjectSnapshot) -> Bool {
        signature == other.signature && master == other.master && inheritedMacros == other.inheritedMacros
            && classAndPackageMacros == other.classAndPackageMacros && inheritedStylePreamble == other.inheritedStylePreamble
            && inputURLs == other.inputURLs && inputMacros == other.inputMacros && bibEntries == other.bibEntries
    }

    func dependsOnFile(at standardizedFileURL: URL, ownerURL: URL?) -> Bool {
        let path = standardizedFileURL.path
        if ownerURL?.path == path || dependencyPaths.contains(path) {
            return true
        }
        let ext = standardizedFileURL.pathExtension.lowercased()
        if ext == "tex" || ext == "bib" || ext == "cls" || ext == "sty" {
            let parentPath = standardizedFileURL.deletingLastPathComponent().path
            if watchedDirectories.contains(parentPath) {
                return true
            }
        }
        return false
    }
}

/// Stores project snapshots and refreshes them: synchronously the first time a document is
/// styled, and on a background queue when its signature changes or a watched file changes.
package enum LaTeXProjectContext {
    struct Key: Hashable, Sendable {
        let fileURL: URL?
        let baseDirectoryURL: URL?

        init(fileURL: URL?, baseDirectoryURL: URL?) {
            self.fileURL = fileURL?.standardizedFileURL
            self.baseDirectoryURL = baseDirectoryURL?.standardizedFileURL
        }
    }

    /// Posted on the main queue after a background refresh changes a snapshot.
    package static let didUpdateNotification = Notification.Name("FolioLaTeXProjectDidUpdate")
    static let factsCache = LaTeXFileFactsCache()
    static let limits = LaTeXProjectLimits()
    private static let maxStoredSnapshots = 32

    private struct State: Sendable {
        var snapshots: [Key: LaTeXProjectSnapshot] = [:]
        var nextVersion: UInt64 = 1
        var queuedSignatures: [Key: LaTeXProjectSignature] = [:]
        var refreshingKeys: Set<Key> = []
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())
    private static let queue = DispatchQueue(label: "app.folio.latex-project", qos: .utility)

    static func snapshot(for key: Key) -> LaTeXProjectSnapshot? {
        state.withLock { $0.snapshots[key] }
    }

    /// Resolves the project on the calling thread and stores the result. The version only
    /// changes when the content does.
    @discardableResult
    static func refresh(
        _ key: Key,
        signature: LaTeXProjectSignature,
        fileSystem: LaTeXProjectFileSystem = .live,
        limits: LaTeXProjectLimits = LaTeXProjectContext.limits
    ) -> LaTeXProjectSnapshot {
        let resolvedBase = resolve(key, signature: signature, fileSystem: fileSystem, limits: limits)
        return state.withLock { state in
            var resolved = resolvedBase
            if let previous = state.snapshots[key], previous.hasSameContent(as: resolved) {
                resolved.version = previous.version
            } else {
                resolved.version = state.nextVersion
                state.nextVersion += 1
            }
            if state.snapshots[key] == nil && state.snapshots.count >= maxStoredSnapshots,
                let evicted = state.snapshots.min(by: { $0.value.version < $1.value.version })
            {
                state.snapshots.removeValue(forKey: evicted.key)
            }
            state.snapshots[key] = resolved
            return resolved
        }
    }

    /// Queues a background refresh. Requests for the same key coalesce to the latest signature.
    static func scheduleRefresh(_ key: Key, signature: LaTeXProjectSignature) {
        let start = state.withLock { state in
            state.queuedSignatures[key] = signature
            return state.refreshingKeys.insert(key).inserted
        }
        guard start else { return }
        queue.async { drainRefreshes(for: key) }
    }

    /// Queues a refresh of every stored snapshot affected by `fileURL` (the document itself,
    /// its master chain, any direct or transitive `\input` file, or `.bib` files).
    package static func scheduleRefresh(forFile fileURL: URL) {
        let standardized = fileURL.standardizedFileURL
        let matches: [(Key, LaTeXProjectSignature)] = state.withLock { state in
            state.snapshots.compactMap { entry in
                entry.value.dependsOnFile(at: standardized, ownerURL: entry.key.fileURL)
                    ? (entry.key, entry.value.signature)
                    : nil
            }
        }
        for (key, signature) in matches {
            scheduleRefresh(key, signature: signature)
        }
    }

    /// Forgets every snapshot and cached file fact. For tests.
    static func removeAll() {
        state.withLock { state in
            state.snapshots.removeAll()
            state.queuedSignatures.removeAll()
        }
        factsCache.removeAll()
        LaTeXDocumentIndexer.invalidateCache()
    }

    private static func drainRefreshes(for key: Key) {
        while true {
            let nextWork: (signature: LaTeXProjectSignature, beforeVersion: UInt64?)? = state.withLock { state in
                guard let signature = state.queuedSignatures.removeValue(forKey: key) else {
                    state.refreshingKeys.remove(key)
                    return nil
                }
                return (signature, state.snapshots[key]?.version)
            }
            guard let nextWork else { return }
            if refresh(key, signature: nextWork.signature).version != nextWork.beforeVersion {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: didUpdateNotification, object: nil)
                }
            }
        }
    }

    private static func resolve(
        _ key: Key,
        signature: LaTeXProjectSignature,
        fileSystem: LaTeXProjectFileSystem,
        limits: LaTeXProjectLimits
    ) -> LaTeXProjectSnapshot {
        var resolver = LaTeXProjectResolver(fileSystem: fileSystem, limits: limits, cache: factsCache)
        var snapshot = LaTeXProjectSnapshot(signature: signature)
        let baseDirectory = key.baseDirectoryURL ?? key.fileURL?.deletingLastPathComponent()
        var styleChunks: [String] = []
        if let fileURL = key.fileURL, let master = resolver.resolveMaster(for: fileURL, signature: signature) {
            snapshot.master = master
            let inherited = resolver.inheritedContext(from: master.url, excluding: fileURL)
            snapshot.inheritedMacros = inherited.macros
            snapshot.classAndPackageMacros = inherited.classAndPackageMacros
            if !inherited.stylePreamble.isEmpty {
                styleChunks.append(inherited.stylePreamble)
            }
        }
        guard let baseDirectory else {
            snapshot.inheritedStylePreamble = styleChunks.joined(separator: "\n")
            snapshot.dependencyPaths = resolver.dependencyPaths
            snapshot.watchedDirectories = resolver.watchedDirectories
            return snapshot
        }
        let masterDirectory = snapshot.master?.url.deletingLastPathComponent()
        if signature.documentClassName != nil || !signature.packageNames.isEmpty {
            var styleDirectories = [baseDirectory]
            if let masterDirectory, masterDirectory != baseDirectory {
                styleDirectories.append(masterDirectory)
            }
            var styleVisited: Set<String> = []
            if let fileURL = key.fileURL { styleVisited.insert(fileURL.standardizedFileURL.path) }
            if let masterURL = snapshot.master?.url { styleVisited.insert(masterURL.standardizedFileURL.path) }
            var ownClassAndPackageMacros: [String: LaTeXMacroDefinition] = [:]
            var ownStyleChunks: [String] = []
            resolver.collectClassAndPackages(
                classNames: signature.documentClassName.map { [$0] } ?? [],
                packageNames: signature.packageNames,
                directories: styleDirectories,
                depth: 0,
                visited: &styleVisited,
                macros: &ownClassAndPackageMacros,
                styleChunks: &ownStyleChunks
            )
            snapshot.classAndPackageMacros.merge(ownClassAndPackageMacros) { _, new in new }
            if !ownStyleChunks.isEmpty {
                styleChunks.append(contentsOf: ownStyleChunks)
            }
        }
        snapshot.inheritedStylePreamble = styleChunks.joined(separator: "\n")
        for path in signature.inputPaths where snapshot.inputURLs[path] == nil {
            var resolvedURL = resolver.resolveTeXPath(path, in: baseDirectory)
            if resolvedURL == nil, let masterDirectory {
                resolvedURL = resolver.resolveTeXPath(path, in: masterDirectory)
            }
            guard let url = resolvedURL else { continue }
            snapshot.inputURLs[path] = url
            snapshot.inputMacros[path] = resolver.macros(ofInput: url, root: masterDirectory ?? baseDirectory)
        }
        snapshot.bibEntries = resolver.bibEntries(files: signature.bibFiles, in: baseDirectory)
        snapshot.dependencyPaths = resolver.dependencyPaths
        snapshot.watchedDirectories = resolver.watchedDirectories
        return snapshot
    }
}
