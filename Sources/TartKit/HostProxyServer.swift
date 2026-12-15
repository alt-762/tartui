#if canImport(Network)
import Foundation
import Network

/// A small HTTP + SOCKS5 proxy that runs in the app, on the host side of a VM's
/// network (its vmnet bridge gateway).
///
/// Why: with a VPN such as Mullvad or IVPN connected, the VPN's firewall drops the
/// NATed traffic coming from the vmnet bridge, so VMs (Softnet ones in particular)
/// have no internet. Connections the host makes itself are tunnelled normally. The
/// VM can always reach its gateway (Softnet's default rules allow it), so a proxy
/// there hands the VM the host's (VPN'd) internet.
///
/// Isolation: each connection is checked against the VM's `HostProxyPolicy` after
/// the host resolves the name, so a Softnet VM still only reaches the internet and
/// its allowed CIDRs, never the LAN, other VMs or the host's loopback.
public final class HostProxyServer: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case starting
        case ready
        case failed(String)
        case stopped
    }

    public let bindAddress: String
    public let port: UInt16
    /// Clients outside this subnet (the bridge's) are refused.
    public let clientSubnet: IPv4CIDR

    private let queue = DispatchQueue(label: "TartUI.HostProxyServer")
    private var listener: NWListener?
    private var sessions: [ObjectIdentifier: ProxySession] = [:]
    private var policies: [UInt32: HostProxyPolicy] = [:]
    private var stateHandler: (@Sendable (State) -> Void)?

    public init(bindAddress: String, port: UInt16, clientSubnet: IPv4CIDR) {
        self.bindAddress = bindAddress
        self.port = port
        self.clientSubnet = clientSubnet
    }

    /// Starts listening on `bindAddress:port`. State changes are reported on a
    /// background queue.
    public func start(onStateChange: @escaping @Sendable (State) -> Void) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw ProcessError.launchFailed("Invalid proxy port \(port)")
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(bindAddress), port: nwPort)
        let listener = try NWListener(using: params)
        queue.sync {
            self.stateHandler = onStateChange
            self.listener = listener
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.stateHandler?(.ready)
            case let .failed(error): self.stateHandler?(.failed(error.localizedDescription))
            case let .waiting(error): self.stateHandler?(.failed(error.localizedDescription))
            case .cancelled: self.stateHandler?(.stopped)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        onStateChange(.starting)
        listener.start(queue: queue)
    }

    public func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            for session in self.sessions.values { session.close() }
            self.sessions.removeAll()
        }
    }

    /// Sets (or with nil, removes) the policy for connections from a VM's IP.
    public func setPolicy(_ policy: HostProxyPolicy?, forClient ip: String) {
        guard let addr = ProxyAddress.parseIPv4(ip) else { return }
        queue.async { self.policies[addr] = policy }
    }

    // MARK: - Connections (on `queue`)

    private func accept(_ connection: NWConnection) {
        guard case let .hostPort(host, _) = connection.endpoint,
              case let .ipv4(v4) = host,
              v4.rawValue.count == 4
        else {
            connection.cancel()
            return
        }
        let raw = v4.rawValue
        let client = UInt32(raw[raw.startIndex]) << 24 | UInt32(raw[raw.startIndex + 1]) << 16
            | UInt32(raw[raw.startIndex + 2]) << 8 | UInt32(raw[raw.startIndex + 3])
        guard clientSubnet.contains(client) else {
            connection.cancel()
            return
        }
        let policy = policies[client] ?? .strict
        let session = ProxySession(client: connection, policy: policy, queue: queue)
        let id = ObjectIdentifier(session)
        sessions[id] = session
        session.onFinish = { [weak self] in self?.sessions[id] = nil }
        session.start()
    }
}

/// One proxied client connection: protocol handshake, policy check, then a
/// byte relay in both directions.
private final class ProxySession {
    private enum Stage { case detect, socksGreeting, socksRequest, http, connecting, relaying, closed }

    private let client: NWConnection
    private var upstream: NWConnection?
    private let policy: HostProxyPolicy
    private let queue: DispatchQueue
    private var stage: Stage = .detect
    private var buffer = Data()
    private var isSOCKS = false
    private var halfClosed = 0
    var onFinish: (() -> Void)?

