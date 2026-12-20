import AppKit
import Foundation
import os
import SwiftMath

private struct SwiftMathCacheKey: Hashable {
    let latex: String
    let macrosVersion: UInt64
    let fontSizeTenths: Int
    let isDisplayStyle: Bool
}

extension LaTeXMathRenderer {
    private struct SwiftMathState {
        var didRegisterSymbols = false
        var fontCache: [Int: MTFont] = [:]
        var layoutCache: [SwiftMathCacheKey: MathLayoutBox] = [:]
        var resolvedLayoutCache: [SwiftMathCacheKey: DisplayMathLayout] = [:]
        var activeDocumentMacros: [String: LaTeXMacroDefinition] = [:]
        var activeMacrosVersion: UInt64 = 1
        var registeredOperators: [String: (text: String, hasLimits: Bool)] = [:]
    }

    private enum ResolvedLookupResult {
        case resolved(DisplayMathLayout)
        case nativeBox(MathLayoutBox, resolvedKey: SwiftMathCacheKey)
        case miss(
            resolvedKey: SwiftMathCacheKey,
            swiftCacheKey: SwiftMathCacheKey,
            activeMacros: [String: LaTeXMacroDefinition]
        )
    }

    private static let swiftMathState = OSAllocatedUnfairLock(uncheckedState: SwiftMathState())

    public static func setDocumentMacros(_ macros: [String: LaTeXMacroDefinition]) {
        swiftMathState.withLockUnchecked { state in
            if state.activeDocumentMacros != macros {
                state.activeDocumentMacros = macros
                state.activeMacrosVersion &+= 1
                if state.activeMacrosVersion == 0 { state.activeMacrosVersion = 1 }
                registerExtraSymbols(&state)
                registerCustomOperators(from: macros, state: &state)
            }
        }
    }

    public static func currentDocumentMacros() -> [String: LaTeXMacroDefinition] {
        swiftMathState.withLockUnchecked { $0.activeDocumentMacros }
    }

    public static func currentMacrosVersion() -> UInt64 {
        swiftMathState.withLockUnchecked { $0.activeMacrosVersion }
    }

    static func registerCustomOperators(from macros: [String: LaTeXMacroDefinition]) {
        swiftMathState.withLockUnchecked { state in
            registerExtraSymbols(&state)
            registerCustomOperators(from: macros, state: &state)
        }
    }

    private static func registerCustomOperators(
        from macros: [String: LaTeXMacroDefinition],
        state: inout SwiftMathState
    ) {
        for definition in macros.values {
            guard let opText = definition.operatorText else { continue }
            let symbolName =
                definition.name.hasPrefix("\\")
                ? String(definition.name.dropFirst())
                : definition.name
            guard !symbolName.isEmpty else { continue }
            if let existing = state.registeredOperators[symbolName],
                existing.text == opText,
                existing.hasLimits == definition.operatorHasLimits
            {
                continue
            }
            MTMathAtomFactory.add(
                latexSymbol: symbolName,
                value: MTMathAtomFactory.operatorWithName(opText, limits: definition.operatorHasLimits)
            )
            state.registeredOperators[symbolName] = (opText, definition.operatorHasLimits)
        }
    }

    private static func macrosVersionKey(
        for explicitMacros: [String: LaTeXMacroDefinition]?,
        activeMacrosVersion: UInt64
    ) -> UInt64 {
        guard let explicitMacros else {
            return activeMacrosVersion & 0x7FFF_FFFF_FFFF_FFFF
        }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ byte: UInt8) {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        func mixString(_ value: String) {
            for b in value.utf8 { mix(b) }
            mix(0xff)
        }
        withUnsafeBytes(of: activeMacrosVersion.littleEndian) { ptr in
            for b in ptr { mix(b) }
        }
        for key in explicitMacros.keys.sorted() {
            guard let def = explicitMacros[key] else { continue }
            mixString(def.name)
            mix(UInt8(truncatingIfNeeded: def.argCount))
            mixString(def.defaultFirstArg ?? "")
            mixString(def.replacement)
            mixString(def.operatorText ?? "")
            mix(def.operatorHasLimits ? 1 : 0)
            mix(def.isEnvironment ? 1 : 0)
            mixString(def.environmentEnd ?? "")
            if let paramText = def.parameterText {
                mixString(String(describing: paramText))
            }
        }
        return 0x8000_0000_0000_0000 | hash
    }

