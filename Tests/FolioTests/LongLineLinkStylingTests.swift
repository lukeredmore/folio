import AppKit
import XCTest
@testable import FolioEditor
@testable import FolioEditorTestSupport
@testable import FolioModels

/// Link styling on very long lines, such as minified JSON or a one-line backup file.
@MainActor
final class LongLineLinkStylingTests: XCTestCase {
    private func style(_ markdown: String) -> NSTextStorage {
        let storage = NSTextStorage(string: markdown)
        _ = MarkdownLiveStyler.applyStyles(
            to: storage,
            theme: .daylight,
            typography: .default,
            sourceCodeMode: false,
            focusMode: false,
            selectedRange: NSRange(location: 0, length: 0),
            containerWidth: 720
        )
        return storage
    }

    private func bareLinkLine(links: Int) -> String {
        (0..<links).map { "\"https://example.com/script/\($0).js\"," }.joined(separator: " ")
    }

    func testBareLinksOnOneLineScaleLinearly() {
        // Each link used to rescan its whole line, so a line with many links styled in quadratic time.
        let largeLine = bareLinkLine(links: 400) as NSString
        XCTAssertLessThan(largeLine.length, MarkdownLiveStyler.maxStyledLineLength, "the large input must still be styled")
        XCTAssertEqual(
            style(largeLine as String).attribute(.underlineStyle, at: largeLine.range(of: "example.com/script/399").location, effectiveRange: nil)
                as? Int,
            NSUnderlineStyle.single.rawValue)
        assertNearLinearScaling("bare links on one line", small: 100) { links in
            _ = style(bareLinkLine(links: links))
        }
    }

    func testLineOverStyledLengthKeepsBaseAttributes() {
        let longLine = bareLinkLine(links: 1000)
        XCTAssertGreaterThan((longLine as NSString).length, MarkdownLiveStyler.maxStyledLineLength)
        let markdown = longLine + "\n\nSee https://example.com/next for **more**."
        let storage = style(markdown)
        var run = NSRange()
        _ = storage.attributes(at: 0, effectiveRange: &run)
        XCTAssertGreaterThanOrEqual(run.length, (longLine as NSString).length, "the long line must be one attribute run")
        let nextLink = (markdown as NSString).range(of: "example.com/next")
        XCTAssertEqual(
            storage.attribute(.underlineStyle, at: nextLink.location, effectiveRange: nil) as? Int, NSUnderlineStyle.single.rawValue,
            "the line after the long line must still be styled")
    }

    func testOneLongLineStylesAndLaysOutLinearly() {
        // TextKit layout of one paragraph with many attribute runs grows faster than quadratically.
        assertNearLinearScaling("style and lay out one long line", small: 1500) { links in
            let storage = style(bareLinkLine(links: links))
            let layoutManager = NSLayoutManager()
            storage.addLayoutManager(layoutManager)
            let container = NSTextContainer(size: NSSize(width: 720, height: CGFloat.greatestFiniteMagnitude))
            layoutManager.addTextContainer(container)
            layoutManager.ensureLayout(for: container)
        }
    }

    func testMultibyteAndZWJEmojiUTF16OffsetsAlignExactly() {
        let markdown = "Cursor\n\na é 😀 日本 x\u{301} 👩‍👩‍👧 [b](c) and **bold** end"
        let storage = style(markdown)
        let ns = markdown as NSString

        let linkTokenRange = ns.range(of: "[b](c)")
        XCTAssertNotEqual(linkTokenRange.location, NSNotFound)
        let openBracketRange = NSRange(location: linkTokenRange.location, length: 1)
        let linkLabelRange = NSRange(location: linkTokenRange.location + 1, length: 1)
        let closeLinkSyntaxRange = NSRange(location: linkTokenRange.location + 2, length: 4)

        XCTAssertEqual(
            storage.attribute(MarkdownLiveStyler.collapsedTokenAttributeKey, at: openBracketRange.location, effectiveRange: nil) as? Bool,
            true
        )
        XCTAssertNil(storage.attribute(MarkdownLiveStyler.collapsedTokenAttributeKey, at: linkLabelRange.location, effectiveRange: nil))
        var effectiveUnderline = NSRange(location: NSNotFound, length: 0)
        XCTAssertEqual(
            storage.attribute(
                .underlineStyle,
                at: linkLabelRange.location,
                longestEffectiveRange: &effectiveUnderline,
                in: NSRange(location: 0, length: storage.length)
            ) as? Int,
            NSUnderlineStyle.single.rawValue
        )
        XCTAssertEqual(effectiveUnderline, linkLabelRange)
        XCTAssertEqual(
            storage.attribute(.foregroundColor, at: linkLabelRange.location, effectiveRange: nil) as? NSColor,
            EditorTheme.daylight.linkNSColor
        )
        for offset in 0..<closeLinkSyntaxRange.length {
            XCTAssertEqual(
                storage.attribute(
                    MarkdownLiveStyler.collapsedTokenAttributeKey,
                    at: closeLinkSyntaxRange.location + offset,
                    effectiveRange: nil
                ) as? Bool,
                true
            )
        }

        let boldTokenRange = ns.range(of: "**bold**")
        XCTAssertNotEqual(boldTokenRange.location, NSNotFound)
        for offset in [0, 1, 6, 7] {
            XCTAssertEqual(
                storage.attribute(
                    MarkdownLiveStyler.collapsedTokenAttributeKey,
                    at: boldTokenRange.location + offset,
                    effectiveRange: nil
                ) as? Bool,
                true
            )
        }
        for offset in 2..<6 {
            let loc = boldTokenRange.location + offset
            XCTAssertNil(storage.attribute(MarkdownLiveStyler.collapsedTokenAttributeKey, at: loc, effectiveRange: nil))
            let font = storage.attribute(.font, at: loc, effectiveRange: nil) as? NSFont
            XCTAssertNotNil(font)
            XCTAssertTrue(NSFontManager.shared.traits(of: font!).contains(.boldFontMask))
        }

        let trailingEndLoc = ns.range(of: " end").location + 1
        XCTAssertNil(storage.attribute(MarkdownLiveStyler.collapsedTokenAttributeKey, at: trailingEndLoc, effectiveRange: nil))
        let endFont = storage.attribute(.font, at: trailingEndLoc, effectiveRange: nil) as? NSFont
        XCTAssertNotNil(endFont)
        XCTAssertFalse(NSFontManager.shared.traits(of: endFont!).contains(.boldFontMask))
    }
}
