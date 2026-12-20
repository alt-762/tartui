import Foundation
import TartKit

/// Something TartUI can set up inside a running guest over SSH.
enum GuestTask: Identifiable, Equatable {
    case installClipboardAgent(vm: String, os: GuestOS, proxy: HostProxyEndpoint?)
    case configureProxy(vm: String, os: GuestOS, endpoint: HostProxyEndpoint)
    case routeAllTraffic(vm: String, os: GuestOS, endpoint: HostProxyEndpoint)
    case removeProxy(vm: String, os: GuestOS)

    var id: String {
        switch self {
        case let .installClipboardAgent(vm, _, _): "clipboard-\(vm)"
        case let .configureProxy(vm, _, _): "proxy-\(vm)"
        case let .routeAllTraffic(vm, _, _): "tunnel-\(vm)"
        case let .removeProxy(vm, _): "unproxy-\(vm)"
        }
    }

    var vm: String {
        switch self {
        case let .installClipboardAgent(vm, _, _), let .configureProxy(vm, _, _), let .routeAllTraffic(vm, _, _), let .removeProxy(vm, _): vm
        }
    }

    var os: GuestOS {
        switch self {
        case let .installClipboardAgent(_, os, _), let .configureProxy(_, os, _), let .routeAllTraffic(_, os, _), let .removeProxy(_, os): os
        }
    }

    var title: String {
        switch self {
        case .installClipboardAgent: "Set Up Clipboard Sharing"
        case .configureProxy: "Use Host Proxy in Guest"
        case .routeAllTraffic: "Route All Guest Traffic Through the Host"
        case .removeProxy: "Remove Proxy from Guest"
        }
    }

    var summary: String {
        switch self {
        case .installClipboardAgent:
            switch os {
            case .linux:
                return "Installs spice-vdagent in the VM, the agent that tart's clipboard sharing talks to. Needs a desktop session in the guest."
            default:
                return "Copies tart-guest-agent (downloaded by your Mac, so the VM needs no internet) into the VM and starts it. tart's clipboard sharing only works while this agent runs in the guest."
            }
        case let .configureProxy(_, _, endpoint):
            return "Sets the VM's system and command-line proxy to \(endpoint.url), TartUI's proxy on your Mac. Traffic then leaves through your Mac's connection, VPN included."
        case let .routeAllTraffic(_, _, endpoint):
            return "Installs a small tunnel (hev-socks5-tunnel, downloaded by your Mac) as a service in the VM. It sends all of the VM's TCP traffic to \(endpoint.url), so every app works, even ones that ignore proxy settings. It needs \"Share this Mac's internet through a proxy\" to stay on: without the proxy the VM has no internet until you remove it. UDP (for example QUIC or games) isn't carried; DNS keeps using the VM's gateway."
        case .removeProxy:
            return "Turns the VM's proxy settings back off and removes the tunnel, if either was set up."
        }
    }
}

enum GuestToolsError: LocalizedError {
    case noIP(String)
    case unsupportedOS
    case download(String)

    var errorDescription: String? {
        switch self {
        case let .noIP(vm): "Couldn't find \(vm)'s IP address. Wait for it to finish booting and try again."
        case .unsupportedOS: "TartUI doesn't know this VM's operating system, so it can't pick the right setup."
        case let .download(detail): "Couldn't download a file the setup needs: \(detail)"
        }
    }
}

enum GuestTools {
    /// Universal macOS build of tart-guest-agent (the project moved from cirruslabs to openai).
    static let agentArchiveURL = URL(string: "https://github.com/openai/tart-guest-agent/releases/latest/download/tart-guest-agent-darwin-all.tar.gz")!

