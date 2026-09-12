import AppKit
import SwiftUI

// MARK: - ChatZoomMetrics + Environment

/// Metrics for flowing the chat UI's display scale through the SwiftUI subtree.
///
/// `scale = 1.0` is 100%. Received via `@Environment(\.chatZoom)` and multiplied
/// into the font computation in `.chatFont(...)` and the `NSFont` size when
/// building `NSAttributedString`. It uses no view transform, so it doesn't collide
/// with AppKit.
public struct ChatZoomMetrics: Equatable, Sendable {
    public let scale: CGFloat

    public static let defaultMetrics = ChatZoomMetrics(scale: 1.0)

    public init(scale: CGFloat) {
        self.scale = scale
    }
}

private struct ChatZoomKey: EnvironmentKey {
    static let defaultValue: ChatZoomMetrics = .defaultMetrics
}

public extension EnvironmentValues {
    var chatZoom: ChatZoomMetrics {
        get { self[ChatZoomKey.self] }
        set { self[ChatZoomKey.self] = newValue }
    }
}

// MARK: - chatFont modifier

/// Helper used in place of `.font(.X)` that applies a Font reflecting
/// `chatZoom.scale`. A simple design that hardcodes macOS's default system font pt
/// and multiplies by scale.
public enum ChatFontSize: Sendable {
    case body, callout, subheadline, footnote, caption, caption2
    case headline, title, title2, title3, largeTitle

    /// macOS system font default pt (based on NSFont internal values).
    public var basePoints: CGFloat {
        switch self {
        case .largeTitle: 26
        case .title: 22
        case .title2: 17
        case .title3: 15
        case .headline: 13
        case .body: 13
        case .callout: 12
        case .subheadline: 11
        case .footnote: 10
        case .caption: 10
        case .caption2: 10
        }
    }

    /// `.headline` is bold by default in SwiftUI. Apply this only when no weight
    /// is explicitly specified.
    public var defaultWeight: Font.Weight {
        self == .headline ? .bold : .regular
    }
}

private struct ChatFontModifier: ViewModifier {
    let size: ChatFontSize
    let design: Font.Design
    let weight: Font.Weight?
    let monospacedDigit: Bool

    @Environment(\.chatZoom) private var zoom

    func body(content: Content) -> some View {
        let pts = size.basePoints * zoom.scale
        var font: Font = .system(size: pts, weight: weight ?? size.defaultWeight, design: design)
        if monospacedDigit {
            font = font.monospacedDigit()
        }
        return content.font(font)
    }
}

public extension View {
    /// Replacement helper for `.font(.X)` family. Applies a
    /// `.system(size:weight:design:)` with `@Environment(\.chatZoom).scale`
    /// multiplied into pt. Maps like `.font(.body)` → `.chatFont(.body)`,
    /// `.font(.caption.weight(.semibold))` → `.chatFont(.caption, weight: .semibold)`,
    /// `.font(.system(.body, design: .monospaced))` →
    /// `.chatFont(.body, design: .monospaced)`.
    func chatFont(
        _ size: ChatFontSize,
        design: Font.Design = .default,
        weight: Font.Weight? = nil,
        monospacedDigit: Bool = false
    ) -> some View {
        modifier(ChatFontModifier(size: size, design: design, weight: weight, monospacedDigit: monospacedDigit))
    }
}
