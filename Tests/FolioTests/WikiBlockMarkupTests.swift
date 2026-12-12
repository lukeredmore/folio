import AppKit
import XCTest
@testable import FolioEditor

/// Front matter and XWiki macro blocks: engine claiming, styling, and conversion to HTML.
@MainActor
final class WikiBlockMarkupTests: XCTestCase {

    override func tearDown() {
        HTMLBlockLayoutCache.shared.removeAll()
        super.tearDown()
    }

    private func renderedSources(_ markdown: String, caret: Int = 0) -> [String] {
        let storage = NSTextStorage(string: markdown)
        let analysis = MarkdownLiveStyler.applyStyles(
            to: storage, theme: .daylight, sourceCodeMode: false, focusMode: false,
            selectedRange: NSRange(location: caret, length: 0), containerWidth: 640, prettyMode: true
        )
        return analysis.decorations.compactMap { decoration in
            guard case let .htmlBlockRendered(source, _, _, _) = decoration.kind else { return nil }
            return source
        }
    }

    // MARK: - Styling

    func testFrontMatterAndMacroGroupsRenderAsWebViewBlocks() {
        let markdown = """
            ---
            title: 'Team Dashboard'
            ---

            Intro.

            {{showhide showmessage="▸ Show" hidemessage="▾ Hide"}}
            {{html}}<ul><li>x</li></ul>{{/html}}
            {{/showhide}}

            After.
            """
        let sources = renderedSources(markdown, caret: (markdown as NSString).length)
        XCTAssertEqual(sources.count, 2)
        XCTAssertTrue(sources[0].hasPrefix("---\ntitle:"))
        XCTAssertTrue(sources[1].hasPrefix("{{showhide"))
        XCTAssertTrue(sources[1].hasSuffix("{{/showhide}}"))
    }

    func testCaretInMacroBlockShowsItsSource() {
        let markdown = "Intro.\n\n{{toc/}}\n\nAfter."
        let caret = (markdown as NSString).range(of: "toc").location
        XCTAssertTrue(renderedSources(markdown, caret: caret).isEmpty)
    }

    // MARK: - Conversion

    func testFrontMatterBecomesADefinitionList() throws {
        let html = try XCTUnwrap(WikiBlockMarkup.html(for: "---\ntitle: 'It''s <here>'\npagePath: \"/a/b\"\n---"))
        XCTAssertEqual(
            html,
            "<dl class=\"folio-front-matter\"><dt>title</dt><dd>It's &lt;here&gt;</dd><dt>pagePath</dt><dd>/a/b</dd></dl>"
        )
    }

    func testShowHideWrapsItsBodyInACollapsedDetailsBox() throws {
        let source = """
            {{showhide showmessage="▸ Show more" hidemessage="▾ Hide more" style="background:#f5f5f5"}}
            {{html}}<ul><li><a href="https://x.example">x</a></li></ul>{{/html}}
            {{/showhide}}
            """
        let html = try XCTUnwrap(WikiBlockMarkup.html(for: source))
        XCTAssertTrue(html.hasPrefix("<details class=\"folio-wiki-showhide\"><summary>"))
        XCTAssertFalse(html.contains("<details open"))
        XCTAssertTrue(html.contains("<span class=\"folio-wiki-show\">▸ Show more</span>"))
        XCTAssertTrue(html.contains("<span class=\"folio-wiki-hide\">▾ Hide more</span>"))
        XCTAssertTrue(html.contains("<ul><li><a href=\"https://x.example\">x</a></li></ul>"))
        XCTAssertFalse(html.contains("{{"))
    }

