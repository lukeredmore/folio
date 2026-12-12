import AppKit
import XCTest
@testable import Folio
@testable import FolioEditor
@testable import FolioEditorTestSupport
@testable import FolioModels
@testable import FolioTestSupport
@testable import FolioWorkspace
@testable import FolioWorkspaceTestSupport

@MainActor
final class CarouselRenderingTests: XCTestCase {

    private func makeEditor(_ markdown: String, cursorLocation: Int? = nil) -> HybridMarkdownTextView {
        let storage = NSTextStorage()
        let layoutManager = WideBlockLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = WideBlockTextContainer(containerSize: NSSize(width: 700, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        let textView = HybridMarkdownTextView(frame: NSRect(x: 0, y: 0, width: 900, height: 900), textContainer: container)
        textView.textContainerInset = NSSize(width: 100, height: 20)
        textView.proseColumnWidth = 700
        textView.string = markdown
        let cursor = cursorLocation ?? (storage.string as NSString).length
        let analysis = MarkdownLiveStyler.applyStyles(
            to: storage,
            theme: .daylight,
            sourceCodeMode: false,
            focusMode: false,
            selectedRange: NSRange(location: cursor, length: 0),
            containerWidth: 700
        )
        textView.lineDecorations = analysis.decorations
        layoutManager.ensureLayout(for: container)
        return textView
    }

    func testSplitSlidesRespectsNestedCodeFences() {
        let body = """
            ![Before](/tmp/before.png)
            <!-- slide -->
            ```markdown
            <!-- slide -->
            literal separator inside code
            ```
            <!--  SLIDE  -->
            ![After](/tmp/after.png)
            """
        let slides = CarouselSlideParser.splitSlides(from: body)
        XCTAssertEqual(slides.count, 3)
        XCTAssertEqual(slides[0], "![Before](/tmp/before.png)")
        XCTAssertTrue(slides[1].contains("<!-- slide -->"))
        XCTAssertEqual(slides[2], "![After](/tmp/after.png)")
    }

    func testParseSlideClassifiesImageCodeMermaidAndMarkdown() {
        XCTAssertEqual(
            CarouselSlideParser.parseSlide("![Before — Dashboard](/Users/test/before.jpg)"),
            .image(url: "/Users/test/before.jpg", alt: "Before — Dashboard", caption: "Before — Dashboard")
        )
        XCTAssertEqual(
            CarouselSlideParser.parseSlide("```python\nprint(42)\n```"),
            .code(language: "python", code: "print(42)")
        )
        XCTAssertEqual(
            CarouselSlideParser.parseSlide("```mermaid\nflowchart LR\nA --> B\n```"),
            .mermaid(source: "flowchart LR\nA --> B")
        )
        XCTAssertEqual(
            CarouselSlideParser.parseSlide("### Walkthrough\n\n- Step **one**\n- Step `two`"),
            .markdown(source: "### Walkthrough\n\n- Step **one**\n- Step `two`")
        )
    }

    func testInactiveCarouselFenceEmitsDecorationAndRevealsWhenActive() throws {
        let markdown = """
            # Screens

            ````carousel
            ![Before](/tmp/before.jpg)
            <!-- slide -->
            ```swift
            let x = 1
            ```
            ````

            Footer paragraph.
            """

        let inactiveEditor = makeEditor(markdown)
        let carouselDec = try XCTUnwrap(
            inactiveEditor.lineDecorations.first {
                if case .carouselBlockRendered = $0.kind { return true }
                return false
            })
        guard case let .carouselBlockRendered(slides, fullBlockRange, _, _) = carouselDec.kind else {
            return XCTFail("Expected .carouselBlockRendered")
        }
        XCTAssertEqual(slides.count, 2)

        // Placing cursor inside the carousel block reveals raw fenced code lines instead of collapsing.
        let activeEditor = makeEditor(markdown, cursorLocation: fullBlockRange.location + 15)
        let hasRenderedWhileActive = activeEditor.lineDecorations.contains {
            if case .carouselBlockRendered = $0.kind { return true }
            return false
        }
        XCTAssertFalse(hasRenderedWhileActive, "Active carousel block should reveal raw markdown source for editing")
    }

    func testClickingCarouselNavigationAdvancesAndWrapsSlides() throws {
        let markdown = """
            # Comparison

            ````carousel
            ![Slide One](/tmp/one.jpg)
            <!-- slide -->
            ![Slide Two](/tmp/two.jpg)
            <!-- slide -->
            ```python
            print("Slide Three")
            ```
            ````

            Done.
            """

        let editor = makeEditor(markdown)
        let carouselInfo: ([String], NSRange, URL?) = try XCTUnwrap(
            editor.lineDecorations.compactMap { dec in
                if case let .carouselBlockRendered(slides, range, baseURL, _) = dec.kind {
                    return (slides, range, baseURL)
                }
                return nil
            }.first)
        let (slides, fullRange, baseURL) = carouselInfo

        let geo = try XCTUnwrap(editor.carouselCardGeometry(for: fullRange, slides: slides, baseDirectoryURL: baseURL))
        XCTAssertEqual(geo.activeIndex, 0)
        XCTAssertEqual(geo.dotRects.count, 3)

        let nextRect = try XCTUnwrap(geo.nextButtonRect)
        let prevRect = try XCTUnwrap(geo.prevButtonRect)

        // Click Next -> slide 1
        XCTAssertTrue(editor.handleCarouselClickIfNeeded(at: NSPoint(x: nextRect.midX, y: nextRect.midY)))
        XCTAssertEqual(editor.activeCarouselSlideIndex(for: slides), 1)

        // Click dot 2 -> slide 2
        let dot2 = geo.dotRects[2]
        XCTAssertTrue(editor.handleCarouselClickIfNeeded(at: NSPoint(x: dot2.midX, y: dot2.midY)))
        XCTAssertEqual(editor.activeCarouselSlideIndex(for: slides), 2)

        // Click Next from last slide -> wraps to slide 0
        XCTAssertTrue(editor.handleCarouselClickIfNeeded(at: NSPoint(x: nextRect.midX, y: nextRect.midY)))
        XCTAssertEqual(editor.activeCarouselSlideIndex(for: slides), 0)

        // Click Prev from slide 0 -> wraps to slide 2
        XCTAssertTrue(editor.handleCarouselClickIfNeeded(at: NSPoint(x: prevRect.midX, y: prevRect.midY)))
        XCTAssertEqual(editor.activeCarouselSlideIndex(for: slides), 2)

        // Clicking body outside controls returns false so mouseDown reveals raw source
        XCTAssertFalse(editor.handleCarouselClickIfNeeded(at: NSPoint(x: geo.contentRect.midX, y: geo.contentRect.midY)))
    }
}
