import AppKit
import FolioEditor
import FolioModels
import FolioQuickLookLib
import XCTest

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
}
