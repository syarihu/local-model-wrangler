import Foundation
import Model

extension StatusBarDisplayMode {
    var label: String {
        switch self {
        case .iconOnly: L10n.menubarModeIconOnly
        case .iconAndDot: L10n.menubarModeIconAndDot
        case .iconAndModelName: L10n.menubarModeIconAndModelName
        }
    }
}

extension AppLanguage {
    var label: String {
        switch self {
        case .system: L10n.settingsLanguageSystem
        case .en: L10n.settingsLanguageEnglish
        case .ja: L10n.settingsLanguageJapanese
        }
    }
}

extension ModelListSortOrder {
    var label: String {
        switch self {
        case .configOrder: L10n.modelListSortConfigOrder
        case .alphabetical: L10n.modelListSortAlphabetical
        }
    }
}

extension ToolBenchmarkMode {
    var label: String {
        switch self {
        case .full: L10n.benchToolModeFull
        case .coreOnly: L10n.benchToolModeCoreOnly
        case .minimal: L10n.benchToolModeMinimal
        }
    }
}

extension EmbeddingModelVariant {
    var label: String {
        switch self {
        case .q4kM: L10n.embeddingVariantQ4KM
        case .q8: L10n.embeddingVariantQ8
        case .q2k: L10n.embeddingVariantQ2K
        }
    }
}

extension AuxiliaryModelVariant {
    var label: String {
        switch self {
        case .udQ4KXL: L10n.auxVariantUDQ4KXL
        case .q5KM: L10n.auxVariantQ5KM
        case .q4kM1BExperimental: L10n.auxVariant1BQ4KMExperimental
        }
    }
}
