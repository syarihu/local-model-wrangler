@testable import CommandSecurity
import Foundation
import Testing

@Suite("SSRFGuard Tests")
struct SSRFGuardTests {
    @Test("Validates globally reachable IPv4 addresses")
    func publicIPv4() {
        #expect(SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "8.8.8.8", isIPv6: false)))
        #expect(SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "1.1.1.1", isIPv6: false)))
        #expect(SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "93.184.216.34", isIPv6: false)))
    }

    @Test("Blocks non-globally reachable IPv4 addresses (RFC 6890)")
    func nonPublicIPv4() {
        // Loopback
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "127.0.0.1", isIPv6: false)))
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "127.0.0.2", isIPv6: false)))

        // Private Use (RFC 1918)
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "10.0.0.1", isIPv6: false)))
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "172.16.0.1", isIPv6: false)))
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "172.31.255.255", isIPv6: false)))
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "192.168.1.1", isIPv6: false)))

        // Link Local (169.254.0.0/16)
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "169.254.1.1", isIPv6: false)))

        // Shared Address Space / CGN (100.64.0.0/10)
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "100.64.0.1", isIPv6: false)))

        // Documentation prefixes (TEST-NET-1, 2, 3)
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "192.0.2.1", isIPv6: false)))
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "198.51.100.1", isIPv6: false)))
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "203.0.113.1", isIPv6: false)))

        // Special / Broadcast / Reserved
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "0.0.0.0", isIPv6: false)))
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "224.0.0.1", isIPv6: false)))
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "255.255.255.255", isIPv6: false)))
    }

    @Test("Validates globally reachable IPv6 addresses")
    func publicIPv6() {
        #expect(SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "2607:f8b0:4005:805::200e", isIPv6: true)))
        #expect(SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "2001:4860:4860::8888", isIPv6: true)))
    }

    @Test("Blocks non-globally reachable IPv6 addresses")
    func nonPublicIPv6() {
        // Loopback & Unspecified
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "::1", isIPv6: true)))
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "::", isIPv6: true)))

        // Link Local (fe80::/10)
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "fe80::1", isIPv6: true)))

        // Unique Local (fc00::/7)
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "fc00::1", isIPv6: true)))
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "fd00::1", isIPv6: true)))

        // Documentation (2001:db8::/32 & 3fff::/20)
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "2001:db8::1", isIPv6: true)))
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "3fff::1", isIPv6: true)))

        // Multicast (ff00::/8)
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "ff02::1", isIPv6: true)))

        // NAT64 prefix (64:ff9b::/96)
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "64:ff9b::1", isIPv6: true)))

        // IPv4-mapped
        #expect(!SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "::ffff:127.0.0.1", isIPv6: true)))
        #expect(SSRFGuard.isGloballyReachable(SSRFGuard.ResolvedAddress(raw: "::ffff:8.8.8.8", isIPv6: true)))
    }

    @Test("validateAllPublic succeeds only when all addresses are public")
    func validateAllPublicBatch() throws {
        let publicList = [
            SSRFGuard.ResolvedAddress(raw: "8.8.8.8", isIPv6: false),
            SSRFGuard.ResolvedAddress(raw: "2001:4860:4860::8888", isIPv6: true)
        ]
        let validated = try SSRFGuard.validateAllPublic(host: "google.com", addresses: publicList)
        #expect(validated.count == 2)

        let mixedList = [
            SSRFGuard.ResolvedAddress(raw: "8.8.8.8", isIPv6: false),
            SSRFGuard.ResolvedAddress(raw: "127.0.0.1", isIPv6: false)
        ]
        #expect(throws: SSRFGuard.ResolveError.self) {
            try SSRFGuard.validateAllPublic(host: "evil.com", addresses: mixedList)
        }
    }
}
