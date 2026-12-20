import Foundation

/// Converts the blocks that the engine claims for front matter and XWiki macros into HTML for an
/// `HTMLBlockWebView`.
///
/// `{{showhide}}` becomes a collapsed `<details>` box and `{{html}}` passes its markup through.
/// `{{iframe}}`, `{{include}}`, and macros that a `FolioEmbedTemplate` names become link cards,
/// or live pages and images on hosts that `FolioWebSessionSettings` trusts. The block page
/// allows no frames or scripts, so `HTMLBlockWebView` covers each live placeholder with its own
/// web view.
enum WikiBlockMarkup {

    static func isWikiSource(_ source: String) -> Bool {
        source.hasPrefix("---") || source.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix("{{")
    }

    /// The page HTML for `source`, or nil when it is not front matter or an XWiki macro group.
    static func html(for source: String, session: FolioWebSessionSettings = .none) -> String? {
        if source.hasPrefix("---") {
            return frontMatterHTML(source)
        }
        if source.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix("{{") {
            return render(parse(source), session: session)
        }
        return nil
    }

    // MARK: - Front Matter

    static func frontMatterHTML(_ source: String) -> String {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let body = lines.dropFirst().prefix { !["---", "..."].contains($0.trimmingCharacters(in: .whitespaces)) }
        var rows = ""
        for line in body where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            if let colon = line.firstIndex(of: ":"), !line.hasPrefix(" "), !line.hasPrefix("\t") {
                let key = String(line[..<colon])
                let value = unquoted(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
                rows += "<dt>\(escape(key))</dt><dd>\(escape(value))</dd>"
            } else {
                rows += "<dt></dt><dd>\(escape(line.trimmingCharacters(in: .whitespaces)))</dd>"
            }
        }
        return "<dl class=\"folio-front-matter\">\(rows)</dl>"
    }

    private static func unquoted(_ value: String) -> String {
        guard value.count >= 2, let first = value.first, first == value.last, first == "'" || first == "\"" else { return value }
        let inner = String(value.dropFirst().dropLast())
        return first == "'" ? inner.replacingOccurrences(of: "''", with: "'") : inner
    }

    // MARK: - Macro Tree

    indirect enum Node: Equatable {
        case text(String)
        case macro(name: String, params: [String: String], body: [Node]?)
        /// Content of a macro whose body is not wiki syntax (`{{html}}`, `{{code}}`).
        case raw(name: String, params: [String: String], content: String)
    }

    /// Macros whose body is passed through without macro parsing.
    static let rawBodyMacros: Set<String> = ["html", "code", "noformat"]

    static func parse(_ source: String) -> [Node] {
        var scanner = Scanner(text: Array(source.unicodeScalars))
        return scanner.parseNodes(until: nil)
    }

    private struct Head {
        let name: String
        let params: [String: String]
        let selfClosing: Bool
        let end: Int
    }

    private struct Scanner {
        let text: [Unicode.Scalar]
        var index = 0

        init(text: [Unicode.Scalar]) {
            self.text = text
        }

        mutating func parseNodes(until closeName: String?) -> [Node] {
            var nodes: [Node] = []
            var textStart = index
            func flush(_ end: Int, into nodes: inout [Node]) {
                if end > textStart {
                    nodes.append(.text(string(textStart..<end)))
                }
            }
            while index < text.count {
                if let name = closeTag(at: index) {
                    if name == closeName {
                        flush(index, into: &nodes)
                        index += name.unicodeScalars.count + 5
                        return nodes
                    }
                    index += 1
                    continue
                }
                guard let head = macroHead(at: index) else {
                    index += 1
                    continue
                }
                flush(index, into: &nodes)
                index = head.end
                if head.selfClosing {
                    nodes.append(.macro(name: head.name, params: head.params, body: nil))
                } else if rawBodyMacros.contains(head.name) {
                    let bodyStart = index
                    let close = findClose(head.name, from: index) ?? text.count
                    nodes.append(.raw(name: head.name, params: head.params, content: string(bodyStart..<close)))
                    index = min(text.count, close + head.name.unicodeScalars.count + 5)
                } else {
                    let body = parseNodes(until: head.name)
                    nodes.append(.macro(name: head.name, params: head.params, body: body))
                }
                textStart = index
            }
            flush(index, into: &nodes)
            return nodes
        }

