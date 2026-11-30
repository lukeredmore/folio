import CryptoKit
import Foundation
import SwiftUI

extension RemoteWorkspaceManager {
    // MARK: - Background Polling & Auto-Reconnect

    public func startBackgroundSyncLoop(intervalSeconds: TimeInterval = 5.0) {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                if let self = self {
                    await self.syncAllMounts()
                }
                try? await Task.sleep(nanoseconds: UInt64(max(0.2, intervalSeconds) * 1_000_000_000))
            }
        }
        replacePollingTask(with: task)
    }

    public func stopBackgroundSyncLoop() {
        replacePollingTask(with: nil)
    }

    public func syncAllMounts(isBackground: Bool = true) async {
        let currentMounts = mounts
        let manager = self
        await withTaskGroup(of: Void.self) { group in
            for mount in currentMounts {
                let mountID = mount.id
                group.addTask {
                    _ = await manager.syncMount(
                        id: mountID,
                        isManualRetry: !isBackground,
                        isBackground: isBackground
                    )
                }
            }
        }
    }

    /// Synchronizes a single mount:
    /// 1. Flushes any queued local writes for this mount first so offline/optimistic saves are never overwritten.
    /// 2. Lists each loaded directory of a folder mount, or fetches the target of a file mount.
    /// 3. Downloads changed files into the local mirror and notifies the workspace view model.
    /// 4. If an error occurs, transitions into `.reconnecting` and schedules an automatic self-healing retry.
    @discardableResult
    public func syncMount(id: UUID, isManualRetry: Bool = false, isBackground: Bool = true) async -> Bool {
        guard let mount = mounts.first(where: { $0.id == id }) else { return false }

        if let inFlightTask = existingInFlightMountSyncTask(for: id) {
            return await inFlightTask.value
        }

        if isManualRetry || !isBackground {
            cancelAndRemoveRetryTask(for: id)
            connectionStates[id] = .syncing(detail: "Reconnecting to \(mount.host)…")
        } else if connectionStates[id] == nil {
            connectionStates[id] = .syncing(detail: "Syncing \(mount.effectiveDisplayName)…")
        }

        let syncToken = UUID()
        let task = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            defer {
                self.clearInFlightMountSync(for: id, matchingToken: syncToken)
            }
            guard let currentMount = self.mounts.first(where: { $0.id == id }) else { return false }
            do {
                try await self.flushPendingWrites(for: currentMount)

                let updatedURLs: [URL]
                switch currentMount.targetKind {
                case .folder:
                    updatedURLs = try await self.refreshFolderMount(
                        currentMount,
                        directories: self.loadedDirectories(for: currentMount.id),
                        refreshAllProbes: isManualRetry || !isBackground
                    )
                case .file:
                    updatedURLs = try await self.refreshFileMount(currentMount)
                }

                guard !Task.isCancelled, self.mounts.contains(where: { $0.id == id }) else { return false }

                self.cancelAndRemoveRetryTask(for: id)
                self.retryCounts[id] = 0
                self.connectionStates[id] = .connected

                self.notifyMirrorUpdated(currentMount.id, updatedURLs)
                return true
            } catch {
                guard !Task.isCancelled, self.mounts.contains(where: { $0.id == id }) else { return false }
                self.handleTransportFailure(for: currentMount, error: error)
                return false
            }
        }
        setInFlightMountSync(for: id, token: syncToken, task: task)
        return await task.value
    }

    // MARK: - Optimistic Local Write + Background Push

    /// Writes `content` to the local mirror immediately (0 ms latency) and pushes it to the remote host.
    /// If the connection is currently offline or fails, the write is queued in `pendingWriteQueue`,
    /// atomically persisted to disk, and pushed automatically as soon as connectivity recovers.
    public func saveRemoteFile(at url: URL, content: String) async {
        guard let resolved = resolveMount(for: url) else { return }
        let mount = resolved.mount
        var relativePath = resolved.relativePath
        if relativePath.isEmpty, mount.targetKind == .file {
            relativePath = (mount.remotePath as NSString).lastPathComponent
        }

        let stdURL =
            relativePath.isEmpty
            ? url.standardizedFileURL
            : localFileURL(for: relativePath, in: mount)
        nextPendingWriteRevision &+= 1
        let writeRevision = nextPendingWriteRevision
        latestWriteRevisions[stdURL] = writeRevision

        let parentDir = stdURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        try? content.write(to: stdURL, atomically: true, encoding: .utf8)

        fileSyncStatuses[stdURL] = .syncing

        pendingWriteQueue.removeAll(where: { $0.localFileURL == stdURL && $0.revision < writeRevision })
        pendingWriteQueue.append(
            PendingRemoteWrite(
                mountID: mount.id,
                relativePath: relativePath,
                localFileURL: stdURL,
                content: content,
                queuedAt: Date(),
                revision: writeRevision
            ))
        persistPendingWriteJournal()

        do {
            let mtime = try await transport.pushFile(content: content, relativePath: relativePath, for: mount)
            let newHash = SHA256.hash(data: Data(content.utf8)).map { String(format: "%02x", $0) }.joined()
            removePendingWrites(forLocalURL: stdURL, upToRevision: writeRevision)

            let hasNewerRevision =
                (latestWriteRevisions[stdURL] ?? writeRevision) > writeRevision
                || pendingWriteQueue.contains(where: { $0.localFileURL == stdURL })
            if !hasNewerRevision {
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date(timeIntervalSince1970: mtime)],
                    ofItemAtPath: stdURL.path
                )
                lastSyncedContentHashes[stdURL] = newHash
                fileSyncStatuses[stdURL] = .synced
            }

            cancelAndRemoveRetryTask(for: mount.id)
            retryCounts[mount.id] = 0
            connectionStates[mount.id] = .connected
            notifyMirrorUpdated(mount.id, [stdURL])
        } catch {
            if pendingWriteQueue.contains(where: { $0.localFileURL == stdURL }) {
                fileSyncStatuses[stdURL] = .pendingUpload
            }
            handleTransportFailure(for: mount, error: error)
        }
    }

    func flushPendingWrites(for mount: RemoteMountSpec) async throws {
        let itemsForMount =
            pendingWriteQueue
            .filter { $0.mountID == mount.id }
            .sorted { $0.revision < $1.revision }
        guard !itemsForMount.isEmpty else { return }

        for item in itemsForMount {
            guard
                let currentQueued =
                    pendingWriteQueue
                    .filter({ $0.localFileURL == item.localFileURL && $0.revision >= item.revision })
                    .max(by: { $0.revision < $1.revision })
            else {
                continue
            }
            let snapshotRevision = max(
                currentQueued.revision,
                latestWriteRevisions[currentQueued.localFileURL] ?? currentQueued.revision
            )
            let localContent: String
            if let diskContent = try? String(contentsOf: currentQueued.localFileURL, encoding: .utf8) {
                localContent = diskContent
            } else {
                localContent = currentQueued.content
                try? FileManager.default.createDirectory(
                    at: currentQueued.localFileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try? localContent.write(to: currentQueued.localFileURL, atomically: true, encoding: .utf8)
            }
            fileSyncStatuses[currentQueued.localFileURL] = .syncing
            do {
                let mtime = try await transport.pushFile(
                    content: localContent,
                    relativePath: currentQueued.relativePath,
                    for: mount
                )
                let newHash = SHA256.hash(data: Data(localContent.utf8)).map { String(format: "%02x", $0) }.joined()
                removePendingWrites(forLocalURL: currentQueued.localFileURL, upToRevision: snapshotRevision)

                let hasNewerRevision =
                    (latestWriteRevisions[currentQueued.localFileURL] ?? snapshotRevision) > snapshotRevision
                    || pendingWriteQueue.contains(where: { $0.localFileURL == currentQueued.localFileURL })
                if !hasNewerRevision {
                    try? FileManager.default.setAttributes(
                        [.modificationDate: Date(timeIntervalSince1970: mtime)],
                        ofItemAtPath: currentQueued.localFileURL.path
                    )
                    lastSyncedContentHashes[currentQueued.localFileURL] = newHash
                    fileSyncStatuses[currentQueued.localFileURL] = .synced
                }
            } catch {
                if pendingWriteQueue.contains(where: { $0.localFileURL == currentQueued.localFileURL }) {
                    fileSyncStatuses[currentQueued.localFileURL] = .pendingUpload
                }
                throw error
            }
        }
    }

    // MARK: - Self-Healing Error & Auto-Reconnect Handling

    func handleTransportFailure(for mount: RemoteMountSpec, error: Error) {
        let attempt = (retryCounts[mount.id] ?? 0) + 1
        retryCounts[mount.id] = attempt

        let delay = min(15.0, retryBackoffBaseSeconds * pow(2.0, Double(min(attempt - 1, 4))))
        let nextRetry = Date().addingTimeInterval(delay)
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription

        connectionStates[mount.id] = .reconnecting(
            attempt: attempt,
            lastError: message,
            nextRetryAt: nextRetry
        )

        let retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.05, delay) * 1_000_000_000))
            guard !Task.isCancelled, let self = self else { return }
            _ = await self.syncMount(id: mount.id)
        }
        replaceRetryTask(for: mount.id, with: retryTask)
    }

    // MARK: - Aggregate Status Helpers for UI Banner

    /// Returns a list of mounts currently experiencing connection issues.
    public var unhealthyMounts: [(mount: RemoteMountSpec, state: RemoteConnectionState)] {
        mounts.compactMap { mount in
            guard let state = connectionStates[mount.id], !state.isHealthy else { return nil }
            return (mount, state)
        }
    }

    /// Retry all unhealthy mounts immediately.
    public func retryUnhealthyMountsNow() async {
        for (mount, _) in unhealthyMounts {
            _ = await syncMount(id: mount.id, isManualRetry: true)
        }
    }

    public func retryAllUnhealthyMounts() {
        Task { @MainActor in
            await retryUnhealthyMountsNow()
        }
    }
}
