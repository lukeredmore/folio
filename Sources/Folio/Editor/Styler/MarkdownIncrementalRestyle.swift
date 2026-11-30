import AppKit
import Foundation

package enum MarkdownRestyleOutcome {
    case restyled(MarkdownStyleResult)
    case needsFullRestyle(MarkdownFullRestyleReason)
}

extension MarkdownLiveStyler {
    /// Restyles only the line regions that `edit` and the selection change since `previous` can
    /// affect, and keeps the attributes, decorations, and headings of every other line. The
    /// result equals a full restyle — when that cannot be shown, nothing is kept and the caller
    /// must run `styleDocument`.
    package static func restyleIncrementally(
        _ storage: NSTextStorage,
        parameters: MarkdownStyleParameters,
        selectedRange: NSRange,
        previous: MarkdownStyleRecord,
        edit: MarkdownTextEdit?
    ) -> MarkdownRestyleOutcome {
        let string = storage.string
        let text = string as NSString
        let plan: MarkdownRestylePlan
        switch MarkdownRestylePlan.make(
            previous: previous, text: text, parameters: parameters, selectedRange: selectedRange, edit: edit
        ) {
        case .success(let value): plan = value
        case .failure(let failure): return .needsFullRestyle(failure.reason)
        }

        let syntax = edit == nil ? previous.syntax : MarkdownParsedDocument.parse(string, sourceCodeMode: false)
        if edit != nil {
            guard previous.syntax.matchesOutsideRegions(newSyntax: syntax, plan: plan) else {
                return .needsFullRestyle(.astChangedOutsideRegions)
            }
            for region in plan.regions {
                if let endLine = region.newEndLine,
                    !syntax.hasCheckpoint(atLine: endLine, location: NSMaxRange(region.newRange))
                {
                    return .needsFullRestyle(.regionDidNotEndAtCheckpoint)
                }
            }
        }

        let macroState = resolveIncrementalMacros(
            string: string,
            text: text,
            parameters: parameters,
            previous: previous,
            plan: plan,
            edit: edit
        )
        guard macroState.macros == previous.documentMacros else {
            return .needsFullRestyle(.documentMacrosChanged)
        }

        let span = EditorPerfPhase.applyStyles.begin()
        defer { span.end() }
        if edit != nil {
            LaTeXBlockStyleCache.invalidate(for: storage)
        }
        LaTeXMathRenderer.setDocumentMacros(macroState.macros)

        let totalLines = syntax.lineCount
        var passes: [MarkdownStylePass] = []
        passes.reserveCapacity(plan.regions.count)
        for region in plan.regions {
            let lastRegionLine = region.newEndLine.map { $0 - 1 } ?? totalLines
            let lineWindow: ClosedRange<Int>? =
                region.newRange.length > 0 && region.newStartLine <= lastRegionLine
                ? (region.newStartLine...lastRegionLine)
                : nil
            let pass = MarkdownStylePass(
                storage: storage,
                string: string,
                nsString: text,
                parameters: parameters,
                selectedRange: selectedRange,
                syntax: syntax,
                lineWindow: lineWindow,
                isEmptyWindow: lineWindow == nil
            )
            storage.beginEditing()
            if region.newRange.length > 0 {
                storage.setAttributes(pass.baseAttributes, range: region.newRange)
            }
            pass.paintRegion()
            storage.endEditing()
            passes.append(pass)
        }

        let decorations = MarkdownDecorationPhases(
            lines: splice(previous.decorations.lines, plan, passes.map(\.decorations.lines)),
            deferredInline: splice(previous.decorations.deferredInline, plan, passes.map(\.decorations.deferredInline)),
            links: splice(previous.decorations.links, plan, passes.map(\.decorations.links))
        )
        let headings = splice(previous.headings, plan, passes.map(\.headings))
        let checkpoints = mergeCheckpoints(kept: plan.keptCheckpoints, passes: passes)
        let balancedCheckpoints =
            macroState.recomputeBalance
            ? areBracesBalancedAtCheckpoints(
                in: text,
                checkpoints: checkpoints,
                hasMacroKeywords: macroState.hasMacroKeywords
            )
            : macroState.macrosBalancedAtCheckpoints

        let record = MarkdownStyleRecord(
            text: text,
            parameters: parameters,
            selectedRange: selectedRange,
            syntax: syntax,
            documentMacros: macroState.macros,
            hasMacroKeywords: macroState.hasMacroKeywords,
            macrosBalancedAtCheckpoints: balancedCheckpoints,
            checkpoints: checkpoints,
            decorations: decorations,
            headings: headings
        )
        return .restyled(
            MarkdownStyleResult(
                analysis: MarkdownDocumentAnalysis(headings: headings, decorations: decorations.all),
                record: record,
                restyledRanges: plan.regions.map(\.newRange)
            ))
    }

