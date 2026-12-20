import CryptoKit
import Foundation
import SwiftUI
import os

// MARK: - Remote Workspace Sync Engine & Local Mirror Manager

public struct PendingRemoteWrite: Codable, Equatable, Sendable {
    public let mountID: UUID
    public let relativePath: String
    public let localFileURL: URL
    public let content: String
    public let queuedAt: Date
    public let revision: UInt64

    public init(
        mountID: UUID,
        relativePath: String,
        localFileURL: URL,
        content: String,
        queuedAt: Date,
        revision: UInt64 = 0
    ) {
        self.mountID = mountID
        self.relativePath = relativePath
        self.localFileURL = localFileURL.standardizedFileURL
        self.content = content
        self.queuedAt = queuedAt
        self.revision = revision
    }
}

struct PendingWriteJournal: Codable, Equatable, Sendable {
    var version: Int = 1
    var lastIssuedRevision: UInt64
    var entries: [PendingRemoteWrite]
}

@MainActor
public final class RemoteWorkspaceManager: ObservableObject {
    @Published public var mounts: [RemoteMountSpec] = []
    @Published public var connectionStates: [UUID: RemoteConnectionState] = [:]
    @Published public var fileSyncStatuses: [URL: RemoteFileSyncStatus] = [:]
    @Published public var pendingWriteQueue: [PendingRemoteWrite] = []

    /// Observers called when a remote mount's mirror directory or file content changes.
    /// Each open document window registers one, so every tab can refresh its tree and buffer.
    private var mirrorUpdateObservers: [ObjectIdentifier: (owner: WeakOwner, handler: (UUID, [URL]) -> Void)] = [:]

    struct WeakOwner { weak var object: AnyObject? }

    /// Registers `handler` for mirror updates until `owner` is deallocated.
    public func observeMirrorUpdates(owner: AnyObject, _ handler: @escaping (UUID, [URL]) -> Void) {
        mirrorUpdateObservers[ObjectIdentifier(owner)] = (WeakOwner(object: owner), handler)
    }

    func notifyMirrorUpdated(_ mountID: UUID, _ urls: [URL]) {
        mirrorUpdateObservers = mirrorUpdateObservers.filter { $0.value.owner.object != nil }
        for observer in mirrorUpdateObservers.values {
            observer.handler(mountID, urls)
        }
    }

    public let mirrorRootURL: URL
    public let legacyMirrorRootURL: URL?
    public var transport: RemoteFileTransport

    /// Tracks the last-known remote SHA-256 hash per mirrored local file URL so we can distinguish
    /// remote changes from local dirty edits.
    var lastSyncedContentHashes: [URL: String] = [:]
    var retryCounts: [UUID: Int] = [:]
    var nextPendingWriteRevision: UInt64 = 0
    var latestWriteRevisions: [URL: UInt64] = [:]

    /// Mount-relative directories that each sync lists, per mount. Persisted. The root is implied.
    var loadedRemoteDirectories: [UUID: Set<String>] = [:]
    /// Directories listed successfully in this session, per mount.
    var listedRemoteDirectories: [UUID: Set<String>] = [:]
    /// Directory loads in progress, keyed by `mountID/relativePath`.
    var inFlightDirectoryLoads: Set<String> = []
    /// Whether each unlisted directory holds a shown document, per mount.
    var directoryProbes: [UUID: [String: RemoteDirectoryProbe]] = [:]
    /// How long a directory probe stays valid during background syncs.
    public var directoryProbeLifetimeSeconds: TimeInterval = 60
    /// File types and folders that each folder mount hides. Persisted.
    @Published public internal(set) var sidebarFilters: [UUID: SidebarRootFilter] = [:]

    struct SyncTaskState: Sendable {
        var inFlightMountSyncs: [UUID: (token: UUID, task: Task<Bool, Never>)] = [:]
        var retryTasks: [UUID: Task<Void, Never>] = [:]
        var pollingTask: Task<Void, Never>?
    }

    private let syncTaskState = OSAllocatedUnfairLock(initialState: SyncTaskState())

    let mountsDefaultsKey: String
    public let userDefaults: UserDefaults

    /// Backoff schedule in seconds: fast initial recovery (1s, 2s, 4s, 8s, capped at 15s).
    public var retryBackoffBaseSeconds: TimeInterval = 1.0

