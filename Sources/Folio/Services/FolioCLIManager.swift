import AppKit
import Foundation
import os

/// Manages installation of the `folio` terminal command (`folio <path>`) on first launch
/// and coordinates opening files/folders requested from the command line.
@MainActor
public final class FolioCLIManager {
    public static let shared = FolioCLIManager()

    public static let cliInstalledDefaultsKey = "Folio.CLIInstalled.v1"
    public static let cliInstalledPathDefaultsKey = "Folio.CLIInstalledPath.v1"

    private let signalSource = OSAllocatedUnfairLock<DispatchSourceSignal?>(uncheckedState: nil)
    private var activeQueueFileURL = FolioCLIManager.defaultQueueFileURL
    private var onOpenRequestsHandler: (@MainActor ([FolioCLIOpenRequest]) -> Void)?

    public init() {}

    deinit {
        let source = signalSource.withLockUnchecked { state -> DispatchSourceSignal? in
            let current = state
            state = nil
            return current
        }
        source?.cancel()
    }

    public static var defaultQueueFileURL: URL {
        let appSupport =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return FolioAppIdentity.current.cliQueueFileURL(in: appSupport)
    }

    public static var defaultCandidateBinDirectories: [URL] {
        [
            URL(fileURLWithPath: "/usr/local/bin", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin", isDirectory: true)
        ]
    }

    public static func bundledCLILauncherURL(in appBundleURL: URL = Bundle.main.bundleURL) -> URL {
        appBundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("folio")
    }

    public static func resolveAppBundlePath(explicitBundleURL: URL? = nil) -> String {
        if let explicit = explicitBundleURL { return explicit.path }
        let mainBundle = Bundle.main.bundleURL
        if mainBundle.pathExtension == "app" { return mainBundle.path }
        let cwdApp = URL(fileURLWithPath: effectiveWorkingDirectoryPath()).appendingPathComponent("Folio.app")
        if FileManager.default.fileExists(atPath: cwdApp.path) { return cwdApp.path }
        return "/Applications/Folio.app"
    }

    /// Installs the launcher on the first release launch. Dev builds never install it on their own.
    @discardableResult
    public func setupCLIOnFirstLaunchIfNeeded(
        candidateBinDirs: [URL]? = nil,
        appBundleURL: URL? = nil,
        queueFileURL: URL? = nil,
        userDefaults: UserDefaults = .standard,
        identity: FolioAppIdentity = .current
    ) -> URL? {
        guard identity.isRelease else { return nil }
        let alreadyInstalled = userDefaults.bool(forKey: Self.cliInstalledDefaultsKey)
        if alreadyInstalled,
            let existingPath = userDefaults.string(forKey: Self.cliInstalledPathDefaultsKey),
            FileManager.default.isExecutableFile(atPath: existingPath),
            let content = try? String(contentsOfFile: existingPath, encoding: .utf8),
            content.contains(Self.cliScriptMarker)
        {
            return URL(fileURLWithPath: existingPath)
        }
        return installCLI(
            into: candidateBinDirs,
            appBundleURL: appBundleURL,
            queueFileURL: queueFileURL,
            userDefaults: userDefaults,
            identity: identity
        )
    }

    /// Writes the launcher as `folio` for release and `folio-dev` for other bundle IDs.
    @discardableResult
    public func installCLI(
        into candidateBinDirs: [URL]? = nil,
        appBundleURL: URL? = nil,
        queueFileURL: URL? = nil,
        userDefaults: UserDefaults = .standard,
        identity: FolioAppIdentity = .current
    ) -> URL? {
        let dirs = candidateBinDirs ?? Self.defaultCandidateBinDirectories
        let bundlePath = Self.resolveAppBundlePath(explicitBundleURL: appBundleURL)
        let scriptContent = Self.generateCLIScript(
            fallbackAppBundlePath: bundlePath,
            queueFilePath: queueFileURL?.path,
            bundleIdentifier: identity.bundleIdentifier
        )
        let fm = FileManager.default
        var primaryInstalledURL: URL?

        for dirURL in dirs {
            var isDir: ObjCBool = false
            if !fm.fileExists(atPath: dirURL.path, isDirectory: &isDir) {
                try? fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
            }
            guard fm.isWritableFile(atPath: dirURL.path) else { continue }
            let targetURL = dirURL.appendingPathComponent(identity.cliCommandName)
            do {
                if let attrs = try? fm.attributesOfItem(atPath: targetURL.path),
                    attrs[.type] as? FileAttributeType == .typeSymbolicLink
                {
                    try? fm.removeItem(at: targetURL)
                }
                try Data(scriptContent.utf8).write(to: targetURL, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetURL.path)
                if primaryInstalledURL == nil {
                    primaryInstalledURL = targetURL
                }
            } catch {
                continue
            }
        }

        if let installed = primaryInstalledURL {
            userDefaults.set(true, forKey: Self.cliInstalledDefaultsKey)
            userDefaults.set(installed.path, forKey: Self.cliInstalledPathDefaultsKey)
        }
        return primaryInstalledURL
    }

    public func installCLIFromMenu() {
        let installedURL = installCLI()
        let command = FolioAppIdentity.current.cliCommandName
        let alert = NSAlert()
        if let installedURL {
            alert.alertStyle = .informational
            alert.messageText = "Installed '\(command)' Command"
            alert.informativeText =
                "The '\(command)' command-line launcher is installed at \(installedURL.path).\n\nOpen files or folders from your terminal with:\n\(command) <path>"
        } else {
            alert.alertStyle = .warning
            alert.messageText = "Could Not Install '\(command)' Command"
            alert.informativeText = "Could not write to /usr/local/bin or ~/.local/bin."
        }
        alert.runModal()
    }

    /// Atomically renames `queueFileURL` to a unique sibling before reading and removing it,
    /// preventing concurrent CLI invocations from losing queued open requests.
    public static func drainPendingOpenRequestItems(
        from queueFileURL: URL = defaultQueueFileURL
    ) -> [FolioCLIOpenRequest] {
        let fm = FileManager.default
        let drainingURL =
            queueFileURL
            .deletingLastPathComponent()
            .appendingPathComponent("cli_open_requests.draining.\(UUID().uuidString).txt")
        do {
            try fm.moveItem(at: queueFileURL, to: drainingURL)
        } catch {
            return []
        }
        defer {
            try? fm.removeItem(at: drainingURL)
        }
        guard let content = try? String(contentsOf: drainingURL, encoding: .utf8) else {
            return []
        }
        return parseQueuedOpenRequests(content)
    }

    public static func drainPendingOpenRequests(from queueFileURL: URL = defaultQueueFileURL) -> [String] {
        drainPendingOpenRequestItems(from: queueFileURL).flatMap(\.paths)
    }

    public func startListeningForCLIOpenRequests(
        queueFileURL: URL = defaultQueueFileURL,
        onOpenRequests: @escaping @MainActor ([FolioCLIOpenRequest]) -> Void
    ) {
        self.activeQueueFileURL = queueFileURL
        self.onOpenRequestsHandler = onOpenRequests
        let alreadyListening = signalSource.withLockUnchecked { $0 != nil }
        guard !alreadyListening else { return }
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let requests = Self.drainPendingOpenRequestItems(from: self.activeQueueFileURL)
                if !requests.isEmpty {
                    self.onOpenRequestsHandler?(requests)
                }
            }
        }
        source.resume()
        let duplicate = signalSource.withLockUnchecked { state -> DispatchSourceSignal? in
            guard state == nil else { return source }
            state = source
            return nil
        }
        duplicate?.cancel()
    }

    public func startListeningForCLIOpenSignal(
        queueFileURL: URL = defaultQueueFileURL,
        onOpenPaths: @escaping @MainActor ([String]) -> Void
    ) {
        startListeningForCLIOpenRequests(queueFileURL: queueFileURL) { requests in
            let paths = requests.flatMap(\.paths)
            if !paths.isEmpty {
                onOpenPaths(paths)
            }
        }
    }
}
