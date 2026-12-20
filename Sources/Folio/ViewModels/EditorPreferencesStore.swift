import AppKit
import Combine
@_exported import FolioEditor
@_exported import FolioModels
import Foundation
import Observation
import SwiftUI

/// App-wide editor appearance, theme, typography, print layout, remote media auth, and recent files.
///
/// One `EditorPreferencesStore` is shared across all open document windows/tabs in a
/// `DocumentWindowRegistry`, so changing a theme, mode, or preference updates every window
/// directly via Swift Observation without copying fields across N per-tab view models or
/// subscribing to `NSApp.effectiveAppearance` N times.
@MainActor
@Observable
public final class EditorPreferencesStore {

    // MARK: - UserDefaults Keys

    public nonisolated static let typographyDefaultsKey = "Folio.EditorTypographySettings.v2"
    public nonisolated static let customThemesDefaultsKey = "Folio.CustomEditorThemes.v1"
    public nonisolated static let activeThemeDataDefaultsKey = "Folio.ActiveEditorThemeData.v1"
    public nonisolated static let recentFilePathsDefaultsKey = "Folio.RecentFilePaths.v1"
    public nonisolated static let themeDefaultsKey = "Folio.EditorTheme.v1"
    public nonisolated static let appearanceModeDefaultsKey = "Folio.AppearanceMode.v1"
    public nonisolated static let sourceCodeModeDefaultsKey = "Folio.SourceCodeMode.v1"
    public nonisolated static let focusModeDefaultsKey = "Folio.FocusMode.v1"
    public nonisolated static let typewriterModeDefaultsKey = "Folio.TypewriterMode.v1"
    public nonisolated static let spellCheckEnabledDefaultsKey = "Folio.SpellCheckEnabled.v1"
    public nonisolated static let sourceLineWidthDefaultsKey = "Folio.SourceLineWidth.v1"
    public nonisolated static let textAlignmentDefaultsKey = "Folio.TextAlignment.v1"
    public nonisolated static let tableLayoutModeDefaultsKey = "Folio.TableLayoutMode.v1"
    public nonisolated static let printPaperSizeDefaultsKey = "Folio.PrintPaperSize.v1"
    public nonisolated static let printOrientationDefaultsKey = "Folio.PrintOrientation.v1"
    public nonisolated static let printMarginsDefaultsKey = "Folio.PrintMargins.v1"
    public nonisolated static let mediaCurlCommandPrefixDefaultsKey = "Folio.MediaCurlCommandPrefix.v1"
    public nonisolated static let mediaUseSSHAuthDefaultsKey = "Folio.MediaUseSSHAuth.v1"
    public nonisolated static let mediaSSHIdentityFileDefaultsKey = "Folio.MediaSSHIdentityFile.v1"
    public nonisolated static let mediaSSHUserDefaultsKey = "Folio.MediaSSHUser.v1"
    public nonisolated static let webSessionCookieFileDefaultsKey = "Folio.WebSessionCookieFile.v1"
    public nonisolated static let trustedEmbedDomainsDefaultsKey = "Folio.TrustedEmbedDomains.v1"
    public nonisolated static let wikiBaseURLDefaultsKey = "Folio.WikiBaseURL.v1"
    public nonisolated static let wikiEmbedTemplatesDefaultsKey = "Folio.WikiEmbedTemplates.v1"

    // MARK: - Dependencies & Internal Synchronization Flags

    private final class WeakMutationObserver {
        weak var owner: AnyObject?
        let handler: @MainActor () -> Void

        init(owner: AnyObject, handler: @escaping @MainActor () -> Void) {
            self.owner = owner
            self.handler = handler
        }
    }

    @ObservationIgnored public let userDefaults: UserDefaults
    @ObservationIgnored public let remoteWorkspaceManager: RemoteWorkspaceManager
    @ObservationIgnored private var mutationObservers: [WeakMutationObserver] = []
    @ObservationIgnored private var isRestoringState: Bool = true
    @ObservationIgnored private var isSyncingThemeTypography: Bool = false
    @ObservationIgnored private var isSyncingThemeAppearance: Bool = false
    @ObservationIgnored private var cancellables: Set<AnyCancellable> = []

