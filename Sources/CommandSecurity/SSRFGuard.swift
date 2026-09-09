import Darwin
import Foundation

/// IP address classification utility for SSRF / DNS rebinding defense. Based on
/// the IANA Special-Purpose Address Registry (RFC 6890 family), it allows only
/// "globally reachable public IPs."
///
/// Before `web_fetch` goes to fetch a URL, it resolves the host via
/// `getaddrinfo` and runs **every IP** obtained through this check. If even one is
/// non-globally-reachable, the fetch itself is refused.
///
/// On the curl side, `--resolve <host>:<port>:<verified_ip>` passes the verified
/// IP to close off DNS rebinding (= IP swap between verification time and
/// connection time).
public enum SSRFGuard {
    public enum ResolveError: Error, LocalizedError, Sendable {
        case invalidHost
        case dnsFailed(host: String, gaiCode: Int32)
        case noAddresses(host: String)
        case nonPublicAddress(host: String, ip: String)

        public var errorDescription: String? {
            switch self {
            case .invalidHost:
                return "host が空 or 不正"
            case let .dnsFailed(host, gaiCode):
                let msg = String(cString: gai_strerror(gaiCode))
                return "DNS 解決失敗 (host=\(host), gai=\(gaiCode): \(msg))"
            case let .noAddresses(host):
                return "DNS で A/AAAA レコードが返らなかった (host=\(host))"
            case let .nonPublicAddress(host, ip):
                return "host=\(host) が non-public な IP=\(ip) に解決されたため拒否"
            }
        }
    }

    public struct ResolvedAddress: Equatable, Sendable {
        public let raw: String // string representation like "203.0.113.5" / "2001:db8::1"
        public let isIPv6: Bool

        public init(raw: String, isIPv6: Bool) {
            self.raw = raw
            self.isIPv6 = isIPv6
        }
    }

