import XCTest
@testable import TartKit

final class HostProxyPolicyTests: XCTestCase {
    private func addr(_ s: String) -> ProxyAddress { ProxyAddress(literal: s)! }

    func testParsesAddresses() {
        XCTAssertEqual(ProxyAddress(literal: "1.2.3.4"), .v4(0x01020304))
        XCTAssertEqual(ProxyAddress(literal: "::1")?.description, "::1")
        XCTAssertEqual(ProxyAddress(literal: "2606:4700::1111")?.description, "2606:4700::1111")
        XCTAssertNil(ProxyAddress(literal: "example.com"))
        XCTAssertNil(ProxyAddress(literal: "1.2.3"))
        XCTAssertEqual(ProxyAddress.v4(0xC0A84001).description, "192.168.64.1")
    }

    func testCIDR() {
        let lan = IPv4CIDR("192.168.1.0/24")!
        XCTAssertTrue(lan.contains(ProxyAddress.parseIPv4("192.168.1.77")!))
        XCTAssertFalse(lan.contains(ProxyAddress.parseIPv4("192.168.2.1")!))
        XCTAssertEqual(IPv4CIDR("10.1.2.3/8")?.description, "10.0.0.0/8")
        XCTAssertEqual(IPv4CIDR("10.1.2.3")?.prefix, 32)
        XCTAssertTrue(IPv4CIDR("0.0.0.0/0")!.contains(0xFFFFFFFF))
        XCTAssertNil(IPv4CIDR("10.0.0.0/33"))
        XCTAssertNil(IPv4CIDR("in @host"))
        XCTAssertNil(IPv4CIDR("10.0.0.0/"))
    }

    func testIsolatedPolicyOnlyAllowsInternet() {
        let p = HostProxyPolicy(isolated: true)
        XCTAssertTrue(p.permits(addr("1.1.1.1")))
        XCTAssertTrue(p.permits(addr("2606:4700::1111")))
        for blocked in ["10.0.0.1", "172.16.5.4", "192.168.1.1", "192.168.64.1", "169.254.1.1",
                        "100.64.0.1", "127.0.0.1", "0.0.0.0", "224.0.0.1", "255.255.255.255",
                        "::1", "::", "fe80::1", "fd00::1", "ff02::1",
                        "::ffff:192.168.1.1", "::ffff:127.0.0.1", "64:ff9b::a00:1"] {
            XCTAssertFalse(p.permits(addr(blocked)), blocked)
        }
        // IPv4-mapped/NAT64 forms of public addresses are fine.
        XCTAssertTrue(p.permits(addr("::ffff:1.1.1.1")))
        XCTAssertTrue(p.permits(addr("64:ff9b::101:101")))
    }

    func testAllowListOpensPrivateRangesButNeverLoopback() {
        let p = HostProxyPolicy(isolated: true, allowed: [IPv4CIDR("192.168.1.0/24")!, IPv4CIDR("127.0.0.0/8")!])
        XCTAssertTrue(p.permits(addr("192.168.1.10")))
        XCTAssertFalse(p.permits(addr("192.168.2.10")))
        XCTAssertFalse(p.permits(addr("127.0.0.1")))
    }

    func testNonIsolatedPolicyAllowsLANButNotLoopback() {
        let p = HostProxyPolicy(isolated: false)
        XCTAssertTrue(p.permits(addr("192.168.1.1")))
        XCTAssertTrue(p.permits(addr("fd00::1")))
        XCTAssertTrue(p.permits(addr("8.8.8.8")))
        XCTAssertFalse(p.permits(addr("127.0.0.1")))
        XCTAssertFalse(p.permits(addr("::1")))
        XCTAssertFalse(p.permits(addr("::ffff:127.0.0.1")))
        XCTAssertFalse(p.permits(addr("0.0.0.0")))
    }

    func testPolicyFromRunOptions() {
        var options = RunOptions()
        XCTAssertEqual(HostProxyPolicy(options: options), HostProxyPolicy(isolated: false))
        options.softnet = true
        options.softnetAllow = ["192.168.1.0/24", "in @host", "10.0.0.5"]
        let p = HostProxyPolicy(options: options)
        XCTAssertTrue(p.isolated)
        XCTAssertEqual(p.allowed, [IPv4CIDR("192.168.1.0/24")!, IPv4CIDR("10.0.0.5/32")!])
    }

    func testResolverReturnsLiterals() {
        XCTAssertEqual(ProxyResolver.resolve("8.8.8.8"), [.v4(0x08080808)])
        XCTAssertEqual(ProxyResolver.resolve("::1"), [addr("::1")])
        XCTAssertTrue(ProxyResolver.resolve("localhost").contains { if case .v4(0x7F000001) = $0 { return true }; return $0 == self.addr("::1") })
    }

