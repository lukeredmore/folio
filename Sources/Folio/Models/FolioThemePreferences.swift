import Foundation

/// Shared `UserDefaults` keys used by both `Folio` and `FolioQuickLook`.
public enum FolioPreferenceKeys {
    public static let typography = "Folio.EditorTypographySettings.v2"
    public static let customThemes = "Folio.CustomEditorThemes.v1"
    public static let activeThemeData = "Folio.ActiveEditorThemeData.v1"
    public static let theme = "Folio.EditorTheme.v1"
    public static let appearanceMode = "Folio.AppearanceMode.v1"
    public static let textAlignment = "Folio.TextAlignment.v1"
    public static let tableLayoutMode = "Folio.TableLayoutMode.v1"
}

/// Read-only snapshot of Folio's active theme, appearance, typography, and layout preferences
/// for out-of-process consumers such as the Quick Look preview extension.
public struct FolioPreviewPreferences: Equatable, Sendable {
    public var theme: EditorTheme
    public var appearanceMode: EditorAppearanceMode
    public var typography: EditorTypographySettings
    public var textAlignment: EditorTextAlignment
    public var tableLayoutMode: TableLayoutMode

    public init(
        theme: EditorTheme = .daylight,
        appearanceMode: EditorAppearanceMode = .system,
        typography: EditorTypographySettings = .default,
        textAlignment: EditorTextAlignment = .left,
        tableLayoutMode: TableLayoutMode = .fullWidth
    ) {
        self.theme = theme
        self.appearanceMode = appearanceMode
        self.typography = typography
        self.textAlignment = textAlignment
        self.tableLayoutMode = tableLayoutMode
    }

    public static func mergeAvailableThemes(customThemes: [EditorTheme]) -> [EditorTheme] {
        let presets = EditorTheme.builtInThemes.map { preset -> EditorTheme in
            if let savedOverride = customThemes.first(where: {
                $0.id.caseInsensitiveCompare(preset.id) == .orderedSame
                    || $0.name.caseInsensitiveCompare(preset.name) == .orderedSame
            }) {
                return savedOverride
            }
            return preset
        }
        let nonPresetCustom = customThemes.filter { custom in
            !EditorTheme.builtInThemes.contains(where: {
                $0.id.caseInsensitiveCompare(custom.id) == .orderedSame
                    || $0.name.caseInsensitiveCompare(custom.name) == .orderedSame
            })
        }
        return presets + nonPresetCustom
    }

    public static func hostBundleIdentifier(forExtensionBundleIdentifier bundleID: String?) -> String {
        let trimmed = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.hasSuffix(".quicklook") {
            let host = String(trimmed.dropLast(".quicklook".count))
            if !host.isEmpty {
                return host
            }
        }
        return FolioAppIdentity(bundleIdentifier: bundleID).bundleIdentifier
    }

    public static func load(from userDefaults: UserDefaults?, systemIsDark: Bool) -> FolioPreviewPreferences {
        let appearanceMode =
            userDefaults?.string(forKey: FolioPreferenceKeys.appearanceMode)
            .flatMap(EditorAppearanceMode.init(rawValue:)) ?? .system

        let customThemes: [EditorTheme]
        if let customData = userDefaults?.data(forKey: FolioPreferenceKeys.customThemes),
            let decodedCustom = try? JSONDecoder().decode([EditorTheme].self, from: customData)
        {
            customThemes = decodedCustom
        } else {
            customThemes = []
        }

        let allAvailable = mergeAvailableThemes(customThemes: customThemes)
        var resolvedTheme: EditorTheme
        if let activeData = userDefaults?.data(forKey: FolioPreferenceKeys.activeThemeData),
            let decodedActive = try? JSONDecoder().decode(EditorTheme.self, from: activeData)
        {
            resolvedTheme = decodedActive
        } else if let rawTheme = userDefaults?.string(forKey: FolioPreferenceKeys.theme) {
            if let matched = allAvailable.first(where: {
                $0.id.caseInsensitiveCompare(rawTheme) == .orderedSame
                    || $0.name.caseInsensitiveCompare(rawTheme) == .orderedSame
            }) ?? EditorTheme(rawValue: rawTheme) {
                resolvedTheme = matched
            } else {
                resolvedTheme = .daylight
            }
            if let data = userDefaults?.data(forKey: FolioPreferenceKeys.typography),
                let decodedTypo = try? JSONDecoder().decode(EditorTypographySettings.self, from: data)
            {
                resolvedTheme.typography = decodedTypo
            }
        } else {
            resolvedTheme = .daylight
            if let data = userDefaults?.data(forKey: FolioPreferenceKeys.typography),
                let decodedTypo = try? JSONDecoder().decode(EditorTypographySettings.self, from: data)
            {
                resolvedTheme.typography = decodedTypo
            }
        }

        resolvedTheme.isDark = appearanceMode.resolvedIsDark(systemIsDark: systemIsDark)

        let textAlignment =
            userDefaults?.string(forKey: FolioPreferenceKeys.textAlignment)
            .flatMap(EditorTextAlignment.init(rawValue:)) ?? .left
        let tableLayoutMode =
            userDefaults?.string(forKey: FolioPreferenceKeys.tableLayoutMode)
            .flatMap(TableLayoutMode.init(rawValue:)) ?? .fullWidth

        return FolioPreviewPreferences(
            theme: resolvedTheme,
            appearanceMode: appearanceMode,
            typography: resolvedTheme.typography,
            textAlignment: textAlignment,
            tableLayoutMode: tableLayoutMode
        )
    }
}
