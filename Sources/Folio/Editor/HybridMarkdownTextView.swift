import AppKit
import FolioEngineFFI
import FolioModels
import SwiftUI

@MainActor
public protocol HybridMarkdownWorkspaceDelegate: AnyObject {
    var currentFileURL: URL? { get }
    var workspaceFolderURL: URL? { get }
    var selectionComments: [SelectionComment] { get }
    var activeCommentID: UUID? { get set }
    var activeCommentDraftRange: NSRange? { get }
    var expandedDiagram: ExpandedDiagram? { get set }
    var showSidebar: Bool { get set }
    var canUndo: Bool { get }
    var canRedo: Bool { get }
    func breakUndoCoalescing()
    func undo()
    func redo()
    func openFile(at url: URL)
    func updateSelectionStats(selectedRange: NSRange, direction: SelectionDirection?)
    func updateSelectionTooltipAnchor(for selectedRange: NSRange?, direction: SelectionDirection?)
    func comment(atCharacterIndex charIndex: Int) -> SelectionComment?
    func handleCommentHighlightClick(_ comment: SelectionComment)
    func beginCommentOnCurrentSelection(for explicitRange: NSRange?)
    @discardableResult func copySelectionFormatted(for explicitRange: NSRange?, to pasteboard: NSPasteboard) -> String?
    @discardableResult func copySelectionRaw(for explicitRange: NSRange?, to pasteboard: NSPasteboard) -> String?
    func printDocument()
    func findNextInDocument()
    func findPreviousInDocument()
    func replaceAllInDocument()
    func replaceCurrentMatch()
    func openDocumentFind(withReplace: Bool)
}

extension HybridMarkdownWorkspaceDelegate {
    public func updateSelectionStats(selectedRange: NSRange) {
        updateSelectionStats(selectedRange: selectedRange, direction: nil)
    }

    public func beginCommentOnCurrentSelection() {
        beginCommentOnCurrentSelection(for: nil)
    }

    @discardableResult
    public func copySelectionFormatted() -> String? {
        copySelectionFormatted(for: nil, to: .general)
    }

    @discardableResult
    public func copySelectionRaw() -> String? {
        copySelectionRaw(for: nil, to: .general)
    }
}

@MainActor
package protocol HybridMarkdownCoordinatorDelegate: AnyObject {
    var isProgrammaticUpdate: Bool { get set }
    var lastKnownTextHash: Int? { get set }
    var perf: EditorPerfRecorder { get }
    func clearReflowAnchors()
    func restyle(textView: HybridMarkdownTextView, incremental: Bool)
    func restyleAfterMarkedText(textView: HybridMarkdownTextView)
}

extension HybridMarkdownCoordinatorDelegate {
    package func restyle(textView: HybridMarkdownTextView) {
        restyle(textView: textView, incremental: false)
    }
}

public final class HybridMarkdownTextView: NSTextView {

    public weak var workspaceViewModel: (any HybridMarkdownWorkspaceDelegate)?
    package weak var editorCoordinator: (any HybridMarkdownCoordinatorDelegate)?
    package let softLineBreakLayoutDelegate = SoftLineBreakLayoutDelegate()
    package var carouselActiveSlideIndices: [Int: Int] = [:]

    public var currentTheme: EditorTheme = .daylight {
        didSet {
            if currentTheme != oldValue {
                needsDisplay = true
                scheduleHTMLBlockOverlaySync()
            }
        }
    }

    public var typographySettings: EditorTypographySettings = .default {
        didSet {
            if typographySettings != oldValue {
                needsDisplay = true
                scheduleHTMLBlockOverlaySync()
            }
        }
    }

    public var lineDecorations: [LineDecoration] = [] {
        didSet {
            if lineDecorations != oldValue {
                refreshWideTableLayout()
                syncInlineVideoOverlayWithDecorations()
                scheduleHTMLBlockOverlaySync()
                needsDisplay = true
            }
        }
    }

    /// Optional horizontal column inset managed by `Coordinator.updateInsets` so centering the
    /// fixed-width prose column during split-view/window resize does not call `setTextContainerInset:`
    /// (which forces `NSLayoutManager.textContainerChangedGeometry` even when container width is unchanged).
    package var horizontalColumnInset: CGFloat? {
        didSet {
            if horizontalColumnInset != oldValue {
                invalidateTextContainerOrigin()
                needsDisplay = true
            }
        }
    }

    /// The column always starts at the inset. NSTextView would otherwise move the container right
    /// so that wide table fragments starting left of the column fit in the view.
    public override var textContainerOrigin: NSPoint {
        NSPoint(x: horizontalColumnInset ?? textContainerInset.width, y: textContainerInset.height)
    }