    func testQuotedParametersMayHoldBracesAndOtherQuotes() {
        let nodes = WikiBlockMarkup.parse(#"{{chart id="D}}" options='{"a": "b"}'/}}"#)
        XCTAssertEqual(nodes, [.macro(name: "chart", params: ["id": "D}}", "options": #"{"a": "b"}"#], body: nil)])
    }

    private static let session = FolioWebSessionSettings(
        cookieFilePath: "",
        trustedDomains: ["intranet.example"],
        wikiBaseURL: "https://wiki.intranet.example",
        embedTemplates: FolioEmbedTemplate.parse(
            """
            # comment lines are ignored
            transclude:Status.Badge = image https://status.intranet.example/{args.service}.svg?label={args.label}
            transclude:Metrics.Dashboard = page https://metrics.intranet.example/d?account={args.account}&name={args.name} 450
            portal = page https://{domain*}/{path*}?{args*}
            board = link https://boards.example.com/{id}
            """
        )
    )

    func testIframeAndIncludeBecomeLinkCardsWithoutASession() throws {
        let iframe = try XCTUnwrap(WikiBlockMarkup.html(for: #"{{iframe url="https://example.com/ops/health" height="900"/}}"#))
        XCTAssertTrue(iframe.hasPrefix("<a class=\"folio-wiki-embed\" href=\"https://example.com/ops/health\">"), iframe)
        XCTAssertTrue(iframe.contains("<span class=\"folio-wiki-embed-kind\">Embedded page</span>"), iframe)

        let include = try XCTUnwrap(WikiBlockMarkup.html(for: #"{{include reference="Team.Calendar.WebHome"/}}"#, session: Self.session))
        XCTAssertTrue(include.contains("href=\"https://wiki.intranet.example/bin/view/Team/Calendar/\""), include)
        let noBase = try XCTUnwrap(WikiBlockMarkup.html(for: #"{{include reference="Team.Calendar"/}}"#))
        XCTAssertTrue(noBase.hasPrefix("<div class=\"folio-wiki-embed\">"), noBase)
    }

    func testTemplatesFillParametersAndArgs() throws {
        let link = try XCTUnwrap(WikiBlockMarkup.html(for: #"{{board id="a b" title="Team board"/}}"#, session: Self.session))
        XCTAssertTrue(link.contains("href=\"https://boards.example.com/a%20b\""), link)
        XCTAssertTrue(link.contains("Team board"), link)

        let portal = try XCTUnwrap(
            WikiBlockMarkup.html(for: #"{{portal domain="portal.intranet.example" path="embed/x" args="a=1&b=2"/}}"#, session: Self.session)
        )
        XCTAssertTrue(portal.contains("data-embed-url=\"https://portal.intranet.example/embed/x?a=1&amp;b=2\""), portal)

        let dashboard = try XCTUnwrap(
            WikiBlockMarkup.html(for: #"{{transclude name="Metrics.Dashboard" args="account=111|name=Main"/}}"#, session: Self.session)
        )
        XCTAssertTrue(dashboard.contains("data-embed-url=\"https://metrics.intranet.example/d?account=111&amp;name=Main\""), dashboard)
        XCTAssertTrue(dashboard.contains("style=\"height:450px\""), dashboard)
    }

    func testUnknownMacroShowsItsParametersWithoutALink() throws {
        let html = try XCTUnwrap(WikiBlockMarkup.html(for: "{{chart leader='someone' by='week'/}}", session: Self.session))
        XCTAssertTrue(html.hasPrefix("<div class=\"folio-wiki-embed\">"), html)
        XCTAssertTrue(html.contains("{{chart}}"), html)
        XCTAssertTrue(html.contains("by=week · leader=someone"), html)
    }

    func testWikiTextBetweenMacrosIsEscapedWithLinks() throws {
        let html = try XCTUnwrap(WikiBlockMarkup.html(for: "{{box}}\nSee [docs](https://d.example) <b>\n{{/box}}"))
        XCTAssertEqual(html, "<p>See <a href=\"https://d.example\">docs</a> &lt;b&gt;</p>")
    }

    func testOtherBlocksAreNotWikiSource() {
        XCTAssertNil(WikiBlockMarkup.html(for: "<div>x</div>"))
    }

    func testTemplateParsingSkipsMalformedLines() {
        let templates = FolioEmbedTemplate.parse(
            "a = page https://x.example/\nb = video https://x.example\nc = page\n = link https://x\nd = image https://y.example 20")
        XCTAssertEqual(Set(templates.keys), ["a", "d"])
        XCTAssertEqual(templates["d"], FolioEmbedTemplate(kind: .image, urlTemplate: "https://y.example", height: 20))
        XCTAssertNil(FolioEmbedTemplate(kind: .page, urlTemplate: "javascript:{x}").url(params: ["x": "1"]))
    }

    // MARK: - Live Embeds

    func testLiveEmbedsBecomePlaceholdersOnlyOnTrustedDomains() throws {
        let trusted = try XCTUnwrap(
            WikiBlockMarkup.html(for: #"{{iframe url="https://ops.intranet.example/health" height="900"/}}"#, session: Self.session)
        )
        XCTAssertTrue(
            trusted.hasPrefix("<div class=\"folio-wiki-live\" data-embed-url=\"https://ops.intranet.example/health\" style=\"height:900px\">"),
            trusted
        )
        let untrusted = try XCTUnwrap(WikiBlockMarkup.html(for: #"{{iframe url="https://example.com/x"/}}"#, session: Self.session))
        XCTAssertTrue(untrusted.hasPrefix("<a class=\"folio-wiki-embed\""), untrusted)

        let include = try XCTUnwrap(WikiBlockMarkup.html(for: #"{{include reference="A.B"/}}"#, session: Self.session))
        XCTAssertTrue(include.contains("data-embed-url=\"https://wiki.intranet.example/bin/view/A/B/?xpage=plain\" style=\"height:600px\""), include)
        XCTAssertEqual(WikiBlockMarkup.Embed.pixelHeight("100%"), 600)
        XCTAssertEqual(WikiBlockMarkup.Embed.pixelHeight("500px"), 500)
        XCTAssertEqual(WikiBlockMarkup.Embed.pixelHeight("AutoFit", fallback: 800), 800)
    }

    func testTrustedImagesLoadThroughTheCookieProxy() throws {
        let badge = try XCTUnwrap(
            WikiBlockMarkup.html(for: #"{{transclude name="Status.Badge" args="service=api|label=API"/}}"#, session: Self.session)
        )
        let badgeURL = try XCTUnwrap(URL(string: "https://status.intranet.example/api.svg?label=API"))
        XCTAssertTrue(badge.contains(WikiBlockMarkup.escape(HTMLBlockPage.proxiedImageURL(for: badgeURL))), badge)

        let html = #"<img src="https://img.intranet.example/s.svg?a=1&amp;b=2" alt="x"/><img src="https://example.com/p.png">"#
        let rewritten = WikiBlockMarkup.proxyingTrustedImages(in: html, session: Self.session)
        let trustedURL = try XCTUnwrap(URL(string: "https://img.intranet.example/s.svg?a=1&b=2"))
        XCTAssertTrue(rewritten.contains(WikiBlockMarkup.escape(HTMLBlockPage.proxiedImageURL(for: trustedURL))), rewritten)
        XCTAssertTrue(rewritten.contains("src=\"https://example.com/p.png\""), rewritten)
        XCTAssertEqual(WikiBlockMarkup.proxyingTrustedImages(in: html, session: .none), html)
    }

    func testProxiedImageURLRoundTripsOnlyForTrustedHosts() throws {
        FolioWebSession.shared.settings = Self.session
        defer { FolioWebSession.shared.settings = .none }
        let url = try XCTUnwrap(URL(string: "https://img.intranet.example/x.svg?a=1&b=two%20words"))
        let proxied = try XCTUnwrap(URL(string: HTMLBlockPage.proxiedImageURL(for: url)))
        XCTAssertEqual(HTMLBlockPage.proxiedRemoteURL(from: proxied), url)
        let external = try XCTUnwrap(URL(string: HTMLBlockPage.proxiedImageURL(for: try XCTUnwrap(URL(string: "https://example.com/x.png")))))
        XCTAssertNil(HTMLBlockPage.proxiedRemoteURL(from: external))
        XCTAssertNil(HTMLBlockPage.proxiedRemoteURL(from: URL(string: "folio-doc://local/x.png")))
    }

    func testEmbedPlacementsDropUntrustedAndMalformedItems() {
        FolioWebSession.shared.settings = Self.session
        defer { FolioWebSession.shared.settings = .none }
        let placements = HTMLBlockWebView.embedPlacements(from: [
            "items": [
                ["key": "0|a", "url": "https://docs.intranet.example/q/1", "x": 0, "y": 10, "w": 600, "h": 500],
                ["key": "1|b", "url": "https://example.com/x", "x": 0, "y": 10, "w": 600, "h": 500],
                ["key": "2|c", "url": "https://docs.intranet.example/x"]
            ]
        ])
        XCTAssertEqual(placements.map(\.key), ["0|a"])
        XCTAssertEqual(placements.first?.rect, NSRect(x: 0, y: 10, width: 600, height: 500))
    }

    func testEmbedsInCollapsedBoxesStayHiddenUntilTheBoxOpens() throws {
        FolioWebSession.shared.settings = Self.session
        defer { FolioWebSession.shared.settings = .none }
        let source = """
            {{showhide showmessage="Show" hidemessage="Hide"}}
            {{iframe url="https://collapsed.intranet.example/x" height="300"/}}
            {{/showhide}}
            {{iframe url="https://open.intranet.example/x" height="200"/}}
            """
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = HTMLBlockWebView(
            source: source,
            style: HTMLBlockPageStyle(theme: .daylight, typography: EditorTheme.daylight.typography, webSession: Self.session),
            baseDirectoryURL: nil, blockRange: NSRange(location: 0, length: (source as NSString).length), layoutWidth: 500
        )
        defer { view.tearDown() }
        view.frame = NSRect(x: 0, y: 0, width: 500, height: 600)
        window.contentView?.addSubview(view)

        XCTAssertTrue(wait(timeout: 20) { view.isReady && view.embedPlacements.count == 2 }, "The page did not report its embeds")
        let collapsed = try XCTUnwrap(view.embedPlacements.first { $0.url.host() == "collapsed.intranet.example" })
        let open = try XCTUnwrap(view.embedPlacements.first { $0.url.host() == "open.intranet.example" })
        XCTAssertEqual(collapsed.rect.size, .zero)
        XCTAssertEqual(open.rect.height, 200, accuracy: 1)
        XCTAssertEqual(view.visibleEmbedViews.map(\.embedURL), [open.url])

        view.evaluateJavaScript("document.querySelector('details').open = true; void 0", in: nil, in: .defaultClient, completionHandler: nil)
        XCTAssertTrue(wait(timeout: 5) { view.visibleEmbedViews.count == 2 }, "Opening the box must show its embed")
    }

    func testEmbedPassesVerticalScrollToTheDocumentUntilThePageCanScroll() throws {
        let view = HTMLBlockEmbedView(url: try XCTUnwrap(URL(string: "https://scroll.intranet.example/x")))
        defer { view.tearDown() }
        XCTAssertTrue(view.passesVerticalScroll(deltaY: 3), "A page that cannot scroll passes scrolling up")
        XCTAssertTrue(view.passesVerticalScroll(deltaY: -3), "A page that cannot scroll passes scrolling down")
        XCTAssertFalse(view.passesVerticalScroll(deltaY: 0))
        XCTAssertTrue(HTMLBlockEmbedView.scrollReportScript.contains("messageHandlers.folioEmbed"))
    }

    private func wait(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    // MARK: - Session

    func testCookieFileParsingKeepsHTTPOnlyAndDropsExpiredAndComments() {
        let now = Date(timeIntervalSince1970: 1_000)
        let text = [
            "# Netscape HTTP Cookie File",
            "#HttpOnly_auth.intranet.example\tFALSE\t/\tTRUE\t2000\tsession\tabc",
            ".intranet.example\tTRUE\t/\tFALSE\t0\tprefs\tdark\tmode",
            "old.intranet.example\tFALSE\t/\tTRUE\t500\texpired\tx",
            "short\tline"
        ].joined(separator: "\n")
        let cookies = FolioWebSession.parseCookieFile(text, now: now)
        XCTAssertEqual(cookies.map(\.name), ["session", "prefs"])
        XCTAssertTrue(cookies[0].isHTTPOnly)
        XCTAssertTrue(cookies[0].isSecure)
        XCTAssertEqual(cookies[0].domain, "auth.intranet.example")
        XCTAssertEqual(cookies[1].value, "dark\tmode")
        XCTAssertTrue(cookies[1].isSessionOnly)
    }

    func testTrustedURLsAreHTTPSOnTrustedDomains() throws {
        let session = FolioWebSessionSettings(
            cookieFilePath: "", trustedDomains: FolioWebSessionSettings.domains(from: " intranet.example, .corp.example "), wikiBaseURL: "",
            embedTemplates: [:]
        )
        XCTAssertEqual(session.trustedDomains, ["intranet.example", "corp.example"])
        for raw in ["https://intranet.example/x", "https://a.b.intranet.example/e", "https://corp.example"] {
            XCTAssertTrue(session.isTrusted(try XCTUnwrap(URL(string: raw))), raw)
        }
        for raw in ["http://intranet.example/x", "https://intranet.example.evil.test", "https://notintranet.example", "folio-doc://remote/"] {
            XCTAssertFalse(session.isTrusted(try XCTUnwrap(URL(string: raw))), raw)
        }
        XCTAssertFalse(FolioWebSessionSettings.none.allowsLiveEmbeds)
    }

    func testCurlSendsTheCookieFileOnlyForWebURLsWithoutTheirOwnCookies() throws {
        let https = try XCTUnwrap(URL(string: "https://img.intranet.example/x.svg"))
        let withCookie = FolioMediaImageCache.buildCurlShellCommand(for: https, commandPrefix: "curl", cookieFile: "/tmp/cookies.txt")
        XCTAssertTrue(withCookie.hasPrefix("curl -b '/tmp/cookies.txt' -sS -L"), withCookie)
        let ownCookie = FolioMediaImageCache.buildCurlShellCommand(for: https, commandPrefix: "curl -b 'a=b'", cookieFile: "/c")
        XCTAssertFalse(ownCookie.contains("'/c'"), ownCookie)
        let sftp = try XCTUnwrap(URL(string: "sftp://host/x.png"))
        XCTAssertFalse(FolioMediaImageCache.buildCurlShellCommand(for: sftp, commandPrefix: "curl", cookieFile: "/c").contains("-b"))
        XCTAssertFalse(FolioMediaImageCache.buildCurlShellCommand(for: https, commandPrefix: "curl").contains("-b"))
    }

    @MainActor
    func testRawHTMLDoesNotEnableLiveEmbedsAndEmbedNavigationEnforcesTrustedDomains() async throws {
        let style = HTMLBlockPageStyle(theme: .daylight, typography: .default, webSession: Self.session)
        let rawAttack = #"<div class="folio-wiki-live" data-embed-url="https://ops.intranet.example/admin">x</div>"#
        let rawDoc = HTMLBlockPage.document(source: rawAttack, style: style)
        XCTAssertFalse(rawDoc.contains("data-folio-wiki-root=\"1\""))

        let wikiDoc = HTMLBlockPage.document(
            source: #"{{iframe url="https://ops.intranet.example/health"/}}"#,
            style: style
        )
        XCTAssertTrue(wikiDoc.contains("data-folio-wiki-root=\"1\""))

        let trustedURL = try XCTUnwrap(URL(string: "https://ops.intranet.example/dashboard"))
        let untrustedURL = try XCTUnwrap(URL(string: "https://attacker.example/steal"))
        var openedExternally: URL?
        XCTAssertEqual(
            HTMLBlockEmbedView.navigationPolicy(
                for: trustedURL,
                navigationType: .other,
                session: Self.session
            ),
            .allow
        )
        XCTAssertEqual(
            HTMLBlockEmbedView.navigationPolicy(
                for: untrustedURL,
                navigationType: .other,
                session: Self.session,
                openExternally: { openedExternally = $0 }
            ),
            .cancel
        )
        XCTAssertNil(openedExternally)
        XCTAssertEqual(
            HTMLBlockEmbedView.navigationPolicy(
                for: untrustedURL,
                navigationType: .linkActivated,
                session: Self.session,
                openExternally: { openedExternally = $0 }
            ),
            .cancel
        )
        XCTAssertEqual(openedExternally, untrustedURL)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "folio-cookie-clear-\(UUID().uuidString)"
        )
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cookieFile = dir.appendingPathComponent("cookies.txt")
        try ".intranet.example\tTRUE\t/\tTRUE\t0\tsession\tsecret1\n".write(
            to: cookieFile,
            atomically: true,
            encoding: .utf8
        )
        let session = FolioWebSession()
        session.settings = FolioWebSessionSettings(
            cookieFilePath: cookieFile.path,
            trustedDomains: ["intranet.example"],
            wikiBaseURL: "",
            embedTemplates: [:]
        )
        await FolioEmbedDataStore.prepare(session: session)
        let loaded = await FolioEmbedDataStore.store.httpCookieStore.allCookies()
        XCTAssertTrue(loaded.contains(where: { $0.name == "session" && $0.value == "secret1" }))

        let clearedSession = FolioWebSession()
        await FolioEmbedDataStore.prepare(session: clearedSession)
        let afterClear = await FolioEmbedDataStore.store.httpCookieStore.allCookies()
        XCTAssertTrue(afterClear.isEmpty, "Clearing cookie file must purge existing cookies from FolioEmbedDataStore")
    }
}
