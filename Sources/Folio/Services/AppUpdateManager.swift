import AppKit
import CryptoKit
import Foundation
import SwiftUI

@MainActor
public final class AppUpdateManager: ObservableObject {
    public static let shared = AppUpdateManager()

    public enum Status: Equatable {
        case idle
        case checking
        case upToDate(AppVersionInfo)
        case updateAvailable(ReleaseManifest)
        case downloading(ReleaseManifest)
        case installing(ReleaseManifest)
        case error(String)
    }

    public nonisolated static let lastInstalledUpdateTokenKey = "folio.lastInstalledUpdateToken"
    public nonisolated static let expectedTeamID = "XU8E27A586"
    public nonisolated static let expectedBundleIdentifier = FolioAppIdentity.releaseBundleIdentifier

    @Published public var status: Status = .idle
    @Published public var showUpdateSheet: Bool = false
    @AppStorage("folio.autoCheckForUpdates") public var autoCheckForUpdates: Bool = true
    @AppStorage(AppUpdateManager.lastInstalledUpdateTokenKey) public var lastInstalledUpdateToken: String = ""

    public let currentVersion: AppVersionInfo
    private let userDefaults: UserDefaults

    public var isRunningDevBuild: Bool {
        currentVersion.isDevBuild
    }

    public init(currentVersion: AppVersionInfo = .current(), userDefaults: UserDefaults = .standard) {
        self.currentVersion = currentVersion
        self.userDefaults = userDefaults
        _autoCheckForUpdates = AppStorage(wrappedValue: true, "folio.autoCheckForUpdates", store: userDefaults)
        _lastInstalledUpdateToken = AppStorage(
            wrappedValue: "",
            Self.lastInstalledUpdateTokenKey,
            store: userDefaults
        )
    }

    /// Evaluates whether a remote release manifest is newer than the currently running build.
    /// Supports both semantic version bumps (`1.0.0` -> `1.1.0`) and rolling builds without version changes
    /// (`1.0.0` build #41 -> `1.0.0` build #42, or differing commit SHA on the same build number).
    /// Also suppresses update loops when a release reuses an unchanged `Folio.dmg` whose digest was already installed.
    public nonisolated static func isUpdateAvailable(
        current: AppVersionInfo,
        remote: ReleaseManifest,
        lastInstalledToken: String = ""
    ) -> Bool {
        if current.isDevBuild {
            return false
        }
        let expectedToken = AppVersionInfo.installedUpdateToken(for: current, remote: remote)
        if !lastInstalledToken.isEmpty && lastInstalledToken == expectedToken {
            return false
        }
        let versionOrder = remote.version.compare(current.shortVersion, options: .numeric)
        if versionOrder == .orderedDescending {
            return true
        }
        if versionOrder == .orderedAscending {
            return false
        }
        if remote.buildNumber > current.buildNumber {
            return true
        }
        if remote.buildNumber == current.buildNumber,
            !current.commitSHA.isEmpty,
            current.commitSHA != "dev",
            !remote.commitSHA.isEmpty,
            !remote.commitSHA.hasPrefix(current.commitSHA),
            !current.commitSHA.hasPrefix(remote.commitSHA)
        {
            return true
        }
        return false
    }

    /// Verify hex SHA-256 digest of a downloaded file. Fails closed when the expected digest is empty or malformed.
    public nonisolated static func verifySHA256(fileURL: URL, expectedHex: String) throws -> Bool {
        var normalizedExpected = expectedHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedExpected.hasPrefix("sha256:") {
            normalizedExpected.removeFirst("sha256:".count)
        }
        guard normalizedExpected.count == 64,
            normalizedExpected.unicodeScalars.allSatisfy({
                ("0"..."9").contains($0) || ("a"..."f").contains($0)
            })
        else {
            return false
        }
        let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        let digest = SHA256.hash(data: data)
        let actualHex = digest.map { String(format: "%02x", $0) }.joined()
        return actualHex == normalizedExpected
    }

    /// Designated requirement for verifying a staged release app bundle against Folio's release bundle ID and team ID.
    public nonisolated static func codeSigningRequirement(
        bundleIdentifier: String = expectedBundleIdentifier,
        teamID: String = expectedTeamID
    ) -> String {
        #"identifier "\#(bundleIdentifier)" and anchor apple generic and certificate leaf[subject.OU] = "\#(teamID)""#
    }