    /// Horizontal scroll offset of each table wider than the canvas, by the table's first character.
    var tableScrollOffsets: [Int: CGFloat] = [:]
    var overflowingTables: [OverflowingTable] = []
    var hoveredTableRange: NSRange?
    var hoveredTableDivider: TableDividerHit?
    var isHoveringTableModePill: Bool = false
    var activeTableColumnDrag: TableColumnDragState?
    /// Callback `(tableKey, override, persistToDisk)` invoked when the user resizes a column or toggles table width mode.
    public var onUpdateTableLayoutOverride: ((String, TableLayoutOverride, Bool) -> Void)?

    public var externalUpdateHighlightRanges: [NSRange] = [] {
        didSet {
            guard externalUpdateHighlightRanges != oldValue else { return }
            if let layoutManager = self.layoutManager {
                let nsLen = (self.string as NSString).length
                for rawRange in oldValue + externalUpdateHighlightRanges {
                    let loc = max(0, min(rawRange.location, nsLen))
                    let len = max(0, min(rawRange.length, nsLen - loc))
                    layoutManager.invalidateDisplay(forCharacterRange: NSRange(location: loc, length: len))
                }
            }
            needsDisplay = true
        }
    }

    public var proseColumnWidth: CGFloat = 0 {
        didSet {
            if abs(proseColumnWidth - oldValue) > 0.5 { needsDisplay = true }
        }
    }

    public var isTypewriterMode: Bool = false
    public var isSourceCodeMode: Bool = false
    var activeHoveredPillRange: NSRange?

    nonisolated public static let taskCheckboxStateAttributeKey = NSAttributedString.Key("FolioTaskCheckboxState")

    public var onToggleCheckboxAtCharacterIndex: ((Int) -> Void)?
    public var mouseSelectionAnchorCharIndex: Int?
    public var detectedSelectionDirection: SelectionDirection = .forward
    var mediaHoverTrackingArea: NSTrackingArea?
    let inlineMediaController = InlineMediaController()
    let htmlBlockController = HTMLBlockOverlayController()

    public var activeInlineVideoURL: String? {
        inlineMediaController.activeVideoURL
    }

    var htmlBlockOverlays: [HTMLBlockWebView] {
        htmlBlockController.overlays
    }

    var pendingHTMLBlockSourceToggle: Task<Void, Never>? {
        get { htmlBlockController.pendingSourceToggle }
        set { htmlBlockController.pendingSourceToggle = newValue }
    }

    public func applyProgrammaticDocumentText(_ newText: String, selectedRange: NSRange) {
        let coord = editorCoordinator
        coord?.isProgrammaticUpdate = true
        coord?.clearReflowAnchors()
        if self.string != newText {
            self.string = newText
            if let storage = self.textStorage {
                LaTeXBlockStyleCache.invalidate(for: storage)
            }
        }
        coord?.lastKnownTextHash = newText.hashValue
        let nsLen = (self.string as NSString).length
        let safeLoc = max(0, min(selectedRange.location, nsLen))
        let safeLen = max(0, min(selectedRange.length, nsLen - safeLoc))
        let clampedRange = NSRange(location: safeLoc, length: safeLen)
        if self.selectedRange() != clampedRange {
            self.setSelectedRange(clampedRange)
        }
        coord?.isProgrammaticUpdate = false
        coord?.restyle(textView: self)
    }

    public override func unmarkText() {
        super.unmarkText()
        editorCoordinator?.restyleAfterMarkedText(textView: self)
    }

    public override func breakUndoCoalescing() {
        super.breakUndoCoalescing()
        workspaceViewModel?.breakUndoCoalescing()
    }

    public override func setSpellingState(_ value: Int, range charRange: NSRange) {
        if value != 0,
            let storage = textStorage,
            WideBlockLayoutManager.shouldSuppressSpellCheck(in: storage, range: charRange)
        {
            super.setSpellingState(0, range: charRange)
            return
        }
        super.setSpellingState(value, range: charRange)
    }

    @objc public func undo(_ sender: Any?) {
        workspaceViewModel?.undo()
    }

    @objc public func redo(_ sender: Any?) {
        workspaceViewModel?.redo()
    }

