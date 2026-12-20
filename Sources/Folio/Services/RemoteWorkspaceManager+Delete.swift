import Foundation

extension RemoteWorkspaceManager {
    /// Deletes a mirrored remote file on the host, then removes the local mirror and its sync state.
    public func deleteRemoteFile(at url: URL) async throws {
        guard let resolved = resolveMount(for: url) else { return }
        var relativePath = resolved.relativePath
        if relativePath.isEmpty, resolved.mount.targetKind == .file {
            relativePath = (resolved.mount.remotePath as NSString).lastPathComponent
        }
        let stdURL =
            relativePath.isEmpty
            ? url.standardizedFileURL
            : localFileURL(for: relativePath, in: resolved.mount)
        try await transport.deleteFile(relativePath: relativePath, for: resolved.mount)
        removePendingWrites(forLocalURL: stdURL)
        latestWriteRevisions.removeValue(forKey: stdURL)
        try? FileManager.default.removeItem(at: stdURL)
        fileSyncStatuses.removeValue(forKey: stdURL)
        lastSyncedContentHashes.removeValue(forKey: stdURL)
        notifyMirrorUpdated(resolved.mount.id, [stdURL])

        if !stdURL.lastPathComponent.lowercased().hasSuffix(SelectionComment.companionFileSuffix) {
            for companionURL in SelectionComment.candidateCompanionURLs(for: stdURL)
            where FileManager.default.fileExists(atPath: companionURL.path) {
                try? await deleteRemoteFile(at: companionURL)
            }
        }
    }
}
