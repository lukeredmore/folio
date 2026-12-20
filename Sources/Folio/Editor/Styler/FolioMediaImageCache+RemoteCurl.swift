import AppKit
import Foundation

extension FolioMediaImageCache {

    /// User-configurable `curl` command prefix used to fetch remote `http://` and `https://` media.
    /// Defaults to `"curl"`, allowing users to include auth cookies, headers, or flags
    /// (e.g. `curl -b "session=..."` or `curl -H "Authorization: Bearer ..."`).
    public var curlCommandPrefix: String {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _curlCommandPrefix
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = trimmed.isEmpty ? Self.defaultCurlCommandPrefix : trimmed
            var didChange = false
            var removedVideos: [URL] = []
            lock.lock()
            if _curlCommandPrefix != normalized {
                _curlCommandPrefix = normalized
                failedRemoteURLs.removeAll()
                removedVideos = removeCachedRemoteEntriesUnlocked()
                didChange = true
            }
            lock.unlock()
            removeTemporaryVideos(removedVideos)
            if didChange {
                postImageDidLoadNotification()
            }
        }
    }

    /// Clears cached remote images and failed remote URL state so subsequent renders re-fetch.
    public func clearRemoteCache() {
        lock.lock()
        failedRemoteURLs.removeAll()
        let removedVideos = removeCachedRemoteEntriesUnlocked()
        lock.unlock()
        for videoURL in removedVideos {
            try? FileManager.default.removeItem(at: videoURL)
        }
        postImageDidLoadNotification()
    }

    private func postImageDidLoadNotification() {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: Self.imageDidLoadNotification, object: nil)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.imageDidLoadNotification, object: nil)
            }
        }
    }

    /// Waits for all in-flight remote image and local video thumbnail fetches to finish (useful for deterministic tests).
    @discardableResult
    public func waitUntilRemoteFetchesIdle(timeout: TimeInterval = 15.0) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            let empty = inFlightRemoteURLs.isEmpty && inFlightLocalVideoKeys.isEmpty
            lock.unlock()
            if empty {
                return true
            }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        lock.lock()
        let empty = inFlightRemoteURLs.isEmpty && inFlightLocalVideoKeys.isEmpty
        lock.unlock()
        return empty
    }

    public static func remoteCacheKey(for url: URL) -> String {
        "remote:\(url.absoluteString)"
    }

    /// Resolves a raw Markdown/HTML image source string into an `http://`, `https://`, `sftp://`, `scp://`, or `ssh://` `URL`.
    public static func resolveRemoteURL(from rawSource: String) -> URL? {
        let trimmed =
            rawSource
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "&amp;", with: "&")
        let lower = trimmed.lowercased()
        let isSupportedRemoteScheme =
            lower.hasPrefix("http://")
            || lower.hasPrefix("https://")
            || lower.hasPrefix("sftp://")
            || lower.hasPrefix("scp://")
            || lower.hasPrefix("ssh://")
        guard isSupportedRemoteScheme else {
            return nil
        }
        if let url = URL(string: trimmed), url.host != nil {
            return url
        }
        if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
            let url = URL(string: encoded),
            url.host != nil
        {
            return url
        }
        return nil
    }

    /// Maximum response size accepted by `curl` (50 MiB).
    public static let maxRemoteFetchBytes = 50 * 1024 * 1024

    /// Builds the shell command executed by `/bin/sh -c` for fetching `url` using `commandPrefix`,
    /// optional SSH credentials (`--key` and `-u`) from `sshAuth`, and the session cookie file
    /// (`-b`) for `http(s)` URLs when `cookieFile` is set.
    ///
    /// Custom `curl` auth prefixes (headers/cookies/credentials) are scoped to `trustedDomains`
    /// or the origin host extracted from a pasted "Copy as cURL" snippet so credentials are not
    /// leaked to unrelated third-party image hosts.
    public static func buildCurlShellCommand(
        for url: URL,
        commandPrefix: String,
        sshAuth: FolioMediaSSHAuthConfig = .disabled,
        cookieFile: String? = nil,
        trustedDomains: [String] = []
    ) -> String {
        var normalizedPrefix =
            commandPrefix
            .replacingOccurrences(of: "\\\r\n", with: " ")
            .replacingOccurrences(of: "\\\n", with: " ")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while normalizedPrefix.hasSuffix("\\") {
            normalizedPrefix.removeLast()
            normalizedPrefix = normalizedPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if normalizedPrefix.isEmpty {
            normalizedPrefix = defaultCurlCommandPrefix
        } else if normalizedPrefix.hasPrefix("-") {
            normalizedPrefix = "curl \(normalizedPrefix)"
        }
        let stripped = stripChromeCopyAsCurlLeadingURL(from: normalizedPrefix)
        normalizedPrefix = stripped.prefix

        if shouldScopeCustomPrefix(normalizedPrefix, originHost: stripped.originHost),
            !isHostAuthorizedForCustomPrefix(
                url: url,
                originHost: stripped.originHost,
                trustedDomains: trustedDomains,
                sshAuth: sshAuth
            )
        {
            normalizedPrefix = defaultCurlCommandPrefix
        }

        let sshFlags = buildSSHAuthCurlFlags(
            for: url,
            normalizedPrefix: normalizedPrefix,
            sshAuth: sshAuth
        )
        let cookieFlags = buildCookieFileCurlFlags(
            for: url,
            originalPrefix: commandPrefix,
            normalizedPrefix: normalizedPrefix,
            cookieFile: cookieFile
        )
        let escapedURL = "'" + url.absoluteString.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "\(normalizedPrefix)\(sshFlags)\(cookieFlags) -sS -L --fail --globoff --max-filesize \(maxRemoteFetchBytes) --max-time 30 \(escapedURL)"
    }

    private static func shouldScopeCustomPrefix(_ prefix: String, originHost: String?) -> Bool {
        if originHost != nil { return true }
        let padded = " \(prefix) "
        return padded.contains(" -H ") || padded.contains(" --header ") || padded.contains(" -b ")
            || padded.contains(" --cookie ") || padded.contains(" -u ") || padded.contains(" --user ")
            || padded.contains(" --oauth2-bearer ") || padded.contains(" --netrc")
    }

    private static func isHostAuthorizedForCustomPrefix(
        url: URL,
        originHost: String?,
        trustedDomains: [String],
        sshAuth: FolioMediaSSHAuthConfig
    ) -> Bool {
        if sshAuth.isEnabled, isSSHFamilyURL(url), hasConfiguredSSHMount(for: url, config: sshAuth) {
            return true
        }
        guard let targetHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines), !targetHost.isEmpty else {
            return false
        }
        if let originHost, targetHost.caseInsensitiveCompare(originHost) == .orderedSame {
            return true
        }
        return FolioWebSessionSettings.host(targetHost, matchesDomains: trustedDomains)
    }

    /// ` -b '<cookieFile>'` for `http(s)` URLs, unless the prefix already sends cookies. curl
    /// reads the file without writing it, and sends each cookie only to its own domain.
    static func buildCookieFileCurlFlags(
        for url: URL,
        originalPrefix: String,
        normalizedPrefix: String,
        cookieFile: String?
    ) -> String {
        guard let cookieFile, !cookieFile.isEmpty, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return "" }
        let paddedOriginal = " \(originalPrefix) "
        let paddedNormalized = " \(normalizedPrefix) "
        guard !paddedOriginal.contains(" -b "), !paddedOriginal.contains(" --cookie "),
            !paddedNormalized.contains(" -b "), !paddedNormalized.contains(" --cookie ")
        else { return "" }
        return " -b '\(cookieFile.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private static let chromeCopyAsCurlLeadingURLRegex = try! NSRegularExpression(
        pattern: #"^(curl(?:\.exe)?)\s+(?:'(https?://[^']+)'|"(https?://[^"]+)"|(https?://\S+))\s*(.*)$"#,
        options: [.caseInsensitive]
    )

    /// If a user pasted a full browser "Copy as cURL" snippet (`curl 'https://example.com/...' -H ...`),
    /// strips the positional URL right after `curl` and returns its host so auth headers stay scoped.
    private static func stripChromeCopyAsCurlLeadingURL(from prefix: String) -> (prefix: String, originHost: String?) {
        guard
            let match = chromeCopyAsCurlLeadingURLRegex.firstMatch(
                in: prefix,
                options: [],
                range: NSRange(prefix.startIndex..., in: prefix)
            ),
            let cmdRange = Range(match.range(at: 1), in: prefix),
            let restRange = Range(match.range(at: 5), in: prefix)
        else {
            return (prefix, nil)
        }
        let capturedURL: String? = (2...4).lazy.compactMap { group -> String? in
            let nsRange = match.range(at: group)
            guard nsRange.location != NSNotFound, let range = Range(nsRange, in: prefix) else { return nil }
            return String(prefix[range])
        }.first
        let originHost = capturedURL.flatMap { URL(string: $0)?.host }
        let cmd = String(prefix[cmdRange])
        let rest = String(prefix[restRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (rest.isEmpty ? cmd : "\(cmd) \(rest)", originHost)
    }

    func triggerRemoteFetchIfNeeded(url: URL, cacheKey: String) {
        lock.lock()
        if inFlightRemoteURLs.contains(cacheKey)
            || failedRemoteURLs.contains(cacheKey)
            || imageCache[cacheKey] != nil
        {
            lock.unlock()
            return
        }
        inFlightRemoteURLs.insert(cacheKey)
        let prefix = _curlCommandPrefix
        let sshAuth = _sshAuthConfig
        lock.unlock()
        let cookieFile = FolioWebSession.shared.activeCookieFilePath
        let trustedDomains = FolioWebSession.shared.settings.trustedDomains

        remoteFetchQueue.addOperation { [weak self] in
            guard let self = self else { return }
            let data = Self.executeCurlFetch(
                url: url,
                commandPrefix: prefix,
                sshAuth: sshAuth,
                cookieFile: cookieFile,
                trustedDomains: trustedDomains
            )
            let loadedImage = data.flatMap { self.decodeRemoteImageData($0, url: url) }

            self.lock.lock()
            self.inFlightRemoteURLs.remove(cacheKey)
            let currentConfigMatches =
                self._curlCommandPrefix == prefix && self._sshAuthConfig == sshAuth
                && FolioWebSession.shared.activeCookieFilePath == cookieFile
            var evictedVideos: [URL] = []
            if let img = loadedImage {
                self.failedRemoteURLs.remove(cacheKey)
                evictedVideos = self.insertImageUnlocked(img, forKey: cacheKey)
            } else if currentConfigMatches {
                self.failedRemoteURLs.insert(cacheKey)
            }
            self.lock.unlock()
            self.removeTemporaryVideos(evictedVideos)

            if loadedImage != nil {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: Self.imageDidLoadNotification, object: url)
                }
            }
        }
    }

    func decodeRemoteImageData(_ data: Data, url: URL) -> NSImage? {
        guard !data.isEmpty else { return nil }
        let cacheKey = Self.remoteCacheKey(for: url)
        let isSVGExtension = url.pathExtension.lowercased() == "svg"
        let headData = data.prefix(1024)
        let headString =
            String(data: headData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        let looksLikeSVG = isSVGExtension || headString.contains("<svg")
        if looksLikeSVG, let svgStr = String(data: data, encoding: .utf8) {
            if let img = svgImage(for: svgStr, cacheImage: false).image {
                return img
            }
        }
        if Self.isVideoURL(url.absoluteString) || Self.looksLikeVideoData(data) {
            if let videoThumb = cacheAndDecodeRemoteVideo(data, url: url, cacheKey: cacheKey) {
                return videoThumb
            }
        }
        if let animated = Self.decodeAnimatedFrames(from: data), let firstFrame = animated.frames.first {
            lock.lock()
            insertAnimatedUnlocked(animated, forKey: cacheKey)
            lock.unlock()
            return firstFrame
        }
        return NSImage(data: data)
    }

    static func runProcessDrainingPipes(
        _ process: Process
    ) -> (terminationStatus: Int32, stdout: Data, stderr: Data)? {
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            return nil
        }

        final class PipeCapture: @unchecked Sendable {
            var stdout = Data()
            var stderr = Data()
        }
        let capture = PipeCapture()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            capture.stdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            capture.stderr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.wait()
        process.waitUntilExit()
        return (process.terminationStatus, capture.stdout, capture.stderr)
    }

    static func executeCurlFetch(
        url: URL,
        commandPrefix: String,
        sshAuth: FolioMediaSSHAuthConfig = .disabled,
        cookieFile: String? = nil,
        trustedDomains: [String] = []
    ) -> Data? {
        let shellCommand = buildCurlShellCommand(
            for: url,
            commandPrefix: commandPrefix,
            sshAuth: sshAuth,
            cookieFile: cookieFile,
            trustedDomains: trustedDomains
        )
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", shellCommand]
        process.environment = FolioShellSearchPath.environment

        if let result = runProcessDrainingPipes(process),
            result.terminationStatus == 0,
            !result.stdout.isEmpty
        {
            return result.stdout
        }

        if sshAuth.isEnabled, isSSHFamilyURL(url) {
            return executeSSHFallbackFetch(url: url, sshAuth: sshAuth)
        }
        return nil
    }
}
