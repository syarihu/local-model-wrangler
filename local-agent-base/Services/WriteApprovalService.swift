import AppKit
import Foundation

/// Surfaces a confirmation dialog on the main thread for destructive write
/// operations (currently `git_commit`). Tools call `requestApproval(...)` from
/// any actor and await a Bool — true if the user approved, false if rejected.
///
/// We intentionally use `NSAlert` rather than a SwiftUI sheet to keep the
/// approval flow self-contained: any caller can pop a modal without the host
/// view having to wire up a binding. This trades richer diff rendering for
/// zero UI plumbing — fine for the first cut.
@MainActor
final class WriteApprovalService {
    static let shared = WriteApprovalService()

    private init() {}

    /// Show a modal alert with the given context. Returns true when the user
    /// clicks "Approve", false on Cancel or any other dismissal.
    func requestApproval(title: String, summary: String, detail: String) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = summary
        alert.addButton(withTitle: "Approve")
        alert.addButton(withTitle: "Cancel")

        // Detail (diff / message) goes into a scrollable accessory view so the
        // alert doesn't grow unbounded for big diffs.
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 240))
        textView.isEditable = false
        textView.isSelectable = true
        textView.string = detail
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.textContainerInset = NSSize(width: 4, height: 4)

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 240))
        scroll.hasVerticalScroller = true
        scroll.borderType = .lineBorder
        scroll.documentView = textView
        alert.accessoryView = scroll

        // Bring the app forward so the alert isn't lost behind another window —
        // we run as an accessory app most of the time.
        NSApp.activate(ignoringOtherApps: true)

        let response = alert.runModal()
        return response == .alertFirstButtonReturn
    }
}