    func testRunOptionsDecodeHostProxy() throws {
        var options = RunOptions()
        options.hostProxy = true
        let data = try JSONEncoder().encode(options)
        XCTAssertTrue(try JSONDecoder().decode(RunOptions.self, from: data).hostProxy)
        // Options saved before the field existed default to off.
        XCTAssertFalse(try JSONDecoder().decode(RunOptions.self, from: Data(#"{"softnet":true}"#.utf8)).hostProxy)
    }
}

final class HostInterfacesTests: XCTestCase {
    private func iface(_ name: String, _ ip: String, _ mask: String) -> HostInterfaceAddress {
        HostInterfaceAddress(name: name, address: ProxyAddress.parseIPv4(ip)!, netmask: ProxyAddress.parseIPv4(mask)!)
    }

    func testFindsBridgeGateway() {
        let interfaces = [
            iface("lo0", "127.0.0.1", "255.0.0.0"),
            iface("en0", "192.168.1.20", "255.255.255.0"),
            iface("utun4", "10.64.0.2", "255.255.255.255"),
            iface("bridge101", "10.99.0.1", "255.255.255.248"),
        ]
        let gw = HostInterfaces.gateway(forGuest: "10.99.0.2", in: interfaces)
        XCTAssertEqual(gw?.name, "bridge101")
        XCTAssertEqual(gw?.addressString, "10.99.0.1")
        XCTAssertEqual(gw?.subnet.description, "10.99.0.0/29")
        XCTAssertNil(HostInterfaces.gateway(forGuest: "172.20.0.2", in: interfaces))
        XCTAssertNil(HostInterfaces.gateway(forGuest: "not an ip", in: interfaces))
    }

    func testPrefersBridgeOverOverlappingInterface() {
        let interfaces = [
            iface("utun3", "192.168.64.200", "255.255.255.0"),
            iface("bridge100", "192.168.64.1", "255.255.255.0"),
        ]
        XCTAssertEqual(HostInterfaces.gateway(forGuest: "192.168.64.5", in: interfaces)?.name, "bridge100")
    }

    func testCurrentInterfacesIncludeLoopback() {
        XCTAssertTrue(HostInterfaces.current().contains { $0.address == 0x7F000001 })
    }
}

final class ProxyProtocolTests: XCTestCase {
    func testDetect() {
        XCTAssertEqual(ProxyProtocolKind.detect(firstByte: 0x05), .socks5)
        XCTAssertEqual(ProxyProtocolKind.detect(firstByte: UInt8(ascii: "C")), .http)
        XCTAssertEqual(ProxyProtocolKind.detect(firstByte: 0x04), .unsupported)
        XCTAssertEqual(ProxyProtocolKind.detect(firstByte: 0x16), .unsupported) // TLS ClientHello
    }

    func testSOCKSGreeting() {
        XCTAssertEqual(SOCKS5.parseGreeting(Data()), .incomplete)
        XCTAssertEqual(SOCKS5.parseGreeting(Data([5])), .incomplete)
        XCTAssertEqual(SOCKS5.parseGreeting(Data([5, 2, 0])), .incomplete)
        XCTAssertEqual(SOCKS5.parseGreeting(Data([5, 2, 0, 2, 0xAA])), .complete([0, 2], consumed: 4))
        XCTAssertEqual(SOCKS5.parseGreeting(Data([4, 1, 0])), .invalid)
        XCTAssertEqual(SOCKS5.methodSelection(for: [2, 0]), Data([5, 0]))
        XCTAssertEqual(SOCKS5.methodSelection(for: [2]), Data([5, 0xFF]))
    }

    func testSOCKSRequests() {
        // CONNECT 1.2.3.4:443
        XCTAssertEqual(SOCKS5.parseRequest(Data([5, 1, 0, 1, 1, 2, 3, 4, 0x01, 0xBB])),
                       .complete(.init(command: 1, host: "1.2.3.4", port: 443), consumed: 10))
        // CONNECT example.com:80, followed by early data
        var domain = Data([5, 1, 0, 3, 11]) + Data("example.com".utf8) + Data([0, 80])
        let consumed = domain.count
        domain.append(contentsOf: [0x47, 0x45])
        XCTAssertEqual(SOCKS5.parseRequest(domain), .complete(.init(command: 1, host: "example.com", port: 80), consumed: consumed))
        // IPv6 ::1 port 22
        var v6 = Data([5, 1, 0, 4]) + Data(repeating: 0, count: 15) + Data([1])
        v6.append(contentsOf: [0, 22])
        XCTAssertEqual(SOCKS5.parseRequest(v6), .complete(.init(command: 1, host: "::1", port: 22), consumed: 22))
        // BIND is parsed but isn't a connect
        if case let .complete(req, _) = SOCKS5.parseRequest(Data([5, 2, 0, 1, 1, 2, 3, 4, 0, 1])) {
            XCTAssertFalse(req.isConnect)
        } else { XCTFail() }
        XCTAssertEqual(SOCKS5.parseRequest(Data([5, 1, 0, 1, 1, 2])), .incomplete)
        XCTAssertEqual(SOCKS5.parseRequest(Data([5, 1, 0, 9, 0, 0, 0])), .invalid)
        XCTAssertEqual(SOCKS5.parseRequest(Data([5, 1, 0, 3, 3]) + Data("a b".utf8) + Data([0, 80])), .invalid)
        XCTAssertEqual(SOCKS5.reply(.notAllowedByRuleset), Data([5, 2, 0, 1, 0, 0, 0, 0, 0, 0]))
    }

    func testHTTPConnect() {
        let head = Data("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n".utf8)
        XCTAssertEqual(HTTPProxy.parse(head), .complete(.connect(host: "example.com", port: 443), consumed: head.count))
        let v6 = Data("CONNECT [2606:4700::1111]:443 HTTP/1.1\r\n\r\n".utf8)
        XCTAssertEqual(HTTPProxy.parse(v6), .complete(.connect(host: "2606:4700::1111", port: 443), consumed: v6.count))
        XCTAssertEqual(HTTPProxy.parse(Data("CONNECT example.com HTTP/1.1\r\n\r\n".utf8)), .invalid)
        XCTAssertEqual(HTTPProxy.parse(Data("CONNECT example.com:443 HTTP/1.1\r\nHost: x".utf8)), .incomplete)
    }

    func testHTTPForwardRewritesRequest() {
        let request = "GET http://example.com:8080/a/b?q=1 HTTP/1.1\r\n" +
            "Host: example.com:8080\r\nProxy-Connection: keep-alive\r\nConnection: keep-alive\r\n" +
            "Proxy-Authorization: Basic eA==\r\nAccept: */*\r\n\r\nBODY"
        guard case let .complete(.forward(host, port, head), consumed) = HTTPProxy.parse(Data(request.utf8)) else {
            return XCTFail("not parsed")
        }
        XCTAssertEqual(host, "example.com")
        XCTAssertEqual(port, 8080)
        XCTAssertEqual(consumed, request.utf8.count - 4)
        XCTAssertEqual(String(decoding: head, as: UTF8.self),
                       "GET /a/b?q=1 HTTP/1.1\r\nHost: example.com:8080\r\nAccept: */*\r\nConnection: close\r\n\r\n")
    }

    func testHTTPForwardDefaultsAndErrors() {
        guard case let .complete(.forward(host, port, head), _) = HTTPProxy.parse(Data("GET http://example.com HTTP/1.0\r\n\r\n".utf8)) else {
            return XCTFail()
        }
        XCTAssertEqual(host, "example.com")
        XCTAssertEqual(port, 80)
        XCTAssertEqual(String(decoding: head, as: UTF8.self), "GET / HTTP/1.0\r\nHost: example.com\r\nConnection: close\r\n\r\n")

        XCTAssertEqual(HTTPProxy.parseDetailed(Data("GET https://example.com/ HTTP/1.1\r\n\r\n".utf8)), .failure(.unsupportedScheme))
        XCTAssertEqual(HTTPProxy.parseDetailed(Data("GET /local HTTP/1.1\r\n\r\n".utf8)), .failure(.badRequest))
        XCTAssertEqual(HTTPProxy.parseDetailed(Data("GARBAGE\r\n\r\n".utf8)), .failure(.badRequest))
        XCTAssertEqual(HTTPProxy.parseDetailed(Data("GET http://a b/ HTTP/1.1\r\n\r\n".utf8)), .failure(.badRequest))
        XCTAssertEqual(HTTPProxy.parseDetailed(Data(repeating: UInt8(ascii: "A"), count: HTTPProxy.maxHeadSize + 10)), .failure(.headTooLarge))
    }

    func testErrorResponse() {
        let text = String(decoding: HTTPProxy.errorResponse(403, "Forbidden", detail: "no"), as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 403 Forbidden\r\n"))
        XCTAssertTrue(text.contains("Content-Length: 3\r\n"))
        XCTAssertTrue(text.hasSuffix("\r\n\r\nno\n"))
    }
}