    private static func resolveIncrementalMacros(
        string: String,
        text: NSString,
        parameters: MarkdownStyleParameters,
        previous: MarkdownStyleRecord,
        plan: MarkdownRestylePlan,
        edit: MarkdownTextEdit?
    ) -> (
        macros: [String: LaTeXMacroDefinition],
        hasMacroKeywords: Bool,
        macrosBalancedAtCheckpoints: Bool,
        recomputeBalance: Bool
    ) {
        guard edit != nil, !parameters.sourceCodeMode else {
            return (
                previous.documentMacros,
                previous.hasMacroKeywords,
                previous.macrosBalancedAtCheckpoints,
                false
            )
        }

        if !previous.hasMacroKeywords {
            let introducedMacroKeyword = plan.regions.contains { region in
                containsMacroKeywords(in: text, range: region.newRange)
            }
            if !introducedMacroKeyword {
                return ([:], false, true, false)
            }
        } else if previous.macrosBalancedAtCheckpoints {
            let touchedBackslash = plan.regions.contains { region in
                (region.oldRange.length > 0
                    && previous.text.range(of: "\\", options: .literal, range: region.oldRange).location != NSNotFound)
                    || (region.newRange.length > 0
                        && text.range(of: "\\", options: .literal, range: region.newRange).location != NSNotFound)
            }
            if !touchedBackslash {
                return (previous.documentMacros, true, true, false)
            }
        }

        let fullRange = NSRange(location: 0, length: text.length)
        let hasKeywords = containsMacroKeywords(in: text, range: fullRange)
        let macros = hasKeywords ? LaTeXMacroExpander.extractDocumentMacros(from: string) : [:]
        return (macros, hasKeywords, true, hasKeywords)
    }

    /// Previous items outside the regions, moved past the edit, with each region's new items in
    /// its place. Advances a single region cursor in $O(D + R)$ time without heap-filtering per item.
    private static func splice<Item: MarkdownPositioned>(
        _ previous: [Item],
        _ plan: MarkdownRestylePlan,
        _ fresh: [[Item]]
    ) -> [Item] {
        let regions = plan.regions
        let regionCount = regions.count
        let shift = plan.shift
        let freshCount = fresh.reduce(0) { $0 + $1.count }
        var result: [Item] = []
        result.reserveCapacity(previous.count + freshCount)

        var regionCursor = 0
        var emittedFreshUpTo = 0

        for item in previous {
            let location = item.location
            while regionCursor < regionCount && location >= NSMaxRange(regions[regionCursor].oldRange) {
                if emittedFreshUpTo <= regionCursor {
                    result.append(contentsOf: fresh[regionCursor])
                    emittedFreshUpTo = regionCursor + 1
                }
                regionCursor += 1
            }
            if regionCursor < regionCount && NSLocationInRange(location, regions[regionCursor].oldRange) {
                if emittedFreshUpTo <= regionCursor {
                    result.append(contentsOf: fresh[regionCursor])
                    emittedFreshUpTo = regionCursor + 1
                }
                continue
            }
            result.append(shift.map { item.moved(by: $0) } ?? item)
        }

        while emittedFreshUpTo < regionCount {
            result.append(contentsOf: fresh[emittedFreshUpTo])
            emittedFreshUpTo += 1
        }
        return result
    }

    /// Merges sorted `kept` checkpoints and sorted per-region pass checkpoints in $O(C)$ linear order.
    private static func mergeCheckpoints(
        kept: [MarkdownStyleCheckpoint],
        passes: [MarkdownStylePass]
    ) -> [MarkdownStyleCheckpoint] {
        let freshCount = passes.reduce(0) { $0 + $1.checkpoints.count }
        guard freshCount > 0 else { return kept }
        guard !kept.isEmpty else {
            var out: [MarkdownStyleCheckpoint] = []
            out.reserveCapacity(freshCount)
            for pass in passes {
                out.append(contentsOf: pass.checkpoints)
            }
            return out
        }

        var merged: [MarkdownStyleCheckpoint] = []
        merged.reserveCapacity(kept.count + freshCount)
        var keptIdx = 0
        for pass in passes {
            for cp in pass.checkpoints {
                while keptIdx < kept.count && kept[keptIdx].lineRange.location < cp.lineRange.location {
                    merged.append(kept[keptIdx])
                    keptIdx += 1
                }
                merged.append(cp)
            }
        }
        if keptIdx < kept.count {
            merged.append(contentsOf: kept[keptIdx...])
        }
        return merged
    }
}

/// An item whose place in the document is one character location.
protocol MarkdownPositioned {
    var location: Int { get }
    func moved(by shift: MarkdownRestyleShift) -> Self
}

extension LineDecoration: MarkdownPositioned {
    var location: Int { lineRange.location }

    func moved(by shift: MarkdownRestyleShift) -> LineDecoration {
        location >= shift.oldBoundary ? shifted(by: shift.delta) : self
    }
}

extension OutlineHeading: MarkdownPositioned {
    var location: Int { characterLocation }

    func moved(by shift: MarkdownRestyleShift) -> OutlineHeading {
        location >= shift.oldBoundary ? shifted(by: shift.delta, lines: shift.lineDelta) : self
    }
}