        private func string(_ range: Range<Int>) -> String {
            var out = String.UnicodeScalarView()
            out.append(contentsOf: text[range])
            return String(out)
        }

        private func matches(_ literal: String, at position: Int) -> Bool {
            var i = position
            for scalar in literal.unicodeScalars {
                guard i < text.count, text[i] == scalar else { return false }
                i += 1
            }
            return true
        }

        private static func isNameScalar(_ s: Unicode.Scalar) -> Bool {
            s.isASCII && (s.properties.isAlphabetic || ("0"..."9").contains(s) || "_-.".unicodeScalars.contains(s))
        }

        /// The name of a `{{/name}}` at `position`.
        private func closeTag(at position: Int) -> String? {
            guard matches("{{/", at: position) else { return nil }
            var i = position + 3
            while i < text.count, Self.isNameScalar(text[i]) { i += 1 }
            guard i > position + 3, matches("}}", at: i) else { return nil }
            return string((position + 3)..<i)
        }

        private func findClose(_ name: String, from start: Int) -> Int? {
            var i = start
            while i < text.count {
                if closeTag(at: i) == name { return i }
                i += 1
            }
            return nil
        }

        private func macroHead(at position: Int) -> Head? {
            guard matches("{{", at: position), position + 2 < text.count,
                text[position + 2].isASCII, text[position + 2].properties.isAlphabetic
            else { return nil }
            var i = position + 2
            while i < text.count, Self.isNameScalar(text[i]) { i += 1 }
            let name = string((position + 2)..<i)
            var params: [String: String] = [:]
            while i < text.count {
                let s = text[i]
                if s == " " || s == "\t" || s == "\n" || s == "\r" {
                    i += 1
                } else if matches("/}}", at: i) {
                    return Head(name: name, params: params, selfClosing: true, end: i + 3)
                } else if matches("}}", at: i) {
                    return Head(name: name, params: params, selfClosing: false, end: i + 2)
                } else {
                    let keyStart = i
                    while i < text.count, Self.isNameScalar(text[i]) { i += 1 }
                    guard i > keyStart, i < text.count, text[i] == "=" else { return nil }
                    let key = string(keyStart..<i)
                    i += 1
                    guard i < text.count, text[i] == "\"" || text[i] == "'" else { return nil }
                    let quote = text[i]
                    i += 1
                    var value = String.UnicodeScalarView()
                    while i < text.count, text[i] != quote {
                        if text[i] == "\\", i + 1 < text.count {
                            i += 1
                        }
                        value.append(text[i])
                        i += 1
                    }
                    guard i < text.count else { return nil }
                    i += 1
                    params[key] = String(value)
                }
            }
            return nil
        }
    }

    // MARK: - Rendering

    static func render(_ nodes: [Node], session: FolioWebSessionSettings = .none) -> String {
        nodes.map { render($0, session: session) }.joined()
    }

    private static func render(_ node: Node, session: FolioWebSessionSettings) -> String {
        switch node {
        case let .text(text):
            return textHTML(text)
        case let .raw(name, _, content):
            if name == "html" { return proxyingTrustedImages(in: content, session: session) }
            return "<pre><code>\(escape(content))</code></pre>"
        case let .macro(name, params, body):
            if name == "showhide" {
                return showHideHTML(params: params, body: render(body ?? [], session: session))
            }
            let bodyHTML = body.map { render($0, session: session) } ?? ""
            if let embed = Embed(name: name, params: params, session: session, hasBody: body != nil) {
                return embed.html(session: session) + bodyHTML
            }
            return bodyHTML
        }
    }

