import Darwin
import Foundation

/// SSRF / DNS rebinding 防御のための IP アドレス判定ユーティリティ。
/// IANA Special-Purpose Address Registry (RFC 6890 系) に基づき
/// 「globally reachable な public IP」のみ許可する。
///
/// `web_fetch` で URL を取りに行く前に host を `getaddrinfo` で解決し、得られた
/// **全 IP** をこの判定に通す。1 つでも non-globally-reachable があれば fetch
/// 自体を拒否する。
///
/// curl 側は `--resolve <host>:<port>:<verified_ip>` で検証済み IP を渡して
/// DNS rebinding (= 検証時と接続時の IP 差し替え) を塞ぐ。
enum SSRFGuard {
    enum ResolveError: Error, LocalizedError {
        case invalidHost
        case dnsFailed(host: String, gaiCode: Int32)
        case noAddresses(host: String)
        case nonPublicAddress(host: String, ip: String)

        var errorDescription: String? {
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

    struct ResolvedAddress: Equatable {
        let raw: String // "203.0.113.5" / "2001:db8::1" のような文字列表現
        let isIPv6: Bool
    }

    /// `host` を全 A/AAAA レコードに解決する。`getaddrinfo(3)` を使うので
    /// /etc/hosts も尊重される (= ユーザーが意図的に上書きした内容に従う)。
    static func resolve(host: String, port: UInt16) throws -> [ResolvedAddress] {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { throw ResolveError.invalidHost }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        // AI_ADDRCONFIG: ローカルに対応する family の interface がある場合のみ
        // そのレコードを返す (= IPv6 link-local しか持ってないマシンで AAAA だけ
        // 返ってくる挙動を避ける)。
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
                addresses.append(ResolvedAddress(raw: String(cString: buf), isIPv6: false))
            case AF_INET6:
                let sin6 = info.ai_addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                var addr = sin6.sin6_addr
                _ = inet_ntop(AF_INET6, &addr, &buf, socklen_t(buf.count))
                addresses.append(ResolvedAddress(raw: String(cString: buf), isIPv6: true))
            default:
                break
            }
            ptr = info.ai_next
        }
        if addresses.isEmpty { throw ResolveError.noAddresses(host: trimmedHost) }
        return addresses
    }

    /// 全 IP が globally reachable か検証する。1 つでも non-public なら throw。
    /// 検証に通った addresses を返す (順序は getaddrinfo の返却順)。
    static func validateAllPublic(host: String, addresses: [ResolvedAddress]) throws -> [ResolvedAddress] {
        for addr in addresses {
            if !isGloballyReachable(addr) {
                throw ResolveError.nonPublicAddress(host: host, ip: addr.raw)
            }
        }
        return addresses
    }

    static func isGloballyReachable(_ address: ResolvedAddress) -> Bool {
        if address.isIPv6 {
            return isPublicIPv6(address.raw)
        }
        return isPublicIPv4(address.raw)
    }

    // MARK: - IPv4 RFC 6890 special-use prefixes

    /// IANA IPv4 Special-Purpose Address Registry (RFC 6890 ベース)。
    /// 「Globally Reachable: True」以外を block する block-list 方式。
    private static func isPublicIPv4(_ str: String) -> Bool {
        var addr = in_addr()
        guard inet_pton(AF_INET, str, &addr) == 1 else { return false }
        // s_addr は network byte order なので host order に直して prefix 比較。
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
        // 192.31.196.0/24 AS112-v4 (一応 globally reachable 扱いだが念のため block)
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
        // 240.0.0.0/4 Reserved (255.255.255.255 含む)
        if (ip & 0xF000_0000) == 0xF000_0000 { return false }
        return true
    }

    // MARK: - IPv6 RFC 6890 special-use prefixes

    /// IPv6 Special-Purpose Address Registry。
    private static func isPublicIPv6(_ str: String) -> Bool {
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
        // 2001::/23 IETF Protocol Assignments (覆: 2001:db8::/32 documentation,
        // 2001:2::/48 benchmarking, 2001:10::/28 ORCHID-deprecated, 等)
        if matchPrefix(bytes, prefix: [0x20, 0x01, 0x00], bits: 23) { return false }
        // 2001:20::/28 ORCHIDv2 (RFC 7343) — 通常 public 宛先として扱わない
        if matchPrefix(bytes, prefix: [0x20, 0x01, 0x00, 0x20], bits: 28) { return false }
        // 2002::/16 6to4 — embedded IPv4 が public か再帰的に検証可能だが、
        // 6to4 自体 deprecated 扱いなので保守的に block。
        if matchPrefix(bytes, prefix: [0x20, 0x02], bits: 16) { return false }
        // 2620:4f:8000::/48 NCC AS112 anycast (RFC 7534)
        if matchPrefix(bytes, prefix: [0x26, 0x20, 0x00, 0x4F, 0x80, 0x00], bits: 48) { return false }
        // 3fff::/20 Documentation (RFC 9637)
        // bits=20 は full byte 2 + remain 4 bit。matchPrefix は remain 比較に
        // prefix[2] を必要とするので、ダミーで 0x00 を含めた 3 byte を渡す。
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

    /// `bytes` の先頭 `bits` ビットが `prefix` と一致するか。
    /// `prefix` が要求 bits 分の長さを持たない呼び出しは **プログラミングミス**
    /// として `precondition` で即時 crash にする。`assert` だと release build
    /// では消えて「block list にマッチしない = public 扱い (fail-open)」に
    /// 倒れるため、SSRF guard の補助関数として致命的なので debug/release
    /// 両方で常に検出する形にしている。
    /// `bytes` 側が短い (in6_addr が 16 byte 未満等) のは入力データ依存の異常
    /// なので false 返却で安全側 (= block しない経路に倒れる代わりに、
    /// resolve 側の検証で別途弾かれる前提)。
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
