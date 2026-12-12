import AppKit
import Foundation

/// Layout geometry for a rendered carousel card, shared between drawing and hit-testing.
struct CarouselCardGeometry {
    let cardRect: NSRect
    let headerRect: NSRect
    let contentRect: NSRect
    let footerRect: NSRect
    let prevButtonRect: NSRect?
    let nextButtonRect: NSRect?
    let expandButtonRect: NSRect?
    let dotRects: [NSRect]
    let slideCount: Int
    let activeIndex: Int
}

extension HybridMarkdownTextView {
    private static let carouselChevronLeft: NSImage? = {
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        return NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Previous slide")?
            .withSymbolConfiguration(config)
    }()

    private static let carouselChevronRight: NSImage? = {
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        return NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Next slide")?
            .withSymbolConfiguration(config)
    }()

    /// Stable key for persisting a carousel's active slide index across restyles.
    static func carouselStateKey(for slides: [String]) -> Int {
        var hasher = Hasher()
        hasher.combine(slides.count)
        for slide in slides {
            hasher.combine(slide)
        }
        return hasher.finalize()
    }

    public func activeCarouselSlideIndex(for slides: [String]) -> Int {
        guard !slides.isEmpty else { return 0 }
        let key = Self.carouselStateKey(for: slides)
        let stored = carouselActiveSlideIndices[key] ?? 0
        return max(0, min(stored, slides.count - 1))
    }

    public func setActiveCarouselSlideIndex(_ index: Int, for slides: [String]) {
        guard !slides.isEmpty else { return }
        let normalized = ((index % slides.count) + slides.count) % slides.count
        let key = Self.carouselStateKey(for: slides)
        carouselActiveSlideIndices[key] = normalized
        needsDisplay = true
    }

    func carouselCardGeometry(
        for fullBlockRange: NSRange,
        slides: [String],
        baseDirectoryURL: URL?
    ) -> CarouselCardGeometry? {
        guard !slides.isEmpty, let cardRect = diagramCardRect(for: fullBlockRange) else { return nil }
        let activeIndex = activeCarouselSlideIndex(for: slides)
        let activeSlide = CarouselSlideParser.parseSlide(slides[activeIndex])

        let headerHeight: CGFloat = 28.0
        let footerHeight: CGFloat = slides.count > 1 ? 34.0 : 0.0
        let headerRect = NSRect(x: cardRect.minX, y: cardRect.minY, width: cardRect.width, height: headerHeight)
        let footerRect = NSRect(x: cardRect.minX, y: cardRect.maxY - footerHeight, width: cardRect.width, height: footerHeight)
        let contentTop = headerRect.maxY
        let contentBottom = footerRect.minY
        let contentRect = NSRect(
            x: cardRect.minX + 1.0,
            y: contentTop,
            width: max(20.0, cardRect.width - 2.0),
            height: max(20.0, contentBottom - contentTop)
        )

        let hasExpandableImage = carouselExpandableImage(for: activeSlide, baseDirectoryURL: baseDirectoryURL) != nil
        let expandButtonRect: NSRect? =
            hasExpandableImage
            ? NSRect(x: cardRect.maxX - 28.0, y: headerRect.midY - 9.0, width: 18.0, height: 18.0)
            : nil

        let prevButtonRect: NSRect?
        let nextButtonRect: NSRect?
        var dotRects: [NSRect] = []

        if slides.count > 1 {
            let btnW: CGFloat = 28.0
            let btnH: CGFloat = 22.0
            let btnY = footerRect.midY - btnH * 0.5
            prevButtonRect = NSRect(x: cardRect.minX + 12.0, y: btnY, width: btnW, height: btnH)
            nextButtonRect = NSRect(x: cardRect.maxX - 12.0 - btnW, y: btnY, width: btnW, height: btnH)

            if slides.count <= 12 {
                let dotSize: CGFloat = 7.0
                let dotSpacing: CGFloat = 10.0
                let totalW = CGFloat(slides.count) * dotSize + CGFloat(slides.count - 1) * dotSpacing
                let startX = footerRect.midX - totalW * 0.5
                let dotY = footerRect.midY - dotSize * 0.5
                dotRects.reserveCapacity(slides.count)
                for idx in 0..<slides.count {
                    let x = startX + CGFloat(idx) * (dotSize + dotSpacing)
                    dotRects.append(NSRect(x: x, y: dotY, width: dotSize, height: dotSize))
                }
            }
        } else {
            prevButtonRect = nil
            nextButtonRect = nil
        }

        return CarouselCardGeometry(
            cardRect: cardRect,
            headerRect: headerRect,
            contentRect: contentRect,
            footerRect: footerRect,
            prevButtonRect: prevButtonRect,
            nextButtonRect: nextButtonRect,
            expandButtonRect: expandButtonRect,
            dotRects: dotRects,
            slideCount: slides.count,
            activeIndex: activeIndex
        )
    }