    static func cachedMathLayout(
        _ latex: String,
        baseFontSize: CGFloat,
        isDisplayStyle: Bool,
        macros: [String: LaTeXMacroDefinition]?
    ) -> DisplayMathLayout {
        let baseTenths = Int((baseFontSize * 10.0).rounded())
        let effectiveSize = isDisplayStyle ? baseFontSize * 1.18 : baseFontSize * 1.04
        let sizeTenths = Int((effectiveSize * 10.0).rounded())

        let lookup = swiftMathState.withLockUnchecked { state -> ResolvedLookupResult in
            let versionKey = macrosVersionKey(for: macros, activeMacrosVersion: state.activeMacrosVersion)
            let resolvedKey = SwiftMathCacheKey(
                latex: latex,
                macrosVersion: versionKey,
                fontSizeTenths: baseTenths,
                isDisplayStyle: isDisplayStyle
            )
            if let cached = state.resolvedLayoutCache[resolvedKey] {
                return .resolved(cached)
            }
            let swiftCacheKey = SwiftMathCacheKey(
                latex: latex,
                macrosVersion: versionKey,
                fontSizeTenths: sizeTenths,
                isDisplayStyle: isDisplayStyle
            )
            if let cachedBox = state.layoutCache[swiftCacheKey] {
                return .nativeBox(cachedBox, resolvedKey: resolvedKey)
            }
            return .miss(
                resolvedKey: resolvedKey,
                swiftCacheKey: swiftCacheKey,
                activeMacros: state.activeDocumentMacros
            )
        }

        switch lookup {
        case .resolved(let cached):
            return cached
        case let .nativeBox(cachedBox, resolvedKey):
            let isStandalone =
                isDisplayStyle && cachedBox.width == 0 && LaTeXMacroExpander.isStandaloneMacroDefinitionBlock(latex)
            let layout = DisplayMathLayout(box: cachedBox, isStandaloneMacroDefinitionBlock: isStandalone)
            swiftMathState.withLockUnchecked { state in
                storeResolvedLayout(layout, for: resolvedKey, state: &state)
            }
            return layout
        case let .miss(resolvedKey, swiftCacheKey, activeMacros):
            var effectiveMacros = activeMacros
            if let macros {
                for (k, v) in macros { effectiveMacros[k] = v }
            }
            let (expanded, tag) = LaTeXMacroExpander.expandAndNormalize(latex, macros: effectiveMacros)
            let isStandaloneWhenEmpty =
                isDisplayStyle && expanded.isEmpty && LaTeXMacroExpander.isStandaloneMacroDefinitionBlock(latex)

            let nativeLayout = swiftMathState.withLockUnchecked { state -> DisplayMathLayout? in
                registerExtraSymbols(&state)
                registerCustomOperators(from: effectiveMacros, state: &state)
                guard
                    let nativeBox = typesetExpandedSwiftMath(
                        expanded,
                        tag: tag,
                        cacheKey: swiftCacheKey,
                        sizeTenths: sizeTenths,
                        baseFontSize: baseFontSize,
                        isDisplayStyle: isDisplayStyle,
                        state: &state
                    )
                else {
                    return nil
                }
                let layout = DisplayMathLayout(
                    box: nativeBox,
                    isStandaloneMacroDefinitionBlock: nativeBox.width == 0 && isStandaloneWhenEmpty
                )
                storeResolvedLayout(layout, for: resolvedKey, state: &state)
                return layout
            }
            if let nativeLayout {
                return nativeLayout
            }

            let fallbackBox = layoutWithFallbackEngine(
                expanded.isEmpty ? latex : expanded,
                baseFontSize: baseFontSize,
                isDisplayStyle: isDisplayStyle,
                tag: tag
            )
            let layout = DisplayMathLayout(
                box: fallbackBox,
                isStandaloneMacroDefinitionBlock: isStandaloneWhenEmpty
                    || (isDisplayStyle && fallbackBox.width == 0 && LaTeXMacroExpander.isStandaloneMacroDefinitionBlock(latex))
            )
            swiftMathState.withLockUnchecked { state in
                storeResolvedLayout(layout, for: resolvedKey, state: &state)
            }
            return layout
        }
    }

