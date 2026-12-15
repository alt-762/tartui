import Foundation

/// Outcome of parsing bytes received so far.
public enum ParseResult<Value: Equatable>: Equatable {
    /// More bytes are needed.
    case incomplete
    /// The bytes can't be a valid message.
    case invalid
    /// A full message, and how many bytes of the buffer it used.
    case complete(Value, consumed: Int)
}

/// Which proxy protocol a client speaks, from its first byte.
public enum ProxyProtocolKind: Equatable, Sendable {
    case socks5
    case http
    case unsupported

    public static func detect(firstByte: UInt8) -> ProxyProtocolKind {
        switch firstByte {
        case 0x05: return .socks5
        case UInt8(ascii: "A")...UInt8(ascii: "Z"): return .http
        default: return .unsupported
        }
    }
}

// MARK: - SOCKS5 (RFC 1928), CONNECT only, no authentication

public enum SOCKS5 {
    public enum Reply: UInt8, Sendable {
        case succeeded = 0x00
        case generalFailure = 0x01
        case notAllowedByRuleset = 0x02
        case networkUnreachable = 0x03
        case hostUnreachable = 0x04
        case connectionRefused = 0x05
        case commandNotSupported = 0x07
        case addressTypeNotSupported = 0x08
    }

    public struct Request: Equatable, Sendable {
        public let command: UInt8
        public let host: String
        public let port: UInt16
        public var isConnect: Bool { command == 0x01 }
    }

    /// Client greeting: VER, NMETHODS, METHODS. Returns the offered methods.
    public static func parseGreeting(_ data: Data) -> ParseResult<[UInt8]> {
        let b = [UInt8](data.prefix(257))
        guard b.count >= 2 else { return b.isEmpty || b[0] == 0x05 ? .incomplete : .invalid }
        guard b[0] == 0x05, b[1] > 0 else { return .invalid }
        let n = Int(b[1])
        guard b.count >= 2 + n else { return .incomplete }
        return .complete(Array(b[2..<(2 + n)]), consumed: 2 + n)
    }

    /// Server choice: no authentication, or 0xFF when the client offers nothing we accept.
    public static func methodSelection(for methods: [UInt8]) -> Data {
        Data([0x05, methods.contains(0x00) ? 0x00 : 0xFF])
    }

    /// Request: VER, CMD, RSV, ATYP, DST.ADDR, DST.PORT.
    public static func parseRequest(_ data: Data) -> ParseResult<Request> {
        let b = [UInt8](data.prefix(262))
        guard b.count >= 5 else { return .incomplete }
        guard b[0] == 0x05, b[2] == 0x00 else { return .invalid }
        let host: String
        let addrEnd: Int
        switch b[3] {
        case 0x01:
            addrEnd = 4 + 4
            guard b.count >= addrEnd + 2 else { return .incomplete }
            host = b[4..<8].map(String.init).joined(separator: ".")
        case 0x03:
            let len = Int(b[4])
            guard len > 0 else { return .invalid }
            addrEnd = 5 + len
            guard b.count >= addrEnd + 2 else { return .incomplete }
            guard let name = String(bytes: b[5..<addrEnd], encoding: .utf8), isValidHostName(name) else { return .invalid }
            host = name
        case 0x04:
            addrEnd = 4 + 16
            guard b.count >= addrEnd + 2 else { return .incomplete }
            host = ProxyAddress.v6(Array(b[4..<20])).description
        default:
            return .invalid
        }
        let port = UInt16(b[addrEnd]) << 8 | UInt16(b[addrEnd + 1])
        return .complete(Request(command: b[1], host: host, port: port), consumed: addrEnd + 2)
    }

