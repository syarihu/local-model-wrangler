import Foundation
import Model

extension SessionMode {
    var label: String {
        switch self {
        case .explore: L10n.sessionModeExplore
        case .edit: L10n.sessionModeEdit
        case .command: L10n.sessionModeCommand
        case .autoCommand: L10n.sessionModeAuto
        }
    }

    var iconSystemName: String {
        switch self {
        case .explore: "magnifyingglass"
        case .edit: "pencil"
        case .command: "terminal"
        case .autoCommand: "wand.and.stars"
        }
    }
}
