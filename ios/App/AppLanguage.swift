// The language the app draws itself in.
//
// Each key in `Localizable.xcstrings` is the English literal from the Swift.
// When a translation lacks a key, the app shows that English text, not a key
// name. This fallback is only a safety net: every language ships every key.
// A test reads the cases below and fails when one of them lacks a key.
//
// To add a language, add one case here and one complete column in the catalog.
import Foundation
import SwiftUI

enum AppLanguage: String, CaseIterable, Identifiable {
    /// Whatever the phone is set to, which is also what an app with no
    /// language setting at all would do.
    case system
    case english = "en"
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case portugueseBrazil = "pt-BR"
    case indonesian = "id"

    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .system: "Follow the system"
        // A language names itself. Someone who cannot read the language the app
        // is currently in still has to be able to find their own in this list,
        // so these labels are marked `shouldTranslate: false` in the catalog.
        case .english: "English"
        case .simplifiedChinese: "简体中文"
        case .traditionalChinese: "繁體中文"
        case .portugueseBrazil: "Português (Brasil)"
        case .indonesian: "Bahasa Indonesia"
        }
    }

    /// `nil` follows the system: the environment keeps the locale SwiftUI
    /// already handed it, so no choice here means no behaviour change.
    var locale: Locale? {
        self == .system ? nil : Locale(identifier: rawValue)
    }

    static func resolved(_ stored: String) -> AppLanguage {
        AppLanguage(rawValue: stored) ?? .system
    }
}
