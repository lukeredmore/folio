import AppKit
import AVFoundation
import Foundation

/// Load status for a media source referenced by Markdown, HTML, or LaTeX.
public enum FolioMediaLoadState: Equatable, Sendable {
    case loaded
    case loading
    case missingLocalFile(resolvedPath: String)
    case failedRemote
    case invalidMedia
}

/// Presentation copy and state for an unloaded media placeholder card.
public struct FolioMediaPlaceholderInfo: Equatable, Sendable {
    public let state: FolioMediaLoadState
    public let titleText: String
    public let subtitleText: String
    public let isError: Bool
    public let tooltipText: String?

    public init(
        state: FolioMediaLoadState,
        titleText: String,
        subtitleText: String,
        isError: Bool,
        tooltipText: String?
    ) {
        self.state = state
        self.titleText = titleText
        self.subtitleText = subtitleText
        self.isError = isError
        self.tooltipText = tooltipText
    }
}

/// Shared cache and loader for local, data-URI, remote, SVG, and Mermaid-generated `NSImage` assets.
public final class FolioMediaImageCache: @unchecked Sendable {
    public static let shared = FolioMediaImageCache()
    public static let imageDidLoadNotification = Notification.Name("FolioMediaImageDidLoadNotification")
    public static let defaultCurlCommandPrefix = "curl"

    static let maxImageCacheEntries = 256
    static let maxAnimatedCacheEntries = 64
    static let maxSVGCacheEntries = 256