    // MARK: - Drawing

    func drawCarouselBlockCard(
        slides: [String],
        fullBlockRange: NSRange,
        baseDirectoryURL: URL?,
        dimFactor: CGFloat
    ) {
        guard let geo = carouselCardGeometry(for: fullBlockRange, slides: slides, baseDirectoryURL: baseDirectoryURL) else {
            return
        }

        let cardPath = NSBezierPath(roundedRect: geo.cardRect, xRadius: 8.0, yRadius: 8.0)
        currentTheme.codeBackgroundNSColor.withAlphaComponent(dimFactor).setFill()
        cardPath.fill()

        let borderColor =
            currentTheme.isDark
            ? NSColor.white.withAlphaComponent(0.11 * dimFactor)
            : NSColor.black.withAlphaComponent(0.09 * dimFactor)
        borderColor.setStroke()
        let strokePath = NSBezierPath(roundedRect: geo.cardRect.insetBy(dx: 0.5, dy: 0.5), xRadius: 8.0, yRadius: 8.0)
        strokePath.lineWidth = 1.0
        strokePath.stroke()

        drawCarouselHeader(geo: geo, dimFactor: dimFactor)

        let activeSlide = CarouselSlideParser.parseSlide(slides[geo.activeIndex])
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: geo.cardRect.insetBy(dx: 1.0, dy: 1.0), xRadius: 7.0, yRadius: 7.0).addClip()
        drawCarouselSlideContent(activeSlide, in: geo.contentRect, baseDirectoryURL: baseDirectoryURL, dimFactor: dimFactor)
        NSGraphicsContext.restoreGraphicsState()

