import Foundation
import WebKit

/// How a wiki macro that a template names renders.
public struct FolioEmbedTemplate: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        /// A live page with the session cookies, on a trusted host; a link card otherwise.
        case page
        /// An image; on a trusted host it loads with the session cookies.
        case image
        /// A link card.
        case link
    }

    public let kind: Kind
    /// URL with `{param}` (query-escaped) and `{param*}` (verbatim) placeholders. A macro's
    /// `args="a=1|b=2"` parameter also fills `{args.a}` and `{args.b}`.
    public let urlTemplate: String
    public let height: Int?

    public init(kind: Kind, urlTemplate: String, height: Int? = nil) {
        self.kind = kind
        self.urlTemplate = urlTemplate
        self.height = height
    }

    /// Parses one template per line: `key = kind url [height]`. `key` is a macro name, or
    /// `macro:name` for a macro with that `name` parameter. Blank and `#` lines are ignored.
    public static func parse(_ text: String) -> [String: FolioEmbedTemplate] {
        var templates: [String: FolioEmbedTemplate] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            let fields = line[line.index(after: equals)...].split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard !key.isEmpty, fields.count >= 2, let kind = Kind(rawValue: fields[0].lowercased()) else { continue }
            let height = fields.count >= 3 ? Int(fields[2]) : nil
            templates[key] = FolioEmbedTemplate(kind: kind, urlTemplate: String(fields[1]), height: height)
        }
        return templates
    }

    /// The template URL with `params` filled in, or nil when it is not an `http(s)` URL.
    public func url(params: [String: String]) -> URL? {
        var values = params
        if let args = params["args"] {
            for pair in args.split(whereSeparator: { $0 == "|" || $0 == "&" }) {
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                if parts.count == 2 { values["args.\(parts[0])"] = String(parts[1]) }
            }
        }
        var out = ""
        var rest = Substring(urlTemplate)
        while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
            out += rest[..<open]
            var name = String(rest[rest.index(after: open)..<close])
            let verbatim = name.hasSuffix("*")
            if verbatim { name.removeLast() }
            let value = values[name] ?? ""
            out += verbatim ? value : (value.addingPercentEncoding(withAllowedCharacters: Self.componentAllowed) ?? value)
            rest = rest[rest.index(after: close)...]
        }
        out += rest
        guard let url = URL(string: out), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host() != nil else { return nil }
        return url
    }

    private static let componentAllowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=?#+/"))
}

/// Settings for wiki pages: a Netscape-format cookie file that remote images and live embeds
/// send, the hosts trusted to load live with it, the wiki that `{{include}}` reads, and embed
/// templates for site-specific macros. All are empty by default.
public struct FolioWebSessionSettings: Hashable, Sendable {
    public var cookieFilePath: String
    /// Domains (and their subdomains) whose `https` pages may load live with the cookies.
    public var trustedDomains: [String]
    /// Base URL of the XWiki that `{{include reference="Space.Page"}}` reads.
    public var wikiBaseURL: String
    public var embedTemplates: [String: FolioEmbedTemplate]

    public static let none = FolioWebSessionSettings(cookieFilePath: "", trustedDomains: [], wikiBaseURL: "", embedTemplates: [:])

    public init(cookieFilePath: String, trustedDomains: [String], wikiBaseURL: String, embedTemplates: [String: FolioEmbedTemplate]) {
        self.cookieFilePath = cookieFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
        self.trustedDomains = trustedDomains.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " .")).lowercased() }.filter { !$0.isEmpty }
        self.wikiBaseURL = wikiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.embedTemplates = embedTemplates
    }

    /// Splits a comma- or whitespace-separated domain list.
    public static func domains(from text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }

    /// True when `host` matches any normalized domain in `domains` (exact or subdomain).
    public static func host(_ host: String, matchesDomains domains: [String]) -> Bool {
        let lowerHost = host.lowercased()
        return domains.contains { domain in
            let normalized = domain.trimmingCharacters(in: CharacterSet(charactersIn: " .")).lowercased()
            return !normalized.isEmpty && (lowerHost == normalized || lowerHost.hasSuffix("." + normalized))
        }
    }

    /// True for `https` URLs on a trusted domain or one of its subdomains.
    public func isTrusted(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host()?.lowercased() else { return false }
        return Self.host(host, matchesDomains: trustedDomains)
    }

    /// Embeds load live only when some domain is trusted.
    public var allowsLiveEmbeds: Bool { !trustedDomains.isEmpty }
}

