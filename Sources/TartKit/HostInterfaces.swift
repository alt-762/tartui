import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// An IPv4 address the host has on one of its interfaces.
public struct HostInterfaceAddress: Hashable, Sendable {
    public let name: String
    public let address: UInt32
    public let netmask: UInt32

    public init(name: String, address: UInt32, netmask: UInt32) {
        self.name = name
        self.address = address
        self.netmask = netmask
    }

    public var subnet: IPv4CIDR { IPv4CIDR(network: address, prefix: netmask.nonzeroBitCount) }
    public var addressString: String { ProxyAddress.v4(address).description }
}

public enum HostInterfaces {
    /// The host's IPv4 interface addresses.
    public static func current() -> [HostInterfaceAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(first) }
        var result: [HostInterfaceAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }
            guard let sa = ifa.pointee.ifa_addr, Int32(sa.pointee.sa_family) == AF_INET,
                  let mask = ifa.pointee.ifa_netmask
            else { continue }
            let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let m = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            result.append(HostInterfaceAddress(name: String(cString: ifa.pointee.ifa_name), address: addr, netmask: m))
        }
        return result
    }

    /// The host side of the network a VM is on: the interface whose subnet holds the
    /// VM's IP. For NAT and Softnet VMs that's the vmnet bridge (`bridge100`...), and
    /// its address is the VM's gateway, which Softnet always lets the VM reach.
    /// Bridges win over other interfaces with an overlapping subnet (e.g. a VPN's).
    public static func gateway(forGuest guestIP: String, in interfaces: [HostInterfaceAddress] = current()) -> HostInterfaceAddress? {
        guard let guest = ProxyAddress.parseIPv4(guestIP) else { return nil }
        let matches = interfaces.filter {
            $0.netmask != 0 && $0.netmask != UInt32.max && $0.address != guest && $0.subnet.contains(guest)
        }
        return matches.first { $0.name.hasPrefix("bridge") } ?? matches.first
    }
}
