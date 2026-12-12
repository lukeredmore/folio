import Foundation

/// The `PATH` for commands that Folio runs through `/bin/sh`, such as the media `curl` prefix.
///
/// An app opened from the Dock or Finder starts with only `/usr/bin:/bin:/usr/sbin:/sbin`, so a
/// prefix that names a tool in `/usr/local/bin` or `/opt/homebrew/bin` would fail. This path is
/// the user's login shell `PATH`, then the inherited one, then common tool folders.
enum FolioShellSearchPath {

    static let commonDirectories = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]

    /// Read once, the first time a command runs. Callers are on background queues.
    static let value: String = {
        let environment = ProcessInfo.processInfo.environment
        return merged([loginShellPath(shell: environment["SHELL"]), environment["PATH"]])
    }()

    /// The process environment with `PATH` set to `value`.
    static var environment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = value
        return environment
    }

    /// Joins `paths` and the common folders, keeping the first occurrence of each folder.
    static func merged(_ paths: [String?]) -> String {
        var seen = Set<String>()
        var out: [String] = []
        let home = FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false)
        let folders = paths.compactMap { $0 }.flatMap { $0.split(separator: ":").map(String.init) } + commonDirectories
        for folder in folders where !folder.isEmpty && seen.insert(folder).inserted {
            out.append(folder.hasPrefix("~/") ? home + String(folder.dropFirst(2)) : folder)
        }
        return out.joined(separator: ":")
    }

    /// `PATH` from `shell -l -c`, or nil when the shell fails or takes longer than 3 seconds.
    private static func loginShellPath(shell: String?) -> String? {
        guard let shell, shell.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: shell) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-c", "printf %s \"$PATH\""]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        final class OutputBox: @unchecked Sendable { var data = Data() }
        let box = OutputBox()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            box.data = output.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }
        if finished.wait(timeout: .now() + 3) == .timedOut {
            process.terminate()
            return nil
        }
        readGroup.wait()
        guard process.terminationStatus == 0, let path = String(data: box.data, encoding: .utf8), !path.isEmpty else { return nil }
        return path.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