    private static func storeResolvedLayout(
        _ layout: DisplayMathLayout,
        for key: SwiftMathCacheKey,
        state: inout SwiftMathState
    ) {
        if state.resolvedLayoutCache.count >= 1024 {
            state.resolvedLayoutCache.removeAll(keepingCapacity: true)
        }
        state.resolvedLayoutCache[key] = layout
    }

    public static func layoutWithSwiftMath(
        _ latex: String,
        baseFontSize: CGFloat,
        isDisplayStyle: Bool,
        macros: [String: LaTeXMacroDefinition]? = nil
    ) -> MathLayoutBox? {
        let effectiveSize = isDisplayStyle ? baseFontSize * 1.18 : baseFontSize * 1.04
        let sizeTenths = Int((effectiveSize * 10.0).rounded())

        let initial: (cached: MathLayoutBox?, cacheKey: SwiftMathCacheKey, activeMacros: [String: LaTeXMacroDefinition]) =
            swiftMathState.withLockUnchecked { state in
                let versionKey = macrosVersionKey(for: macros, activeMacrosVersion: state.activeMacrosVersion)
                let cacheKey = SwiftMathCacheKey(
                    latex: latex,
                    macrosVersion: versionKey,
                    fontSizeTenths: sizeTenths,
                    isDisplayStyle: isDisplayStyle
                )
                if let cached = state.layoutCache[cacheKey] {
                    return (cached, cacheKey, [:])
                }
                return (nil, cacheKey, state.activeDocumentMacros)
            }
        if let cached = initial.cached {
            return cached
        }

        var effectiveMacros = initial.activeMacros
        if let macros {
            for (k, v) in macros { effectiveMacros[k] = v }
        }
        let (expanded, tag) = LaTeXMacroExpander.expandAndNormalize(latex, macros: effectiveMacros)

        return swiftMathState.withLockUnchecked { state in
            registerExtraSymbols(&state)
            registerCustomOperators(from: effectiveMacros, state: &state)
            return typesetExpandedSwiftMath(
                expanded,
                tag: tag,
                cacheKey: initial.cacheKey,
                sizeTenths: sizeTenths,
                baseFontSize: baseFontSize,
                isDisplayStyle: isDisplayStyle,
                state: &state
            )
        }
    }

    private static func typesetExpandedSwiftMath(
        _ expanded: String,
        tag: String?,
        cacheKey: SwiftMathCacheKey,
        sizeTenths: Int,
        baseFontSize: CGFloat,
        isDisplayStyle: Bool,
        state: inout SwiftMathState
    ) -> MathLayoutBox? {
        if let cached = state.layoutCache[cacheKey] {
            return cached
        }
        if expanded.isEmpty {
            let emptyBox = MathLayoutBox(
                width: 0,
                ascent: baseFontSize * 0.72,
                descent: baseFontSize * 0.22,
                tag: tag,
                usesNativeOpenTypeMath: true
            ) { _, _, _ in }
            if state.layoutCache.count >= 512 {
                state.layoutCache.removeAll(keepingCapacity: true)
            }
            state.layoutCache[cacheKey] = emptyBox
            return emptyBox
        }

        let box: MathLayoutBox
        if expanded.contains("\\boxed"),
            let boxedComposite = layoutBoxedSwiftMath(
                expanded,
                sizeTenths: sizeTenths,
                baseFontSize: baseFontSize,
                isDisplayStyle: isDisplayStyle,
                tag: tag,
                state: &state
            )
        {
            box = boxedComposite
        } else if let single = layoutSingleSwiftMath(
            expanded,
            sizeTenths: sizeTenths,
            baseFontSize: baseFontSize,
            isDisplayStyle: isDisplayStyle,
            tag: tag,
            state: &state
        ) {
            box = single
        } else {
            return nil
        }

        if state.layoutCache.count >= 512 {
            state.layoutCache.removeAll(keepingCapacity: true)
        }
        state.layoutCache[cacheKey] = box
        return box
    }

