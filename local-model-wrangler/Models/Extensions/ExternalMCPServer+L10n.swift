import Foundation
import Model

extension ExternalMCPTransportKind {
    var displayName: String {
        switch self {
        case .http: return "HTTP / SSE" // Protocol name; not localized.
        case .stdio: return L10n.externalMcpTransportStdio
        }
    }
}

extension ExternalMCPAuthMode {
    var displayName: String {
        switch self {
        case .none: return L10n.externalMcpAuthNone
        case .staticHeaders: return L10n.externalMcpAuthStaticHeaders
        case .oauth: return "OAuth" // Protocol name; not localized.
        }
    }
}

extension ExternalMCPServer {
    /// One-line summary of where this server connects, for card display.
    var endpointSummary: String {
        switch transportKind {
        case .http:
            return url.isEmpty ? L10n.externalMcpEndpointUrlUnset : url
        case .stdio:
            let joined = ([command] + args).joined(separator: " ")
            return joined.isEmpty ? L10n.externalMcpEndpointCommandUnset : joined
        }
    }
}