    /// Reply with a zero bound address (clients don't use it for CONNECT).
    public static func reply(_ code: Reply) -> Data {
        Data([0x05, code.rawValue, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
    }
}

// MARK: - HTTP proxy (CONNECT and absolute-form http:// requests)

public enum HTTPProxy {
    /// Request heads larger than this are refused.
    public static let maxHeadSize = 64 * 1024

    public enum Request: Equatable, Sendable {
        /// `CONNECT host:port`: a raw tunnel, usually for HTTPS.
        case connect(host: String, port: UInt16)
        /// A plain `http://` request. `head` is the request rewritten for the origin
        /// server (origin-form target, proxy headers removed, `Connection: close`).
        case forward(host: String, port: UInt16, head: Data)
    }

    public enum Failure: Equatable, Sendable {
        case badRequest
        case headTooLarge
        case unsupportedScheme
    }

    /// Parses an HTTP proxy request head. `.invalid` details come from `failure(for:)`.
    public static func parse(_ data: Data) -> ParseResult<Request> {
        switch parseDetailed(data) {
        case .incomplete: return .incomplete
        case .failure: return .invalid
        case let .request(r, consumed): return .complete(r, consumed: consumed)
        }
    }

    public enum Detailed: Equatable {
        case incomplete
        case failure(Failure)
        case request(Request, consumed: Int)
    }

    public static func parseDetailed(_ data: Data) -> Detailed {
        let bytes = [UInt8](data.prefix(maxHeadSize + 4))
        guard let end = headEnd(bytes) else {
            return bytes.count >= maxHeadSize ? .failure(.headTooLarge) : .incomplete
        }
        guard let text = String(bytes: bytes[0..<end], encoding: .utf8) else { return .failure(.badRequest) }
        var lines = text.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else { return .failure(.badRequest) }
        let method = requestLine[0], target = requestLine[1], version = requestLine[2]
        let consumed = end + 4

        if method.uppercased() == "CONNECT" {
            guard let (host, port) = splitHostPort(target, defaultPort: nil) else { return .failure(.badRequest) }
            return .request(.connect(host: host, port: port), consumed: consumed)
        }

        // Absolute-form: http://host[:port]/path?query
        guard let schemeEnd = target.range(of: "://") else { return .failure(.badRequest) }
        guard target[..<schemeEnd.lowerBound].lowercased() == "http" else { return .failure(.unsupportedScheme) }
        let rest = target[schemeEnd.upperBound...]
        let authorityEnd = rest.firstIndex(where: { $0 == "/" || $0 == "?" }) ?? rest.endIndex
        var authority = String(rest[..<authorityEnd])
        if let at = authority.lastIndex(of: "@") { authority = String(authority[authority.index(after: at)...]) }
        var path = String(rest[authorityEnd...])
        if path.isEmpty { path = "/" } else if path.hasPrefix("?") { path = "/" + path }
        guard let (host, port) = splitHostPort(authority, defaultPort: 80) else { return .failure(.badRequest) }

        var head = "\(method) \(path) \(version)\r\n"
        var hasHost = false
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return .failure(.badRequest) }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if ["proxy-connection", "proxy-authorization", "connection", "keep-alive"].contains(name) { continue }
            if name == "host" { hasHost = true }
            head += line + "\r\n"
        }
        if !hasHost { head += "Host: \(authority)\r\n" }
        // One request per connection: the next request on a kept-alive client
        // connection could be for another server.
        head += "Connection: close\r\n\r\n"
        return .request(.forward(host: host, port: port, head: Data(head.utf8)), consumed: consumed)
    }

    /// Splits `host:port`, `[v6]:port` or (with a default) a bare host.
    static func splitHostPort(_ s: String, defaultPort: UInt16?) -> (String, UInt16)? {
        var host: Substring
        var portText: Substring?
        if s.hasPrefix("[") {
            guard let close = s.firstIndex(of: "]") else { return nil }
            host = s[s.index(after: s.startIndex)..<close]
            let after = s[s.index(after: close)...]
            if !after.isEmpty {
                guard after.hasPrefix(":") else { return nil }
                portText = after.dropFirst()
            }
        } else if let colon = s.lastIndex(of: ":") {
            host = s[..<colon]
            portText = s[s.index(after: colon)...]
            if host.contains(":") { return nil } // unbracketed IPv6
        } else {
            host = Substring(s)
        }
        guard !host.isEmpty, isValidHostName(String(host)) || ProxyAddress(literal: String(host)) != nil else { return nil }
        let port: UInt16
        if let portText {
            guard let p = UInt16(portText), p > 0 else { return nil }
            port = p
        } else {
            guard let defaultPort else { return nil }
            port = defaultPort
        }
        return (String(host), port)
    }

    static func headEnd(_ b: [UInt8]) -> Int? {
        guard b.count >= 4 else { return nil }
        for i in 0...(b.count - 4) where b[i] == 13 && b[i + 1] == 10 && b[i + 2] == 13 && b[i + 3] == 10 {
            return i
        }
        return nil
    }

    public static let connectEstablished = Data("HTTP/1.1 200 Connection established\r\n\r\n".utf8)

    /// A short error response; the proxy closes the connection after sending it.
    public static func errorResponse(_ status: Int, _ reason: String, detail: String) -> Data {
        let body = detail + "\n"
        return Data((
            "HTTP/1.1 \(status) \(reason)\r\n" +
            "Content-Type: text/plain; charset=utf-8\r\n" +
            "Content-Length: \(body.utf8.count)\r\n" +
            "Connection: close\r\n\r\n" + body
        ).utf8)
    }
}

/// Letters, digits, hyphens, underscores and dots; no spaces or control characters.
func isValidHostName(_ s: String) -> Bool {
    guard !s.isEmpty, s.utf8.count <= 253 else { return false }
    return s.unicodeScalars.allSatisfy {
        CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "." || $0 == "_"
    }
}