    private static func layoutSingleSwiftMath(
        _ latex: String,
        sizeTenths: Int,
        baseFontSize: CGFloat,
        isDisplayStyle: Bool,
        tag: String?,
        state: inout SwiftMathState
    ) -> MathLayoutBox? {
        guard let mathList = buildMathList(from: latex),
            let mtFont = mtFont(sizeTenths: sizeTenths, state: &state),
            let displayList = mathList.folioTypeset(
                font: mtFont,
                style: isDisplayStyle ? .display : .text
            )
        else {
            return nil
        }

        let width = max(1.0, ceil(displayList.width))
        let ascent = max(baseFontSize * 0.68, ceil(displayList.ascent))
        let descent = max(baseFontSize * 0.20, ceil(displayList.descent))

        return MathLayoutBox(
            width: width,
            ascent: ascent,
            descent: descent,
            tag: tag,
            usesNativeOpenTypeMath: true
        ) { originX, baselineY, color in
            guard let cgContext = NSGraphicsContext.current?.cgContext else { return }
            let isFlipped = NSGraphicsContext.current?.isFlipped ?? false
            cgContext.saveGState()
            if isFlipped {
                cgContext.translateBy(x: originX, y: baselineY)
                cgContext.scaleBy(x: 1.0, y: -1.0)
                cgContext.textMatrix = .identity
                swiftMathState.withLockUnchecked { _ in
                    displayList.folioDraw(in: cgContext, at: .zero, color: color)
                }
            } else {
                cgContext.textMatrix = .identity
                swiftMathState.withLockUnchecked { _ in
                    displayList.folioDraw(in: cgContext, at: CGPoint(x: originX, y: baselineY), color: color)
                }
            }
            cgContext.restoreGState()
        }
    }

