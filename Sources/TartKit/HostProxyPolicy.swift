import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// An IP address the host proxy may connect to on a VM's behalf.
public enum ProxyAddress: Hashable, Sendable, CustomStringConvertible {
    /// IPv4 address in host byte order.
    case v4(UInt32)
    /// IPv6 address, 16 bytes in network order.
    case v6([UInt8])

    /// Parses a literal IPv4 or IPv6 address (no brackets, no zone).
    public init?(literal: String) {
        if let v4 = Self.parseIPv4(literal) {
            self = .v4(v4)
        } else if let v6 = Self.parseIPv6(literal) {
            self = .v6(v6)
        } else {
            return nil
        }
    }

    public static func parseIPv4(_ s: String) -> UInt32? {
        var addr = in_addr()
        guard inet_pton(AF_INET, s, &addr) == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }

    public static func parseIPv6(_ s: String) -> [UInt8]? {
        var addr = in6_addr()
        guard inet_pton(AF_INET6, s, &addr) == 1 else { return nil }
        return withUnsafeBytes(of: &addr) { Array($0) }
    }

    /// The four bytes of an IPv4 address, in network order.
    public var bytes: [UInt8] {
        switch self {
        case let .v4(a): return [UInt8(a >> 24), UInt8((a >> 16) & 0xFF), UInt8((a >> 8) & 0xFF), UInt8(a & 0xFF)]
        case let .v6(b): return b
        }
    }

    public var description: String {
        switch self {
        case .v4:
            return bytes.map(String.init).joined(separator: ".")
        case let .v6(b):
            var addr = in6_addr()
            withUnsafeMutableBytes(of: &addr) { $0.copyBytes(from: b) }
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            inet_ntop(AF_INET6, &addr, &buf, socklen_t(buf.count))
            return String(cString: buf)
        }
    }

    /// The IPv4 address embedded in an IPv4-mapped (::ffff:a.b.c.d) or NAT64
    /// (64:ff9b::a.b.c.d) IPv6 address. Policy treats those as the IPv4 they carry.
    var embeddedIPv4: UInt32? {
        guard case let .v6(b) = self, b.count == 16 else { return nil }
        let tail = UInt32(b[12]) << 24 | UInt32(b[13]) << 16 | UInt32(b[14]) << 8 | UInt32(b[15])
        let mapped = b[0..<10].allSatisfy { $0 == 0 } && b[10] == 0xFF && b[11] == 0xFF
        let nat64 = b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xFF && b[3] == 0x9B && b[4..<12].allSatisfy { $0 == 0 }
        return (mapped || nat64) ? tail : nil
    }
}

/// An IPv4 network such as `192.168.1.0/24`.
public struct IPv4CIDR: Hashable, Sendable, CustomStringConvertible {
    public let network: UInt32
    public let prefix: Int

    public init(network: UInt32, prefix: Int) {
        self.prefix = max(0, min(32, prefix))
        self.network = network & Self.mask(self.prefix)
    }

    /// Parses `a.b.c.d/n`, or a bare `a.b.c.d` as a /32.
    public init?(_ string: String) {
        let parts = string.trimmingCharacters(in: .whitespaces).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2,
              let addr = ProxyAddress.parseIPv4(String(parts[0]))
        else { return nil }
        var prefix = 32
        if parts.count == 2 {
            guard let p = Int(parts[1]), (0...32).contains(p) else { return nil }
            prefix = p
        }
        self.init(network: addr, prefix: prefix)
    }

    static func mask(_ prefix: Int) -> UInt32 {
        prefix == 0 ? 0 : UInt32.max << UInt32(32 - prefix)
    }

    public func contains(_ address: UInt32) -> Bool {
        address & Self.mask(prefix) == network
    }

    public var description: String { "\(ProxyAddress.v4(network))/\(prefix)" }
}

/// Decides which destinations the host proxy connects to for one VM.
///
/// The proxy makes connections from the host, so without a policy it would hand a
/// Softnet-isolated VM everything the host can reach: the LAN, other VMs and the
/// host's own loopback services. To keep Softnet's isolation the policy mirrors
/// Softnet's default rules: globally routable addresses only, plus the CIDRs the VM
/// was explicitly allowed with `--net-softnet-allow`. The host's loopback is never
/// reachable, whatever the network mode.
public struct HostProxyPolicy: Hashable, Sendable {
    /// True for Softnet VMs: only globally routable destinations (and `allowed`).
    public var isolated: Bool
    /// Extra IPv4 networks the VM may reach (its Softnet allow list).
    public var allowed: [IPv4CIDR]

