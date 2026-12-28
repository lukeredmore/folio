import AppKit
import FolioEditor
import FolioModels
import FolioQuickLookLib
import os
import XCTest

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let handlerLock = OSAllocatedUnfairLock<(@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?>(
        initialState: nil
    )

    static func setHandler(_ handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?) {
        handlerLock.withLock { $0 = handler }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler = Self.handlerLock.withLock { $0 }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class QuickLookPreviewTests: XCTestCase {

    // MARK: - Google Drive URL Resolution

    func testGoogleDrivePreviewURLMappingForAllExtensions() throws {
        let json = Data(#"{"doc_id":"1AbCdEf_123-xyz","resource_key":"0-rk_test","email":"a@b.com"}"#.utf8)

        let docURL = try GoogleDrivePreviewTarget.resolvePreviewURL(from: json, fileExtension: "gdoc")
        XCTAssertEqual(
            docURL.absoluteString,
            "https://docs.google.com/document/d/1AbCdEf_123-xyz/preview?resourcekey=0-rk_test"
        )

        let sheetURL = try GoogleDrivePreviewTarget.resolvePreviewURL(from: json, fileExtension: "GSHEET")
        XCTAssertEqual(
            sheetURL.absoluteString,
            "https://docs.google.com/spreadsheets/d/1AbCdEf_123-xyz/preview?resourcekey=0-rk_test"
        )

        let slidesURL = try GoogleDrivePreviewTarget.resolvePreviewURL(from: json, fileExtension: "gslides")
        XCTAssertEqual(
            slidesURL.absoluteString,
            "https://docs.google.com/presentation/d/1AbCdEf_123-xyz/preview?resourcekey=0-rk_test"
        )

        let drawURL = try GoogleDrivePreviewTarget.resolvePreviewURL(from: json, fileExtension: "gdraw")
        XCTAssertEqual(
            drawURL.absoluteString,
            "https://docs.google.com/drawings/d/1AbCdEf_123-xyz/preview?resourcekey=0-rk_test"
        )

        let formURL = try GoogleDrivePreviewTarget.resolvePreviewURL(from: json, fileExtension: "gform")
        XCTAssertEqual(
            formURL.absoluteString,
            "https://docs.google.com/forms/d/1AbCdEf_123-xyz/viewform?resourcekey=0-rk_test"
        )
    }

    func testGoogleDrivePreviewOmitsResourceKeyWhenAbsent() throws {
        let json = Data(#"{"doc_id":"abc123"}"#.utf8)
        let url = try GoogleDrivePreviewTarget.resolvePreviewURL(from: json, fileExtension: "gdoc")
        XCTAssertEqual(url.absoluteString, "https://docs.google.com/document/d/abc123/preview")
    }

    func testGoogleDrivePreviewFallsBackToAllowedHTTPSURL() throws {
        let json = Data(#"{"url":"https://docs.google.com/document/d/abc123/edit"}"#.utf8)
        let url = try GoogleDrivePreviewTarget.resolvePreviewURL(from: json, fileExtension: "gdoc")
        XCTAssertEqual(url.absoluteString, "https://docs.google.com/document/d/abc123/edit")
    }

    func testGoogleDrivePreviewRejectsUntrustedURLsAndInvalidDocIDs() {
        let badID = Data(#"{"doc_id":"../evil"}"#.utf8)
        XCTAssertThrowsError(try GoogleDrivePreviewTarget.resolvePreviewURL(from: badID, fileExtension: "gdoc")) { error in
            XCTAssertEqual(error as? GoogleDrivePreviewError, .invalidPreviewURL)
        }

        for untrusted in [
            #"{"url":"file:///etc/passwd"}"#,
            #"{"url":"javascript:alert(1)"}"#,
            #"{"url":"https://evil.example/doc"}"#,
            #"{"url":"http://docs.google.com/document/d/abc/preview"}"#
        ] {
            let data = Data(untrusted.utf8)
            XCTAssertThrowsError(try GoogleDrivePreviewTarget.resolvePreviewURL(from: data, fileExtension: "gdoc")) {
                error in
                XCTAssertEqual(error as? GoogleDrivePreviewError, .invalidPreviewURL)
            }
        }

        let malformed = Data("not-json".utf8)
        XCTAssertThrowsError(try GoogleDrivePreviewTarget.resolvePreviewURL(from: malformed, fileExtension: "gdoc")) {
            error in
            XCTAssertEqual(error as? GoogleDrivePreviewError, .invalidShortcutFormat)
        }
    }

    // MARK: - Theme Preference Loading

    func testHostBundleIdentifierMapping() {
        XCTAssertEqual(
            FolioPreviewPreferences.hostBundleIdentifier(forExtensionBundleIdentifier: "app.folio.macos.quicklook"),
            "app.folio.macos"
        )
        XCTAssertEqual(
            FolioPreviewPreferences.hostBundleIdentifier(forExtensionBundleIdentifier: "app.folio.macos.dev.quicklook"),
            "app.folio.macos.dev"
        )
        XCTAssertEqual(
            FolioPreviewPreferences.hostBundleIdentifier(forExtensionBundleIdentifier: nil),
            "app.folio.macos.dev"
        )
    }

    func testPreviewPreferencesLoadsThemeAndAppearanceModes() throws {
        let suiteName = "app.folio.macos.quicklook.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let empty = FolioPreviewPreferences.load(from: nil, systemIsDark: true)
        XCTAssertEqual(empty.theme.id, EditorTheme.daylight.id)
        XCTAssertTrue(empty.theme.isDark)

        var custom = EditorTheme.parchment
        custom.typography.maxColumnWidth = 840
        let encodedTheme = try JSONEncoder().encode(custom)
        defaults.set(encodedTheme, forKey: FolioPreferenceKeys.activeThemeData)
        defaults.set(EditorAppearanceMode.system.rawValue, forKey: FolioPreferenceKeys.appearanceMode)
        defaults.set(EditorTextAlignment.justified.rawValue, forKey: FolioPreferenceKeys.textAlignment)
        defaults.set(TableLayoutMode.pageWidth.rawValue, forKey: FolioPreferenceKeys.tableLayoutMode)

        let systemDark = FolioPreviewPreferences.load(from: defaults, systemIsDark: true)
        XCTAssertEqual(systemDark.theme.id, "Parchment")
        XCTAssertTrue(systemDark.theme.isDark)
        XCTAssertEqual(systemDark.typography.maxColumnWidth, 840)
        XCTAssertEqual(systemDark.textAlignment, .justified)
        XCTAssertEqual(systemDark.tableLayoutMode, .pageWidth)

        defaults.set(EditorAppearanceMode.light.rawValue, forKey: FolioPreferenceKeys.appearanceMode)
        let forcedLight = FolioPreviewPreferences.load(from: defaults, systemIsDark: true)
        XCTAssertFalse(forcedLight.theme.isDark)

        defaults.set(EditorAppearanceMode.dark.rawValue, forKey: FolioPreferenceKeys.appearanceMode)
        let forcedDark = FolioPreviewPreferences.load(from: defaults, systemIsDark: false)
        XCTAssertTrue(forcedDark.theme.isDark)
    }

    // MARK: - Document Loading & PreviewViewController Smoke Tests

    @MainActor
    func testPreviewViewControllerRendersMarkdownLaTeXTextBundleAndInvalidGDoc() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folio-ql-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mdURL = tempDir.appendingPathComponent("sample.md")
        try "# Heading\n\nBody text with **bold** and $x^2$.\n".write(to: mdURL, atomically: true, encoding: .utf8)

        let texURL = tempDir.appendingPathComponent("sample.tex")
        try "\\documentclass{article}\n\\begin{document}\n\\section{Intro}\nHello.\n\\end{document}\n".write(
            to: texURL,
            atomically: true,
            encoding: .utf8
        )

        let bundleURL = tempDir.appendingPathComponent("note.textbundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        let bundleTextURL = bundleURL.appendingPathComponent("text.md")
        try "# Bundle Note\n\nInside bundle.\n".write(to: bundleTextURL, atomically: true, encoding: .utf8)

        let badGdocURL = tempDir.appendingPathComponent("broken.gdoc")
        try "not valid json".write(to: badGdocURL, atomically: true, encoding: .utf8)

        let controller = PreviewViewController()

        for fileURL in [mdURL, texURL, bundleURL] {
            let expectation = expectation(description: "preview-\(fileURL.lastPathComponent)")
            controller.preparePreviewOfFile(at: fileURL) { error in
                XCTAssertNil(error)
                expectation.fulfill()
            }
            wait(for: [expectation], timeout: 5.0)

            let scrollView = controller.view.subviews.compactMap { $0 as? NSScrollView }.first
            XCTAssertNotNil(scrollView, "expected NSScrollView for \(fileURL.lastPathComponent)")
            let textView = scrollView?.documentView as? HybridMarkdownTextView
            XCTAssertNotNil(textView, "expected HybridMarkdownTextView for \(fileURL.lastPathComponent)")
            XCTAssertEqual(textView?.isEditable, false)
            XCTAssertFalse(textView?.lineDecorations.isEmpty ?? true)
        }

        let gdocExpectation = expectation(description: "preview-invalid-gdoc")
        controller.preparePreviewOfFile(at: badGdocURL) { error in
            XCTAssertNil(error)
            gdocExpectation.fulfill()
        }
        wait(for: [gdocExpectation], timeout: 5.0)
        XCTAssertTrue(controller.view.subviews.contains { $0 is NSTextField })
    }

    // MARK: - Google Drive OAuth, PKCE, Store & PDF Export

    func testParseGoogleCredentialsJSON() throws {
        let wrapped = Data(
            #"{"installed":{"client_id":"123.apps.googleusercontent.com","client_secret":"sec-1"}}"#.utf8
        )
        let parsedWrapped = try GoogleDriveOAuthClientConfig.parseGoogleCredentialsJSON(wrapped)
        XCTAssertEqual(parsedWrapped.clientID, "123.apps.googleusercontent.com")
        XCTAssertEqual(parsedWrapped.clientSecret, "sec-1")

        let flat = Data(#"{"client_id":"456.apps.googleusercontent.com"}"#.utf8)
        let parsedFlat = try GoogleDriveOAuthClientConfig.parseGoogleCredentialsJSON(flat)
        XCTAssertEqual(parsedFlat.clientID, "456.apps.googleusercontent.com")
        XCTAssertEqual(parsedFlat.clientSecret, "")

        let emptyID = Data(#"{"installed":{"client_id":"   "}}"#.utf8)
        XCTAssertThrowsError(try GoogleDriveOAuthClientConfig.parseGoogleCredentialsJSON(emptyID)) { error in
            XCTAssertEqual(error as? GoogleDriveAuthError, .invalidClientConfig)
        }
    }

    func testPKCEChallengeRFC7636VectorAndAuthorizationURL() throws {
        // RFC 7636 Appendix B test vector
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        XCTAssertEqual(
            GoogleDriveOAuth.pkceChallenge(for: verifier),
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        )

        let pair = GoogleDriveOAuth.makePKCEPair()
        XCTAssertEqual(pair.challenge, GoogleDriveOAuth.pkceChallenge(for: pair.verifier))
        XCTAssertFalse(pair.verifier.contains("="))

        let url = try GoogleDriveOAuth.authorizationURL(
            clientID: "client-1",
            redirectURI: "http://127.0.0.1:54321/oauth2/callback",
            state: "state-xyz",
            codeChallenge: pair.challenge
        )
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(items["client_id"], "client-1")
        XCTAssertEqual(items["redirect_uri"], "http://127.0.0.1:54321/oauth2/callback")
        XCTAssertEqual(items["response_type"], "code")
        XCTAssertEqual(items["code_challenge"], pair.challenge)
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["access_type"], "offline")
    }

    func testGoogleDriveAuthStorePersistenceAndPermissions() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folio-auth-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = GoogleDriveAuthStore(
            sessionFileURL: dir.appendingPathComponent("google-drive-auth.json"),
            clientConfigFileURL: dir.appendingPathComponent("google-drive-client.json")
        )
        XCTAssertNil(store.loadSession())
        XCTAssertNil(store.loadClientConfig())

        let config = GoogleDriveOAuthClientConfig(clientID: "cid", clientSecret: "csec")
        try store.saveClientConfig(config)
        XCTAssertEqual(store.loadClientConfig(), config)

        let session = GoogleDriveOAuthSession(
            clientID: "cid",
            clientSecret: "csec",
            accessToken: "acc",
            refreshToken: "ref",
            expiresAt: Date(timeIntervalSince1970: 2_000_000_000),
            accountEmail: "user@example.com"
        )
        try store.saveSession(session)
        XCTAssertEqual(store.loadSession(), session)

        let attrs = try FileManager.default.attributesOfItem(atPath: store.sessionFileURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        try store.clearSession()
        XCTAssertNil(store.loadSession())
    }

    func testParseShortcutSupportsPDFExportFlags() throws {
        let doc = try GoogleDrivePreviewTarget.parseShortcut(
            from: Data(#"{"doc_id":"abc123","resource_key":"rk1"}"#.utf8),
            fileExtension: "gdoc"
        )
        XCTAssertTrue(doc.supportsPDFExport)
        XCTAssertEqual(doc.docID, "abc123")
        XCTAssertEqual(doc.resourceKey, "rk1")

        let form = try GoogleDrivePreviewTarget.parseShortcut(
            from: Data(#"{"doc_id":"abc123"}"#.utf8),
            fileExtension: "gform"
        )
        XCTAssertFalse(form.supportsPDFExport)
    }

    func testValidAccessTokenRefreshAndPDFExportWithStubbedSession() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folio-oauth-http-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = GoogleDriveAuthStore(
            sessionFileURL: dir.appendingPathComponent("google-drive-auth.json"),
            clientConfigFileURL: dir.appendingPathComponent("google-drive-client.json")
        )
        let expiredSession = GoogleDriveOAuthSession(
            clientID: "cid",
            clientSecret: "csec",
            accessToken: "old-token",
            refreshToken: "refresh-1",
            expiresAt: Date.distantPast,
            accountEmail: "user@example.com"
        )
        try store.saveSession(expiredSession)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let stubSession = URLSession(configuration: cfg)
        defer { StubURLProtocol.setHandler(nil) }

        StubURLProtocol.setHandler { request in
            let url = request.url!
            if url.host == "oauth2.googleapis.com" {
                let body = Data(#"{"access_token":"fresh-token","expires_in":3600}"#.utf8)
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, body)
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fresh-token")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Goog-Drive-Resource-Keys"), "doc1/rk1")
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data("%PDF-1.4\n%%EOF\n".utf8))
        }

        let token = try await GoogleDriveOAuth.validAccessToken(store: store, urlSession: stubSession)
        XCTAssertEqual(token, "fresh-token")
        XCTAssertEqual(store.loadSession()?.accessToken, "fresh-token")

        let pdfData = try await GoogleDriveOAuth.exportPDF(
            docID: "doc1",
            resourceKey: "rk1",
            accessToken: token,
            urlSession: stubSession
        )
        XCTAssertTrue(pdfData.starts(with: Data("%PDF".utf8)))

        StubURLProtocol.setHandler { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
            return (resp, Data(#"{"error":"invalid_grant"}"#.utf8))
        }
        do {
            _ = try await GoogleDriveOAuth.validAccessToken(store: store, forceRefresh: true, urlSession: stubSession)
            XCTFail("Expected sessionExpired")
        } catch let error as GoogleDriveAuthError {
            XCTAssertEqual(error, .sessionExpired)
        }
    }

    func testCustomHTTPTransportTokenRefreshAndPDFExport() async throws {
        struct StubTransport: GoogleDriveHTTPTransport {
            func send(_ request: URLRequest) async throws -> (Data, Int) {
                if request.url?.host == "oauth2.googleapis.com" {
                    return (Data(#"{"access_token":"wk-token","expires_in":3600}"#.utf8), 200)
                }
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer wk-token")
                return (Data("%PDF-1.7\n%%EOF\n".utf8), 200)
            }
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folio-oauth-transport-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = GoogleDriveAuthStore(
            sessionFileURL: dir.appendingPathComponent("google-drive-auth.json"),
            clientConfigFileURL: dir.appendingPathComponent("google-drive-client.json")
        )
        try store.saveSession(
            GoogleDriveOAuthSession(
                clientID: "cid",
                clientSecret: "csec",
                accessToken: "stale",
                refreshToken: "ref-1",
                expiresAt: Date.distantPast
            )
        )

        let transport = StubTransport()
        let token = try await GoogleDriveOAuth.validAccessToken(store: store, transport: transport)
        XCTAssertEqual(token, "wk-token")
        let pdf = try await GoogleDriveOAuth.exportPDF(
            docID: "doc-wk",
            resourceKey: nil,
            accessToken: token,
            transport: transport
        )
        XCTAssertTrue(pdf.starts(with: Data("%PDF-1.7".utf8)))
    }
}