    let lock = NSLock()
    var imageCache: [String: NSImage] = [:]
    var imageCacheOrder: [String] = []
    var animatedFramesCache: [String: FolioAnimatedMediaFrames] = [:]
    var animatedCacheOrder: [String] = []
    var remoteVideoFileURLs: [String: URL] = [:]
    var svgStringCache: [String: String] = [:]
    var svgCacheOrder: [String] = []
    var inFlightRemoteURLs: Set<String> = []
    var failedRemoteURLs: Set<String> = []
    var inFlightLocalVideoKeys: Set<String> = []
    var failedLocalVideoKeys: Set<String> = []
    var _curlCommandPrefix: String = FolioMediaImageCache.defaultCurlCommandPrefix
    var _sshAuthConfig: FolioMediaSSHAuthConfig = .disabled
    let remoteFetchQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.folio.media.remote-fetch"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 6
        return queue
    }()

    public init() {}

    public func mermaidImage(for source: String, isDark: Bool) -> (image: NSImage?, svg: String) {
        let key = "mermaid:\(isDark ? "dark" : "light"):\(source)"
        lock.lock()
        let cachedImg = imageCache[key]
        let cachedSVG = svgStringCache[key]
        if cachedImg != nil { touchOrder(key, in: &imageCacheOrder) }
        if cachedSVG != nil { touchOrder(key, in: &svgCacheOrder) }
        lock.unlock()

        if let svg = cachedSVG, let img = cachedImg {
            return (img, svg)
        }

        let span = EditorPerfPhase.mediaDecode.begin()
        defer { span.end() }
        let svg = MarkdownLiveStyler.renderMermaidSVG(source, isDark: isDark)
        let img = svg.data(using: .utf8)
            .flatMap { NSImage(data: $0) }
            .map { DiagramImageRenderer.rasterizeVectorImage($0) }
        var evictedVideos: [URL] = []
        lock.lock()
        insertSVGUnlocked(svg, forKey: key)
        if let img = img {
            evictedVideos = insertImageUnlocked(img, forKey: key)
        }
        lock.unlock()
        removeTemporaryVideos(evictedVideos)
        return (img, svg)
    }

    public func svgImage(for rawSVG: String, cacheImage: Bool = true) -> (image: NSImage?, svg: String) {
        let key = "svg:\(rawSVG)"
        lock.lock()
        let cachedImg = imageCache[key]
        let cachedSVG = svgStringCache[key]
        if cachedImg != nil { touchOrder(key, in: &imageCacheOrder) }
        if cachedSVG != nil { touchOrder(key, in: &svgCacheOrder) }
        lock.unlock()

        if let svg = cachedSVG, let img = cachedImg {
            return (img, svg)
        }

        let span = EditorPerfPhase.mediaDecode.begin()
        defer { span.end() }
        let normalized = MarkdownLiveStyler.normalizeSVG(rawSVG)
        let img = normalized.data(using: .utf8)
            .flatMap { NSImage(data: $0) }
            .map { DiagramImageRenderer.rasterizeVectorImage($0) }
        var evictedVideos: [URL] = []
        lock.lock()
        insertSVGUnlocked(normalized, forKey: key)
        if cacheImage, let img = img {
            evictedVideos = insertImageUnlocked(img, forKey: key)
        }
        lock.unlock()
        removeTemporaryVideos(evictedVideos)
        return (img, normalized)
    }

    public func displaySize(
        for rawSource: String,
        explicitWidth: CGFloat? = nil,
        explicitHeight: CGFloat? = nil,
        maxColumnWidth: CGFloat = 680.0,
        baseDirectoryURL: URL? = nil,
        isDark: Bool = false
    ) -> (size: NSSize, isLoaded: Bool) {
        if let img = image(for: rawSource, baseDirectoryURL: baseDirectoryURL, isDark: isDark),
            img.size.width > 0,
            img.size.height > 0
        {
            let natW = img.size.width
            let natH = img.size.height
            let aspect = natH / max(1.0, natW)
            let targetW: CGFloat
            let targetH: CGFloat
            if let ew = explicitWidth, let eh = explicitHeight {
                targetW = ew
                targetH = eh
            } else if let ew = explicitWidth {
                targetW = ew
                targetH = round(ew * aspect)
            } else if let eh = explicitHeight {
                targetH = eh
                targetW = round(eh / max(0.01, aspect))
            } else {
                targetW = natW
                targetH = natH
            }
            let maxW = max(120.0, maxColumnWidth)
            let maxH: CGFloat = 420.0
            let scale = min(1.0, min(maxW / max(1.0, targetW), maxH / max(1.0, targetH)))
            return (NSSize(width: ceil(targetW * scale), height: ceil(targetH * scale)), true)
        }
        let fallbackW = min(max(120.0, maxColumnWidth), explicitWidth ?? 360.0)
        return (NSSize(width: fallbackW, height: 48.0), false)
    }

    public func image(for rawSource: String, baseDirectoryURL: URL? = nil, isDark: Bool = false) -> NSImage? {
        let trimmed = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Remote HTTP/HTTPS URL (canonical cache key independent of baseDirectoryURL / isDark)
        if let remoteURL = Self.resolveRemoteURL(from: trimmed) {
            let remoteKey = Self.remoteCacheKey(for: remoteURL)
            lock.lock()
            if let cached = imageCache[remoteKey] {
                touchOrder(remoteKey, in: &imageCacheOrder)
                lock.unlock()
                return cached
            }
            lock.unlock()
            triggerRemoteFetchIfNeeded(url: remoteURL, cacheKey: remoteKey)
            return nil
        }

        let cacheKey = canonicalCacheKey(for: trimmed, baseDirectoryURL: baseDirectoryURL)
        lock.lock()
        if let cached = imageCache[cacheKey] {
            touchOrder(cacheKey, in: &imageCacheOrder)
            lock.unlock()
            return cached
        }
        lock.unlock()

        // 2. Inline <svg ...> string
        if trimmed.lowercased().hasPrefix("<svg") {
            let (img, _) = svgImage(for: trimmed, cacheImage: false)
            if let img = img {
                storeImage(img, forKey: cacheKey)
            }
            return img
        }

        // 3. data: URI (e.g. data:image/svg+xml;utf8,<svg...> or data:image/png;base64,...)
        if trimmed.lowercased().hasPrefix("data:") {
            if let commaIdx = trimmed.firstIndex(of: ",") {
                let header = String(trimmed[..<commaIdx]).lowercased()
                let payload = String(trimmed[trimmed.index(after: commaIdx)...])
                if header.contains(";base64") {
                    if let data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters) {
                        if header.contains("image/svg"), let svgStr = String(data: data, encoding: .utf8) {
                            let (img, _) = svgImage(for: svgStr, cacheImage: false)
                            if let img = img { storeImage(img, forKey: cacheKey) }
                            return img
                        } else if let img = storeAndDecodeImageData(data, forKey: cacheKey) {
                            return img
                        }
                    }
                } else {
                    let decoded = payload.removingPercentEncoding ?? payload
                    if header.contains("image/svg") || decoded.lowercased().contains("<svg") {
                        let (img, _) = svgImage(for: decoded, cacheImage: false)
                        if let img = img { storeImage(img, forKey: cacheKey) }
                        return img
                    } else if let data = decoded.data(using: .utf8),
                        let img = storeAndDecodeImageData(data, forKey: cacheKey)
                    {
                        return img
                    }
                }
            }
            return nil
        }

        // 4. Local file:// URL, ~/path, /absolute/path, or relative path
        if let fileURL = resolveLocalFileURL(from: trimmed, baseDirectoryURL: baseDirectoryURL),
            FileManager.default.fileExists(atPath: fileURL.path)
        {
            let ext = fileURL.pathExtension.lowercased()
            if ext == "svg",
                let rawSVG = try? String(contentsOf: fileURL, encoding: .utf8)
            {
                let (img, _) = svgImage(for: rawSVG, cacheImage: false)
                if let img = img {
                    storeImage(img, forKey: cacheKey)
                    return img
                }
            }
            if ["mp4", "mov", "m4v", "webm"].contains(ext) {
                triggerLocalVideoThumbnailFetchIfNeeded(fileURL: fileURL, cacheKey: cacheKey)
                return nil
            }
            if let data = try? Data(contentsOf: fileURL),
                let img = storeAndDecodeImageData(data, forKey: cacheKey)
            {
                return img
            }
            if let img = NSImage(contentsOf: fileURL) {
                storeImage(img, forKey: cacheKey)
                return img
            }
        }

        return nil
    }

    public func loadState(
        for rawSource: String,
        baseDirectoryURL: URL? = nil,
        isDark: Bool = false
    ) -> FolioMediaLoadState {
        let trimmed = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .invalidMedia }

        if let remoteURL = Self.resolveRemoteURL(from: trimmed) {
            let remoteKey = Self.remoteCacheKey(for: remoteURL)
            lock.lock()
            if imageCache[remoteKey] != nil {
                lock.unlock()
                return .loaded
            }
            if failedRemoteURLs.contains(remoteKey) {
                lock.unlock()
                return .failedRemote
            }
            if inFlightRemoteURLs.contains(remoteKey) {
                lock.unlock()
                return .loading
            }
            lock.unlock()
            triggerRemoteFetchIfNeeded(url: remoteURL, cacheKey: remoteKey)
            return .loading
        }

        let cacheKey = canonicalCacheKey(for: trimmed, baseDirectoryURL: baseDirectoryURL)
        lock.lock()
        if imageCache[cacheKey] != nil {
            lock.unlock()
            return .loaded
        }
        if failedLocalVideoKeys.contains(cacheKey) {
            lock.unlock()
            return .invalidMedia
        }
        if inFlightLocalVideoKeys.contains(cacheKey) {
            lock.unlock()
            return .loading
        }
        lock.unlock()

        if trimmed.lowercased().hasPrefix("<svg") || trimmed.lowercased().hasPrefix("data:") {
            return image(for: rawSource, baseDirectoryURL: baseDirectoryURL, isDark: isDark) != nil
                ? .loaded
                : .invalidMedia
        }

        guard let fileURL = resolveLocalFileURL(from: trimmed, baseDirectoryURL: baseDirectoryURL) else {
            return .invalidMedia
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return .missingLocalFile(resolvedPath: fileURL.path)
        }
        if image(for: rawSource, baseDirectoryURL: baseDirectoryURL, isDark: isDark) != nil {
            return .loaded
        }
        lock.lock()
        let isLoading = inFlightLocalVideoKeys.contains(cacheKey)
        lock.unlock()
        return isLoading ? .loading : .invalidMedia
    }

    public func placeholderInfo(
        for rawSource: String,
        alt: String,
        baseDirectoryURL: URL? = nil,
        isDark: Bool = false
    ) -> FolioMediaPlaceholderInfo {
        let trimmed = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let state = loadState(for: trimmed, baseDirectoryURL: baseDirectoryURL, isDark: isDark)
        let fallbackName = (trimmed as NSString).lastPathComponent
        let titleText = alt.isEmpty ? (fallbackName.isEmpty ? trimmed : fallbackName) : alt

        switch state {
        case .loading:
            return FolioMediaPlaceholderInfo(
                state: state,
                titleText: titleText,
                subtitleText: trimmed,
                isError: false,
                tooltipText: alt.isEmpty ? "Loading \(trimmed)…" : "\(alt) (Loading \(trimmed)…)"
            )
        case .missingLocalFile(let resolvedPath):
            return FolioMediaPlaceholderInfo(
                state: state,
                titleText: titleText,
                subtitleText: "File not found · \(trimmed)",
                isError: true,
                tooltipText: alt.isEmpty
                    ? "File not found: \(resolvedPath)"
                    : "\(alt) — File not found: \(resolvedPath)"
            )
        case .failedRemote:
            return FolioMediaPlaceholderInfo(
                state: state,
                titleText: titleText,
                subtitleText: "Failed to load · \(trimmed)",
                isError: true,
                tooltipText: alt.isEmpty
                    ? "Failed to load: \(trimmed)"
                    : "\(alt) — Failed to load: \(trimmed)"
            )
        case .invalidMedia, .loaded:
            return FolioMediaPlaceholderInfo(
                state: state,
                titleText: titleText,
                subtitleText: "Cannot decode · \(trimmed)",
                isError: true,
                tooltipText: alt.isEmpty ? nil : alt
            )
        }
    }

    func resolveLocalFileURL(from trimmed: String, baseDirectoryURL: URL?) -> URL? {
        if trimmed.lowercased().hasPrefix("file://") {
            if let url = URL(string: trimmed), url.isFileURL {
                return url
            }
            let stripped = String(trimmed.dropFirst("file://".count))
            let hostless =
                stripped.lowercased().hasPrefix("localhost/")
                ? "/" + String(stripped.dropFirst("localhost/".count))
                : stripped
            let path = hostless.removingPercentEncoding ?? hostless
            return URL(fileURLWithPath: path)
        }
        let unescaped = trimmed.removingPercentEncoding ?? trimmed
        let resolved: URL
        if unescaped.hasPrefix("~/") {
            let expanded = (unescaped as NSString).expandingTildeInPath
            resolved = URL(fileURLWithPath: expanded)
        } else if unescaped.hasPrefix("/") {
            resolved = URL(fileURLWithPath: unescaped)
        } else {
            let baseDir = baseDirectoryURL ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            resolved = baseDir.appendingPathComponent(unescaped).standardizedFileURL
        }
        if !FileManager.default.fileExists(atPath: resolved.path), resolved.pathExtension.isEmpty {
            for ext in ["png", "jpg", "jpeg", "svg", "gif", "webp"] {
                let withExt = resolved.appendingPathExtension(ext)
                if FileManager.default.fileExists(atPath: withExt.path) {
                    return withExt
                }
            }
        }
        return resolved
    }

    func storeAndDecodeImageData(_ data: Data, forKey key: String) -> NSImage? {
        let span = EditorPerfPhase.mediaDecode.begin()
        defer { span.end() }
        if let animated = Self.decodeAnimatedFrames(from: data), let first = animated.frames.first {
            lock.lock()
            insertAnimatedUnlocked(animated, forKey: key)
            let evictedVideos = insertImageUnlocked(first, forKey: key)
            lock.unlock()
            removeTemporaryVideos(evictedVideos)
            return first
        }
        guard let img = NSImage(data: data) else { return nil }
        storeImage(img, forKey: key)
        return img
    }

    public static func isVideoURL(_ rawURL: String) -> Bool {
        let lower = rawURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let pathPart = lower.split(separator: "?").first.map(String.init) ?? lower
        return pathPart.hasSuffix(".mp4")
            || pathPart.hasSuffix(".mov")
            || pathPart.hasSuffix(".m4v")
            || pathPart.hasSuffix(".webm")
            || lower.hasPrefix("data:video/")
    }

    func storeImage(_ image: NSImage, forKey key: String) {
        lock.lock()
        let evictedVideos = insertImageUnlocked(image, forKey: key)
        lock.unlock()
        removeTemporaryVideos(evictedVideos)
    }

    func touchOrder(_ key: String, in order: inout [String]) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
    }

    private func insertBounded<V>(
        _ value: V,
        forKey key: String,
        into dict: inout [String: V],
        order: inout [String],
        limit: Int
    ) -> [String] {
        if dict[key] != nil {
            touchOrder(key, in: &order)
        } else {
            order.append(key)
        }
        dict[key] = value
        var evicted: [String] = []
        while order.count > limit {
            let oldKey = order.removeFirst()
            dict.removeValue(forKey: oldKey)
            evicted.append(oldKey)
        }
        return evicted
    }

    @discardableResult
    func insertImageUnlocked(_ image: NSImage, forKey key: String) -> [URL] {
        insertBounded(image, forKey: key, into: &imageCache, order: &imageCacheOrder, limit: Self.maxImageCacheEntries)
            .compactMap { remoteVideoFileURLs.removeValue(forKey: $0) }
    }

    func insertAnimatedUnlocked(_ animated: FolioAnimatedMediaFrames, forKey key: String) {
        _ = insertBounded(
            animated,
            forKey: key,
            into: &animatedFramesCache,
            order: &animatedCacheOrder,
            limit: Self.maxAnimatedCacheEntries
        )
    }

    func insertSVGUnlocked(_ svg: String, forKey key: String) {
        _ = insertBounded(svg, forKey: key, into: &svgStringCache, order: &svgCacheOrder, limit: Self.maxSVGCacheEntries)
    }

    func removeTemporaryVideos(_ urls: [URL]) {
        for videoURL in urls {
            try? FileManager.default.removeItem(at: videoURL)
        }
    }

    func removeCachedRemoteEntriesUnlocked() -> [URL] {
        let removedVideos = Array(remoteVideoFileURLs.values)
        remoteVideoFileURLs.removeAll()
        imageCache = imageCache.filter { !$0.key.hasPrefix("remote:") }
        imageCacheOrder.removeAll { $0.hasPrefix("remote:") }
        animatedFramesCache = animatedFramesCache.filter { !$0.key.hasPrefix("remote:") }
        animatedCacheOrder.removeAll { $0.hasPrefix("remote:") }
        return removedVideos
    }
}