    public init(isolated: Bool, allowed: [IPv4CIDR] = []) {
        self.isolated = isolated
        self.allowed = allowed
    }

    /// The policy for a VM's run options. Softnet allow entries that are plain CIDRs
    /// or addresses are honoured; richer Softnet rules (`in @host`, ports...) are ignored,
    /// which only makes the proxy stricter than Softnet.
    public init(options: RunOptions) {
        self.init(isolated: options.softnet, allowed: options.softnet ? options.softnetAllow.compactMap(IPv4CIDR.init) : [])
    }

    /// The strictest policy, for clients the proxy can't match to a VM.
    public static let strict = HostProxyPolicy(isolated: true)

    public func permits(_ address: ProxyAddress) -> Bool {
        if let v4 = address.embeddedIPv4 { return permitsIPv4(v4) }
        switch address {
        case let .v4(a):
            return permitsIPv4(a)
        case let .v6(b):
            if Self.isIPv6Loopback(b) || Self.isIPv6Unspecified(b) { return false }
            return !isolated || Self.isGlobalIPv6(b)
        }
    }

    private func permitsIPv4(_ a: UInt32) -> Bool {
        if Self.ipv4NeverAllowed.contains(where: { $0.contains(a) }) { return false }
        if allowed.contains(where: { $0.contains(a) }) { return true }
        return !isolated || Self.isGlobalIPv4(a)
    }

    /// Loopback and "this network": the host's own services, never reachable.
    static let ipv4NeverAllowed: [IPv4CIDR] = ["0.0.0.0/8", "127.0.0.0/8"].compactMap(IPv4CIDR.init)

    /// IPv4 ranges that aren't globally routable (IANA special-purpose registry).
    static let ipv4NonGlobal: [IPv4CIDR] = [
        "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
        "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24", "192.88.99.0/24", "192.168.0.0/16",
        "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4",
    ].compactMap(IPv4CIDR.init)

    public static func isGlobalIPv4(_ a: UInt32) -> Bool {
        !ipv4NonGlobal.contains { $0.contains(a) }
    }

    static func isIPv6Loopback(_ b: [UInt8]) -> Bool {
        b.count == 16 && b[0..<15].allSatisfy { $0 == 0 } && b[15] == 1
    }

    static func isIPv6Unspecified(_ b: [UInt8]) -> Bool {
        b.allSatisfy { $0 == 0 }
    }

    public static func isGlobalIPv6(_ b: [UInt8]) -> Bool {
        guard b.count == 16 else { return false }
        if isIPv6Loopback(b) || isIPv6Unspecified(b) { return false }
        if b[0] & 0xFE == 0xFC { return false }                    // fc00::/7 unique local
        if b[0] == 0xFE && b[1] & 0xC0 == 0x80 { return false }    // fe80::/10 link-local
        if b[0] == 0xFE && b[1] & 0xC0 == 0xC0 { return false }    // fec0::/10 site-local (deprecated)
        if b[0] == 0xFF { return false }                           // ff00::/8 multicast
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0D && b[3] == 0xB8 { return false } // 2001:db8::/32 docs
        if b[0] == 0x01 && b[1..<8].allSatisfy({ $0 == 0 }) { return false }            // 100::/64 discard
        if b[0..<12].allSatisfy({ $0 == 0 }) { return false }      // ::/96 IPv4-compatible (deprecated)
        return true
    }
}

/// Resolves a destination host name to addresses, on the host (so DNS goes through
/// the host's resolver and VPN).
public enum ProxyResolver {
    /// Blocking: call from a background queue. Literal addresses are returned as is.
    public static func resolve(_ host: String) -> [ProxyAddress] {
        if let literal = ProxyAddress(literal: host) { return [literal] }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if os(Linux)
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #else
        hints.ai_socktype = SOCK_STREAM
        #endif
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return [] }
        defer { freeaddrinfo(first) }

        var addresses: [ProxyAddress] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            if let sa = info.pointee.ai_addr {
                switch Int32(sa.pointee.sa_family) {
                case AF_INET:
                    let v4 = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                    addresses.append(.v4(v4))
                case AF_INET6:
                    let v6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { ptr -> [UInt8] in
                        var a = ptr.pointee.sin6_addr
                        return withUnsafeBytes(of: &a) { Array($0) }
                    }
                    addresses.append(.v6(v6))
                default: break
                }
            }
            cursor = info.pointee.ai_next
        }
        // Keep order (the resolver's preference) but drop duplicates from multiple socktypes.
        var seen = Set<ProxyAddress>()
        return addresses.filter { seen.insert($0).inserted }
    }
}