    public var baseRetryDelaySeconds: TimeInterval {
        get { retryBackoffBaseSeconds }
        set { retryBackoffBaseSeconds = newValue }
    }

    /// On-disk JSON journal persisting `pendingWriteQueue` and `nextPendingWriteRevision` inside `mirrorRootURL`.
    public var pendingWritesJournalURL: URL {
        mirrorRootURL.appendingPathComponent("pending_writes.json", isDirectory: false)
    }

    /// Resolves the durable Application Support mirror root directory for `identity`.
    public nonisolated static func defaultMirrorRootURL(
        in applicationSupport: URL? = nil,
        identity: FolioAppIdentity = .current
    ) -> URL {
        let baseSupport =
            applicationSupport
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return identity.remoteWorkspacesDirectory(in: baseSupport)
    }

    /// Resolves the legacy `~/Library/Caches` mirror root directory used by older builds.
    public nonisolated static func legacyCachesMirrorRootURL(
        in caches: URL? = nil,
        identity: FolioAppIdentity = .current
    ) -> URL {
        let baseCaches =
            caches
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return identity.remoteMirrorRootURL(in: baseCaches)
    }

    private nonisolated static func isolatedTemporaryMirrorRootURL(
        for userDefaults: UserDefaults,
        mountsDefaultsKey: String
    ) -> URL {
        let key = mountsDefaultsKey + ".IsolatedMirrorRootPath"
        if let existingPath = userDefaults.string(forKey: key), !existingPath.isEmpty {
            return URL(fileURLWithPath: existingPath, isDirectory: true)
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioIsolatedRemoteWorkspaces-\(UUID().uuidString)", isDirectory: true)
        userDefaults.set(tempDir.path, forKey: key)
        return tempDir
    }

    public init(
        transport: RemoteFileTransport = SSHRemoteTransport(),
        mirrorRootURL: URL? = nil,
        mirrorBaseDirectory: URL? = nil,
        userDefaults: UserDefaults = .standard,
        mountsDefaultsKey: String = "Folio.RemoteMounts.v1",
        legacyMirrorRootURL: URL? = nil
    ) {
        self.transport = transport
        self.userDefaults = userDefaults
        self.mountsDefaultsKey = mountsDefaultsKey

        if let customRoot = mirrorBaseDirectory ?? mirrorRootURL {
            self.mirrorRootURL = customRoot
            self.legacyMirrorRootURL = legacyMirrorRootURL
        } else if userDefaults === UserDefaults.standard {
            self.mirrorRootURL = Self.defaultMirrorRootURL(identity: .current)
            self.legacyMirrorRootURL = legacyMirrorRootURL ?? Self.legacyCachesMirrorRootURL(identity: .current)
        } else {
            self.mirrorRootURL = Self.isolatedTemporaryMirrorRootURL(
                for: userDefaults,
                mountsDefaultsKey: mountsDefaultsKey
            )
            self.legacyMirrorRootURL = legacyMirrorRootURL
        }

        try? FileManager.default.createDirectory(at: self.mirrorRootURL, withIntermediateDirectories: true)

        if let savedData = userDefaults.data(forKey: mountsDefaultsKey),
            let decoded = try? JSONDecoder().decode([RemoteMountSpec].self, from: savedData)
        {
            self.mounts = decoded
            if let legacyRoot = self.legacyMirrorRootURL {
                Self.migrateLegacyCachesMirrorsIfNeeded(
                    from: legacyRoot,
                    to: self.mirrorRootURL,
                    for: decoded
                )
            }
            if let filterData = userDefaults.data(forKey: sidebarFiltersDefaultsKey),
                let filters = try? JSONDecoder().decode([UUID: SidebarRootFilter].self, from: filterData)
            {
                self.sidebarFilters = filters
            }
            self.loadedRemoteDirectories = Self.decodeLoadedDirectories(
                userDefaults.dictionary(forKey: loadedDirectoriesDefaultsKey) ?? [:]
            )
            for mount in decoded {
                let dir = localMirrorDirectory(for: mount)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                self.connectionStates[mount.id] = .syncing(detail: "Connecting to \(mount.host)…")
            }
        }

        loadPendingWriteJournal()
    }

    deinit {
        let snapshot = syncTaskState.withLock { state -> SyncTaskState in
            let current = state
            state = SyncTaskState()
            return current
        }
        snapshot.pollingTask?.cancel()
        for (_, entry) in snapshot.inFlightMountSyncs {
            entry.task.cancel()
        }
        for (_, task) in snapshot.retryTasks {
            task.cancel()
        }
    }

    // MARK: - Concurrency-Safe Task Handle Management

    func replacePollingTask(with newTask: Task<Void, Never>?) {
        let previous = syncTaskState.withLock { state -> Task<Void, Never>? in
            let old = state.pollingTask
            state.pollingTask = newTask
            return old
        }
        previous?.cancel()
    }

    func cancelAndRemoveRetryTask(for mountID: UUID) {
        let previous = syncTaskState.withLock { $0.retryTasks.removeValue(forKey: mountID) }
        previous?.cancel()
    }

    func replaceRetryTask(for mountID: UUID, with newTask: Task<Void, Never>) {
        let previous = syncTaskState.withLock { state -> Task<Void, Never>? in
            let old = state.retryTasks[mountID]
            state.retryTasks[mountID] = newTask
            return old
        }
        previous?.cancel()
    }

    func existingInFlightMountSyncTask(for mountID: UUID) -> Task<Bool, Never>? {
        syncTaskState.withLock { $0.inFlightMountSyncs[mountID]?.task }
    }

    func setInFlightMountSync(for mountID: UUID, token: UUID, task: Task<Bool, Never>) {
        syncTaskState.withLock { state in
            state.inFlightMountSyncs[mountID] = (token, task)
        }
    }

    func clearInFlightMountSync(for mountID: UUID, matchingToken token: UUID) {
        syncTaskState.withLock { state in
            if state.inFlightMountSyncs[mountID]?.token == token {
                state.inFlightMountSyncs.removeValue(forKey: mountID)
            }
        }
    }

    func cancelAndRemoveInFlightMountSync(for mountID: UUID) {
        let entry = syncTaskState.withLock { $0.inFlightMountSyncs.removeValue(forKey: mountID) }
        entry?.task.cancel()
    }

    // MARK: - Legacy Caches Mirror Migration

    public nonisolated static func migrateLegacyCachesMirrorsIfNeeded(
        from legacyRootURL: URL,
        to destinationRootURL: URL,
        for mounts: [RemoteMountSpec],
        fileManager: FileManager = .default
    ) {
        let legacyStd = legacyRootURL.standardizedFileURL
        let destStd = destinationRootURL.standardizedFileURL
        guard legacyStd != destStd, fileManager.fileExists(atPath: legacyStd.path) else { return }

        try? fileManager.createDirectory(at: destStd, withIntermediateDirectories: true)

        for mount in mounts {
            let legacyMountDir = legacyStd.appendingPathComponent(mount.id.uuidString, isDirectory: true)
            guard fileManager.fileExists(atPath: legacyMountDir.path) else { continue }

            let destMountDir = destStd.appendingPathComponent(mount.id.uuidString, isDirectory: true)
            if !fileManager.fileExists(atPath: destMountDir.path) {
                do {
                    try fileManager.moveItem(at: legacyMountDir, to: destMountDir)
                    continue
                } catch {
                    try? fileManager.createDirectory(at: destMountDir, withIntermediateDirectories: true)
                }
            }
            mergeDirectoryContents(from: legacyMountDir, into: destMountDir, fileManager: fileManager)
            try? fileManager.removeItem(at: legacyMountDir)
        }

        let legacyJournal = legacyStd.appendingPathComponent("pending_writes.json", isDirectory: false)
        let destJournal = destStd.appendingPathComponent("pending_writes.json", isDirectory: false)
        if fileManager.fileExists(atPath: legacyJournal.path), !fileManager.fileExists(atPath: destJournal.path) {
            try? fileManager.moveItem(at: legacyJournal, to: destJournal)
        }

        if let remaining = try? fileManager.contentsOfDirectory(atPath: legacyStd.path), remaining.isEmpty {
            try? fileManager.removeItem(at: legacyStd)
        }
    }

    private nonisolated static func mergeDirectoryContents(
        from sourceDir: URL,
        into destinationDir: URL,
        fileManager: FileManager
    ) {
        guard
            let children = try? fileManager.contentsOfDirectory(
                at: sourceDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: []
            )
        else {
            return
        }
        try? fileManager.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        for child in children {
            let destChild = destinationDir.appendingPathComponent(child.lastPathComponent)
            let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                if !fileManager.fileExists(atPath: destChild.path) {
                    if (try? fileManager.moveItem(at: child, to: destChild)) != nil {
                        continue
                    }
                }
                mergeDirectoryContents(from: child, into: destChild, fileManager: fileManager)
                try? fileManager.removeItem(at: child)
            } else if !fileManager.fileExists(atPath: destChild.path) {
                if (try? fileManager.moveItem(at: child, to: destChild)) == nil {
                    try? fileManager.copyItem(at: child, to: destChild)
                    try? fileManager.removeItem(at: child)
                }
            }
        }
    }