    init(client: NWConnection, policy: HostProxyPolicy, queue: DispatchQueue) {
        self.client = client
        self.policy = policy
        self.queue = queue
    }

    func start() {
        client.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        client.start(queue: queue)
        readHandshake()
    }

    func close() {
        guard stage != .closed else { return }
        stage = .closed
        client.cancel()
        upstream?.cancel()
        let finish = onFinish
        onFinish = nil
        finish?()
    }

    // MARK: Handshake

    private func readHandshake() {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, self.stage != .closed else { return }
            if let data, !data.isEmpty { self.buffer.append(data) }
            if error != nil { return self.close() }
            self.process(clientFinished: isComplete)
        }
    }

    private func process(clientFinished: Bool) {
        switch stage {
        case .detect:
            guard let first = buffer.first else { return clientFinished ? close() : readHandshake() }
            switch ProxyProtocolKind.detect(firstByte: first) {
            case .socks5: isSOCKS = true; stage = .socksGreeting
            case .http: stage = .http
            case .unsupported: return close()
            }
            process(clientFinished: clientFinished)

        case .socksGreeting:
            switch SOCKS5.parseGreeting(buffer) {
            case .incomplete: clientFinished ? close() : readHandshake()
            case .invalid: close()
            case let .complete(methods, consumed):
                buffer.removeFirst(consumed)
                let selection = SOCKS5.methodSelection(for: methods)
                guard selection.last == 0x00 else { return sendAndClose(selection) }
                client.send(content: selection, completion: .contentProcessed { [weak self] error in
                    guard let self, self.stage != .closed else { return }
                    if error != nil { return self.close() }
                    self.stage = .socksRequest
                    self.process(clientFinished: clientFinished)
                })
            }

        case .socksRequest:
            switch SOCKS5.parseRequest(buffer) {
            case .incomplete: clientFinished ? close() : readHandshake()
            case .invalid: sendAndClose(SOCKS5.reply(.generalFailure))
            case let .complete(request, consumed):
                buffer.removeFirst(consumed)
                guard request.isConnect else { return sendAndClose(SOCKS5.reply(.commandNotSupported)) }
                connect(host: request.host, port: request.port) { [weak self] in
                    guard let self else { return }
                    self.client.send(content: SOCKS5.reply(.succeeded), completion: .contentProcessed { [weak self] error in
                        if error != nil { self?.close() } else { self?.beginRelay(initialUpstreamData: nil) }
                    })
                }
            }

        case .http:
            switch HTTPProxy.parseDetailed(buffer) {
            case .incomplete:
                clientFinished ? close() : readHandshake()
            case .failure(.headTooLarge):
                sendAndClose(HTTPProxy.errorResponse(431, "Request Header Fields Too Large", detail: "Request head too large."))
            case .failure(.unsupportedScheme):
                sendAndClose(HTTPProxy.errorResponse(400, "Bad Request", detail: "Only http:// URLs can be proxied directly. Use CONNECT for HTTPS."))
            case .failure(.badRequest):
                sendAndClose(HTTPProxy.errorResponse(400, "Bad Request", detail: "Malformed proxy request."))
            case let .request(request, consumed):
                buffer.removeFirst(consumed)
                switch request {
                case let .connect(host, port):
                    connect(host: host, port: port) { [weak self] in
                        guard let self else { return }
                        self.client.send(content: HTTPProxy.connectEstablished, completion: .contentProcessed { [weak self] error in
                            if error != nil { self?.close() } else { self?.beginRelay(initialUpstreamData: nil) }
                        })
                    }
                case let .forward(host, port, head):
                    connect(host: host, port: port) { [weak self] in
                        self?.beginRelay(initialUpstreamData: head)
                    }
                }
            }

        case .connecting, .relaying, .closed:
            break
        }
    }

    private func sendAndClose(_ data: Data) {
        client.send(content: data, completion: .contentProcessed { [weak self] _ in self?.close() })
    }

    private func fail(denied: Bool, detail: String) {
        if isSOCKS {
            sendAndClose(SOCKS5.reply(denied ? .notAllowedByRuleset : .hostUnreachable))
        } else if denied {
            sendAndClose(HTTPProxy.errorResponse(403, "Forbidden", detail: detail))
        } else {
            sendAndClose(HTTPProxy.errorResponse(502, "Bad Gateway", detail: detail))
        }
    }

    // MARK: Upstream

    /// Resolves on the host, drops addresses the policy forbids, then tries the rest in order.
    private func connect(host: String, port: UInt16, onReady: @escaping () -> Void) {
        stage = .connecting
        let policy = self.policy
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let resolved = ProxyResolver.resolve(host)
            let permitted = resolved.filter { policy.permits($0) }
            guard let self else { return }
            self.queue.async {
                guard self.stage != .closed else { return }
                if resolved.isEmpty {
                    return self.fail(denied: false, detail: "Could not resolve \(host).")
                }
                if permitted.isEmpty {
                    return self.fail(denied: true, detail: "\(host) is not reachable from this VM: its network isolation only allows internet addresses.")
                }
                self.tryConnect(permitted[...], port: port, onReady: onReady)
            }
        }
    }

    private func tryConnect(_ candidates: ArraySlice<ProxyAddress>, port: UInt16, onReady: @escaping () -> Void) {
        guard let address = candidates.first, let nwPort = NWEndpoint.Port(rawValue: port) else {
            return fail(denied: false, detail: "Could not connect to the destination.")
        }
        let host: NWEndpoint.Host
        switch address {
        case .v4:
            guard let v4 = IPv4Address(Data(address.bytes)) else { return tryConnect(candidates.dropFirst(), port: port, onReady: onReady) }
            host = .ipv4(v4)
        case let .v6(bytes):
            guard let v6 = IPv6Address(Data(bytes)) else { return tryConnect(candidates.dropFirst(), port: port, onReady: onReady) }
            host = .ipv6(v6)
        }
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 15
        tcp.noDelay = true
        let connection = NWConnection(host: host, port: nwPort, using: NWParameters(tls: nil, tcp: tcp))
        upstream = connection
        var settled = false
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, self.stage != .closed else { return }
            switch state {
            case .ready:
                guard !settled else { return }
                settled = true
                onReady()
            case .waiting, .failed:
                // Before ready: try the next address. After: the relay notices.
                guard !settled else {
                    if case .failed = state { self.close() }
                    return
                }
                settled = true
                connection.cancel()
                self.tryConnect(candidates.dropFirst(), port: port, onReady: onReady)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    // MARK: Relay

    private func beginRelay(initialUpstreamData: Data?) {
        guard stage != .closed, let upstream else { return }
        stage = .relaying
        var first = initialUpstreamData ?? Data()
        first.append(buffer)
        buffer = Data()
        let startPumps = { [weak self] in
            guard let self else { return }
            self.pump(from: self.client, to: upstream)
            self.pump(from: upstream, to: self.client)
        }
        if first.isEmpty {
            startPumps()
        } else {
            upstream.send(content: first, completion: .contentProcessed { [weak self] error in
                if error != nil { self?.close() } else { startPumps() }
            })
        }
    }

    /// Copies one direction until EOF, then half-closes the other side. Reads the
    /// next chunk only once the previous one was sent, so a slow side applies
    /// back-pressure instead of buffering without limit.
    private func pump(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, self.stage == .relaying else { return }
            let finishDirection = {
                destination.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
                self.halfClosed += 1
                if self.halfClosed >= 2 { self.close() }
            }
            if let data, !data.isEmpty {
                destination.send(content: data, completion: .contentProcessed { [weak self] sendError in
                    guard let self, self.stage == .relaying else { return }
                    if sendError != nil { return self.close() }
                    if isComplete { finishDirection() }
                    else if error != nil { self.close() }
                    else { self.pump(from: source, to: destination) }
                })
            } else if isComplete {
                finishDirection()
            } else if error != nil {
                self.close()
            } else {
                self.pump(from: source, to: destination)
            }
        }
    }
}
#endif
