import Foundation
import Observation
import TartKit

/// Where a VM can reach TartUI's proxy, once it's up.
struct HostProxyEndpoint: Equatable {
    let vmIP: String
    let gateway: String
    let port: UInt16
    var url: String { "http://\(gateway):\(port)" }
}

/// Runs a `HostProxyServer` on the gateway of each VM that has "Share host internet
/// through a proxy" on, and keeps each VM's policy current. Reconciled on every poll,
/// so it follows VMs started, stopped or re-addressed from anywhere.
@MainActor
@Observable
final class HostProxyController {
    enum Status: Equatable {
        case waitingForIP
        case noGateway(vmIP: String)
        case starting(HostProxyEndpoint)
        case ready(HostProxyEndpoint)
        case failed(String)

        var endpoint: HostProxyEndpoint? {
            switch self {
            case let .starting(e), let .ready(e): return e
            default: return nil
            }
        }
    }

    /// Per-VM status, for VMs that want the proxy and are running.
    private(set) var statuses: [String: Status] = [:]

    private struct ServerEntry {
        let server: HostProxyServer
        var state: HostProxyServer.State
    }

    /// Servers by "gateway:port".
    @ObservationIgnored private var servers: [String: ServerEntry] = [:]
    /// Last known IP per running VM (cleared when it stops).
    @ObservationIgnored private var vmIPs: [String: String] = [:]
    /// Which server key and client IP each VM is registered on.
    @ObservationIgnored private var registrations: [String: (key: String, ip: String)] = [:]

    static let defaultPort: UInt16 = 3128

    var port: UInt16 {
        let stored = UserDefaults.standard.integer(forKey: "hostProxyPort")
        return (1...65535).contains(stored) ? UInt16(stored) : Self.defaultPort
    }

    func status(for vm: String) -> Status? { statuses[vm] }

    /// Brings servers and policies in line with the VMs that are running with the proxy on.
    /// `wanted` maps VM name to its run options; `lookUpIP` is `tart ip`.
    func reconcile(wanted: [String: RunOptions], lookUpIP: (String) async -> String?) async {
        // Forget VMs that stopped or turned the proxy off.
        for name in Array(statuses.keys) where wanted[name] == nil {
            unregister(name)
            statuses[name] = nil
            vmIPs[name] = nil
        }

        let interfaces = HostInterfaces.current()
        for (name, options) in wanted {
            if vmIPs[name] == nil, let ip = await lookUpIP(name), !ip.isEmpty {
                vmIPs[name] = ip
            }
            guard let ip = vmIPs[name] else {
                statuses[name] = .waitingForIP
                continue
            }
            guard let gateway = HostInterfaces.gateway(forGuest: ip, in: interfaces) else {
                // The VM may have a new address (e.g. after a resume); look it up again next time.
                vmIPs[name] = nil
                statuses[name] = .noGateway(vmIP: ip)
                continue
            }
            let endpoint = HostProxyEndpoint(vmIP: ip, gateway: gateway.addressString, port: port)
            let key = "\(endpoint.gateway):\(endpoint.port)"

            if let reg = registrations[name], reg.key != key || reg.ip != ip { unregister(name) }
            if servers[key] == nil { startServer(key: key, gateway: gateway, port: endpoint.port) }
            guard let entry = servers[key] else { continue }
            entry.server.setPolicy(HostProxyPolicy(options: options), forClient: ip)
            registrations[name] = (key, ip)

            switch entry.state {
            case .ready: statuses[name] = .ready(endpoint)
            case .starting: statuses[name] = .starting(endpoint)
            case let .failed(message): statuses[name] = .failed(Self.describe(failure: message, port: endpoint.port))
            case .stopped: statuses[name] = .failed("The proxy stopped.")
            }
        }

        // Stop servers nobody uses any more (and failed ones, so they're retried).
        let inUse = Set(registrations.values.map { $0.key })
        for (key, entry) in servers where !inUse.contains(key) || entry.state.isFailed {
            entry.server.stop()
            servers[key] = nil
            if entry.state.isFailed {
                for (name, reg) in registrations where reg.key == key { registrations[name] = nil }
            }
        }
    }

    func stopAll() {
        for entry in servers.values { entry.server.stop() }
        servers.removeAll()
        registrations.removeAll()
        statuses.removeAll()
        vmIPs.removeAll()
    }

    private func unregister(_ name: String) {
        guard let reg = registrations.removeValue(forKey: name) else { return }
        servers[reg.key]?.server.setPolicy(nil, forClient: reg.ip)
    }

    private func startServer(key: String, gateway: HostInterfaceAddress, port: UInt16) {
        let server = HostProxyServer(bindAddress: gateway.addressString, port: port, clientSubnet: gateway.subnet)
        servers[key] = ServerEntry(server: server, state: .starting)
        do {
            try server.start { [weak self] state in
                Task { @MainActor in self?.serverStateChanged(key: key, server: server, state: state) }
            }
        } catch {
            servers[key]?.state = .failed(error.localizedDescription)
        }
    }

    private func serverStateChanged(key: String, server: HostProxyServer, state: HostProxyServer.State) {
        guard servers[key]?.server === server else { return }
        servers[key]?.state = state
        for (name, reg) in registrations where reg.key == key {
            guard let endpoint = statuses[name]?.endpoint else { continue }
            switch state {
            case .ready: statuses[name] = .ready(endpoint)
            case .starting: statuses[name] = .starting(endpoint)
            case let .failed(message): statuses[name] = .failed(Self.describe(failure: message, port: endpoint.port))
            case .stopped: break
            }
        }
    }

    static func describe(failure: String, port: UInt16) -> String {
        if failure.localizedCaseInsensitiveContains("address already in use") {
            return "Port \(port) is already in use on the VM's gateway. Choose another proxy port in TartUI Settings."
        }
        return "The proxy couldn't start: \(failure)"
    }
}

private extension HostProxyServer.State {
    /// Failed, or stopped by something other than TartUI (e.g. its bridge went away):
    /// drop the server so the next pass starts a fresh one.
    var isFailed: Bool {
        switch self {
        case .failed, .stopped: return true
        case .starting, .ready: return false
        }
    }
}
