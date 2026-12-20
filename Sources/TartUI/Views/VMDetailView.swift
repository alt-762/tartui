import SwiftUI
import AppKit
import TartKit

struct VMDetailView: View {
    @Environment(VMStore.self) private var store
    let vm: TartVM
    @Binding var sheet: ActiveSheet?

    @State private var runOptions = RunOptions()
    @State private var sharedDir = ""
    @State private var softnetAllow = ""
    @State private var softnetExpose = ""
    @State private var ip: String?
    @State private var confirmDelete = false
    @State private var confirmColdBoot = false
    /// Which VM the form's run options were loaded for; saving waits until this matches.
    @State private var optionsLoadedFor: String?

    // Editable settings (populated from `tart get`)
    @State private var cpu = 4
    @State private var memoryMB = 8192
    @State private var diskGB = 50
    @State private var display = ""
    @State private var loadedConfig: TartVMConfig?

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: store.guestOS(for: vm).symbolName)
                        .font(.system(size: 36))
                        .foregroundStyle(vm.isRunning ? .green : vm.isSuspended ? .orange : .secondary)
                    VStack(alignment: .leading) {
                        Text(vm.name).font(.title2.bold())
                        Text("\(vm.state.capitalized) · \(osLabel)")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    lifecycleButtons
                }
                if vm.isRunning {
                    LabeledContent("IP address") {
                        HStack {
                            Text(ip ?? "…").textSelection(.enabled).monospaced()
                            if let ip {
                                Button("Copy SSH") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString("ssh admin@\(ip)", forType: .string)
                                }
                            }
                        }
                    }
                }
            }

            if vm.isRunning {
                Section("Screen") {
                    VMPreviewView(vmName: vm.name, headless: store.isHeadless(vm.name))
                }
            }

            Section {
                Toggle("Allow suspend", isOn: $runOptions.suspendable)
                    .help("Runs with --suspendable so the VM can be suspended and resumed later. tart turns off audio for this, and closing the VM window suspends it instead of shutting it down.")
                Toggle("Headless (no graphics window)", isOn: $runOptions.noGraphics)
                Toggle("Boot into recovery", isOn: $runOptions.recovery)
                Toggle("Disable audio", isOn: $runOptions.noAudio)
                    .help("Runs with --no-audio. Without it, a VM started with \"Allow suspend\" off gets your Mac's microphone as its audio input, so macOS asks TartUI for microphone access.")
                HStack {
                    TextField("Shared folder (name:/path[:ro])", text: $sharedDir)
                    Button("Choose…", action: chooseSharedFolder)
                }
                Toggle("Isolate network (Softnet)", isOn: $runOptions.softnet)
                    .help("Runs with --net-softnet: the VM can reach the internet but not your LAN or other VMs. tart may ask for your password the first time to set up the softnet helper.")
                if runOptions.softnet {
                    TextField("Allow networks (CIDRs, comma-separated)", text: $softnetAllow, prompt: Text("192.168.1.0/24"))
                        .help("--net-softnet-allow: networks the VM may still reach")
                    TextField("Expose ports (host:guest, comma-separated)", text: $softnetExpose, prompt: Text("2222:22, 8080:80"))
                        .help("--net-softnet-expose: forward host ports into the VM")
                }
            } header: {
                Text("Run options")
            } footer: {
                if vm.isSuspended {
                    Text("Paused with these options. Resume needs the same ones, so they're locked until you cold boot.")
                }
            }
            .disabled(vm.isRunning || vm.isSuspended)

            proxySection

            if vm.isRunning {
                clipboardSection
            }

            Section("Hardware") {
                Stepper("CPU cores: \(cpu)", value: $cpu, in: 1...ProcessInfo.processInfo.activeProcessorCount)
                Stepper("Memory: \(memoryMB / 1024) GB", value: $memoryMB, in: 1024...131072, step: 1024)
                Stepper("Disk: \(diskGB) GB", value: $diskGB, in: max(10, loadedConfig?.diskGB ?? 10)...2048, step: 10)
                    .help("Disks can only grow, not shrink")
                TextField("Display (e.g. 1920x1080)", text: $display)
                HStack {
                    Spacer()
                    Button("Revert") { if let c = loadedConfig { apply(c) } }
                        .disabled(!hasChanges)
                    Button("Apply") {
                        guard let c = loadedConfig else { return }
                        store.applySettings(
                            vm.name,
                            cpu: cpu != c.cpu ? cpu : nil,
                            memoryMB: memoryMB != c.memoryMB ? memoryMB : nil,
                            diskSizeGB: diskGB != c.diskGB ? diskGB : nil,
                            display: display != c.display ? display : nil
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!hasChanges)
                }
            }
            .disabled(vm.isRunning || vm.isSuspended)

            Section("Storage") {
                LabeledContent("Allocated disk", value: vm.diskGB.map { "\($0) GB" } ?? "—")
                LabeledContent("Size on disk", value: vm.sizeGB.map { "\($0) GB" } ?? "—")
                if let accessed = vm.accessed { LabeledContent("Last accessed", value: accessed) }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(vm.name)
        .toolbar {
            ToolbarItemGroup(placement: .secondaryAction) {
                Button("Clone…") { sheet = .clone(source: vm.name) }
                Button("Push…") { sheet = .push(local: vm.name) }
                Button("Delete…", role: .destructive) { confirmDelete = true }
                    .disabled(vm.isRunning)
            }
        }
        .confirmationDialog("Cold boot \(vm.name)?", isPresented: $confirmColdBoot) {
            Button("Cold Boot", role: .destructive) { store.coldBoot(vm.name, options: currentOptions) }
        } message: {
            Text("This discards the paused state and starts the VM fresh. Anything unsaved in the VM is lost.")
        }
        .confirmationDialog("Delete \(vm.name)?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { store.delete(vm.name) }
        } message: {
            Text("This permanently removes the VM and its disk.")
        }
        .onChange(of: vm.name, initial: true) { loadSavedOptions() }
        .onChange(of: currentOptions) { _, new in
            // Remember options per VM (e.g. Softnet stays on for next launch).
            if optionsLoadedFor == vm.name { store.saveRunOptions(new, for: vm.name) }
        }
        .task(id: vm.name) {
            await store.loadConfig(for: vm.name)
            if let c = store.configs[vm.name] { apply(c) }
        }
        .onChange(of: store.configs[vm.name]) { _, new in
            if let new { apply(new) }
        }
        .task(id: "\(vm.name)-\(vm.state)") {
            ip = nil
            if vm.isRunning { ip = await store.ip(for: vm.name) }
        }
    }

    // MARK: - Proxy (VPN-friendly internet)

    @ViewBuilder
    private var proxySection: some View {
        let status = store.hostProxy.status(for: vm.name)
        Section {
            Toggle("Share this Mac's internet through a proxy", isOn: $runOptions.hostProxy)
                .help("Runs an HTTP and SOCKS5 proxy on the VM's gateway. Use it when a VPN on this Mac (Mullvad, IVPN...) leaves the VM without internet.")
            if runOptions.hostProxy && vm.isRunning {
                switch status {
                case let .ready(endpoint)?, let .starting(endpoint)?:
                    LabeledContent("Proxy (HTTP and SOCKS5)") {
                        HStack {
                            Text("\(endpoint.gateway):\(endpoint.port)").monospaced().textSelection(.enabled)
                            if case .starting = status { ProgressView().controlSize(.small) }
                            Button("Copy") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(endpoint.url, forType: .string)
                            }
                        }
                    }
                    HStack {
                        Spacer()
                        Button("Remove from Guest…") {
                            sheet = .guestTask(.removeProxy(vm: vm.name, os: store.guestOS(for: vm)))
                        }
                        Button("Proxy Settings Only…") {
                            sheet = .guestTask(.configureProxy(vm: vm.name, os: store.guestOS(for: vm), endpoint: endpoint))
                        }
                        .help("Set the VM's system and command-line proxy settings. Apps that ignore proxy settings won't work.")
                        Button("Route All Traffic…") {
                            sheet = .guestTask(.routeAllTraffic(vm: vm.name, os: store.guestOS(for: vm), endpoint: endpoint))
                        }
                        .buttonStyle(.borderedProminent)
                        .help("Install a small tunnel in the VM that sends every app's traffic through the proxy.")
                    }
                    .disabled(store.guestOS(for: vm) == .unknown)
                case .waitingForIP?, nil:
                    LabeledContent("Proxy") {
                        HStack { ProgressView().controlSize(.small); Text("Waiting for the VM's IP address…").foregroundStyle(.secondary) }
                    }
                case let .noGateway(ip)?:
                    LabeledContent("Proxy", value: "No host network found for \(ip). Is the VM using bridged networking?")
                        .foregroundStyle(.secondary)
                case let .failed(message)?:
                    Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
        } header: {
            Text("Internet through a VPN")
        } footer: {
            if runOptions.hostProxy {
                Text(proxyFooter)
            }
        }
    }

    private var proxyFooter: String {
        var text = "Traffic sent to the proxy goes out through this Mac, VPN included. Route All Traffic installs a tunnel in the VM so every app uses it; Proxy Settings Only sets the VM's proxy settings, which most but not all apps follow."
        if runOptions.softnet {
            text += " Softnet isolation still applies: through the proxy the VM can reach internet addresses"
            text += runOptions.softnetAllow.isEmpty ? " only," : " and its allowed networks only,"
            text += " not your LAN, other VMs or services on this Mac."
        } else {
            text += " The proxy never connects to services listening only on this Mac's loopback."
        }
        text += " If the VM can't reach the proxy, turn on Local Network Sharing (Mullvad) or Allow LAN Traffic (IVPN)."
        return text
    }

    // MARK: - Clipboard

    @ViewBuilder
    private var clipboardSection: some View {
        let os = store.guestOS(for: vm)
        Section {
            LabeledContent("Clipboard sharing") {
                Button("Set Up in Guest…") {
                    sheet = .guestTask(.installClipboardAgent(vm: vm.name, os: os, proxy: store.hostProxy.status(for: vm.name)?.endpoint))
                }
                .disabled(os == .unknown)
            }
        } footer: {
            switch os {
            case .linux:
                Text("tart shares the clipboard over a SPICE agent channel. Linux guests need spice-vdagent and a desktop session; this installs it.")
            default:
                Text("tart shares the clipboard over a SPICE agent channel. macOS guests need tart-guest-agent running in the logged-in session; this installs and starts it (your Mac downloads it, so the VM needs no internet).")
            }
        }
    }

    private var osLabel: String {
        let os = store.guestOS(for: vm)
        return os == .unknown ? (loadedConfig?.os ?? "—") : os.displayName
    }

    @ViewBuilder
    private var lifecycleButtons: some View {
        let busy = store.startingVMs.contains(vm.name) || store.suspendingVMs.contains(vm.name)
        if busy {
            ProgressView().controlSize(.small)
            Text(store.suspendingVMs.contains(vm.name) ? "Suspending…" : "Starting…")
                .foregroundStyle(.secondary)
        } else if vm.isRunning {
            Button { store.suspend(vm.name) } label: { Label("Suspend", systemImage: "pause.fill") }
                .disabled(!store.canSuspend(vm.name))
                .help(store.canSuspend(vm.name)
                      ? "Save the VM's state and stop it, to resume later"
                      : "This VM was started without \"Allow suspend\". Stop it, turn that on, and start it again to suspend.")
            Button { store.stop(vm.name) } label: { Label("Stop", systemImage: "stop.fill") }
                .buttonStyle(.borderedProminent).tint(.red)
        } else if vm.isSuspended {
            Button { confirmColdBoot = true } label: { Label("Cold Boot", systemImage: "power") }
                .help("Discard the paused state and start fresh")
            Button { store.resume(vm.name) } label: { Label("Resume", systemImage: "play.fill") }
                .buttonStyle(.borderedProminent)
                .help("Continue from where the VM was paused")
        } else {
            Button { store.start(vm.name, options: currentOptions) } label: { Label("Start", systemImage: "play.fill") }
                .buttonStyle(.borderedProminent)
        }
    }

    /// Run options as currently shown in the form (text fields parsed).
    private var currentOptions: RunOptions {
        var opts = runOptions
        opts.sharedDirectories = sharedDir.isEmpty ? [] : [sharedDir]
        opts.softnetAllow = Self.splitList(softnetAllow)
        opts.softnetExpose = Self.splitList(softnetExpose)
        return opts
    }

    /// Loads the options saved for this VM into the form.
    private func loadSavedOptions() {
        let saved = store.runOptions(for: vm.name)
        runOptions = saved
        sharedDir = saved.sharedDirectories.first ?? ""
        softnetAllow = saved.softnetAllow.joined(separator: ", ")
        softnetExpose = saved.softnetExpose.joined(separator: ", ")
        optionsLoadedFor = vm.name
    }

    /// Splits a comma- or whitespace-separated field into trimmed, non-empty items.
    static func splitList(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }

    private var hasChanges: Bool {
        guard let c = loadedConfig else { return false }
        return cpu != c.cpu || memoryMB != c.memoryMB || diskGB != c.diskGB || display != c.display
    }

    private func apply(_ c: TartVMConfig) {
        loadedConfig = c
        cpu = c.cpu
        memoryMB = c.memoryMB
        diskGB = c.diskGB
        display = c.display
    }

    private func chooseSharedFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK, let url = panel.url {
            sharedDir = "\(url.lastPathComponent):\(url.path)"
        }
    }
}