    /// Runs a task, streaming progress lines.
    static func run(_ task: GuestTask, ip: String, user: String, password: String) -> AsyncThrowingStream<String, Error> {
        let ssh = GuestSSH(host: ip, user: user, password: password)
        return AsyncThrowingStream { continuation in
            let work = Task {
                do {
                    switch task {
                    case let .installClipboardAgent(_, os, proxy):
                        switch os {
                        case .macOS:
                            continuation.yield("Downloading tart-guest-agent on this Mac…")
                            let archive = try await cachedDownload(agentArchiveURL, as: "tart-guest-agent-darwin-all.tar.gz")
                            continuation.yield("Copying it to the VM…")
                            for try await line in ssh.upload(archive, to: GuestScripts.agentArchiveGuestPath) { continuation.yield(line) }
                            try await pipe(ssh.run(script: GuestScripts.macOSInstallClipboardAgent()), into: continuation)
                        case .linux:
                            try await pipe(ssh.run(script: GuestScripts.linuxInstallClipboardAgent(proxy: proxy?.url)), into: continuation)
                        case .unknown:
                            throw GuestToolsError.unsupportedOS
                        }
                    case let .configureProxy(_, os, endpoint):
                        let script: String
                        switch os {
                        case .macOS: script = GuestScripts.macOSConfigureProxy(gateway: endpoint.gateway, port: endpoint.port)
                        case .linux: script = GuestScripts.linuxConfigureProxy(gateway: endpoint.gateway, port: endpoint.port)
                        case .unknown: throw GuestToolsError.unsupportedOS
                        }
                        try await pipe(ssh.run(script: script), into: continuation)
                    case let .routeAllTraffic(_, os, endpoint):
                        let asset: String
                        let script: String
                        switch os {
                        case .macOS:
                            asset = "hev-socks5-tunnel-darwin-arm64"
                            script = GuestScripts.macOSInstallTunnel(port: endpoint.port)
                        case .linux:
                            asset = "hev-socks5-tunnel-linux-arm64"
                            script = GuestScripts.linuxInstallTunnel(port: endpoint.port)
                        case .unknown:
                            throw GuestToolsError.unsupportedOS
                        }
                        continuation.yield("Downloading hev-socks5-tunnel on this Mac…")
                        let binary = try await cachedDownload(tunnelBaseURL.appendingPathComponent(asset), as: asset)
                        continuation.yield("Copying it to the VM…")
                        for try await line in ssh.upload(binary, to: GuestScripts.tunnelBinaryGuestPath) { continuation.yield(line) }
                        try await pipe(ssh.run(script: script), into: continuation)
                    case let .removeProxy(_, os):
                        let script: String
                        switch os {
                        case .macOS: script = GuestScripts.macOSRemoveTunnel() + "\n" + GuestScripts.macOSRemoveProxy()
                        case .linux: script = GuestScripts.linuxRemoveTunnel() + "\n" + GuestScripts.linuxRemoveProxy()
                        case .unknown: throw GuestToolsError.unsupportedOS
                        }
                        try await pipe(ssh.run(script: script), into: continuation)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }

    private static func pipe(_ stream: AsyncThrowingStream<String, Error>, into continuation: AsyncThrowingStream<String, Error>.Continuation) async throws {
        for try await line in stream { continuation.yield(line) }
    }

    /// Static arm64 builds of hev-socks5-tunnel, a tun-to-SOCKS5 forwarder (MIT).
    static let tunnelBaseURL = URL(string: "https://github.com/heiher/hev-socks5-tunnel/releases/latest/download")!

    /// A release file, downloaded once a day into ~/Library/Caches/TartUI. If a
    /// download fails, an older cached copy is used.
    static func cachedDownload(_ url: URL, as fileName: String) async throws -> URL {
        let fm = FileManager.default
        let dir = (fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory)
            .appendingPathComponent("TartUI", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(fileName)
        if let attrs = try? fm.attributesOfItem(atPath: dest.path),
           let modified = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < 24 * 3600 {
            return dest
        }
        do {
            let (tmp, response) = try await URLSession.shared.download(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw GuestToolsError.download("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
            }
            _ = try? fm.removeItem(at: dest)
            try fm.moveItem(at: tmp, to: dest)
            return dest
        } catch let error as GuestToolsError {
            if fm.fileExists(atPath: dest.path) { return dest }
            throw error
        } catch {
            if fm.fileExists(atPath: dest.path) { return dest }
            throw GuestToolsError.download(error.localizedDescription)
        }
    }
}