    func addObserver(owner: AnyObject, _ handler: @escaping @MainActor () -> Void) {
        mutationObservers.removeAll { $0.owner == nil }
        mutationObservers.append(WeakMutationObserver(owner: owner, handler: handler))
    }

    private func notifyPreferenceMutated() {
        mutationObservers.removeAll { $0.owner == nil }
        for observer in mutationObservers where observer.owner != nil {
            observer.handler()
        }
    }

    // MARK: - Appearance, Theme & Typography

    public var appearanceMode: EditorAppearanceMode = .system {
        didSet {
            syncThemeAppearance()
            guard !isRestoringState, appearanceMode != oldValue else { return }
            userDefaults.set(appearanceMode.rawValue, forKey: Self.appearanceModeDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    public var systemIsDark: Bool = false {
        didSet {
            syncThemeAppearance()
            if !isRestoringState, systemIsDark != oldValue {
                notifyPreferenceMutated()
            }
        }
    }

    public var effectiveIsDark: Bool {
        appearanceMode.resolvedIsDark(systemIsDark: systemIsDark)
    }

    public var customThemes: [EditorTheme] = [] {
        didSet {
            guard !isRestoringState, customThemes != oldValue else { return }
            if let encoded = try? JSONEncoder().encode(customThemes) {
                userDefaults.set(encoded, forKey: Self.customThemesDefaultsKey)
            }
            notifyPreferenceMutated()
        }
    }

    public var theme: EditorTheme = .daylight {
        didSet {
            let dark = effectiveIsDark
            if !isSyncingThemeAppearance && theme.isDark != dark {
                isSyncingThemeAppearance = true
                theme.isDark = dark
                isSyncingThemeAppearance = false
                return
            }
            if !isSyncingThemeTypography && typography != theme.typography {
                isSyncingThemeTypography = true
                typography = theme.typography
                isSyncingThemeTypography = false
            }
            guard !isRestoringState, theme != oldValue else { return }
            persistActiveThemeState()
            notifyPreferenceMutated()
        }
    }

    public var typography: EditorTypographySettings = .default {
        didSet {
            if !isSyncingThemeTypography && theme.typography != typography {
                isSyncingThemeTypography = true
                theme.typography = typography
                isSyncingThemeTypography = false
            }
            guard !isRestoringState, typography != oldValue else { return }
            persistActiveThemeState()
            notifyPreferenceMutated()
        }
    }

    // MARK: - Editor Modes & Reflow

    public var sourceCodeMode: Bool = false {
        didSet {
            guard !isRestoringState, sourceCodeMode != oldValue else { return }
            userDefaults.set(sourceCodeMode, forKey: Self.sourceCodeModeDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    public var prettyModeEnabled: Bool = true {
        didSet {
            guard !isRestoringState, prettyModeEnabled != oldValue else { return }
            notifyPreferenceMutated()
        }
    }

    public var focusMode: Bool = false {
        didSet {
            guard !isRestoringState, focusMode != oldValue else { return }
            userDefaults.set(focusMode, forKey: Self.focusModeDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    public var typewriterMode: Bool = false {
        didSet {
            guard !isRestoringState, typewriterMode != oldValue else { return }
            userDefaults.set(typewriterMode, forKey: Self.typewriterModeDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    public var spellCheckEnabled: Bool = false {
        didSet {
            guard !isRestoringState, spellCheckEnabled != oldValue else { return }
            userDefaults.set(spellCheckEnabled, forKey: Self.spellCheckEnabledDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    /// Column width that edited paragraphs are hard-wrapped to in the Markdown source (0 = off).
    public var sourceLineWidth: Int = MarkdownSourceReflow.defaultWidth {
        didSet {
            guard !isRestoringState, sourceLineWidth != oldValue else { return }
            userDefaults.set(sourceLineWidth, forKey: Self.sourceLineWidthDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    /// Editor-wide alignment for prose.
    public var textAlignment: EditorTextAlignment = .left {
        didSet {
            guard !isRestoringState, textAlignment != oldValue else { return }
            userDefaults.set(textAlignment.rawValue, forKey: Self.textAlignmentDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    /// Default layout mode for Markdown tables (Full Width with scroll, or Page Width).
    public var tableLayoutMode: TableLayoutMode = .fullWidth {
        didSet {
            guard !isRestoringState, tableLayoutMode != oldValue else { return }
            userDefaults.set(tableLayoutMode.rawValue, forKey: Self.tableLayoutModeDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    // MARK: - Print & Page Setup

    public var printPaperSize: PrintPaperSize = .letter {
        didSet {
            guard !isRestoringState, printPaperSize != oldValue else { return }
            userDefaults.set(printPaperSize.rawValue, forKey: Self.printPaperSizeDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    public var printOrientation: PrintOrientation = .portrait {
        didSet {
            guard !isRestoringState, printOrientation != oldValue else { return }
            userDefaults.set(printOrientation.rawValue, forKey: Self.printOrientationDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    public var printMargins: PrintPageMargins = .default {
        didSet {
            guard !isRestoringState, printMargins != oldValue else { return }
            if let encoded = try? JSONEncoder().encode(printMargins) {
                userDefaults.set(encoded, forKey: Self.printMarginsDefaultsKey)
            }
            notifyPreferenceMutated()
        }
    }

    // MARK: - Remote Media, SSH Auth & Wiki Session

    public var mediaCurlCommandPrefix: String = FolioMediaImageCache.defaultCurlCommandPrefix {
        didSet {
            FolioMediaImageCache.shared.curlCommandPrefix = mediaCurlCommandPrefix
            guard !isRestoringState, mediaCurlCommandPrefix != oldValue else { return }
            userDefaults.set(mediaCurlCommandPrefix, forKey: Self.mediaCurlCommandPrefixDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    public var useSSHAuthForMedia: Bool = false {
        didSet {
            syncMediaSSHAuthConfig()
            guard !isRestoringState, useSSHAuthForMedia != oldValue else { return }
            userDefaults.set(useSSHAuthForMedia, forKey: Self.mediaUseSSHAuthDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    public var mediaSSHIdentityFile: String = "" {
        didSet {
            syncMediaSSHAuthConfig()
            guard !isRestoringState, mediaSSHIdentityFile != oldValue else { return }
            userDefaults.set(mediaSSHIdentityFile, forKey: Self.mediaSSHIdentityFileDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    public var mediaSSHUser: String = "" {
        didSet {
            syncMediaSSHAuthConfig()
            guard !isRestoringState, mediaSSHUser != oldValue else { return }
            userDefaults.set(mediaSSHUser, forKey: Self.mediaSSHUserDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    public var webSessionCookieFile: String = "" {
        didSet {
            syncWebSession()
            guard !isRestoringState, webSessionCookieFile != oldValue else { return }
            userDefaults.set(webSessionCookieFile, forKey: Self.webSessionCookieFileDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    public var trustedEmbedDomains: String = "" {
        didSet {
            syncWebSession()
            guard !isRestoringState, trustedEmbedDomains != oldValue else { return }
            userDefaults.set(trustedEmbedDomains, forKey: Self.trustedEmbedDomainsDefaultsKey)
            FolioMediaImageCache.shared.clearRemoteCache()
            notifyPreferenceMutated()
        }
    }

    public var wikiBaseURL: String = "" {
        didSet {
            syncWebSession()
            guard !isRestoringState, wikiBaseURL != oldValue else { return }
            userDefaults.set(wikiBaseURL, forKey: Self.wikiBaseURLDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    public var wikiEmbedTemplates: String = "" {
        didSet {
            syncWebSession()
            guard !isRestoringState, wikiEmbedTemplates != oldValue else { return }
            userDefaults.set(wikiEmbedTemplates, forKey: Self.wikiEmbedTemplatesDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    // MARK: - App-Wide Recent Files

    public var recentFileURLs: [URL] = [] {
        didSet {
            guard !isRestoringState, recentFileURLs != oldValue else { return }
            userDefaults.set(recentFileURLs.map(\.path), forKey: Self.recentFilePathsDefaultsKey)
            notifyPreferenceMutated()
        }
    }

    // MARK: - Initialization & Restoration

    public init(
        userDefaults: UserDefaults = .standard,
        remoteWorkspaceManager: RemoteWorkspaceManager? = nil
    ) {
        self.userDefaults = userDefaults
        self.remoteWorkspaceManager = remoteWorkspaceManager ?? RemoteWorkspaceManager(userDefaults: userDefaults)
        restoreFromDefaults()
    }

    private func restoreFromDefaults() {
        isRestoringState = true
        if userDefaults === UserDefaults.standard {
            systemIsDark = EditorAppearanceMode.currentSystemIsDark
            if let app = NSApp {
                app.publisher(for: \.effectiveAppearance)
                    .receive(on: RunLoop.main)
                    .sink { [weak self] appearance in
                        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                        self?.systemIsDark = isDark
                    }
                    .store(in: &cancellables)
            }
        } else {
            systemIsDark = false
        }

        let loadedCustomThemes: [EditorTheme]
        if let customData = userDefaults.data(forKey: Self.customThemesDefaultsKey),
            let decodedCustom = try? JSONDecoder().decode([EditorTheme].self, from: customData)
        {
            loadedCustomThemes = decodedCustom
        } else {
            loadedCustomThemes = []
        }
        customThemes = loadedCustomThemes

        let allAvailable = Self.mergeAvailableThemes(customThemes: loadedCustomThemes)
        var restoredTheme: EditorTheme
        if let activeData = userDefaults.data(forKey: Self.activeThemeDataDefaultsKey),
            let decodedActive = try? JSONDecoder().decode(EditorTheme.self, from: activeData)
        {
            restoredTheme = decodedActive
        } else if let rawTheme = userDefaults.string(forKey: Self.themeDefaultsKey) {
            if let matched = allAvailable.first(where: {
                $0.id.caseInsensitiveCompare(rawTheme) == .orderedSame || $0.name.caseInsensitiveCompare(rawTheme) == .orderedSame
            }) ?? EditorTheme(rawValue: rawTheme) {
                restoredTheme = matched
            } else {
                restoredTheme = .daylight
            }
            if let data = userDefaults.data(forKey: Self.typographyDefaultsKey),
                let decodedTypo = try? JSONDecoder().decode(EditorTypographySettings.self, from: data)
            {
                restoredTheme.typography = decodedTypo
            }
        } else {
            restoredTheme = .daylight
            if let data = userDefaults.data(forKey: Self.typographyDefaultsKey),
                let decodedTypo = try? JSONDecoder().decode(EditorTypographySettings.self, from: data)
            {
                restoredTheme.typography = decodedTypo
            }
        }

        if let rawAppearance = userDefaults.string(forKey: Self.appearanceModeDefaultsKey),
            let decodedAppearance = EditorAppearanceMode(rawValue: rawAppearance)
        {
            appearanceMode = decodedAppearance
        } else {
            appearanceMode = .system
        }

        restoredTheme.isDark = effectiveIsDark
        theme = restoredTheme
        typography = restoredTheme.typography

        sourceCodeMode = userDefaults.bool(forKey: Self.sourceCodeModeDefaultsKey)
        focusMode = userDefaults.bool(forKey: Self.focusModeDefaultsKey)
        typewriterMode = userDefaults.bool(forKey: Self.typewriterModeDefaultsKey)
        spellCheckEnabled = userDefaults.bool(forKey: Self.spellCheckEnabledDefaultsKey)
        restorePageLayoutSettings()
        if userDefaults.object(forKey: Self.sourceLineWidthDefaultsKey) != nil {
            sourceLineWidth = max(0, userDefaults.integer(forKey: Self.sourceLineWidthDefaultsKey))
        } else {
            sourceLineWidth = MarkdownSourceReflow.defaultWidth
        }

        if let savedCurlPrefix = userDefaults.string(forKey: Self.mediaCurlCommandPrefixDefaultsKey) {
            let trimmed = savedCurlPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
            mediaCurlCommandPrefix = trimmed.isEmpty ? FolioMediaImageCache.defaultCurlCommandPrefix : savedCurlPrefix
        } else {
            mediaCurlCommandPrefix = FolioMediaImageCache.defaultCurlCommandPrefix
        }
        useSSHAuthForMedia = userDefaults.bool(forKey: Self.mediaUseSSHAuthDefaultsKey)
        mediaSSHIdentityFile = userDefaults.string(forKey: Self.mediaSSHIdentityFileDefaultsKey) ?? ""
        mediaSSHUser = userDefaults.string(forKey: Self.mediaSSHUserDefaultsKey) ?? ""
        webSessionCookieFile = userDefaults.string(forKey: Self.webSessionCookieFileDefaultsKey) ?? ""
        trustedEmbedDomains = userDefaults.string(forKey: Self.trustedEmbedDomainsDefaultsKey) ?? ""
        wikiBaseURL = userDefaults.string(forKey: Self.wikiBaseURLDefaultsKey) ?? ""
        wikiEmbedTemplates = userDefaults.string(forKey: Self.wikiEmbedTemplatesDefaultsKey) ?? ""
        syncWebSession()
        FolioMediaImageCache.shared.curlCommandPrefix = mediaCurlCommandPrefix
        syncMediaSSHAuthConfig()

        if let savedRecentPaths = userDefaults.stringArray(forKey: Self.recentFilePathsDefaultsKey) {
            let fm = FileManager.default
            recentFileURLs = savedRecentPaths.compactMap { path in
                var isDir: ObjCBool = false
                guard !path.isEmpty,
                    fm.fileExists(atPath: path, isDirectory: &isDir),
                    !isDir.boolValue
                else {
                    return nil
                }
                return URL(fileURLWithPath: path)
            }
        } else {
            recentFileURLs = []
        }

        remoteWorkspaceManager.$mounts
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncMediaSSHAuthConfig()
                }
            }
            .store(in: &cancellables)

        isRestoringState = false
    }

    private func restorePageLayoutSettings() {
        textAlignment =
            userDefaults.string(forKey: Self.textAlignmentDefaultsKey)
            .flatMap(EditorTextAlignment.init(rawValue:)) ?? .left
        tableLayoutMode =
            userDefaults.string(forKey: Self.tableLayoutModeDefaultsKey)
            .flatMap(TableLayoutMode.init(rawValue:)) ?? .fullWidth
        printPaperSize =
            userDefaults.string(forKey: Self.printPaperSizeDefaultsKey)
            .flatMap(PrintPaperSize.init(rawValue:)) ?? .letter
        printOrientation =
            userDefaults.string(forKey: Self.printOrientationDefaultsKey)
            .flatMap(PrintOrientation.init(rawValue:)) ?? .portrait
        if let data = userDefaults.data(forKey: Self.printMarginsDefaultsKey),
            let decoded = try? JSONDecoder().decode(PrintPageMargins.self, from: data)
        {
            printMargins = decoded
        } else {
            printMargins = .default
        }
    }

    private func syncThemeAppearance() {
        let dark = effectiveIsDark
        if !isSyncingThemeAppearance && theme.isDark != dark {
            isSyncingThemeAppearance = true
            theme.isDark = dark
            isSyncingThemeAppearance = false
        }
    }

    func persistActiveThemeState() {
        userDefaults.set(theme.rawValue, forKey: Self.themeDefaultsKey)
        if let encodedTheme = try? JSONEncoder().encode(theme) {
            userDefaults.set(encodedTheme, forKey: Self.activeThemeDataDefaultsKey)
        }
        if let encodedTypo = try? JSONEncoder().encode(typography) {
            userDefaults.set(encodedTypo, forKey: Self.typographyDefaultsKey)
        }
    }

    // MARK: - Theme & Typography Operations

    public static func mergeAvailableThemes(customThemes: [EditorTheme]) -> [EditorTheme] {
        let presets = EditorTheme.builtInThemes.map { preset -> EditorTheme in
            if let savedOverride = customThemes.first(where: {
                $0.id.caseInsensitiveCompare(preset.id) == .orderedSame || $0.name.caseInsensitiveCompare(preset.name) == .orderedSame
            }) {
                return savedOverride
            }
            return preset
        }
        let nonPresetCustom = customThemes.filter { custom in
            !EditorTheme.builtInThemes.contains(where: {
                $0.id.caseInsensitiveCompare(custom.id) == .orderedSame || $0.name.caseInsensitiveCompare(custom.name) == .orderedSame
            })
        }
        return presets + nonPresetCustom
    }

    public var availableThemes: [EditorTheme] {
        Self.mergeAvailableThemes(customThemes: customThemes)
    }

    public var savedReferenceForCurrentTheme: EditorTheme? {
        availableThemes.first {
            $0.id == theme.id || $0.name.caseInsensitiveCompare(theme.name) == .orderedSame
        }
    }

    public var isCurrentThemeModified: Bool {
        guard let reference = savedReferenceForCurrentTheme else { return true }
        return !theme.hasSameDefinition(as: reference)
    }

    public var defaultPresetForCurrentTheme: EditorTheme? {
        theme.defaultPreset
    }

    public var canResetCurrentPresetToDefault: Bool {
        guard let factoryDefault = defaultPresetForCurrentTheme else { return false }
        return !theme.hasSameDefinition(as: factoryDefault)
    }

    public var printTheme: EditorTheme {
        guard theme.isDark else { return theme }
        if theme.usesSeparateDarkPalette {
            return theme.withAppearance(isDark: false)
        }
        var light = EditorTheme.daylight.withAppearance(isDark: false)
        light.typography = typography
        return light
    }

    public func selectTheme(_ selected: EditorTheme) {
        theme = selected
    }

    public func selectTheme(id: String) {
        if let found = availableThemes.first(where: {
            $0.id == id || $0.name.caseInsensitiveCompare(id) == .orderedSame
        }) {
            theme = found
        }
    }

    @discardableResult
    public func saveCurrentTheme() -> EditorTheme {
        saveCurrentTheme(as: theme.name)
    }

    @discardableResult
    public func saveCurrentTheme(as name: String) -> EditorTheme {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmed.isEmpty ? "Custom Theme" : trimmed

        if let preset = EditorTheme.builtInPreset(id: resolvedName) {
            var savedPreset = theme
            savedPreset.id = preset.id
            savedPreset.name = preset.name
            savedPreset.isBuiltIn = true
            savedPreset.basePresetID = preset.id

            if savedPreset.hasSameDefinition(as: preset) {
                customThemes.removeAll {
                    $0.id.caseInsensitiveCompare(preset.id) == .orderedSame || $0.name.caseInsensitiveCompare(preset.name) == .orderedSame
                }
            } else if let existingIdx = customThemes.firstIndex(where: {
                $0.id.caseInsensitiveCompare(preset.id) == .orderedSame || $0.name.caseInsensitiveCompare(preset.name) == .orderedSame
            }) {
                customThemes[existingIdx] = savedPreset
            } else {
                customThemes.append(savedPreset)
            }
            theme = savedPreset
            return savedPreset
        }

        if let existingIdx = customThemes.firstIndex(where: {
            $0.name.caseInsensitiveCompare(resolvedName) == .orderedSame
                || (!theme.isBuiltIn && $0.id == theme.id && $0.name.caseInsensitiveCompare(resolvedName) == .orderedSame)
        }) {
            let existingID = customThemes[existingIdx].id
            let updated = theme.savedAsCustomTheme(name: resolvedName, id: existingID)
            customThemes[existingIdx] = updated
            theme = updated
            return updated
        } else {
            let created = theme.savedAsCustomTheme(name: resolvedName)
            customThemes.append(created)
            theme = created
            return created
        }
    }

    public func updateCurrentCustomTheme() {
        saveCurrentTheme()
    }

    public func deleteCustomTheme(id: String) {
        let wasActive = (theme.id == id)
        let fallbackPresetID = customThemes.first(where: { $0.id == id })?.basePresetID ?? theme.basePresetID
        customThemes.removeAll { $0.id == id }
        if wasActive {
            let targetID = fallbackPresetID ?? "Daylight"
            theme =
                availableThemes.first(where: { $0.id.caseInsensitiveCompare(targetID) == .orderedSame })
                ?? EditorTheme.builtInPreset(id: targetID)
                ?? .daylight
        }
    }

    public func resetCurrentTheme() {
        if let reference = savedReferenceForCurrentTheme {
            theme = reference
        } else if let baseID = theme.basePresetID, let preset = EditorTheme.builtInPreset(id: baseID) {
            theme = preset
        } else {
            theme = .daylight
        }
    }

    public func resetCurrentThemeToDefault() {
        guard let factoryDefault = defaultPresetForCurrentTheme else {
            resetCurrentTheme()
            return
        }
        customThemes.removeAll {
            $0.id.caseInsensitiveCompare(factoryDefault.id) == .orderedSame || $0.name.caseInsensitiveCompare(factoryDefault.name) == .orderedSame
        }
        theme = factoryDefault
    }

    public func resetTypographyToDefaults() {
        typography = .default
    }

    // MARK: - Media Auth & Recent File Operations

    public func resetMediaCurlCommandPrefixToDefault() {
        mediaCurlCommandPrefix = FolioMediaImageCache.defaultCurlCommandPrefix
        useSSHAuthForMedia = false
        mediaSSHIdentityFile = ""
        mediaSSHUser = ""
        webSessionCookieFile = ""
        trustedEmbedDomains = ""
    }

    public func reloadRemoteMediaImages() {
        syncMediaSSHAuthConfig()
        FolioMediaImageCache.shared.clearRemoteCache()
    }

    public func syncMediaSSHAuthConfig() {
        FolioMediaImageCache.shared.sshAuthConfig = FolioMediaSSHAuthConfig(
            isEnabled: useSSHAuthForMedia,
            identityFile: mediaSSHIdentityFile,
            user: mediaSSHUser,
            mounts: remoteWorkspaceManager.mounts
        )
    }

    public func syncWebSession() {
        let settings = FolioWebSessionSettings(
            cookieFilePath: webSessionCookieFile,
            trustedDomains: FolioWebSessionSettings.domains(from: trustedEmbedDomains),
            wikiBaseURL: wikiBaseURL,
            embedTemplates: FolioEmbedTemplate.parse(wikiEmbedTemplates)
        )
        guard FolioWebSession.shared.settings != settings else { return }
        let cookiesChanged = FolioWebSession.shared.settings.cookieFilePath != settings.cookieFilePath
        FolioWebSession.shared.settings = settings
        if cookiesChanged {
            FolioMediaImageCache.shared.clearRemoteCache()
        }
    }

    public func applySSHAuthFromMount(_ mount: RemoteMountSpec) {
        useSSHAuthForMedia = true
        if let user = mount.user, !user.isEmpty {
            mediaSSHUser = user
        }
        if let key = mount.identityFile, !key.isEmpty {
            mediaSSHIdentityFile = key
        }
        syncMediaSSHAuthConfig()
    }

    public func addRecentFile(_ url: URL) {
        var updated = recentFileURLs
        updated.removeAll(where: { $0.standardizedFileURL == url.standardizedFileURL })
        updated.insert(url, at: 0)
        if updated.count > 15 {
            updated = Array(updated.prefix(15))
        }
        if recentFileURLs != updated {
            recentFileURLs = updated
        }
    }

    public func clearRecentFiles() {
        if !recentFileURLs.isEmpty {
            recentFileURLs = []
        }
    }
}
