import SwiftUI
import AppKit
import ScreenCaptureKit

/// Finds a running VM's tart window and takes small screenshots of it.
///
/// Kept cheap on purpose: one still image every second or so (slower when TartUI
/// isn't frontmost, none while its window is hidden or the detail page is closed),
/// scaled down to the preview size, without the cursor. The window list is looked
/// up again only when the cached window stops capturing.
final class VMWindowCapturer {
    private var window: SCWindow?
    private var lastLookup: Date = .distantPast

    enum Result {
        case image(CGImage, pid: pid_t)
        case noWindow
        case permissionNeeded
        case failed(String)
    }

    /// `pid` is the `tart run` process when TartUI started the VM; otherwise the
    /// window is matched by owner (a tart process) and title (tart titles it with the VM name).
    @MainActor func capture(vmName: String, pid: pid_t?, maxPixelWidth: Int) async -> Result {
        guard CGPreflightScreenCaptureAccess() else { return .permissionNeeded }
        // Enumerating windows costs more than a screenshot: refresh the cached window
        // every 10 s, and while there's none, look again at most every 3 s.
        let sinceLookup = Date().timeIntervalSince(lastLookup)
        if (window == nil && sinceLookup > 3) || sinceLookup > 10 {
            window = await findWindow(vmName: vmName, pid: pid)
            lastLookup = Date()
        }
        guard let window else { return .noWindow }
        do {
            return .image(try await shoot(window, maxPixelWidth: maxPixelWidth), pid: window.owningApplication?.processID ?? 0)
        } catch {
            // The window may have closed or been recreated: look it up once more.
            self.window = await findWindow(vmName: vmName, pid: pid)
            lastLookup = Date()
            guard let retry = self.window else { return .noWindow }
            do {
                return .image(try await shoot(retry, maxPixelWidth: maxPixelWidth), pid: retry.owningApplication?.processID ?? 0)
            } catch {
                return .failed(error.localizedDescription)
            }
        }
    }

    @MainActor func reset() {
        window = nil
        lastLookup = .distantPast
    }

    @MainActor private func findWindow(vmName: String, pid: pid_t?) async -> SCWindow? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else { return nil }
        let me = ProcessInfo.processInfo.processIdentifier
        let candidates = content.windows.filter { window in
            guard let app = window.owningApplication, app.processID != me,
                  window.windowLayer == 0, window.frame.width > 100, window.frame.height > 100
            else { return false }
            if let pid, app.processID == pid { return true }
            let isTart = app.bundleIdentifier.lowercased().contains("tart") || app.applicationName.lowercased() == "tart"
            return isTart && window.title == vmName
        }
        // Prefer an exact title match, then the largest window.
        return candidates.max { a, b in
            let aTitle = a.title == vmName, bTitle = b.title == vmName
            if aTitle != bTitle { return !aTitle }
            return a.frame.width * a.frame.height < b.frame.width * b.frame.height
        }
    }

    @MainActor private func shoot(_ window: SCWindow, maxPixelWidth: Int) async throws -> CGImage {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let scale = min(1, CGFloat(maxPixelWidth) / max(window.frame.width, 1))
        config.width = max(2, Int(window.frame.width * scale))
        config.height = max(2, Int(window.frame.height * scale))
        config.showsCursor = false
        config.scalesToFit = true
        config.ignoreShadowsSingleWindow = true
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }
}

/// A live thumbnail of a running VM's screen. Click it to bring the VM window forward.
struct VMPreviewView: View {
    @Environment(VMStore.self) private var store
    let vmName: String
    let headless: Bool

    @AppStorage("showVMPreview") private var enabled = true
    @State private var image: CGImage?
    @State private var ownerPID: pid_t = 0
    @State private var message: String?
    @State private var needsPermission = false
    @State private var capturer = VMWindowCapturer()

    var body: some View {
        Group {
            if !enabled {
                placeholder("Preview is off", systemImage: "eye.slash") {
                    Button("Show Preview") { enabled = true }
                }
            } else if headless {
                placeholder("Headless VM: no screen to preview", systemImage: "display.trianglebadge.exclamationmark") { EmptyView() }
            } else if needsPermission {
                placeholder("TartUI needs Screen Recording permission to preview VM windows", systemImage: "lock.display") {
                    HStack {
                        Button("Allow…") {
                            if !CGRequestScreenCaptureAccess() {
                                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                            }
                        }
                        Button("Turn Off Preview") { enabled = false }
                    }
                    Text("After allowing it, quit and reopen TartUI.").font(.caption).foregroundStyle(.secondary)
                }
            } else if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.medium)
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
                    .contentShape(Rectangle())
                    .onTapGesture { bringToFront() }
                    .help("Click to show the VM window")
                    .contextMenu { Button("Turn Off Preview") { enabled = false } }
            } else {
                placeholder(message ?? "Looking for the VM window…", systemImage: "macwindow") { EmptyView() }
            }
        }
        .frame(maxWidth: .infinity)
        .task(id: "\(vmName)-\(enabled)-\(headless)") { await captureLoop() }
    }

    @MainActor private func captureLoop() async {
        image = nil
        message = nil
        capturer.reset()
        guard enabled, !headless else { return }
        while !Task.isCancelled {
            // Nothing to show while TartUI's window is hidden or minimized.
            let visible = NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) && !$0.isMiniaturized }
            if visible {
                switch await capturer.capture(vmName: vmName, pid: store.runProcessID(for: vmName), maxPixelWidth: 960) {
                case let .image(captured, pid):
                    image = captured
                    ownerPID = pid
                    needsPermission = false
                    message = nil
                case .noWindow:
                    image = nil
                    message = "No VM window found. It may be minimized or still opening."
                case .permissionNeeded:
                    needsPermission = true
                case let .failed(error):
                    message = "Preview unavailable: \(error)"
                }
            }
            // ~1 fps while TartUI is frontmost, every 3 s otherwise.
            let interval: Duration = NSApp.isActive ? .seconds(1) : .seconds(3)
            try? await Task.sleep(for: needsPermission ? .seconds(5) : interval)
        }
    }

    @MainActor private func bringToFront() {
        let pid = ownerPID != 0 ? ownerPID : (store.runProcessID(for: vmName) ?? 0)
        guard pid != 0, let app = NSRunningApplication(processIdentifier: pid) else { return }
        _ = app.activate()
    }

    private func placeholder<Actions: View>(_ text: String, systemImage: String, @ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage).font(.system(size: 28)).foregroundStyle(.secondary)
            Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center)
            actions()
        }
        .frame(maxWidth: .infinity, minHeight: 160)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }
}
