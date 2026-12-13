import CoreGraphics
import Foundation

/// Controls how a Markdown table lays out its columns relative to the prose page width.
public enum TableLayoutMode: String, Codable, CaseIterable, Equatable, Sendable {
    case fullWidth
    case pageWidth

    public var displayTitle: String {
        switch self {
        case .fullWidth: return "Full Width"
        case .pageWidth: return "Page Width"
        }
    }
}

/// Per-table layout state persisted across quits and document reopens.
public struct TableLayoutOverride: Codable, Equatable, Sendable {
    public var mode: TableLayoutMode?
    public var columnWidths: [CGFloat]?

    public init(mode: TableLayoutMode? = nil, columnWidths: [CGFloat]? = nil) {
        self.mode = mode
        self.columnWidths = columnWidths
    }

    public var isEmpty: Bool {
        mode == nil && (columnWidths == nil || columnWidths?.isEmpty == true)
    }
}

/// Pure layout calculations for full-width, page-width, and user-resized table columns.
public enum TableColumnLayout {
    public static let minDraggedColumnWidth: CGFloat = 48.0
    public static let defaultMinColumnWidth: CGFloat = 64.0
    public static let compactPageMinColumnWidth: CGFloat = 48.0

    /// Stable key identifying a table within a document across edits outside the table.
    public static func tableKey(headerCells: [String], occurrence: Int) -> String {
        let normalized =
            headerCells
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .joined(separator: "|")
        return "\(normalized)#\(occurrence)"
    }

    /// Computes final column widths for a table.
    ///
    /// - Parameters:
    ///   - naturalWidths: Unwrapped full-content width per column (including horizontal padding).
    ///   - minWordWidths: Minimum readable width per column (e.g. longest word + padding).
    ///   - containerWidth: Target prose/page width.
    ///   - mode: Effective layout mode (`.fullWidth` or `.pageWidth`).
    ///   - customWidths: Optional user-dragged column widths (used when count matches `naturalWidths`).
    /// - Returns: Final width in points for each column.
    public static func computeColumnWidths(
        naturalWidths: [CGFloat],
        minWordWidths: [CGFloat],
        containerWidth: CGFloat,
        mode: TableLayoutMode,
        customWidths: [CGFloat]?
    ) -> [CGFloat] {
        let numCols = naturalWidths.count
        guard numCols > 0 else { return [] }

        if let customWidths, customWidths.count == numCols {
            return customWidths.map { max(minDraggedColumnWidth, ceil($0)) }
        }

        let naturalSum = naturalWidths.reduce(0, +)
        if naturalSum > 0 && naturalSum < containerWidth {
            var expanded = naturalWidths
            let extra = containerWidth - naturalSum
            let perCol = floor(extra / CGFloat(numCols))
            expanded = expanded.map { $0 + perCol }
            let expandedSum = expanded.reduce(0, +)
            if expandedSum < containerWidth {
                expanded[numCols - 1] += (containerWidth - expandedSum)
            }
            return expanded
        }

        guard mode == .pageWidth, containerWidth > 0, naturalSum > containerWidth else {
            return naturalWidths
        }

        return computePageWidthColumns(
            naturalWidths: naturalWidths,
            minWordWidths: minWordWidths,
            targetWidth: containerWidth
        )
    }

    /// Shrinks wide columns to fit `targetWidth` with minimal (preferring zero) horizontal scroll,
    /// keeping short columns intact and distributing remaining width sublinearly so medium columns
    /// stay readable while very wide columns wrap.
    public static func computePageWidthColumns(
        naturalWidths: [CGFloat],
        minWordWidths: [CGFloat],
        targetWidth: CGFloat
    ) -> [CGFloat] {
        let numCols = naturalWidths.count
        guard numCols > 0 else { return [] }

        let maxReasonableFloor = max(84.0, floor(targetWidth / CGFloat(numCols) * 0.65))
        var floors: [CGFloat] = (0..<numCols).map { idx in
            let natural = naturalWidths[idx]
            let wordFloor = idx < minWordWidths.count ? minWordWidths[idx] : defaultMinColumnWidth
            let desiredFloor = max(60.0, min(wordFloor, maxReasonableFloor))
            return min(natural, desiredFloor)
        }

        var floorSum = floors.reduce(0, +)
        if floorSum > targetWidth {
            // Fall back to a tighter readable minimum so we still avoid horizontal scroll when possible.
            floors = naturalWidths.map { min($0, compactPageMinColumnWidth) }
            floorSum = floors.reduce(0, +)
            if floorSum >= targetWidth {
                return floors
            }
        }

        var widths = floors
        var remaining = targetWidth - floorSum
        var active = Array(repeating: true, count: numCols)

        // Iteratively water-fill remaining width using sublinear excess weights, capping at natural width.
        for _ in 0..<numCols {
            guard remaining > 0.5 else { break }
            var weights = Array(repeating: CGFloat(0), count: numCols)
            var totalWeight: CGFloat = 0
            for idx in 0..<numCols where active[idx] {
                let headroom = naturalWidths[idx] - widths[idx]
                if headroom <= 0.5 {
                    active[idx] = false
                } else {
                    let weight = pow(headroom, 0.7)
                    weights[idx] = weight
                    totalWeight += weight
                }
            }
            guard totalWeight > 0 else { break }

            var cappedAny = false
            var distributed: CGFloat = 0
            for idx in 0..<numCols where weights[idx] > 0 {
                let share = remaining * (weights[idx] / totalWeight)
                let headroom = naturalWidths[idx] - widths[idx]
                if share >= headroom {
                    widths[idx] = naturalWidths[idx]
                    distributed += headroom
                    active[idx] = false
                    cappedAny = true
                } else {
                    let rounded = floor(share)
                    widths[idx] += rounded
                    distributed += rounded
                }
            }
            remaining = max(0, remaining - distributed)
            if !cappedAny {
                break
            }
        }

        // Assign any sub-pixel rounding remainder to the widest active column (or widest column overall).
        let finalSum = widths.reduce(0, +)
        if finalSum < targetWidth {
            let expandableIndices: [Int] = (0..<numCols).filter { idx in widths[idx] < naturalWidths[idx] }
            let widestExpandable: Int? = expandableIndices.max { lhs, rhs in widths[lhs] < widths[rhs] }
            let widestOverall: Int? = (0..<numCols).max { lhs, rhs in widths[lhs] < widths[rhs] }
            let targetIdx: Int = widestExpandable ?? widestOverall ?? (numCols - 1)
            widths[targetIdx] += floor(targetWidth - finalSum)
        }

        return widths
    }
}

