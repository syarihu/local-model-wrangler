import Foundation
import LMWProtocol

/// The terminal side of folder trust: the question, its answer, and the notes
/// about a missing or limited target.
extension Repl {
    /// True while the user has to answer the trust question.
    var awaitingTrust: Bool {
        if case .awaitingTrust = state { return true }
        return false
    }

    /// What limits a session that does have its target.
    static func limitText(note: String?) -> String? {
        switch note {
        case "explore_only":
            return "This folder is not trusted: explore only, and git is off until you trust it (`lmw --trust`)."
        case "trusted_not_saved":
            return "Trust holds for this session only: trusted_folders.yaml could not be saved."
        default:
            return nil
        }
    }

    static func noTargetText(note: String?) -> String {
        switch note {
        case "too_broad":
            return "none (this directory is too broad to be a target)"
        case "declined":
            return "none (not trusted; run `lmw --trust` here to trust it)"
        case "declined_not_saved":
            return "none (not trusted; trusted_folders.yaml could not be saved, so this was not remembered)"
        default:
            return "none (this directory is not a registered target)"
        }
    }

    // MARK: - Folder trust

    /// `text` with control characters replaced, so that a folder name cannot
    /// redraw the terminal.
    static func printable(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map {
            $0.properties.generalCategory == .control ? "?" : $0
        }))
    }

    func emitTrustQuestion(path: String) {
        ui.emit(ANSI.yellow("Trust this folder?") + "\n")
        ui.emit("  \(Self.printable(path))\n")
        ui.emit(ANSI.dim("  The model can then read it and run git in it. The edit and command modes") + "\n")
        ui.emit(ANSI.dim("  also let it change files or run commands there.") + "\n")
        ui.emit(ANSI.dim("  Your answer is remembered. [y/n]") + "\n")
    }

    func handleTrustInput(_ line: String, path: String) async {
        let trusted: Bool
        switch line.trimmingCharacters(in: .whitespaces).lowercased() {
        case "y", "yes":
            trusted = true
        case "n", "no":
            trusted = false
        default:
            // Probably a prompt typed ahead: keep it and ask again.
            if !line.isEmpty {
                ui.setBuffer(line)
            }
            emitTrustQuestion(path: path)
            return
        }
        ui.emit(ANSI.userEcho("❯ ") + (trusted ? "y" : "n") + "\n\n")
        transition(to: .starting)
        await client.send(.trustResponse(.init(trusted: trusted)))
    }
}