    private static func layoutBoxedSwiftMath(
        _ expanded: String,
        sizeTenths: Int,
        baseFontSize: CGFloat,
        isDisplayStyle: Bool,
        tag: String?,
        state: inout SwiftMathState
    ) -> MathLayoutBox? {
        let chars = Array(expanded)
        var segments: [(text: String, isBoxed: Bool)] = []
        var current = ""
        var i = 0
        var foundBoxed = false
        while i < chars.count {
            if chars[i] == "\\",
                String(chars[i...]).hasPrefix("\\boxed")
            {
                var j = i + 6
                while j < chars.count && chars[j].isWhitespace { j += 1 }
                if j < chars.count && chars[j] == "{" {
                    var depth = 1
                    var k = j + 1
                    while k < chars.count && depth > 0 {
                        if chars[k] == "\\" {
                            k += 2
                            continue
                        }
                        if chars[k] == "{" { depth += 1 } else if chars[k] == "}" { depth -= 1 }
                        k += 1
                    }
                    if depth == 0 {
                        let trimmedCur = current.trimmingCharacters(in: .whitespaces)
                        if !trimmedCur.isEmpty { segments.append((trimmedCur, false)) }
                        current = ""
                        let inner = String(chars[(j + 1)..<(k - 1)])
                        segments.append((inner, true))
                        foundBoxed = true
                        i = k
                        continue
                    }
                }
            }
            current.append(chars[i])
            i += 1
        }
        let trailing = current.trimmingCharacters(in: .whitespaces)
        if !trailing.isEmpty { segments.append((trailing, false)) }
        guard foundBoxed, !segments.isEmpty else { return nil }

        var boxes: [(box: MathLayoutBox, isPunct: Bool)] = []
        for seg in segments {
            guard
                let rawBox = layoutSingleSwiftMath(
                    seg.text,
                    sizeTenths: sizeTenths,
                    baseFontSize: baseFontSize,
                    isDisplayStyle: isDisplayStyle,
                    tag: nil,
                    state: &state
                )
            else {
                return nil
            }
            let finalBox = seg.isBoxed ? wrapInBoxedFrame(rawBox) : rawBox
            let isPunct = !seg.isBoxed && (seg.text == "." || seg.text == "," || seg.text == ";")
            boxes.append((finalBox, isPunct))
        }

        var totalW: CGFloat = 0
        var maxAsc: CGFloat = baseFontSize * 0.68
        var maxDesc: CGFloat = baseFontSize * 0.20
        for (idx, item) in boxes.enumerated() {
            if idx > 0 { totalW += item.isPunct ? 1.5 : 4.0 }
            totalW += item.box.width
            maxAsc = max(maxAsc, item.box.ascent)
            maxDesc = max(maxDesc, item.box.descent)
        }
        return MathLayoutBox(
            width: totalW,
            ascent: maxAsc,
            descent: maxDesc,
            tag: tag,
            usesNativeOpenTypeMath: true
        ) { x, baselineY, color in
            var curX = x
            for (idx, item) in boxes.enumerated() {
                if idx > 0 { curX += item.isPunct ? 1.5 : 4.0 }
                item.box.drawBox(curX, baselineY, color)
                curX += item.box.width
            }
        }
    }

    private static func mtFont(sizeTenths: Int, state: inout SwiftMathState) -> MTFont? {
        if let cached = state.fontCache[sizeTenths] {
            return cached
        }
        let font = MTFontManager().font(withName: "latinmodern-math", size: CGFloat(sizeTenths) / 10.0)
        if let font {
            state.fontCache[sizeTenths] = font
        }
        return font
    }

    private static func buildMathList(from latex: String) -> MTMathList? {
        var error: NSError?
        if let list = MTMathListBuilder.build(fromString: latex, error: &error), error == nil {
            return list
        }
        let balanced = autoBalanceIncompleteLatex(latex)
        guard balanced != latex else { return nil }
        var retryError: NSError?
        if let list = MTMathListBuilder.build(fromString: balanced, error: &retryError), retryError == nil {
            return list
        }
        return nil
    }

    private static func autoBalanceIncompleteLatex(_ latex: String) -> String {
        var result = latex
        while result.hasSuffix("\\") {
            result.removeLast()
        }
        var openBraces = 0
        let chars = Array(result)
        var i = 0
        while i < chars.count {
            if chars[i] == "\\" {
                i += 2
                continue
            }
            if chars[i] == "{" { openBraces += 1 } else if chars[i] == "}" { openBraces = max(0, openBraces - 1) }
            i += 1
        }
        if openBraces > 0 {
            result.append(String(repeating: "}", count: openBraces))
        }
        let leftCount = countDelimiterCommand("\\left", in: result)
        let rightCount = countDelimiterCommand("\\right", in: result)
        if leftCount > rightCount {
            result.append(String(repeating: " \\right.", count: leftCount - rightCount))
        }
        return result
    }

    private static func countDelimiterCommand(_ command: String, in text: String) -> Int {
        var count = 0
        var searchStart = text.startIndex
        while let match = text.range(of: command, range: searchStart..<text.endIndex) {
            let after = match.upperBound
            let isFollowedByLetter = after < text.endIndex && text[after].isASCII && text[after].isLetter
            if !isFollowedByLetter {
                count += 1
            }
            searchStart = after
        }
        return count
    }