    /// Verify that a staged `.app` bundle has a valid code signature satisfying the given requirement.
    public nonisolated static func verifyCodeSignature(
        appBundleURL: URL,
        requirement: String = codeSigningRequirement()
    ) throws {
        let proc = Process()
        let stderrPipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        proc.arguments = [
            "--verify",
            "--deep",
            "--strict",
            "-R=\(requirement)",
            appBundleURL.path
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderrPipe
        try proc.run()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let details =
                String(data: stderrData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let message =
                details.isEmpty
                ? "Staged Folio.app failed code signature verification."
                : "Staged Folio.app failed code signature verification: \(details)"
            throw NSError(
                domain: "AppUpdateManager",
                code: Int(proc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }
    }

    public var latestReleaseAPIURL: URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.github.com"
        let repositoryPath = currentVersion.repository.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let effectiveRepo = repositoryPath.isEmpty ? "lukeredmore/folio" : repositoryPath
        components.path = "/repos/\(effectiveRepo)/releases/latest"
        return components.url ?? URL(fileURLWithPath: "/")
    }

    public func checkForUpdatesOnLaunchIfNeeded() {
        guard autoCheckForUpdates, !isRunningDevBuild else { return }
        Task {
            await checkForUpdates(userInitiated: false)
        }
    }

    public func checkForUpdates(userInitiated: Bool) async {
        guard userInitiated || !isRunningDevBuild else { return }
        status = .checking
        if userInitiated {
            showUpdateSheet = true
        }

        do {
            var request = URLRequest(url: latestReleaseAPIURL)
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.timeoutInterval = 15

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                (200...299).contains(httpResponse.statusCode)
            else {
                if userInitiated {
                    status = .error("No published GitHub Release found yet.")
                } else {
                    status = .idle
                }
                return
            }

            let manifest = try ReleaseManifest.fromGitHubReleaseAPI(
                data: data,
                defaultRepository: currentVersion.repository
            )
            if Self.isUpdateAvailable(
                current: currentVersion,
                remote: manifest,
                lastInstalledToken: lastInstalledUpdateToken
            ) {
                status = .updateAvailable(manifest)
                showUpdateSheet = true
            } else {
                status = .upToDate(currentVersion)
            }
        } catch {
            status = userInitiated ? .error("Update check failed: \(error.localizedDescription)") : .idle
        }
    }

    public func downloadAndInstallUpdate(_ manifest: ReleaseManifest) async {
        // A dev build must never replace an installed release app.
        guard !isRunningDevBuild else {
            status = .error("Dev builds do not install updates.")
            return
        }
        guard let dmgURL = URL(string: manifest.dmgURL),
            dmgURL.scheme?.lowercased() == "https",
            dmgURL.host != nil
        else {
            status = .error("Invalid or non-HTTPS DMG download URL: \(manifest.dmgURL)")
            return
        }
        status = .downloading(manifest)

        do {
            let tempRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("folio-update-\(UUID().uuidString)", isDirectory: true)
            var preserveTempRootForSwap = false
            defer {
                if !preserveTempRootForSwap {
                    try? FileManager.default.removeItem(at: tempRoot)
                }
            }
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

            let downloadedDMG = tempRoot.appendingPathComponent("Folio.dmg")
            let (tempFileURL, response) = try await URLSession.shared.download(from: dmgURL)
            guard let httpResponse = response as? HTTPURLResponse,
                (200...299).contains(httpResponse.statusCode)
            else {
                try? FileManager.default.removeItem(at: tempFileURL)
                status = .error("Failed to download Folio.dmg from GitHub Releases.")
                return
            }

            if FileManager.default.fileExists(atPath: downloadedDMG.path) {
                try FileManager.default.removeItem(at: downloadedDMG)
            }
            try FileManager.default.moveItem(at: tempFileURL, to: downloadedDMG)

            let expectedSHA256 = manifest.dmgSHA256
            let digestValid = try await Task.detached(priority: .userInitiated) {
                try Self.verifySHA256(fileURL: downloadedDMG, expectedHex: expectedSHA256)
            }.value
            guard digestValid else {
                status = .error("Downloaded DMG failed SHA-256 integrity verification.")
                return
            }

            status = .installing(manifest)
            let runningVersion = currentVersion
            let (installedVersion, scheduledSwap) = try await Task.detached(priority: .userInitiated) {
                try Self.mountExtractAndScheduleSwap(
                    dmgURL: downloadedDMG,
                    workDir: tempRoot,
                    currentVersion: runningVersion
                )
            }.value
            preserveTempRootForSwap = scheduledSwap

            let resolvedVersion = installedVersion ?? currentVersion
            lastInstalledUpdateToken = AppVersionInfo.installedUpdateToken(
                for: resolvedVersion,
                remote: manifest
            )
            userDefaults.synchronize()

            guard scheduledSwap else {
                status = .upToDate(currentVersion)
                showUpdateSheet = false
                return
            }

            // Dismiss attached sheets before terminating so AppKit does not block termination.
            showUpdateSheet = false
            for window in NSApplication.shared.windows {
                if let sheet = window.attachedSheet {
                    window.endSheet(sheet)
                }
            }
            DocumentWindowRegistry.shared.activeViewModel?.flushPendingAutoSave()
            NSApplication.shared.terminate(nil)
        } catch {
            status = .error("Failed to install update: \(error.localizedDescription)")
        }
    }

    /// Positional-argument bundle swap script (`$1` = staged `.app`, `$2` = target `.app`,
    /// `$3` = temp work directory, `$4` = optional PID to await, `$5` = `"1"` to relaunch or `"0"` to skip).
    /// Backs up any existing target bundle before moving the staged bundle into place and rolls back on failure.
    package nonisolated static let bundleSwapScript = """
        set -euo pipefail
        STAGED_APP="$1"
        TARGET_APP="$2"
        WORK_DIR="$3"
        WAIT_PID="${4:-}"
        RELAUNCH="${5:-1}"
        BACKUP_APP="${WORK_DIR}/Folio.backup.app"
        SWAP_COMMITTED=0

        cleanup() {
            if [ "$SWAP_COMMITTED" = "0" ] && [ -e "$BACKUP_APP" ] && [ ! -e "$TARGET_APP" ]; then
                mv -- "$BACKUP_APP" "$TARGET_APP" || true
            fi
            rm -rf -- "$WORK_DIR" || true
        }
        trap cleanup EXIT

        if [ -n "$WAIT_PID" ]; then
            for _ in {1..10}; do
                kill -0 "$WAIT_PID" 2>/dev/null || break
                sleep 0.2
            done
            if kill -0 "$WAIT_PID" 2>/dev/null; then
                kill -TERM "$WAIT_PID" 2>/dev/null || true
                sleep 0.3
                kill -9 "$WAIT_PID" 2>/dev/null || true
            fi
        fi

        rm -rf -- "$BACKUP_APP"
        if [ -e "$TARGET_APP" ]; then
            mv -- "$TARGET_APP" "$BACKUP_APP"
        fi

        if ! mv -- "$STAGED_APP" "$TARGET_APP"; then
            rm -rf -- "$TARGET_APP" || true
            exit 1
        fi

        SWAP_COMMITTED=1
        rm -rf -- "$BACKUP_APP"
        if [ "$RELAUNCH" = "1" ]; then
            open -n -- "$TARGET_APP" || true
        fi
        """

    nonisolated static func mountExtractAndScheduleSwap(
        dmgURL: URL,
        workDir: URL,
        currentVersion: AppVersionInfo? = nil,
        codeSigningRequirement: String = codeSigningRequirement()
    ) throws -> (AppVersionInfo?, Bool) {
        var preserveWorkDir = false
        defer {
            if !preserveWorkDir {
                try? FileManager.default.removeItem(at: workDir)
            }
        }

        let mountPoint = workDir.appendingPathComponent("mnt", isDirectory: true)
        let stagedApp = workDir.appendingPathComponent("Folio.app", isDirectory: true)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)

        let attachProc = Process()
        attachProc.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        attachProc.arguments = ["attach", "-nobrowse", "-readonly", "-mountpoint", mountPoint.path, dmgURL.path]
        try attachProc.run()
        attachProc.waitUntilExit()
        guard attachProc.terminationStatus == 0 else {
            throw NSError(
                domain: "AppUpdateManager", code: Int(attachProc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "hdiutil failed to mount Folio.dmg"])
        }

        var isMounted = true
        func detachMount() {
            guard isMounted else { return }
            isMounted = false
            let detachProc = Process()
            detachProc.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            detachProc.arguments = ["detach", mountPoint.path, "-force"]
            if (try? detachProc.run()) != nil {
                detachProc.waitUntilExit()
            }
        }
        defer { detachMount() }

        let mountedApp = mountPoint.appendingPathComponent("Folio.app", isDirectory: true)
        guard FileManager.default.fileExists(atPath: mountedApp.path) else {
            throw NSError(
                domain: "AppUpdateManager", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Folio.app not found inside mounted DMG"])
        }

        let mountedVersion = AppVersionInfo.fromAppBundle(at: mountedApp)
        if let currentVersion, let mountedVersion, currentVersion.matchesReleaseIdentity(of: mountedVersion) {
            return (mountedVersion, false)
        }

        let dittoProc = Process()
        dittoProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        dittoProc.arguments = [mountedApp.path, stagedApp.path]
        try dittoProc.run()
        dittoProc.waitUntilExit()
        detachMount()
        guard dittoProc.terminationStatus == 0 else {
            throw NSError(
                domain: "AppUpdateManager", code: Int(dittoProc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "ditto failed to stage Folio.app"])
        }

        try verifyCodeSignature(appBundleURL: stagedApp, requirement: codeSigningRequirement)

        // Release builds are signed with a pinned Apple Development certificate (Team ID XU8E27A586)
        // without Developer ID notarization, so clear quarantine only after code signature verification succeeds.
        let xattrProc = Process()
        xattrProc.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattrProc.arguments = ["-cr", stagedApp.path]
        if (try? xattrProc.run()) != nil {
            xattrProc.waitUntilExit()
        }

        let runningBundleURL = Bundle.main.bundleURL
        let targetAppPath =
            (runningBundleURL.pathExtension == "app" && !runningBundleURL.path.hasPrefix("/Volumes/"))
            ? runningBundleURL.path : "/Applications/Folio.app"

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let swapProc = Process()
        swapProc.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        swapProc.arguments = [
            "/bin/bash",
            "-c",
            bundleSwapScript,
            "folio-apply-update",
            stagedApp.path,
            targetAppPath,
            workDir.path,
            String(currentPID),
            "1"
        ]
        swapProc.standardInput = FileHandle.nullDevice
        swapProc.standardOutput = FileHandle.nullDevice
        swapProc.standardError = FileHandle.nullDevice
        try swapProc.run()
        preserveWorkDir = true
        return (mountedVersion, true)
    }
}