    /// Resolve `host` to all A/AAAA records. Uses `getaddrinfo(3)`, so /etc/hosts
    /// is honored too (= follows content the user intentionally overrode).
    public static func resolve(host: String, port: UInt16) throws -> [ResolvedAddress] {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { throw ResolveError.invalidHost }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        // AI_ADDRCONFIG: return a family's records only if the local machine has an
        // interface for that family (= avoids the behavior where a machine with
        // only IPv6 link-local gets back only AAAA records).
        hints.ai_flags = AI_ADDRCONFIG

        var result: UnsafeMutablePointer<addrinfo>?
        let portStr = String(port)
        let ret = getaddrinfo(trimmedHost, portStr, &hints, &result)
        defer { if result != nil { freeaddrinfo(result) } }
        if ret != 0 {
            throw ResolveError.dnsFailed(host: trimmedHost, gaiCode: ret)
        }

        var addresses: [ResolvedAddress] = []
        var ptr = result
        while let info = ptr?.pointee {
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            switch info.ai_family {
            case AF_INET:
                let sin = info.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var addr = sin.sin_addr
                _ = inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count))
                let ipStr = buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                addresses.append(ResolvedAddress(raw: ipStr, isIPv6: false))
            case AF_INET6:
                let sin6 = info.ai_addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                var addr = sin6.sin6_addr
                _ = inet_ntop(AF_INET6, &addr, &buf, socklen_t(buf.count))
                let ipStr = buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                addresses.append(ResolvedAddress(raw: ipStr, isIPv6: true))
            default:
                break
            }
            ptr = info.ai_next
        }
        if addresses.isEmpty { throw ResolveError.noAddresses(host: trimmedHost) }
        return addresses
    }

    /// Verify that all IPs are globally reachable. Throws if even one is
    /// non-public. Returns the addresses that passed (in getaddrinfo return order).
    public static func validateAllPublic(host: String, addresses: [ResolvedAddress]) throws -> [ResolvedAddress] {
        for addr in addresses {
            if !isGloballyReachable(addr) {
                throw ResolveError.nonPublicAddress(host: host, ip: addr.raw)
            }
        }
        return addresses
    }

    public static func isGloballyReachable(_ address: ResolvedAddress) -> Bool {
        if address.isIPv6 {
            return isPublicIPv6(address.raw)
        }
        return isPublicIPv4(address.raw)
    }

    // MARK: - IPv4 RFC 6890 special-use prefixes

    /// IANA IPv4 Special-Purpose Address Registry (based on RFC 6890). A block-list
    /// approach that blocks everything except "Globally Reachable: True".
    public static func isPublicIPv4(_ str: String) -> Bool {
        var addr = in_addr()
        guard inet_pton(AF_INET, str, &addr) == 1 else { return false }
        let ip = UInt32(bigEndian: addr.s_addr)

        // 0.0.0.0/8 "This network"
        if (ip & 0xFF00_0000) == 0x0000_0000 { return false }
        // 10.0.0.0/8 Private-Use
        if (ip & 0xFF00_0000) == 0x0A00_0000 { return false }
        // 100.64.0.0/10 Shared Address Space (CGN)
        if (ip & 0xFFC0_0000) == 0x6440_0000 { return false }
        // 127.0.0.0/8 Loopback
        if (ip & 0xFF00_0000) == 0x7F00_0000 { return false }
        // 169.254.0.0/16 Link Local
        if (ip & 0xFFFF_0000) == 0xA9FE_0000 { return false }
        // 172.16.0.0/12 Private-Use
        if (ip & 0xFFF0_0000) == 0xAC10_0000 { return false }
        // 192.0.0.0/24 IETF Protocol Assignments
        if (ip & 0xFFFF_FF00) == 0xC000_0000 { return false }
        // 192.0.2.0/24 Documentation (TEST-NET-1)
        if (ip & 0xFFFF_FF00) == 0xC000_0200 { return false }
        // 192.31.196.0/24 AS112-v4 (technically globally reachable, but block to be safe)
        if (ip & 0xFFFF_FF00) == 0xC01F_C400 { return false }
        // 192.52.193.0/24 AMT
        if (ip & 0xFFFF_FF00) == 0xC034_C100 { return false }
        // 192.88.99.0/24 Deprecated 6to4 Relay Anycast
        if (ip & 0xFFFF_FF00) == 0xC058_6300 { return false }
        // 192.168.0.0/16 Private-Use
        if (ip & 0xFFFF_0000) == 0xC0A8_0000 { return false }
        // 192.175.48.0/24 AS112-v4
        if (ip & 0xFFFF_FF00) == 0xC0AF_3000 { return false }
        // 198.18.0.0/15 Benchmarking
        if (ip & 0xFFFE_0000) == 0xC612_0000 { return false }
        // 198.51.100.0/24 Documentation (TEST-NET-2)
        if (ip & 0xFFFF_FF00) == 0xC633_6400 { return false }
        // 203.0.113.0/24 Documentation (TEST-NET-3)
        if (ip & 0xFFFF_FF00) == 0xCB00_7100 { return false }
        // 224.0.0.0/4 Multicast
        if (ip & 0xF000_0000) == 0xE000_0000 { return false }
        // 240.0.0.0/4 Reserved (includes 255.255.255.255)
        if (ip & 0xF000_0000) == 0xF000_0000 { return false }
        return true
    }

    // MARK: - IPv6 RFC 6890 special-use prefixes

    /// IPv6 Special-Purpose Address Registry.
    public static func isPublicIPv6(_ str: String) -> Bool {
        var addr6 = in6_addr()
        guard inet_pton(AF_INET6, str, &addr6) == 1 else { return false }
        let bytes: [UInt8] = withUnsafeBytes(of: &addr6) { Array($0) }
        guard bytes.count == 16 else { return false }

        // ::/128 Unspecified
        if bytes.allSatisfy({ $0 == 0 }) { return false }
        // ::1/128 Loopback
        if bytes[0 ..< 15].allSatisfy({ $0 == 0 }), bytes[15] == 1 { return false }
        // ::ffff:0:0/96 IPv4-mapped — extract embedded IPv4 and recheck
        if matchPrefix(bytes, prefix: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF], bits: 96) {
            let v4 = "\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])"
            return isPublicIPv4(v4)
        }
        // 64:ff9b::/96 NAT64 Well-Known Prefix — embedded IPv4 of remote target
        // could be private; safer to reject the whole prefix.
        if matchPrefix(bytes, prefix: [0x00, 0x64, 0xFF, 0x9B], bits: 32) { return false }
        // 64:ff9b:1::/48 Local-Use NAT64
        if matchPrefix(bytes, prefix: [0x00, 0x64, 0xFF, 0x9B, 0x00, 0x01], bits: 48) { return false }
        // 100::/64 Discard-Only
        if matchPrefix(bytes, prefix: [0x01, 0x00, 0, 0, 0, 0, 0, 0], bits: 64) { return false }
        // 2001::/23 IETF Protocol Assignments (covers: 2001:db8::/32 documentation,
        // 2001:2::/48 benchmarking, 2001:10::/28 ORCHID-deprecated, etc.)
        if matchPrefix(bytes, prefix: [0x20, 0x01, 0x00], bits: 23) { return false }
        // 2001:db8::/32 Documentation (RFC 3849)
        if matchPrefix(bytes, prefix: [0x20, 0x01, 0x0D, 0xB8], bits: 32) { return false }
        // 2001:20::/28 ORCHIDv2 (RFC 7343) — normally not treated as a public destination
        if matchPrefix(bytes, prefix: [0x20, 0x01, 0x00, 0x20], bits: 28) { return false }
        // 2002::/16 6to4 — could recursively verify whether the embedded IPv4 is
        // public, but 6to4 itself is deprecated, so block conservatively.
        if matchPrefix(bytes, prefix: [0x20, 0x02], bits: 16) { return false }
        // 2620:4f:8000::/48 NCC AS112 anycast (RFC 7534)
        if matchPrefix(bytes, prefix: [0x26, 0x20, 0x00, 0x4F, 0x80, 0x00], bits: 48) { return false }
        // 3fff::/20 Documentation (RFC 9637)
        // bits=20 is 2 full bytes + 4 remaining bits. matchPrefix needs prefix[2]
        // for the remainder comparison, so pass 3 bytes including a dummy 0x00.
        if matchPrefix(bytes, prefix: [0x3F, 0xFF, 0x00], bits: 20) { return false }
        // 5f00::/16 Segment Routing (RFC 9602)
        if matchPrefix(bytes, prefix: [0x5F, 0x00], bits: 16) { return false }
        // fc00::/7 Unique Local
        if (bytes[0] & 0xFE) == 0xFC { return false }
        // fe80::/10 Link-Local
        if bytes[0] == 0xFE, (bytes[1] & 0xC0) == 0x80 { return false }
        // ff00::/8 Multicast
        if bytes[0] == 0xFF { return false }
        return true
    }

    /// Whether the first `bits` bits of `bytes` match `prefix`.
    /// A call where `prefix` isn't long enough for the requested bits is a
    /// **programming error** and crashes immediately via `precondition`. With
    /// `assert` it would be stripped in release builds and fall into "doesn't match
    /// the block list = treated as public (fail-open)," which is fatal for an SSRF
    /// guard helper, so it's set up to always detect this in both debug/release.
    private static func matchPrefix(_ bytes: [UInt8], prefix: [UInt8], bits: Int) -> Bool {
        let fullBytes = bits / 8
        let remainBits = bits % 8
        let requiredBytes = remainBits > 0 ? fullBytes + 1 : fullBytes
        precondition(
            prefix.count >= requiredBytes,
            "matchPrefix: prefix length \(prefix.count) < required \(requiredBytes) for bits=\(bits)"
        )
        if bytes.count < requiredBytes { return false }
        for index in 0 ..< fullBytes where bytes[index] != prefix[index] {
            return false
        }
        if remainBits > 0 {
            let mask: UInt8 = 0xFF << (8 - remainBits)
            if (bytes[fullBytes] & mask) != (prefix[fullBytes] & mask) { return false }
        }
        return true
    }
}
