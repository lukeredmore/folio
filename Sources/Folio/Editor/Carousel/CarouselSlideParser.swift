import AppKit
import Foundation

/// Parsed representation of a single slide inside an Antigravity `carousel` fenced block.
public enum CarouselSlideContent: Equatable, Sendable {
    case image(url: String, alt: String, caption: String?)
    case code(language: String, code: String)
    case mermaid(source: String)
    case svg(source: String)
    case markdown(source: String)
}

/// Parses Antigravity `carousel` fenced code block bodies into ordered Markdown slides.
public enum CarouselSlideParser {
    private static let markdownImageLineRegex = try! NSRegularExpression(
        pattern: #"^!\[([^\]]*)\]\(\s*(?:<([^>\n]+)>|([^\s)]+))(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)$"#
    )
    private static let htmlImgRegex = try! NSRegularExpression(
        pattern: #"^<img\b[^>]*>$"#,
        options: [.caseInsensitive]
    )
    private static let htmlSrcAttrRegex = try! NSRegularExpression(
        pattern: #"\bsrc\s*=\s*(?:"([^"]*)"|'([^']*)')"#,
        options: [.caseInsensitive]
    )
    private static let htmlAltAttrRegex = try! NSRegularExpression(
        pattern: #"\balt\s*=\s*(?:"([^"]*)"|'([^']*)')"#,
        options: [.caseInsensitive]
    )
    private static let fenceOpenRegex = try! NSRegularExpression(
        pattern: #"^ {0,3}(`{3,}|~{3,})([ \t]*[^`~\n]*)$"#
    )