    private static let imageSourcePattern = try? NSRegularExpression(
        pattern: #"(<img\b[^>]*?\bsrc\s*=\s*)(["'])(https://[^"']+)\2"#,
        options: [.caseInsensitive]
    )

    /// Points `<img src>` on trusted hosts to the cookie image proxy. The page's own requests
    /// for them would be third-party and carry no cookies.
    static func proxyingTrustedImages(in html: String, session: FolioWebSessionSettings) -> String {
        guard session.allowsLiveEmbeds, let imageSourcePattern else { return html }
        let ns = html as NSString
        var out = ""
        var cursor = 0
        for match in imageSourcePattern.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let raw = ns.substring(with: match.range(at: 3)).replacingOccurrences(of: "&amp;", with: "&")
            guard let url = URL(string: raw), session.isTrusted(url) else { continue }
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let quote = ns.substring(with: match.range(at: 2))
            out += ns.substring(with: match.range(at: 1)) + quote + escape(HTMLBlockPage.proxiedImageURL(for: url)) + quote
            cursor = NSMaxRange(match.range)
        }
        return out + ns.substring(from: cursor)
    }

    private static func showHideHTML(params: [String: String], body: String) -> String {
        let show = params["showmessage"] ?? "Show"
        let hide = params["hidemessage"] ?? "Hide"
        return """
            <details class="folio-wiki-showhide"><summary>\
            <span class="folio-wiki-show">\(escape(show))</span><span class="folio-wiki-hide">\(escape(hide))</span>\
            </summary><div class="folio-wiki-body">\(body)</div></details>
            """
    }

    /// Paragraphs of wiki text, with `[label](url)` links. Blank text renders nothing.
    private static func textHTML(_ text: String) -> String {
        text.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { "<p>\(linkedText($0))</p>" }
            .joined()
    }

    private static let linkPattern = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\((https?://[^\s)]+)\)"#)

    private static func linkedText(_ text: String) -> String {
        guard let linkPattern else { return escape(text) }
        let ns = text as NSString
        var out = ""
        var cursor = 0
        for match in linkPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += escape(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            out += "<a href=\"\(escape(ns.substring(with: match.range(at: 2))))\">\(escape(ns.substring(with: match.range(at: 1))))</a>"
            cursor = NSMaxRange(match.range)
        }
        return out + escape(ns.substring(from: cursor))
    }

    static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for character in text {
            switch character {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            default: out.append(character)
            }
        }
        return out
    }

    // MARK: - Embeds

    /// A macro that embeds another page or an image: `{{iframe}}`, `{{include}}`, and macros
    /// that an embed template names.
    struct Embed: Equatable {
        let kind: FolioEmbedTemplate.Kind
        /// Small label above the title, such as "Embedded page".
        let label: String
        let title: String
        let url: URL?
        let height: Int
        /// The page that loads live, when it differs from the link (`{{include}}` loads the
        /// page without the wiki's chrome).
        let liveURL: URL?

        init(kind: FolioEmbedTemplate.Kind, label: String, title: String, url: URL?, height: Int = 600, liveURL: URL? = nil) {
            self.kind = kind
            self.label = label
            self.title = title
            self.url = url
            self.height = height
            self.liveURL = liveURL ?? url
        }

        init?(name: String, params: [String: String], session: FolioWebSessionSettings, hasBody: Bool = false) {
            let height = Self.pixelHeight(params["height"])
            let title = params["title"] ?? params["name"] ?? params["alias"]
            if let template = params["name"].flatMap({ session.embedTemplates["\(name):\($0)"] }) ?? session.embedTemplates[name] {
                let url = template.url(params: params)
                let label = template.kind == .image ? "Image" : "Embedded page"
                self.init(
                    kind: template.kind, label: label, title: title ?? url?.host() ?? name, url: url,
                    height: template.height ?? height
                )
                return
            }
            switch name {
            case "iframe":
                let url = params["url"].flatMap(Self.webURL)
                self.init(kind: .page, label: "Embedded page", title: title ?? url?.host() ?? "Embedded page", url: url, height: height)
            case "include":
                let reference = params["reference"] ?? params["page"] ?? ""
                let url = Self.wikiPageURL(reference, base: session.wikiBaseURL)
                let plain = url.flatMap { Self.webURL($0.absoluteString + "?xpage=plain") }
                self.init(kind: .page, label: "Included wiki page", title: reference, url: url, height: height, liveURL: plain)
            default:
                // An unknown container macro, such as a layout box, renders its body only.
                guard !hasBody else { return nil }
                let detail = params.keys.sorted().map { "\($0)=\(params[$0] ?? "")" }.joined(separator: " · ")
                self.init(kind: .link, label: "{{\(name)}}", title: title ?? name, url: nil)
                self.detailOverride = detail
            }
        }

        private(set) var detailOverride: String?

        var detail: String {
            if let detailOverride { return detailOverride }
            guard let url else { return "" }
            let path = url.path()
            return (url.host() ?? "") + (path == "/" ? "" : path)
        }

        func html(session: FolioWebSessionSettings) -> String {
            switch kind {
            case .page:
                if let liveURL, session.isTrusted(liveURL) {
                    let open = url.map { " <a href=\"\(escape($0.absoluteString))\">Open ↗</a>" } ?? ""
                    return """
                        <div class="folio-wiki-live" data-embed-url="\(escape(liveURL.absoluteString))" style="height:\(height)px">\
                        <span>Loading \(escape(title))…</span>\(open)</div>
                        """
                }
                return cardHTML
            case .image:
                guard let url else { return cardHTML }
                let source = session.isTrusted(url) ? HTMLBlockPage.proxiedImageURL(for: url) : url.absoluteString
                return "<p class=\"folio-wiki-badge\"><img src=\"\(escape(source))\" alt=\"\(escape(title))\"></p>"
            case .link:
                return cardHTML
            }
        }

        var cardHTML: String {
            let open = url == nil ? "" : "<span class=\"folio-wiki-embed-open\">Open ↗</span>"
            let detailHTML = detail.isEmpty ? "" : "<span class=\"folio-wiki-embed-detail\">\(escape(detail))</span>"
            let body = """
                <span class="folio-wiki-embed-kind">\(escape(label))</span>\
                <span class="folio-wiki-embed-title">\(escape(title))</span>\(open)\(detailHTML)
                """
            guard let url else {
                return "<div class=\"folio-wiki-embed\">\(body)</div>"
            }
            return "<a class=\"folio-wiki-embed\" href=\"\(escape(url.absoluteString))\">\(body)</a>"
        }

        /// Pixel height from a macro `height` value such as `900` or `500px`. Percentages and
        /// `AutoFit` use `fallback`.
        static func pixelHeight(_ value: String?, fallback: Int = 600) -> Int {
            guard let value = value?.trimmingCharacters(in: .whitespaces).lowercased() else { return fallback }
            let digits = value.hasSuffix("px") ? String(value.dropLast(2)) : value
            guard let height = Int(digits), height > 0 else { return fallback }
            return min(height, 4000)
        }

        /// `<base>/bin/view/Space/Page/` for `Space.Page` (or `Space.Page.WebHome`).
        static func wikiPageURL(_ reference: String, base: String) -> URL? {
            var parts = reference.split(separator: ".").map(String.init)
            if parts.last == "WebHome" { parts.removeLast() }
            let trimmedBase = base.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            guard !parts.isEmpty, !trimmedBase.isEmpty else { return nil }
            let path = parts.map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? $0 }
            return webURL(trimmedBase + "/bin/view/" + path.joined(separator: "/") + "/")
        }

        static func webURL(_ string: String) -> URL? {
            guard let url = URL(string: string), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            return url
        }
    }
}