/// The current `FolioWebSessionSettings`, shared by remote images and HTML block pages.
public final class FolioWebSession: @unchecked Sendable {

    public static let shared = FolioWebSession()

    /// Posted on the main thread when the settings change.
    public static let didChangeNotification = Notification.Name("FolioWebSessionDidChange")

    private let lock = NSLock()
    private var _settings = FolioWebSessionSettings.none

    public var settings: FolioWebSessionSettings {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _settings
        }
        set {
            lock.lock()
            let changed = _settings != newValue
            _settings = newValue
            lock.unlock()
            guard changed else { return }
            if Thread.isMainThread {
                NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
            } else {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
                }
            }
        }
    }

    /// The expanded cookie file path, when one is set and readable.
    public var activeCookieFilePath: String? {
        let raw = settings.cookieFilePath
        guard !raw.isEmpty else { return nil }
        let path = (raw as NSString).expandingTildeInPath
        return FileManager.default.isReadableFile(atPath: path) ? path : nil
    }

    var cookieFileModificationDate: Date? {
        guard let path = activeCookieFilePath else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    func readCookies(now: Date = Date()) -> [HTTPCookie] {
        guard let path = activeCookieFilePath, let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return Self.parseCookieFile(text, now: now)
    }

    /// Parses a Netscape cookie file (the `curl` format). Lines prefixed with `#HttpOnly_` are
    /// HTTP-only cookies; other `#` lines are comments. Expired cookies are dropped.
    public static func parseCookieFile(_ text: String, now: Date = Date()) -> [HTTPCookie] {
        text.split(whereSeparator: \.isNewline).compactMap { rawLine in
            var line = Substring(rawLine)
            var isHTTPOnly = false
            if line.hasPrefix("#HttpOnly_") {
                line = line.dropFirst("#HttpOnly_".count)
                isHTTPOnly = true
            } else if line.hasPrefix("#") {
                return nil
            }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 7, let expiry = TimeInterval(fields[4]) else { return nil }
            var properties: [HTTPCookiePropertyKey: Any] = [
                .domain: String(fields[0]),
                .path: String(fields[2]),
                .name: String(fields[5]),
                .value: fields[6...].joined(separator: "\t")
            ]
            if fields[3].uppercased() == "TRUE" {
                properties[.secure] = "TRUE"
            }
            if expiry > 0 {
                let expires = Date(timeIntervalSince1970: expiry)
                guard expires > now else { return nil }
                properties[.expires] = expires
            }
            if isHTTPOnly {
                properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"
            }
            return HTTPCookie(properties: properties)
        }
    }
}

/// The cookie store that live embeds load with. It holds only the cookie file's cookies, in
/// memory, and reloads them when the file changes.
@MainActor
enum FolioEmbedDataStore {
    static let store = WKWebsiteDataStore.nonPersistent()
    private static var copy: (path: String?, modified: Date?, task: Task<Void, Never>)?

    /// Copies the cookie file into the store when it changed since the last copy, removing
    /// stale cookies first, and waits for the update to finish.
    static func prepare(session: FolioWebSession = .shared) async {
        let path = session.activeCookieFilePath
        let modified = session.cookieFileModificationDate
        if let copy, copy.path == path, copy.modified == modified {
            await copy.task.value
            return
        }
        let previousTask = copy?.task
        let cookies = session.readCookies()
        let cookieStore = store.httpCookieStore
        let task = Task { @MainActor in
            await previousTask?.value
            for existing in await cookieStore.allCookies() {
                await cookieStore.deleteCookie(existing)
            }
            for cookie in cookies {
                await cookieStore.setCookie(cookie)
            }
        }
        copy = (path, modified, task)
        await task.value
    }
}