    /// Returns true when `line` is a `<!-- slide -->` separator comment (case-insensitive, flexible whitespace).
    public static func isSlideSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<!--"), trimmed.hasSuffix("-->"), trimmed.count >= 7 else {
            return false
        }
        let start = trimmed.index(trimmed.startIndex, offsetBy: 4)
        let end = trimmed.index(trimmed.endIndex, offsetBy: -3)
        let inner = trimmed[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        return inner.caseInsensitiveCompare("slide") == .orderedSame
    }

    /// Splits a `carousel` block body on `<!-- slide -->` lines, ignoring separators inside nested code fences.
    public static func splitSlides(from body: String) -> [String] {
        var slides: [String] = []
        var currentLines: [String] = []
        var inNestedFence = false
        var nestedFenceChar: Character = "`"
        var nestedFenceLen = 0

        let rawLines = body.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            line.hasSuffix("\r") ? String(line.dropLast()) : String(line)
        }

        for line in rawLines {
            if !inNestedFence {
                if isSlideSeparator(line) {
                    appendTrimmedSlide(&slides, from: &currentLines)
                    continue
                }
                if let (fenceChar, fenceLen) = parseOpeningFence(line) {
                    inNestedFence = true
                    nestedFenceChar = fenceChar
                    nestedFenceLen = fenceLen
                }
                currentLines.append(line)
            } else {
                if isClosingFence(line, fenceChar: nestedFenceChar, minLength: nestedFenceLen) {
                    inNestedFence = false
                }
                currentLines.append(line)
            }
        }

        appendTrimmedSlide(&slides, from: &currentLines)
        return slides
    }

    /// Classifies a single trimmed slide's Markdown into an image, code block, diagram, or general Markdown.
    public static func parseSlide(_ slideMarkdown: String) -> CarouselSlideContent {
        let trimmed = slideMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .markdown(source: "") }

        let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let nonEmptyLines = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }

        if let firstNonEmpty = nonEmptyLines.first,
            let image = parseSingleImageLine(firstNonEmpty),
            nonEmptyLines.count <= 2
        {
            let caption: String?
            if nonEmptyLines.count == 2 {
                caption = stripSimpleCaptionFormatting(nonEmptyLines[1])
            } else {
                caption = image.alt.isEmpty ? nil : image.alt
            }
            return .image(url: image.url, alt: image.alt, caption: caption)
        }

        if let fenced = parseStandaloneFencedBlock(lines) {
            let lowerLang = fenced.language.lowercased()
            if lowerLang == "mermaid" {
                return .mermaid(source: fenced.body)
            }
            if lowerLang == "svg" || (lowerLang == "xml" && fenced.body.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<svg")) {
                return .svg(source: fenced.body)
            }
            return .code(language: fenced.language, code: fenced.body)
        }

        if trimmed.hasPrefix("<svg") && trimmed.contains("</svg>") {
            return .svg(source: trimmed)
        }

        return .markdown(source: trimmed)
    }

    /// Computes a stable card height across all slides so navigating between slides does not jump layout.
    public static func estimateCardHeight(
        slides: [String],
        availableWidth: CGFloat,
        baseDirectoryURL: URL?,
        isDark: Bool,
        baseFontSize: CGFloat
    ) -> CGFloat {
        let innerWidth = max(180.0, availableWidth - 2.0)
        let headerHeight: CGFloat = 28.0
        let footerHeight: CGFloat = slides.count > 1 ? 34.0 : 0.0
        var maxContentHeight: CGFloat = 100.0

        for slide in slides {
            let parsed = parseSlide(slide)
            let slideHeight: CGFloat
            switch parsed {
            case let .image(url, _, caption):
                let captionHeight: CGFloat = (caption?.isEmpty == false) ? 24.0 : 0.0
                if let image = FolioMediaImageCache.shared.image(for: url, baseDirectoryURL: baseDirectoryURL, isDark: isDark),
                    image.size.width > 0, image.size.height > 0
                {
                    let scale = min(1.5, innerWidth / image.size.width)
                    let scaledH = min(420.0, max(100.0, round(image.size.height * scale)))
                    slideHeight = scaledH + captionHeight
                } else {
                    slideHeight = 140.0 + captionHeight
                }
            case let .mermaid(source):
                let key = DiagramImageRenderer.Key(kind: .mermaid(isDark: isDark), source: source)
                if let img = DiagramImageRenderer.shared.image(for: key), img.size.width > 0, img.size.height > 0 {
                    let scale = min(1.5, innerWidth / img.size.width)
                    slideHeight = min(420.0, max(100.0, round(img.size.height * scale)))
                } else {
                    slideHeight = 190.0
                }
            case let .svg(source):
                let key = DiagramImageRenderer.Key(kind: .svg, source: source)
                if let img = DiagramImageRenderer.shared.image(for: key), img.size.width > 0, img.size.height > 0 {
                    let scale = min(1.5, innerWidth / img.size.width)
                    slideHeight = min(420.0, max(100.0, round(img.size.height * scale)))
                } else {
                    slideHeight = 170.0
                }
            case let .code(_, code):
                let lineCount = max(1, code.split(separator: "\n", omittingEmptySubsequences: false).count)
                let lineHeight = ceil(baseFontSize * 0.92 * 1.45)
                slideHeight = min(380.0, max(84.0, CGFloat(lineCount) * lineHeight + 24.0))
            case let .markdown(source):
                let lineCount = max(1, source.split(separator: "\n", omittingEmptySubsequences: false).count)
                let lineHeight = ceil(baseFontSize * 1.5)
                slideHeight = min(380.0, max(88.0, CGFloat(lineCount) * lineHeight + 22.0))
            }
            maxContentHeight = max(maxContentHeight, slideHeight)
        }

        return min(540.0, max(140.0, round(headerHeight + maxContentHeight + footerHeight)))
    }

    // MARK: - Helpers

    private static func appendTrimmedSlide(_ slides: inout [String], from currentLines: inout [String]) {
        defer { currentLines.removeAll(keepingCapacity: true) }
        guard let first = currentLines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
            let last = currentLines.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        else {
            return
        }
        slides.append(currentLines[first...last].joined(separator: "\n"))
    }

    private static func parseOpeningFence(_ line: String) -> (Character, Int)? {
        let ns = line as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = fenceOpenRegex.firstMatch(in: line, options: [], range: range) else {
            return nil
        }
        let marker = ns.substring(with: match.range(at: 1))
        let info = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
        guard let fenceChar = marker.first else { return nil }
        if fenceChar == "`" && info.contains("`") {
            return nil
        }
        return (fenceChar, marker.count)
    }

    private static func isClosingFence(_ line: String, fenceChar: Character, minLength: Int) -> Bool {
        let leadingSpaces = line.prefix(while: { $0 == " " }).count
        guard leadingSpaces <= 3 else { return false }
        let afterLeading = line.dropFirst(leadingSpaces)
        let fenceRun = afterLeading.prefix(while: { $0 == fenceChar })
        guard fenceRun.count >= minLength else { return false }
        return afterLeading.dropFirst(fenceRun.count).trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func parseSingleImageLine(_ line: String) -> (url: String, alt: String)? {
        let ns = line as NSString
        let range = NSRange(location: 0, length: ns.length)
        if let match = markdownImageLineRegex.firstMatch(in: line, options: [], range: range) {
            let alt = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let urlRange = match.range(at: 2).location != NSNotFound ? match.range(at: 2) : match.range(at: 3)
            guard urlRange.location != NSNotFound else { return nil }
            let url = ns.substring(with: urlRange).trimmingCharacters(in: .whitespaces)
            return url.isEmpty ? nil : (url, alt)
        }
        if htmlImgRegex.firstMatch(in: line, options: [], range: range) != nil,
            let srcMatch = htmlSrcAttrRegex.firstMatch(in: line, options: [], range: range)
        {
            let srcRange = srcMatch.range(at: 1).location != NSNotFound ? srcMatch.range(at: 1) : srcMatch.range(at: 2)
            guard srcRange.location != NSNotFound else { return nil }
            let src = ns.substring(with: srcRange).trimmingCharacters(in: .whitespaces)
            var alt = ""
            if let altMatch = htmlAltAttrRegex.firstMatch(in: line, options: [], range: range) {
                let altRange = altMatch.range(at: 1).location != NSNotFound ? altMatch.range(at: 1) : altMatch.range(at: 2)
                if altRange.location != NSNotFound {
                    alt = ns.substring(with: altRange).trimmingCharacters(in: .whitespaces)
                }
            }
            return src.isEmpty ? nil : (src, alt)
        }
        return nil
    }

    private static func stripSimpleCaptionFormatting(_ line: String) -> String {
        var result = line.trimmingCharacters(in: .whitespaces)
        if (result.hasPrefix("*") && result.hasSuffix("*") && result.count >= 2 && !result.hasPrefix("**"))
            || (result.hasPrefix("_") && result.hasSuffix("_") && result.count >= 2 && !result.hasPrefix("__"))
        {
            result = String(result.dropFirst().dropLast())
        }
        return result
    }

    private static func parseStandaloneFencedBlock(_ lines: [String]) -> (language: String, body: String)? {
        guard lines.count >= 2, let firstLine = lines.first, let lastLine = lines.last else {
            return nil
        }
        let nsFirst = firstLine as NSString
        guard let match = fenceOpenRegex.firstMatch(in: firstLine, options: [], range: NSRange(location: 0, length: nsFirst.length)) else {
            return nil
        }
        let marker = nsFirst.substring(with: match.range(at: 1))
        let info = nsFirst.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
        guard let fenceChar = marker.first, !(fenceChar == "`" && info.contains("`")) else {
            return nil
        }
        guard isClosingFence(lastLine, fenceChar: fenceChar, minLength: marker.count) else {
            return nil
        }
        // Make sure no earlier line closed this fence prematurely.
        for middle in lines.dropFirst().dropLast() {
            if isClosingFence(middle, fenceChar: fenceChar, minLength: marker.count) {
                return nil
            }
        }
        let lang = info.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        let body = lines.dropFirst().dropLast().joined(separator: "\n")
        return (lang, body)
    }
}