    public override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(undo(_:)) {
            return workspaceViewModel?.canUndo ?? false
        }
        if item.action == #selector(redo(_:)) {
            return workspaceViewModel?.canRedo ?? false
        }
        return super.validateUserInterfaceItem(item)
    }

    static let supportedCodeFenceLanguages: [(id: String, title: String, aliases: [String])] = [
        ("swift", "Swift", ["swift"]),
        ("python", "Python", ["python", "py"]),
        ("javascript", "JavaScript", ["javascript", "js", "jsx"]),
        ("typescript", "TypeScript", ["typescript", "ts", "tsx"]),
        ("rust", "Rust", ["rust", "rs"]),
        ("go", "Go", ["go", "golang"]),
        ("c", "C", ["c", "h"]),
        ("cpp", "C++", ["cpp", "c++", "hpp"]),
        ("objc", "Objective-C", ["objc", "objective-c"]),
        ("bash", "Shell / Bash", ["bash", "sh", "zsh", "shell"]),
        ("json", "JSON", ["json", "jsonc"]),
        ("yaml", "YAML", ["yaml", "yml"]),
        ("toml", "TOML", ["toml"]),
        ("html", "HTML / XML", ["html", "xml"]),
        ("svg", "SVG Vector", ["svg"]),
        ("mermaid", "Mermaid Diagram", ["mermaid", "mmd"]),
        ("css", "CSS / SCSS", ["css", "scss"]),
        ("sql", "SQL", ["sql"])
    ]

    final class CodeFenceLanguageActionPayload: NSObject {
        let lineRange: NSRange
        let languageId: String

        init(lineRange: NSRange, languageId: String) {
            self.lineRange = lineRange
            self.languageId = languageId
        }
    }

    static func languageAccentColor(for rawLang: String, isDark: Bool) -> NSColor {
        let rgba = rawLang.withCString { cStr in
            ot_engine_language_accent_color(cStr, isDark)
        }
        return NSColor(srgbRed: rgba.r, green: rgba.g, blue: rgba.b, alpha: rgba.a)
    }

    static func languageMenuDotImage(for rawLang: String, isDark: Bool) -> NSImage {
        let size = NSSize(width: 8, height: 8)
        let img = NSImage(size: size)
        img.lockFocus()
        languageAccentColor(for: rawLang, isDark: isDark).setFill()
        NSBezierPath(ovalIn: NSRect(origin: .zero, size: size)).fill()
        img.unlockFocus()
        return img
    }

    struct CodeFenceBadgeGeometry {
        let pillRect: NSRect
        let dotRect: NSRect
        let textPoint: NSPoint
        let chevronCenter: NSPoint
        let badgeString: NSString
        let badgeAttributes: [NSAttributedString.Key: Any]
        let accent: NSColor
    }

    func computeCodeFenceBadgeGeometry(
        for lineRange: NSRange,
        language: String,
        layoutManager: NSLayoutManager,
        origin: NSPoint,
        contentWidth: CGFloat
    ) -> CodeFenceBadgeGeometry? {
        let glyphRange = layoutManager.glyphRange(forCharacterRange: lineRange, actualCharacterRange: nil)
        guard glyphRange.location != NSNotFound else { return nil }

        let firstFrag = layoutManager.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
        let glyphLoc = layoutManager.location(forGlyphAt: glyphRange.location)
        let baselineY = origin.y + firstFrag.minY + glyphLoc.y
        let codeMono = currentTheme.codeFont(size: currentTheme.baseFontSize * typographySettings.fontSizeScale * 0.88)
        let textVisualMidY = baselineY - (codeMono.ascender + codeMono.descender) * 0.5

        let trimmedLang = language.trimmingCharacters(in: .whitespaces)
        let labelText = trimmedLang.isEmpty ? "PLAIN TEXT" : trimmedLang.uppercased()
        let accent = Self.languageAccentColor(for: trimmedLang, isDark: currentTheme.isDark)
        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: accent
        ]
        let badgeStr = labelText as NSString
        let badgeSize = badgeStr.size(withAttributes: badgeAttrs)

        let pillPadH: CGFloat = 7.5
        let pillPadV: CGFloat = 2.5
        let dotSpace: CGFloat = 10.0
        let chevronSpace: CGFloat = 12.0
        let pillW = badgeSize.width + pillPadH * 2 + dotSpace + chevronSpace
        let pillH = badgeSize.height + pillPadV * 2
        let pillRect = NSRect(
            x: origin.x + contentWidth - pillW - 8.0,
            y: floor(textVisualMidY - pillH * 0.5),
            width: pillW,
            height: pillH
        )
        let dotRect = NSRect(
            x: pillRect.minX + pillPadH,
            y: pillRect.midY - 3.0,
            width: 6.0,
            height: 6.0
        )
        let textPoint = NSPoint(
            x: pillRect.minX + pillPadH + dotSpace,
            y: pillRect.minY + pillPadV
        )
        let chevronCenter = NSPoint(
            x: pillRect.maxX - pillPadH - 3.0,
            y: pillRect.midY + 0.5
        )
        return CodeFenceBadgeGeometry(
            pillRect: pillRect,
            dotRect: dotRect,
            textPoint: textPoint,
            chevronCenter: chevronCenter,
            badgeString: badgeStr,
            badgeAttributes: badgeAttrs,
            accent: accent
        )
    }

    func presentCodeFenceLanguageMenu(for lineRange: NSRange, currentLanguage: String, badgeRect: NSRect) {
        let menu = NSMenu(title: "Select Language")
        let normalizedCurrent = currentLanguage.lowercased().trimmingCharacters(in: .whitespaces)
        var matchedAny = false

        for lang in Self.supportedCodeFenceLanguages {
            let item = NSMenuItem(
                title: lang.title,
                action: #selector(handleSelectCodeFenceLanguage(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = CodeFenceLanguageActionPayload(lineRange: lineRange, languageId: lang.id)
            item.image = Self.languageMenuDotImage(for: lang.id, isDark: currentTheme.isDark)
            if lang.aliases.contains(normalizedCurrent) {
                item.state = .on
                matchedAny = true
            }
            menu.addItem(item)
        }

        if !normalizedCurrent.isEmpty && !matchedAny {
            menu.insertItem(.separator(), at: 0)
            let customItem = NSMenuItem(
                title: normalizedCurrent.uppercased(),
                action: #selector(handleSelectCodeFenceLanguage(_:)),
                keyEquivalent: ""
            )
            customItem.target = self
            customItem.representedObject = CodeFenceLanguageActionPayload(lineRange: lineRange, languageId: normalizedCurrent)
            customItem.image = Self.languageMenuDotImage(for: normalizedCurrent, isDark: currentTheme.isDark)
            customItem.state = .on
            menu.insertItem(customItem, at: 0)
        }

        menu.addItem(.separator())
        let plainItem = NSMenuItem(
            title: "Plain Text",
            action: #selector(handleSelectCodeFenceLanguage(_:)),
            keyEquivalent: ""
        )
        plainItem.target = self
        plainItem.representedObject = CodeFenceLanguageActionPayload(lineRange: lineRange, languageId: "")
        plainItem.image = Self.languageMenuDotImage(for: "", isDark: currentTheme.isDark)
        if normalizedCurrent.isEmpty {
            plainItem.state = .on
        }
        menu.addItem(plainItem)

        menu.popUp(
            positioning: nil,
            at: NSPoint(x: badgeRect.minX, y: badgeRect.maxY + 4.0),
            in: self
        )
    }

    static func updatedCodeFenceLine(_ lineContent: String, languageId: String) -> String {
        var index = lineContent.startIndex
        while index < lineContent.endIndex {
            let ch = lineContent[index]
            if ch == " " || ch == "\t" || ch == ">" {
                index = lineContent.index(after: index)
            } else {
                break
            }
        }
        let prefix = lineContent[..<index]
        var fence = "```"
        if index < lineContent.endIndex, lineContent[index] == "`" || lineContent[index] == "~" {
            let marker = lineContent[index]
            var fenceEnd = index
            while fenceEnd < lineContent.endIndex && lineContent[fenceEnd] == marker {
                fenceEnd = lineContent.index(after: fenceEnd)
            }
            let run = String(lineContent[index..<fenceEnd])
            if run.count >= 3 {
                fence = run
            }
        }
        return "\(prefix)\(fence)\(languageId)"
    }

    func applyCodeFenceLanguage(_ languageId: String, toLineAt location: Int) {
        let nsStr = self.string as NSString
        guard location >= 0, location < nsStr.length else { return }

        let safeLineRange = nsStr.lineRange(for: NSRange(location: location, length: 0))
        var contentEnd = NSMaxRange(safeLineRange)
        while contentEnd > safeLineRange.location {
            let ch = nsStr.character(at: contentEnd - 1)
            if ch == 10 || ch == 13 {
                contentEnd -= 1
            } else {
                break
            }
        }
        let contentRange = NSRange(location: safeLineRange.location, length: contentEnd - safeLineRange.location)
        let currentLineContent = nsStr.substring(with: contentRange)
        let newLineContent = Self.updatedCodeFenceLine(currentLineContent, languageId: languageId)

        if shouldChangeText(in: contentRange, replacementString: newLineContent) {
            replaceCharacters(in: contentRange, with: newLineContent)
            didChangeText()
        }
    }

    @objc func handleSelectCodeFenceLanguage(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? CodeFenceLanguageActionPayload else { return }
        applyCodeFenceLanguage(payload.languageId, toLineAt: payload.lineRange.location)
    }
}
