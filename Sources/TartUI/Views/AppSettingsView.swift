import SwiftUI

/// The app's Settings window (⌘,). VM hardware settings live on each VM's detail page.
struct AppSettingsView: View {
    @Environment(VMStore.self) private var store
    @AppStorage("tartPath") private var tartPath = ""
    @State private var confirmPrune = false
    @AppStorage("hostProxyPort") private var proxyPort = 3128
    @AppStorage("showVMPreview") private var showVMPreview = true

    var body: some View {
        Form {
            Section("tart CLI") {
                TextField("Path override", text: $tartPath, prompt: Text("/opt/homebrew/bin/tart"))
                LabeledContent("Detected version", value: store.tartVersion ?? "not found")
                Button("Re-detect") { store.reloadCLI() }
            }
            Section {
                TextField("Proxy port", value: $proxyPort, format: .number.grouping(.never))
                Toggle("Show live preview of running VMs", isOn: $showVMPreview)
            } header: {
                Text("VMs")
            } footer: {
                Text("The proxy listens on each VM's gateway address on this port, for VMs with \"Share this Mac's internet through a proxy\" on. The preview needs Screen Recording permission and captures about one frame per second, only while a VM's page is open.")
            }
            Section("Cache") {
                Button("Prune cached images…", role: .destructive) { confirmPrune = true }
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .onChange(of: proxyPort) { Task { await store.reconcileHostProxy() } }
        .confirmationDialog("Prune tart caches?", isPresented: $confirmPrune) {
            Button("Prune", role: .destructive) { store.prune() }
        } message: {
            Text("Removes cached OCI images and IPSW downloads. Local VMs are kept.")
        }
    }
}
