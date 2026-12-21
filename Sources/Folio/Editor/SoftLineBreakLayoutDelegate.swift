import AppKit

/// Renders source newlines marked with `MarkdownLiveStyler.softLineBreakAttributeKey` as a
/// space, keeps inactive `$...$` inline math spans atomic across line wraps, and expands
/// line fragment heights to accommodate tall inline equations.
package final class SoftLineBreakLayoutDelegate: NSObject, NSLayoutManagerDelegate {
    package override init() {
        super.init()
    }

    package func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldUse action: NSLayoutManager.ControlCharacterAction,
        forControlCharacterAt charIndex: Int
    ) -> NSLayoutManager.ControlCharacterAction {
        isSoftLineBreak(at: charIndex, in: layoutManager) ? .whitespace : action
    }

    package func layoutManager(
        _ layoutManager: NSLayoutManager,
        boundingBoxForControlGlyphAt glyphIndex: Int,
        for textContainer: NSTextContainer,
        proposedLineFragment proposedRect: NSRect,
        glyphPosition: NSPoint,
        characterIndex charIndex: Int
    ) -> NSRect {
        guard isSoftLineBreak(at: charIndex, in: layoutManager),
            let storage = layoutManager.textStorage
        else {
            return NSRect(origin: glyphPosition, size: .zero)
        }
        if storage.attribute(MarkdownLiveStyler.collapsedTokenAttributeKey, at: charIndex, effectiveRange: nil) != nil {
            return NSRect(origin: glyphPosition, size: .zero)
        }
        let font =
            (storage.attribute(.font, at: charIndex, effectiveRange: nil) as? NSFont)
            ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let spaceWidth = (" " as NSString).size(withAttributes: [.font: font]).width
        return NSRect(x: glyphPosition.x, y: 0, width: spaceWidth, height: 0)
    }

    package func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldBreakLineByWordBeforeCharacterAt charIndex: Int
    ) -> Bool {
        shouldAllowBreak(beforeCharacterAt: charIndex, in: layoutManager)
    }

    package func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldBreakLineByHyphenatingBeforeCharacterAt charIndex: Int
    ) -> Bool {
        shouldAllowBreak(beforeCharacterAt: charIndex, in: layoutManager)
    }

    package func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
        lineFragmentUsedRect: UnsafeMutablePointer<NSRect>,
        baselineOffset: UnsafeMutablePointer<CGFloat>,
        in textContainer: NSTextContainer,
        forGlyphRange glyphRange: NSRange
    ) -> Bool {
        guard let storage = layoutManager.textStorage, storage.length > 0 else { return false }
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let clampedLoc = max(0, min(charRange.location, storage.length))
        let clampedLen = max(0, min(charRange.length, storage.length - clampedLoc))
        guard clampedLen > 0 else { return false }

        var maxNeededAscent: CGFloat = 0.0
        var maxNeededDescent: CGFloat = 0.0
        storage.enumerateAttribute(
            MarkdownLiveStyler.inlineMathSpanAttributeKey,
            in: NSRange(location: clampedLoc, length: clampedLen),
            options: []
        ) { value, _, _ in
            guard let info = value as? MarkdownLiveStyler.InlineMathLayoutInfo else { return }
            maxNeededAscent = max(maxNeededAscent, info.ascent + info.padding)
            maxNeededDescent = max(maxNeededDescent, info.descent + info.padding)
        }
        guard maxNeededAscent > 0.0 || maxNeededDescent > 0.0 else { return false }

        let currentBaseline = baselineOffset.pointee
        let currentHeight = lineFragmentRect.pointee.height
        let currentDescent = max(0.0, currentHeight - currentBaseline)
        let neededAscent = ceil(maxNeededAscent)
        let neededDescent = ceil(maxNeededDescent)
        let extraTop = max(0.0, neededAscent - currentBaseline)
        let extraBottom = max(0.0, neededDescent - currentDescent)
        guard extraTop > 0.5 || extraBottom > 0.5 else { return false }

        baselineOffset.pointee = currentBaseline + extraTop
        lineFragmentRect.pointee.size.height = currentHeight + extraTop + extraBottom
        lineFragmentUsedRect.pointee.size.height = max(
            lineFragmentUsedRect.pointee.size.height + extraTop + extraBottom,
            lineFragmentRect.pointee.size.height
        )
        return true
    }

    func shouldAllowBreak(beforeCharacterAt charIndex: Int, in layoutManager: NSLayoutManager) -> Bool {
        guard charIndex > 0,
            let storage = layoutManager.textStorage,
            charIndex <= storage.length
        else { return true }
        var effectiveSpanRange = NSRange(location: 0, length: 0)
        if let prevInfo = storage.attribute(
            MarkdownLiveStyler.inlineMathSpanAttributeKey,
            at: charIndex - 1,
            longestEffectiveRange: &effectiveSpanRange,
            in: NSRange(location: 0, length: storage.length)
        ) as? MarkdownLiveStyler.InlineMathLayoutInfo {
            let spanLength = max(1, prevInfo.range.length)
            let runEnd = NSMaxRange(effectiveSpanRange)
            let offsetInRun = charIndex - effectiveSpanRange.location
            let isAtSpanBoundary = offsetInRun % spanLength == 0
            if !isAtSpanBoundary && charIndex < runEnd {
                return false
            }
            if charIndex == runEnd || isAtSpanBoundary, charIndex < storage.length {
                let ch = (storage.string as NSString).character(at: charIndex)
                if isAttachedTrailingPunctuation(ch) {
                    return false
                }
            }
        }
        return true
    }

    private func isAttachedTrailingPunctuation(_ unichar: UInt16) -> Bool {
        switch unichar {
        case 44, 46, 59, 58, 33, 63, 41, 93: // , . ; : ! ? ) ]
            return true
        default:
            return false
        }
    }

    private func isSoftLineBreak(at charIndex: Int, in layoutManager: NSLayoutManager) -> Bool {
        guard let storage = layoutManager.textStorage, charIndex < storage.length else { return false }
        return storage.attribute(MarkdownLiveStyler.softLineBreakAttributeKey, at: charIndex, effectiveRange: nil) != nil
    }
}