/// Persists per-document table layout overrides (mode and dragged column widths) across quits and reopens.
///
/// Mirrors `UndoTimelineStore`: production `UserDefaults.standard` writes to Application Support
/// (`table_layouts.json`), while isolated test suites stay inside their own `UserDefaults` or explicit URL.
@MainActor
public final class TableLayoutStore {
    public nonisolated static let defaultsKey = "Folio.TableLayouts.v1"
    public nonisolated static let maxPersistedDocuments = 256

    public var layoutsByDocument: [String: [String: TableLayoutOverride]] = [:]
    public var hasLoaded: Bool = false
    public let storageFileURL: URL?

    public init(storageFileURL: URL? = nil) {
        self.storageFileURL = storageFileURL
    }

    public nonisolated static func defaultStorageFileURL(
        for defaults: UserDefaults,
        identity: FolioAppIdentity = .current
    ) -> URL? {
        guard defaults === UserDefaults.standard,
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else {
            return nil
        }
        return identity.tableLayoutsFileURL(in: appSupport)
    }

    public func loadIfNeeded(from defaults: UserDefaults) {
        guard !hasLoaded else { return }
        hasLoaded = true

        if let fileURL = storageFileURL ?? Self.defaultStorageFileURL(for: defaults) {
            if let data = try? Data(contentsOf: fileURL),
                let decoded = try? JSONDecoder().decode([String: [String: TableLayoutOverride]].self, from: data)
            {
                layoutsByDocument = decoded
                return
            }
            layoutsByDocument = [:]
            return
        }

        if let data = defaults.data(forKey: Self.defaultsKey),
            let decoded = try? JSONDecoder().decode([String: [String: TableLayoutOverride]].self, from: data)
        {
            layoutsByDocument = decoded
        } else {
            layoutsByDocument = [:]
        }
    }

    public func overrides(forDocument documentKey: String) -> [String: TableLayoutOverride] {
        layoutsByDocument[documentKey] ?? [:]
    }

    public func setOverride(
        _ override: TableLayoutOverride,
        forDocument documentKey: String,
        tableKey: String,
        defaults: UserDefaults
    ) {
        loadIfNeeded(from: defaults)
        var docOverrides = layoutsByDocument[documentKey] ?? [:]
        if override.isEmpty {
            docOverrides.removeValue(forKey: tableKey)
        } else {
            docOverrides[tableKey] = override
        }
        if docOverrides.isEmpty {
            layoutsByDocument.removeValue(forKey: documentKey)
        } else {
            layoutsByDocument[documentKey] = docOverrides
        }
        persist(to: defaults)
    }

    public func persist(to defaults: UserDefaults) {
        var bounded = layoutsByDocument
        if bounded.count > Self.maxPersistedDocuments {
            let keysToKeep = Array(bounded.keys.sorted().suffix(Self.maxPersistedDocuments))
            bounded = Dictionary(uniqueKeysWithValues: keysToKeep.compactMap { k in bounded[k].map { (k, $0) } })
        }
        guard let encoded = try? JSONEncoder().encode(bounded) else { return }

        if let fileURL = storageFileURL ?? Self.defaultStorageFileURL(for: defaults) {
            try? FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? encoded.write(to: fileURL, options: .atomic)
        } else {
            defaults.set(encoded, forKey: Self.defaultsKey)
        }
    }
}
