import CryptoKit
import Darwin
import Foundation

/// Names the state that one build of Folio owns, derived from its bundle ID.
///
/// Dev builds use their own bundle ID, so their preferences, queue file, caches, and launcher
/// stay apart from the installed release app.
public struct FolioAppIdentity: Equatable, Sendable {
    public static let releaseBundleIdentifier = "app.folio.macos"
    public static let devBundleIdentifier = "app.folio.macos.dev"
    public static let current = FolioAppIdentity(bundleIdentifier: Bundle.main.bundleIdentifier)

    public let bundleIdentifier: String

    /// A missing bundle ID resolves to the dev ID, so an unbundled process never uses release state.
    public init(bundleIdentifier: String?) {
        let trimmed = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.bundleIdentifier = trimmed.isEmpty ? Self.devBundleIdentifier : trimmed
    }

    public var isRelease: Bool {
        bundleIdentifier == Self.releaseBundleIdentifier
    }

    /// Release keeps `name`, the path it used before dev builds had their own ID.
    public func scopedName(_ name: String) -> String {
        isRelease ? name : "\(name)-\(bundleIdentifier)"
    }

    public var cliCommandName: String {
        isRelease ? "folio" : "folio-dev"
    }

    public var signpostSubsystem: String {
        bundleIdentifier
    }

    public func applicationSupportDirectory(in applicationSupport: URL) -> URL {
        applicationSupport.appendingPathComponent(scopedName("Folio"), isDirectory: true)
    }

    public func cliQueueFileURL(in applicationSupport: URL) -> URL {
        applicationSupportDirectory(in: applicationSupport).appendingPathComponent("cli_open_requests.txt")
    }

    public func undoTimelinesFileURL(in applicationSupport: URL) -> URL {
        applicationSupportDirectory(in: applicationSupport).appendingPathComponent("undo_timelines.json")
    }

    public func tableLayoutsFileURL(in applicationSupport: URL) -> URL {
        applicationSupportDirectory(in: applicationSupport).appendingPathComponent("table_layouts.json")
    }

    public func remoteWorkspacesDirectory(in applicationSupport: URL) -> URL {
        applicationSupportDirectory(in: applicationSupport).appendingPathComponent("RemoteWorkspaces", isDirectory: true)
    }

    /// Legacy `~/Library/Caches` mirror root used before remote workspaces moved to Application Support.
    public func remoteMirrorRootURL(in caches: URL) -> URL {
        caches.appendingPathComponent(scopedName("FolioRemoteMirrors"), isDirectory: true)
    }

    public func remoteMediaDirectory(in temporaryDirectory: URL) -> URL {
        temporaryDirectory.appendingPathComponent(scopedName("folio-remote-media"), isDirectory: true)
    }

    public func sshControlSocketDirectory(
        in temporaryDirectory: URL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    ) -> URL {
        // Keep directory name short so the full Unix socket path stays below macOS UNIX_PATH_MAX (104 bytes).
        let dirName: String
        if isRelease {
            dirName = "f-ssh"
        } else if bundleIdentifier == Self.devBundleIdentifier {
            dirName = "f-ssh-dev"
        } else {
            let digest = SHA256.hash(data: Data(bundleIdentifier.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
            dirName = "f-ssh-\(digest)"
        }
        return temporaryDirectory.appendingPathComponent(dirName, isDirectory: true)
    }

    public func sshControlSocketPath(
        hash: String,
        in temporaryDirectory: URL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    ) -> String {
        sshControlSocketDirectory(in: temporaryDirectory).appendingPathComponent("\(hash).sock").path
    }

    public static func realUserHomeDirectoryURL() -> URL {
        if let pwDir = getpwuid(getuid())?.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: pwDir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    public static func realApplicationSupportDirectoryURL() -> URL {
        realUserHomeDirectoryURL().appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    public func quickLookAuthDirectoryURL(in applicationSupport: URL) -> URL {
        applicationSupportDirectory(in: applicationSupport).appendingPathComponent("QuickLookAuth", isDirectory: true)
    }

    public func googleDriveAuthFileURL(in applicationSupport: URL) -> URL {
        quickLookAuthDirectoryURL(in: applicationSupport).appendingPathComponent("google-drive-auth.json", isDirectory: false)
    }

    public func googleDriveClientConfigFileURL(in applicationSupport: URL) -> URL {
        quickLookAuthDirectoryURL(in: applicationSupport).appendingPathComponent("google-drive-client.json", isDirectory: false)
    }
}