        if geo.slideCount > 1 {
            drawCarouselFooter(geo: geo, dimFactor: dimFactor)
        }
    }

    private func drawCarouselHeader(geo: CarouselCardGeometry, dimFactor: CGFloat) {
        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 9.5, weight: .semibold),
            .foregroundColor: currentTheme.secondaryTextNSColor.withAlphaComponent(0.85 * dimFactor)
        ]
        let title = (geo.slideCount > 1 ? "CAROUSEL  \(geo.activeIndex + 1) / \(geo.slideCount)" : "CAROUSEL") as NSString
        let size = title.size(withAttributes: badgeAttrs)
        title.draw(
            at: NSPoint(x: geo.headerRect.minX + 12.0, y: geo.headerRect.midY - size.height * 0.5),
            withAttributes: badgeAttrs
        )

        if let expandRect = geo.expandButtonRect {
            drawCarouselSymbolButton(
                symbolName: "arrow.up.left.and.arrow.down.right",
                pointSize: 9.5,
                in: expandRect,
                dimFactor: dimFactor
            )
        }

        let dividerColor =
            currentTheme.isDark
            ? NSColor.white.withAlphaComponent(0.07 * dimFactor)
            : NSColor.black.withAlphaComponent(0.06 * dimFactor)
        dividerColor.setFill()
        NSRect(x: geo.cardRect.minX + 1.0, y: geo.headerRect.maxY - 0.5, width: geo.cardRect.width - 2.0, height: 1.0).fill()
    }

    private func drawCarouselFooter(geo: CarouselCardGeometry, dimFactor: CGFloat) {
        let dividerColor =
            currentTheme.isDark
            ? NSColor.white.withAlphaComponent(0.07 * dimFactor)
            : NSColor.black.withAlphaComponent(0.06 * dimFactor)
        dividerColor.setFill()
        NSRect(x: geo.cardRect.minX + 1.0, y: geo.footerRect.minY, width: geo.cardRect.width - 2.0, height: 1.0).fill()

        if let prevRect = geo.prevButtonRect {
            drawCarouselNavButton(image: Self.carouselChevronLeft, in: prevRect, dimFactor: dimFactor)
        }
        if let nextRect = geo.nextButtonRect {
            drawCarouselNavButton(image: Self.carouselChevronRight, in: nextRect, dimFactor: dimFactor)
        }

        if !geo.dotRects.isEmpty {
            for (idx, dotRect) in geo.dotRects.enumerated() {
                if idx == geo.activeIndex {
                    currentTheme.linkNSColor.withAlphaComponent(0.95 * dimFactor).setFill()
                } else {
                    currentTheme.secondaryTextNSColor.withAlphaComponent(0.32 * dimFactor).setFill()
                }
                NSBezierPath(ovalIn: dotRect).fill()
            }
        } else {
            let label = "Slide \(geo.activeIndex + 1) of \(geo.slideCount)" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: currentTheme.secondaryTextNSColor.withAlphaComponent(0.85 * dimFactor)
            ]
            let size = label.size(withAttributes: attrs)
            label.draw(
                at: NSPoint(x: geo.footerRect.midX - size.width * 0.5, y: geo.footerRect.midY - size.height * 0.5),
                withAttributes: attrs
            )
        }
    }

    private func drawCarouselNavButton(image: NSImage?, in rect: NSRect, dimFactor: CGFloat) {
        let fill =
            currentTheme.isDark
            ? NSColor.white.withAlphaComponent(0.08 * dimFactor)
            : NSColor.black.withAlphaComponent(0.06 * dimFactor)
        fill.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 5.0, yRadius: 5.0).fill()

        guard let image else { return }
        let tint = currentTheme.textNSColor.withAlphaComponent(0.85 * dimFactor)
        drawTintedSymbol(image, tint: tint, centeredIn: rect)
    }

    private func drawCarouselSymbolButton(symbolName: String, pointSize: CGFloat, in rect: NSRect, dimFactor: CGFloat) {
        currentTheme.secondaryTextNSColor.withAlphaComponent(0.10 * dimFactor).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 4.0, yRadius: 4.0).fill()
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?.withSymbolConfiguration(config) else {
            return
        }
        let tint = currentTheme.secondaryTextNSColor.withAlphaComponent(0.9 * dimFactor)
        drawTintedSymbol(symbol, tint: tint, centeredIn: rect)
    }

    private func drawTintedSymbol(_ symbol: NSImage, tint: NSColor, centeredIn rect: NSRect) {
        let size = symbol.size
        guard size.width > 0, size.height > 0 else { return }
        let tinted = NSImage(size: size, flipped: false) { drawRect in
            symbol.draw(in: drawRect)
            tint.set()
            drawRect.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(
            in: NSRect(x: rect.midX - size.width * 0.5, y: rect.midY - size.height * 0.5, width: size.width, height: size.height),
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0,
            respectFlipped: true,
            hints: nil
        )
    }

    private func drawCarouselSlideContent(
        _ slide: CarouselSlideContent,
        in rect: NSRect,
        baseDirectoryURL: URL?,
        dimFactor: CGFloat
    ) {
        switch slide {
        case let .image(url, alt, caption):
            drawCarouselImageSlide(url: url, alt: alt, caption: caption, in: rect, baseDirectoryURL: baseDirectoryURL, dimFactor: dimFactor)
        case let .mermaid(source):
            let key = DiagramImageRenderer.Key(kind: .mermaid(isDark: currentTheme.isDark), source: source)
            drawCarouselDiagramSlide(key: key, in: rect, dimFactor: dimFactor)
        case let .svg(source):
            let key = DiagramImageRenderer.Key(kind: .svg, source: source)
            drawCarouselDiagramSlide(key: key, in: rect, dimFactor: dimFactor)
        case let .code(language, code):
            drawCarouselCodeSlide(language: language, code: code, in: rect, dimFactor: dimFactor)
        case let .markdown(source):
            drawCarouselMarkdownSlide(source: source, in: rect, dimFactor: dimFactor)
        }
    }

    private func drawCarouselImageSlide(
        url: String,
        alt: String,
        caption: String?,
        in rect: NSRect,
        baseDirectoryURL: URL?,
        dimFactor: CGFloat
    ) {
        let hasCaption = caption.map { !$0.isEmpty } ?? false
        let captionHeight: CGFloat = hasCaption ? 22.0 : 0.0
        let imageArea = NSRect(
            x: rect.minX,
            y: rect.minY,
            width: rect.width,
            height: max(20.0, rect.height - captionHeight)
        )

        if let img = FolioMediaImageCache.shared.image(for: url, baseDirectoryURL: baseDirectoryURL, isDark: currentTheme.isDark),
            img.size.width > 0, img.size.height > 0
        {
            let scale = min(1.5, min(imageArea.width / img.size.width, imageArea.height / img.size.height))
            let drawW = round(img.size.width * scale)
            let drawH = round(img.size.height * scale)
            let drawRect = NSRect(
                x: round(imageArea.midX - drawW * 0.5),
                y: round(imageArea.midY - drawH * 0.5),
                width: drawW,
                height: drawH
            )
            DiagramImageRenderer.drawCached(img, in: drawRect, fraction: dimFactor)
        } else {
            let placeholder = FolioMediaImageCache.shared.placeholderInfo(
                for: url,
                alt: alt,
                baseDirectoryURL: baseDirectoryURL,
                isDark: currentTheme.isDark
            )
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                .foregroundColor: currentTheme.textNSColor.withAlphaComponent(0.85 * dimFactor)
            ]
            let subAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11.0, weight: .regular),
                .foregroundColor: currentTheme.secondaryTextNSColor.withAlphaComponent(0.8 * dimFactor)
            ]
            let titleStr = placeholder.titleText as NSString
            let subStr = placeholder.subtitleText as NSString
            let titleSize = titleStr.size(withAttributes: titleAttrs)
            let subSize = subStr.size(withAttributes: subAttrs)
            let totalH = titleSize.height + 4.0 + subSize.height
            let topY = imageArea.midY - totalH * 0.5
            titleStr.draw(
                in: NSRect(x: imageArea.minX + 12.0, y: topY, width: imageArea.width - 24.0, height: titleSize.height + 2.0),
                withAttributes: titleAttrs
            )
            subStr.draw(
                in: NSRect(x: imageArea.minX + 12.0, y: topY + titleSize.height + 4.0, width: imageArea.width - 24.0, height: subSize.height + 2.0),
                withAttributes: subAttrs
            )
        }

        if let caption, !caption.isEmpty {
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            para.lineBreakMode = .byTruncatingTail
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: currentTheme.secondaryTextNSColor.withAlphaComponent(0.9 * dimFactor),
                .paragraphStyle: para
            ]
            let captionRect = NSRect(x: rect.minX + 8.0, y: imageArea.maxY + 4.0, width: max(20.0, rect.width - 16.0), height: 18.0)
            (caption as NSString).draw(in: captionRect, withAttributes: attrs)
        }
    }

    private func drawCarouselDiagramSlide(key: DiagramImageRenderer.Key, in rect: NSRect, dimFactor: CGFloat) {
        if let img = DiagramImageRenderer.shared.image(for: key, prioritize: true),
            img.size.width > 0, img.size.height > 0
        {
            let scale = min(1.5, min(rect.width / img.size.width, rect.height / img.size.height))
            let drawW = round(img.size.width * scale)
            let drawH = round(img.size.height * scale)
            let drawRect = NSRect(
                x: round(rect.midX - drawW * 0.5),
                y: round(rect.midY - drawH * 0.5),
                width: drawW,
                height: drawH
            )
            DiagramImageRenderer.drawCached(img, in: drawRect, fraction: dimFactor)
        } else {
            drawDiagramPlaceholder(in: rect, key: key, dimFactor: dimFactor)
        }
    }

    private func drawCarouselCodeSlide(language: String, code: String, in rect: NSRect, dimFactor: CGFloat) {
        if !language.isEmpty {
            let langAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 9.5, weight: .semibold),
                .foregroundColor: currentTheme.secondaryTextNSColor.withAlphaComponent(0.8 * dimFactor)
            ]
            let langStr = language.uppercased() as NSString
            let langSize = langStr.size(withAttributes: langAttrs)
            langStr.draw(
                at: NSPoint(x: rect.maxX - langSize.width - 12.0, y: rect.minY + 8.0),
                withAttributes: langAttrs
            )
        }

        let fontSize = max(11.0, currentTheme.baseFontSize * typographySettings.fontSizeScale * 0.88)
        let para = NSMutableParagraphStyle()
        para.lineHeightMultiple = 1.35
        let codeAttrs: [NSAttributedString.Key: Any] = [
            .font: currentTheme.codeFont(size: fontSize),
            .foregroundColor: currentTheme.textNSColor.withAlphaComponent(0.95 * dimFactor),
            .paragraphStyle: para
        ]
        let textRect = rect.insetBy(dx: 14.0, dy: 10.0)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: textRect).addClip()
        (code as NSString).draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: codeAttrs)
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawCarouselMarkdownSlide(source: String, in rect: NSRect, dimFactor: CGFloat) {
        let attributed = buildCarouselMarkdownAttributedString(source: source, dimFactor: dimFactor)
        let textRect = rect.insetBy(dx: 14.0, dy: 10.0)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: textRect).addClip()
        attributed.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        NSGraphicsContext.restoreGraphicsState()
    }

    private func buildCarouselMarkdownAttributedString(source: String, dimFactor: CGFloat) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let baseSize = max(12.0, currentTheme.baseFontSize * typographySettings.fontSizeScale * 0.94)
        let bodyFont = currentTheme.bodyFont(size: baseSize)
        let boldFont = NSFontManager.shared.convert(bodyFont, toHaveTrait: .boldFontMask)
        let italicFont = NSFontManager.shared.convert(bodyFont, toHaveTrait: .italicFontMask)
        let codeFont = currentTheme.codeFont(size: baseSize * 0.9)
        let textColor = currentTheme.textNSColor.withAlphaComponent(dimFactor)
        let headingColor = currentTheme.headingNSColor.withAlphaComponent(dimFactor)
        let secondaryColor = currentTheme.secondaryTextNSColor.withAlphaComponent(dimFactor)

        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var inCodeFence = false

        for (idx, line) in lines.enumerated() {
            if idx > 0 {
                result.append(NSAttributedString(string: "\n"))
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inCodeFence.toggle()
                continue
            }
            if inCodeFence {
                let para = NSMutableParagraphStyle()
                para.headIndent = 10.0
                para.firstLineHeadIndent = 10.0
                para.lineHeightMultiple = 1.25
                result.append(
                    NSAttributedString(
                        string: line,
                        attributes: [
                            .font: codeFont,
                            .foregroundColor: textColor,
                            .paragraphStyle: para
                        ]
                    ))
                continue
            }

            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix(while: { $0 == "#" })
                if hashes.count <= 6 && trimmed.dropFirst(hashes.count).first == " " {
                    let headingText = String(trimmed.dropFirst(hashes.count + 1))
                    let scale: CGFloat = hashes.count == 1 ? 1.3 : (hashes.count == 2 ? 1.18 : 1.08)
                    let hFont = NSFontManager.shared.convert(currentTheme.bodyFont(size: baseSize * scale), toHaveTrait: .boldFontMask)
                    let para = NSMutableParagraphStyle()
                    para.paragraphSpacing = 4.0
                    result.append(
                        NSAttributedString(
                            string: headingText,
                            attributes: [
                                .font: hFont,
                                .foregroundColor: headingColor,
                                .paragraphStyle: para
                            ]
                        ))
                    continue
                }
            }

            var displayLine = line
            let para = NSMutableParagraphStyle()
            para.lineHeightMultiple = 1.35
            var lineColor = textColor
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                displayLine = "• " + String(trimmed.dropFirst(2))
                para.headIndent = 14.0
                para.firstLineHeadIndent = 4.0
            } else if trimmed.hasPrefix("> ") {
                displayLine = String(trimmed.dropFirst(2))
                para.headIndent = 14.0
                para.firstLineHeadIndent = 14.0
                lineColor = secondaryColor
            }

            appendInlineFormattedMarkdown(
                displayLine,
                to: result,
                bodyFont: bodyFont,
                boldFont: boldFont,
                italicFont: italicFont,
                codeFont: codeFont,
                textColor: lineColor,
                codeBackground: currentTheme.isDark
                    ? NSColor.white.withAlphaComponent(0.08 * dimFactor)
                    : NSColor.black.withAlphaComponent(0.06 * dimFactor),
                paragraphStyle: para
            )
        }
        return result
    }

    private func appendInlineFormattedMarkdown(
        _ line: String,
        to target: NSMutableAttributedString,
        bodyFont: NSFont,
        boldFont: NSFont,
        italicFont: NSFont,
        codeFont: NSFont,
        textColor: NSColor,
        codeBackground: NSColor,
        paragraphStyle: NSParagraphStyle
    ) {
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: bodyFont,
            .foregroundColor: textColor,
            .paragraphStyle: paragraphStyle
        ]
        var cursor = line.startIndex
        while cursor < line.endIndex {
            if line[cursor] == "`",
                let close = line[line.index(after: cursor)...].firstIndex(of: "`")
            {
                let content = String(line[line.index(after: cursor)..<close])
                var attrs = baseAttrs
                attrs[.font] = codeFont
                attrs[.backgroundColor] = codeBackground
                target.append(NSAttributedString(string: content, attributes: attrs))
                cursor = line.index(after: close)
                continue
            }
            if line[cursor...].hasPrefix("**") {
                let afterOpen = line.index(cursor, offsetBy: 2)
                if let closeRange = line[afterOpen...].range(of: "**") {
                    let content = String(line[afterOpen..<closeRange.lowerBound])
                    var attrs = baseAttrs
                    attrs[.font] = boldFont
                    target.append(NSAttributedString(string: content, attributes: attrs))
                    cursor = closeRange.upperBound
                    continue
                }
            }
            if line[cursor] == "*",
                let close = line[line.index(after: cursor)...].firstIndex(of: "*")
            {
                let content = String(line[line.index(after: cursor)..<close])
                var attrs = baseAttrs
                attrs[.font] = italicFont
                target.append(NSAttributedString(string: content, attributes: attrs))
                cursor = line.index(after: close)
                continue
            }
            let nextSpecial = line[line.index(after: cursor)...].firstIndex(where: { $0 == "`" || $0 == "*" }) ?? line.endIndex
            target.append(NSAttributedString(string: String(line[cursor..<nextSpecial]), attributes: baseAttrs))
            cursor = nextSpecial
        }
    }

    // MARK: - Interaction

    private func carouselExpandableImage(for slide: CarouselSlideContent, baseDirectoryURL: URL?) -> (source: String, image: NSImage)? {
        switch slide {
        case let .image(url, _, _):
            guard let img = FolioMediaImageCache.shared.image(for: url, baseDirectoryURL: baseDirectoryURL, isDark: currentTheme.isDark) else {
                return nil
            }
            return (url, img)
        case let .mermaid(source):
            let key = DiagramImageRenderer.Key(kind: .mermaid(isDark: currentTheme.isDark), source: source)
            guard let img = DiagramImageRenderer.shared.image(for: key) else { return nil }
            return (source, img)
        case let .svg(source):
            let key = DiagramImageRenderer.Key(kind: .svg, source: source)
            guard let img = DiagramImageRenderer.shared.image(for: key) else { return nil }
            return (source, img)
        case .code, .markdown:
            return nil
        }
    }

    /// Handles clicks on carousel navigation controls (prev/next/dots/expand).
    /// Returns `false` when the click is outside controls so normal mouseDown reveals raw source.
    @discardableResult
    func handleCarouselClickIfNeeded(at point: NSPoint) -> Bool {
        guard !isSourceCodeMode else { return false }
        let probeRect = NSRect(x: point.x - 16.0, y: point.y - 16.0, width: 32.0, height: 32.0)
        let visibleChars = visibleDecorationCharacterRange(for: probeRect, margin: 64.0)

        for dec in lineDecorations {
            guard case let .carouselBlockRendered(slides, fullBlockRange, baseDirectoryURL, _) = dec.kind else {
                continue
            }
            if let visibleChars, !Self.decorationSpan(fullBlockRange, touches: visibleChars) {
                continue
            }
            guard let geo = carouselCardGeometry(for: fullBlockRange, slides: slides, baseDirectoryURL: baseDirectoryURL),
                geo.cardRect.contains(point)
            else {
                continue
            }

            if let prevRect = geo.prevButtonRect, prevRect.insetBy(dx: -4.0, dy: -4.0).contains(point) {
                setActiveCarouselSlideIndex(geo.activeIndex - 1, for: slides)
                return true
            }
            if let nextRect = geo.nextButtonRect, nextRect.insetBy(dx: -4.0, dy: -4.0).contains(point) {
                setActiveCarouselSlideIndex(geo.activeIndex + 1, for: slides)
                return true
            }
            for (idx, dotRect) in geo.dotRects.enumerated() {
                if dotRect.insetBy(dx: -4.0, dy: -6.0).contains(point) {
                    setActiveCarouselSlideIndex(idx, for: slides)
                    return true
                }
            }
            if let expandRect = geo.expandButtonRect, expandRect.insetBy(dx: -4.0, dy: -4.0).contains(point) {
                let activeSlide = CarouselSlideParser.parseSlide(slides[geo.activeIndex])
                if let expanded = carouselExpandableImage(for: activeSlide, baseDirectoryURL: baseDirectoryURL) {
                    workspaceViewModel?.expandedDiagram = ExpandedDiagram(source: expanded.source, image: expanded.image)
                    return true
                }
            }
            return false
        }
        return false
    }

    func carouselHoverInfo(at point: NSPoint) -> (isInteractive: Bool, tooltip: String?)? {
        guard !isSourceCodeMode else { return nil }
        let probeRect = NSRect(x: point.x - 16.0, y: point.y - 16.0, width: 32.0, height: 32.0)
        let visibleChars = visibleDecorationCharacterRange(for: probeRect, margin: 64.0)

        for dec in lineDecorations {
            guard case let .carouselBlockRendered(slides, fullBlockRange, baseDirectoryURL, _) = dec.kind else {
                continue
            }
            if let visibleChars, !Self.decorationSpan(fullBlockRange, touches: visibleChars) {
                continue
            }
            guard let geo = carouselCardGeometry(for: fullBlockRange, slides: slides, baseDirectoryURL: baseDirectoryURL),
                geo.cardRect.contains(point)
            else {
                continue
            }
            if let prevRect = geo.prevButtonRect, prevRect.insetBy(dx: -4.0, dy: -4.0).contains(point) {
                return (true, "Previous slide")
            }
            if let nextRect = geo.nextButtonRect, nextRect.insetBy(dx: -4.0, dy: -4.0).contains(point) {
                return (true, "Next slide")
            }
            for (idx, dotRect) in geo.dotRects.enumerated() {
                if dotRect.insetBy(dx: -4.0, dy: -6.0).contains(point) {
                    return (true, "Slide \(idx + 1) of \(geo.slideCount)")
                }
            }
            if let expandRect = geo.expandButtonRect, expandRect.insetBy(dx: -4.0, dy: -4.0).contains(point) {
                return (true, "Expand slide")
            }
            return (false, "Click to edit carousel source")
        }
        return nil
    }
}
