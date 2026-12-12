import AppKit
import Foundation
import SwiftUI

extension EditorWorkspaceViewModel {

    // MARK: - Theme & Typography Management (Delegated to `EditorPreferencesStore`)

    public static func mergeAvailableThemes(customThemes: [EditorTheme]) -> [EditorTheme] {
        EditorPreferencesStore.mergeAvailableThemes(customThemes: customThemes)
    }

    public var availableThemes: [EditorTheme] {
        preferences.availableThemes
    }

    func persistActiveThemeState() {
        preferences.persistActiveThemeState()
    }

    public var savedReferenceForCurrentTheme: EditorTheme? {
        preferences.savedReferenceForCurrentTheme
    }

    public var isCurrentThemeModified: Bool {
        preferences.isCurrentThemeModified
    }

    public var defaultPresetForCurrentTheme: EditorTheme? {
        preferences.defaultPresetForCurrentTheme
    }

    public var canResetCurrentPresetToDefault: Bool {
        preferences.canResetCurrentPresetToDefault
    }

    public func selectTheme(_ selected: EditorTheme) {
        preferences.selectTheme(selected)
    }

    public func selectTheme(id: String) {
        preferences.selectTheme(id: id)
    }

    @discardableResult
    public func saveCurrentTheme() -> EditorTheme {
        preferences.saveCurrentTheme()
    }

    @discardableResult
    public func saveCurrentTheme(as name: String) -> EditorTheme {
        preferences.saveCurrentTheme(as: name)
    }

    public func updateCurrentCustomTheme() {
        preferences.updateCurrentCustomTheme()
    }

    public func deleteCustomTheme(id: String) {
        preferences.deleteCustomTheme(id: id)
    }

    public func resetCurrentTheme() {
        preferences.resetCurrentTheme()
    }

    public func resetCurrentThemeToDefault() {
        preferences.resetCurrentThemeToDefault()
    }
}
