import SwiftUI
import TartKit

/// Asks for the guest's SSH login, runs a `GuestTask` and shows its output.
struct GuestTaskSheet: View {
    @Environment(VMStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let task: GuestTask

    // Cirrus Labs images use admin/admin; remember the user name, never the password.
    @AppStorage("guestSSHUser") private var user = "admin"
    @State private var password = ""
    @State private var lines: [String] = []
    @State private var phase: Phase = .idle
    @State private var work: Task<Void, Never>?

    enum Phase: Equatable { case idle, running, succeeded, failed(String) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(task.title).font(.headline).padding([.top, .horizontal])
            Form {
                Section {
                    Text(task.summary).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    TextField("User", text: $user)
                    SecureField("Password", text: $password, prompt: Text("admin"))
                } header: {
                    Text("SSH login for \(task.vm)")
                } footer: {
                    Text("Used for SSH and sudo in the VM. Leave the password empty to use \"admin\" (the Cirrus Labs image default). Remote Login must be on in the guest. The password isn't stored.")
                }
                .disabled(phase == .running)
                if !lines.isEmpty || phase != .idle {
                    Section("Output") {
                        ScrollViewReader { proxy in
                            ScrollView {
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                                        Text(line).font(.system(.caption, design: .monospaced))
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .id(index)
                                    }
                                }
                            }
                            .frame(minHeight: 120, maxHeight: 220)
                            .onChange(of: lines.count) { _, count in proxy.scrollTo(count - 1, anchor: .bottom) }
                        }
                        switch phase {
                        case .succeeded:
                            Label("Done", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        case let .failed(message):
                            Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                        default:
                            EmptyView()
                        }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                if phase == .running { ProgressView().controlSize(.small) }
                Spacer()
                if phase == .running {
                    Button("Cancel", role: .cancel) { work?.cancel() }
                } else {
                    Button(phase == .succeeded ? "Close" : "Cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                if phase != .succeeded {
                    Button(phase == .idle ? "Run" : "Try Again", action: start)
                        .keyboardShortcut(.defaultAction)
                        .disabled(phase == .running || user.isEmpty)
                }
            }
            .padding()
        }
        .frame(width: 520)
        .onDisappear { work?.cancel() }
    }

    private func start() {
        lines = []
        phase = .running
        let pw = password.isEmpty ? "admin" : password
        work = Task {
            guard let ip = await store.ip(for: task.vm), !ip.isEmpty else {
                phase = .failed(GuestToolsError.noIP(task.vm).localizedDescription)
                return
            }
            lines.append("Connecting to \(user)@\(ip)…")
            do {
                for try await line in GuestTools.run(task, ip: ip, user: user, password: pw) {
                    lines.append(line)
                    if lines.count > 400 { lines.removeFirst(lines.count - 400) }
                }
                phase = Task.isCancelled ? .failed("Cancelled") : .succeeded
            } catch {
                phase = .failed(Self.explain(error))
            }
        }
    }

    /// Turns common ssh failures into something actionable.
    static func explain(_ error: Error) -> String {
        var text = error.localizedDescription
        if case let ProcessError.nonZeroExit(_, code, stderr) = error {
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            text = detail.isEmpty ? "The command failed (exit \(code))." : detail
        }
        if text.contains("Permission denied") { return "SSH login failed. Check the user name and password." }
        if text.contains("Connection refused") { return "The VM refused SSH. Turn on Remote Login (macOS) or install openssh-server (Linux) in the guest." }
        if text.contains("timed out") { return "Couldn't reach the VM over SSH (timed out)." }
        if text.contains("incorrect password") || text.contains("Sorry, try again") { return "sudo rejected the password." }
        return text
    }
}