    private static func registerExtraSymbols(_ state: inout SwiftMathState) {
        guard !state.didRegisterSymbols else { return }
        state.didRegisterSymbols = true

        let largeOps: [(String, String, Bool)] = [
            ("iint", "\u{222C}", false), ("iiint", "\u{222D}", false), ("iiiint", "\u{2A0C}", false),
            ("oiint", "\u{222F}", false), ("oiiint", "\u{2230}", false), ("argmin", "arg min", true),
            ("argmax", "arg max", true), ("Tr", "Tr", false), ("tr", "tr", false),
            ("rank", "rank", false), ("diag", "diag", false), ("sgn", "sgn", false),
            ("cov", "cov", false), ("Var", "Var", false), ("erf", "erf", false),
            ("erfc", "erfc", false), ("sech", "sech", false), ("csch", "csch", false)
        ]
        for (name, val, limits) in largeOps {
            MTMathAtomFactory.add(latexSymbol: name, value: MTMathAtomFactory.operatorWithName(val, limits: limits))
        }

        let relations: [(String, String)] = [
            ("implies", "\u{27F9}"), ("impliedby", "\u{27F8}"), ("longmapsto", "\u{27FC}"),
            ("hookrightarrow", "\u{21AA}"), ("hookleftarrow", "\u{21A9}"), ("rightharpoonup", "\u{21C0}"),
            ("rightharpoondown", "\u{21C1}"), ("leftharpoonup", "\u{21BC}"), ("leftharpoondown", "\u{21BD}"),
            ("rightleftharpoons", "\u{21CC}"), ("coloneqq", "\u{2254}"), ("coloneq", "\u{2254}"),
            ("eqqcolon", "\u{2255}"), ("eqcolon", "\u{2255}"), ("triangleq", "\u{225C}"),
            ("lesssim", "\u{2272}"), ("gtrsim", "\u{2273}"), ("leqslant", "\u{2A7D}"),
            ("geqslant", "\u{2A7E}"), ("subsetneq", "\u{228A}"), ("supsetneq", "\u{228B}"),
            ("nleq", "\u{2270}"), ("ngeq", "\u{2271}"), ("vDash", "\u{22A8}"),
            ("vdash", "\u{22A2}"), ("dashv", "\u{22A3}"), ("nvdash", "\u{22AC}"),
            ("nvDash", "\u{22AD}"), ("bowtie", "\u{22C8}")
        ]
        for (name, val) in relations {
            MTMathAtomFactory.folioAddSymbol(name, type: .relation, value: val)
        }

        let ordinaries: [(String, MTMathAtomType, String)] = [
            ("varnothing", .ordinary, "\u{2205}"), ("nexists", .ordinary, "\u{2204}"), ("complement", .ordinary, "\u{2201}"),
            ("checkmark", .ordinary, "\u{2713}"), ("Box", .ordinary, "\u{25A1}"), ("blacksquare", .ordinary, "\u{25A0}"),
            ("qed", .ordinary, "\u{25A0}"), ("dots", .ordinary, "\u{2026}"), ("dotsc", .ordinary, "\u{2026}"),
            ("dotsb", .ordinary, "\u{22EF}"), ("dotsm", .ordinary, "\u{22EF}"), ("dotsi", .ordinary, "\u{22EF}"),
            ("dotso", .ordinary, "\u{2026}"), ("lvert", .open, "|"), ("rvert", .close, "|"),
            ("lVert", .open, "\u{2016}"), ("rVert", .close, "\u{2016}"), ("llbracket", .open, "\u{27E6}"),
            ("rrbracket", .close, "\u{27E7}"), ("diamond", .binaryOperator, "\u{22C4}"),
            ("triangleleft", .binaryOperator, "\u{25C3}"), ("triangleright", .binaryOperator, "\u{25B9}")
        ]
        for (name, kind, val) in ordinaries {
            MTMathAtomFactory.folioAddSymbol(name, type: kind, value: val)
        }
    }
}