    // MARK: - Pending Write Journal Persistence

    func persistPendingWriteJournal() {
        let journal = PendingWriteJournal(
            lastIssuedRevision: nextPendingWriteRevision,
            entries: pendingWriteQueue
        )
        guard let encoded = try? JSONEncoder().encode(journal) else { return }
        let journalURL = pendingWritesJournalURL
        try? FileManager.default.createDirectory(
            at: journalURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? encoded.write(to: journalURL, options: .atomic)
    }

    private func loadPendingWriteJournal() {
        guard let data = try? Data(contentsOf: pendingWritesJournalURL),
            let journal = try? JSONDecoder().decode(PendingWriteJournal.self, from: data)
        else {
            return
        }
        let maxEntryRevision = journal.entries.map(\.revision).max() ?? 0
        nextPendingWriteRevision = max(journal.lastIssuedRevision, maxEntryRevision)

        var restoredByURL: [URL: PendingRemoteWrite] = [:]
        var needsRewrite = false
        for entry in journal.entries.sorted(by: { $0.revision < $1.revision }) {
            let resolvedURL: URL
            if let mount = mounts.first(where: { $0.id == entry.mountID }) {
                resolvedURL =
                    entry.relativePath.isEmpty
                    ? entry.localFileURL.standardizedFileURL
                    : localFileURL(for: entry.relativePath, in: mount)
            } else {
                resolvedURL = entry.localFileURL.standardizedFileURL
            }
            if resolvedURL != entry.localFileURL {
                needsRewrite = true
            }
            let normalizedEntry = PendingRemoteWrite(
                mountID: entry.mountID,
                relativePath: entry.relativePath,
                localFileURL: resolvedURL,
                content: entry.content,
                queuedAt: entry.queuedAt,
                revision: entry.revision
            )
            if let existing = restoredByURL[resolvedURL], existing.revision >= normalizedEntry.revision {
                needsRewrite = true
                continue
            }
            if restoredByURL[resolvedURL] != nil {
                needsRewrite = true
            }
            restoredByURL[resolvedURL] = normalizedEntry
        }

        let restoredEntries = restoredByURL.values.sorted { $0.revision < $1.revision }
        pendingWriteQueue = restoredEntries
        for entry in restoredEntries {
            latestWriteRevisions[entry.localFileURL] = max(
                latestWriteRevisions[entry.localFileURL] ?? 0,
                entry.revision
            )
            fileSyncStatuses[entry.localFileURL] = .pendingUpload
            if mounts.contains(where: { $0.id == entry.mountID }) {
                try? FileManager.default.createDirectory(
                    at: entry.localFileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                if (try? String(contentsOf: entry.localFileURL, encoding: .utf8)) != entry.content {
                    try? entry.content.write(to: entry.localFileURL, atomically: true, encoding: .utf8)
                }
            }
        }
        if needsRewrite {
            persistPendingWriteJournal()
        }
    }

    /// Removes queued pending writes for `url` (up to `maxRevision` when provided, or all revisions when `nil`)
    /// and updates the persisted pending-write journal on disk.
    public func removePendingWrites(forLocalURL url: URL, upToRevision maxRevision: UInt64? = nil) {
        let stdURL = url.standardizedFileURL
        let previousCount = pendingWriteQueue.count
        if let maxRevision {
            pendingWriteQueue.removeAll { $0.localFileURL == stdURL && $0.revision <= maxRevision }
        } else {
            pendingWriteQueue.removeAll { $0.localFileURL == stdURL }
        }
        if maxRevision == nil, !pendingWriteQueue.contains(where: { $0.localFileURL == stdURL }) {
            if case .pendingUpload = fileSyncStatuses[stdURL] {
                fileSyncStatuses.removeValue(forKey: stdURL)
            }
        }
        if pendingWriteQueue.count != previousCount {
            persistPendingWriteJournal()
        }
    }

    /// Removes all queued pending writes belonging to `mountID` and updates the persisted journal on disk.
    public func removePendingWrites(forMountID mountID: UUID) {
        let removedURLs = pendingWriteQueue.filter { $0.mountID == mountID }.map(\.localFileURL)
        guard !removedURLs.isEmpty else { return }
        pendingWriteQueue.removeAll { $0.mountID == mountID }
        for url in removedURLs {
            latestWriteRevisions.removeValue(forKey: url)
            fileSyncStatuses.removeValue(forKey: url)
            lastSyncedContentHashes.removeValue(forKey: url)
        }
        persistPendingWriteJournal()
    }

    // MARK: - Mirror URL Resolution

    /// Returns the local mirror root directory on disk for a given `RemoteMountSpec`.
    public func localMirrorDirectory(for mount: RemoteMountSpec) -> URL {
        mirrorRootURL.appendingPathComponent(mount.id.uuidString, isDirectory: true)
    }

    /// Alias for `localMirrorDirectory(for:)`.
    public func mirrorRootURL(for mount: RemoteMountSpec) -> URL {
        localMirrorDirectory(for: mount)
    }

    /// Sanitizes a mount-relative path, rejecting NUL bytes, `.`, `..`, and empty paths.
    public nonisolated static func sanitizedMirrorRelativePath(_ rawPath: String) -> String? {
        guard !rawPath.isEmpty, !rawPath.contains("\0") else { return nil }
        let components = rawPath.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty else { return nil }
        for component in components {
            if component == "." || component == ".." {
                return nil
            }
        }
        return components.joined(separator: "/")
    }

    private func isContainedMirrorURL(_ candidate: URL, under root: URL) -> Bool {
        let rootStd = root.standardizedFileURL.path
        let candidateStd = candidate.standardizedFileURL.path
        let rootPrefix = rootStd.hasSuffix("/") ? rootStd : rootStd + "/"
        guard candidateStd.hasPrefix(rootPrefix) else { return false }

        // Resolve symlinks on the deepest existing ancestor so symlinks inside the mirror cannot escape.
        var cursor = candidate.standardizedFileURL
        while !FileManager.default.fileExists(atPath: cursor.path) {
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedCursor = cursor.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
        return resolvedCursor == resolvedRoot || resolvedCursor.hasPrefix(resolvedPrefix)
    }

    /// Returns a validated local mirror file URL strictly inside `mount`'s mirror root, or `nil` on traversal.
    public func validatedLocalFileURL(for relativePath: String, in mount: RemoteMountSpec) -> URL? {
        guard let cleanRel = Self.sanitizedMirrorRelativePath(relativePath) else { return nil }
        let root = localMirrorDirectory(for: mount).standardizedFileURL
        let candidate = root.appendingPathComponent(cleanRel, isDirectory: false).standardizedFileURL
        guard isContainedMirrorURL(candidate, under: root) else { return nil }
        return candidate
    }

    /// Returns a validated local mirror directory URL strictly inside `mount`'s mirror root, or `nil` on traversal.
    func validatedLocalDirectoryURL(for relativePath: String, in mount: RemoteMountSpec, allowRoot: Bool = false) -> URL? {
        let root = localMirrorDirectory(for: mount).standardizedFileURL
        if relativePath.isEmpty {
            return allowRoot ? root : nil
        }
        guard let cleanRel = Self.sanitizedMirrorRelativePath(relativePath) else { return nil }
        let candidate = root.appendingPathComponent(cleanRel, isDirectory: true).standardizedFileURL
        guard isContainedMirrorURL(candidate, under: root) else { return nil }
        return candidate
    }

    /// Returns the local mirror URL for a specific relative path inside a mount.
    public func localFileURL(for relativePath: String, in mount: RemoteMountSpec) -> URL {
        if let valid = validatedLocalFileURL(for: relativePath, in: mount) {
            return valid
        }
        let base = localMirrorDirectory(for: mount).standardizedFileURL
        let safeName =
            relativePath
            .split(separator: "/")
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
            .joined(separator: "/")
        let fallback = safeName.isEmpty ? "_invalid" : safeName
        return base.appendingPathComponent(fallback, isDirectory: false).standardizedFileURL
    }

    /// Resolves which `RemoteMountSpec` and relative path own a given local mirror `URL`, if any.
    public func resolveMount(for url: URL) -> (mount: RemoteMountSpec, relativePath: String)? {
        let stdPath = url.standardizedFileURL.path
        for mount in mounts {
            if let rel = Self.relativePath(
                forStandardizedPath: stdPath,
                underRootPath: localMirrorDirectory(for: mount).standardizedFileURL.path
            ) {
                return (mount, rel)
            }
            if let legacyRoot = legacyMirrorRootURL {
                let legacyMountPath =
                    legacyRoot
                    .appendingPathComponent(mount.id.uuidString, isDirectory: true)
                    .standardizedFileURL.path
                if let rel = Self.relativePath(
                    forStandardizedPath: stdPath,
                    underRootPath: legacyMountPath
                ) {
                    return (mount, rel)
                }
            }
        }
        return nil
    }

    private nonisolated static func relativePath(
        forStandardizedPath stdPath: String,
        underRootPath rootPath: String
    ) -> String? {
        if stdPath == rootPath {
            return ""
        }
        let prefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
        if stdPath.hasPrefix(prefix) {
            return String(stdPath.dropFirst(prefix.count))
        }
        return nil
    }

    /// Returns the `RemoteMountSpec` owning a given local mirror `URL`, if any.
    public func mount(forLocalURL url: URL) -> RemoteMountSpec? {
        resolveMount(for: url)?.mount
    }

    /// Returns the live `RemoteFileSyncStatus` for a given local mirror `URL`.
    public func syncStatus(forLocalURL url: URL) -> RemoteFileSyncStatus {
        fileSyncStatuses[url.standardizedFileURL] ?? .synced
    }

    /// Returns a human-readable `user@host:/path/to/file` display string for a local mirror URL.
    public func remoteSSHDisplayPath(forLocalURL url: URL) -> String? {
        guard let resolved = resolveMount(for: url) else { return nil }
        if resolved.relativePath.isEmpty || resolved.mount.targetKind == .file {
            return resolved.mount.connectionSpecString
        }
        let base =
            resolved.mount.remotePath.hasSuffix("/")
            ? String(resolved.mount.remotePath.dropLast())
            : resolved.mount.remotePath
        return "\(resolved.mount.sshDestination):\(base)/\(resolved.relativePath)"
    }

    /// Returns true if the given URL belongs to any mounted remote workspace.
    public func isRemoteURL(_ url: URL) -> Bool {
        resolveMount(for: url) != nil
    }

    // MARK: - Adding & Removing Remote Mounts

    @discardableResult
    public func addMount(_ spec: RemoteMountSpec) async -> Bool {
        recordRecentHost(spec)
        if let existingIdx = mounts.firstIndex(where: {
            $0.host == spec.host && $0.user == spec.user && $0.port == spec.port && $0.remotePath == spec.remotePath
        }) {
            let existing = mounts[existingIdx]
            return await syncMount(id: existing.id)
        }

        let dir = localMirrorDirectory(for: spec)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        mounts.append(spec)
        persistMounts()
        connectionStates[spec.id] = .syncing(detail: "Connecting to \(spec.host)…")

        return await syncMount(id: spec.id)
    }

    public func removeMount(id: UUID) {
        cancelAndRemoveInFlightMountSync(for: id)
        cancelAndRemoveRetryTask(for: id)
        retryCounts.removeValue(forKey: id)
        connectionStates.removeValue(forKey: id)
        loadedRemoteDirectories.removeValue(forKey: id)
        listedRemoteDirectories.removeValue(forKey: id)
        persistLoadedDirectories()
        sidebarFilters.removeValue(forKey: id)
        persistSidebarFilters()
        removePendingWrites(forMountID: id)

        if let mount = mounts.first(where: { $0.id == id }) {
            let dir = localMirrorDirectory(for: mount)
            try? FileManager.default.removeItem(at: dir)
        }

        mounts.removeAll(where: { $0.id == id })
        persistMounts()
    }

    func persistMounts() {
        if let encoded = try? JSONEncoder().encode(mounts) {
            userDefaults.set(encoded, forKey: mountsDefaultsKey)
        }
    }
}
