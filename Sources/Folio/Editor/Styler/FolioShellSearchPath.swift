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
        let rawHome = FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false)
        let home = rawHome.hasSuffix("/") ? rawHome : rawHome + "/"
        let folders = paths.compactMap { $0 }.flatMap { $0.split(separator: ":").map(String.init) } + commonDirectories
        for folder in folders where !folder.isEmpty {
            let expanded = folder.hasPrefix("~/") ? home + String(folder.dropFirst(2)) : folder
            if seen.insert(expanded).inserted {
                out.append(expanded)
            }
        }
        return out.joined(separator: ":")
    }

    /// `PATH` from `shell -l -c`, or nil when the shell fails or takes longer than 3 seconds.
    private static func loginShellPath(shell: String?) -> String? {
        guard let shell, shell.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: shell) else { return nil }
        let shellName = URL(fileURLWithPath: shell).lastPathComponent.lowercased()
        let startMarker = "__FOLIO_PATH_START__"
        let endMarker = "__FOLIO_PATH_END__"
        let probeCommand: String
        switch shellName {
        case "fish":
            probeCommand = "printf '\(startMarker)%s\(endMarker)' (string join : $PATH)"
        case "csh", "tcsh":
            probeCommand = "sh -c 'printf \"\(startMarker)%s\(endMarker)\" \"$PATH\"'"
        default:
            probeCommand = "printf '\(startMarker)%s\(endMarker)' \"$PATH\""
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-c", probeCommand]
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
        guard process.terminationStatus == 0, let rawOutput = String(data: box.data, encoding: .utf8) else { return nil }
        guard let startRange = rawOutput.range(of: startMarker),
            let endRange = rawOutput.range(of: endMarker, range: startRange.upperBound..<rawOutput.endIndex)
        else { return nil }
        let extracted = String(rawOutput[startRange.upperBound..<endRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        return extracted.isEmpty ? nil : extracted
    }
}
