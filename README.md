# TartUI

A native macOS app (SwiftUI) for [Tart](https://github.com/cirruslabs/tart) virtual machines on Apple Silicon.

## Features

| Area | What you can do | tart command |
|---|---|---|
| VMs | List local VMs with live state | `tart list --format json` (polled every 5s) |
| Create | From a registry image, from a macOS IPSW, or an empty Linux VM | `tart clone <image> <name>`, `tart create --from-ipsw`, `tart create --linux` |
| Run | Start (with headless, recovery, shared folder, Softnet isolation with allowed networks and exposed ports), stop, suspend, see IP, copy SSH command | `tart run`, `tart stop`, `tart suspend`, `tart ip` |
| Clone | Clone any local VM or cached image into a new VM | `tart clone` |
| Settings | CPU, memory, disk size, display | `tart get --format json`, `tart set` |
| Preview | Live thumbnail of a running VM's screen on its page; click it to bring the VM window forward | ScreenCaptureKit (no tart command) |
| Clipboard | One-click setup of the guest agent that tart's clipboard sharing needs | SSH into the guest |
| VPN | Internet for VMs when a VPN (Mullvad, IVPN...) blocks their NAT traffic, keeping Softnet isolation | built-in proxy on the VM's gateway |
| Images | List cached OCI images, pull, push, delete, registry login, prune cache | `tart pull`, `tart push`, `tart delete`, `tart login`, `tart prune` |
| Activity | Live progress log for creates, clones, pulls and pushes, with cancel | streamed stdout/stderr |

## Architecture

```
┌──────────────────────── TartUI (executable, SwiftUI) ────────────────────────┐
│  Views                                                                       │
│   ContentView ── NavigationSplitView                                         │
│     sidebar: Virtual Machines · Images · Activity                            │
│     detail:  VMDetailView · ImageDetailView · ActivityView                   │
│     sheets:  Create · Clone · Pull · Push · Login                             │
│   AppSettingsView (⌘,)                                                       │
│                         │ @Environment                                       │
│  VMStore  (@MainActor @Observable)                                           │
│    vms, configs, operations, lastError                                       │
│    polling · lifecycle actions · TartOperation tracking for long jobs        │
└─────────────────────────┬────────────────────────────────────────────────────┘
                          │
┌─────────────────────────▼──────── TartKit (library, no UI) ──────────────────┐
│  TartCLI       typed API: list/get/create/clone/run/stop/set/pull/push/...   │
│  Models        TartVM, TartVMConfig, RunOptions (lenient JSON decoding)      │
│  ProcessRunner run-to-completion · line streaming · detached launch          │
└─────────────────────────┬────────────────────────────────────────────────────┘
                          ▼
                    /opt/homebrew/bin/tart
```

Design choices:

- **Wrap the CLI, don't reimplement it.** Every action maps to one `tart` subcommand, so the app keeps working as tart evolves and never edits `~/.tart` directly.
- **TartKit is UI-free** so it can be unit tested and reused (e.g. a future menu bar extra or widget).
- **`tart run` is launched detached.** The VM window is tart's own; the app tracks the process and refreshes when it exits. If it crashes, the last log lines are shown in an alert and the full output stays in `~/Library/Logs/TartUI/<vm>.log`.
- **tart gets a usable PATH.** Apps opened from Finder only see `/usr/bin:/bin:/usr/sbin:/sbin`, so tart's child processes get the tart directory, `/opt/homebrew/bin` and `/usr/local/bin` prepended. Without this tart can't find `softnet`.
- **Checks before launching.** Before `tart run` the app checks that the Mac supports virtualization (a Mac that is itself a VM can't run tart VMs) and, for Softnet, that `softnet` is installed and setuid root. tart normally asks for a sudo password in Terminal to set that up; a GUI launch has no terminal, so the app asks once with the standard macOS admin dialog instead.
- **Run options are remembered per VM** (Softnet, allowed networks, exposed ports, shared folder, headless, recovery) and reused by Start in the sidebar menu too.
- **Long jobs stream.** Pull, push, create and clone print progress; `ProcessRunner.stream` splits on `\n` and `\r` so progress bars show up line by line in Activity.
- **Polling** keeps the list in sync with VMs started or stopped from the terminal or CI.

## Clipboard, VPNs and the preview

### Clipboard sharing

tart turns clipboard sharing on for every VM (a SPICE agent port, unless
`--no-clipboard` is passed), but nothing happens until an agent runs **inside
the guest**:

- **macOS guests:** [tart-guest-agent](https://github.com/openai/tart-guest-agent) (`--run-agent`) in the logged-in user's session.
- **Linux guests:** `spice-vdagent`, in a desktop session.

On a running VM's page, **Clipboard sharing → Set Up in Guest…** asks for the
guest's SSH login (Cirrus Labs images: `admin`/`admin`; Remote Login must be on)
and installs the agent. For macOS guests your Mac downloads the agent and copies
it in, so the VM needs no internet. If the image already has a LaunchAgent for it,
that one is reused (and repaired if its binary is missing), so two agents never
compete for the port.

### VMs behind a VPN

With a VPN such as Mullvad or IVPN connected, the VPN's firewall drops the
NATed traffic coming from the vmnet bridge, so VMs (Softnet ones included) get
no internet. Connections the Mac makes itself go through the tunnel as usual.

Turn on **Internet through a VPN → Share this Mac's internet through a proxy**
for the VM. TartUI then runs an HTTP + SOCKS5 proxy (port 3128 by default,
changeable in Settings) bound to the VM's gateway, the host side of its vmnet
bridge. Softnet always lets a VM reach its gateway, so this works without
loosening Softnet's rules. Then, on the VM's page:

- **Route All Traffic…** installs [hev-socks5-tunnel](https://github.com/heiher/hev-socks5-tunnel)
  in the guest as a service (systemd on Linux, a LaunchDaemon on macOS). Your Mac
  downloads it and copies it in over SSH. It sends every app's TCP traffic into the
  proxy through a virtual network interface, so apps that ignore proxy settings work
  too. Its routes (`0.0.0.0/1`, `128.0.0.0/1`) are more specific than the default
  route, and the gateway is looked up each time the service starts. UDP isn't carried
  (QUIC falls back to TCP), and DNS keeps using the VM's gateway. While the tunnel is
  installed the VM has internet only while the proxy is on.
- **Proxy Settings Only…** sets the guest's system proxy (networksetup on macOS;
  GNOME, `/etc/environment`, apt and dnf on Linux) and its shell `http(s)_proxy`
  variables instead. Most apps follow these, but not all.
- **Remove from Guest…** undoes either one.

Isolation is kept. The proxy resolves names on the host, then checks every
address against the VM's policy before connecting:

- Softnet VMs reach globally routable addresses plus their `--net-softnet-allow`
  CIDRs only. Not the LAN, not other VMs, not the Mac's own services. That is the same as Softnet's own rules.
- Other VMs reach anything except the Mac's loopback.
- Only clients inside the bridge's subnet are served, and the listener is bound
  to the bridge address, never `0.0.0.0`.

If the VM can't reach the proxy at all, turn on *Local Network Sharing*
(Mullvad) or *Allow LAN traffic* (IVPN). macOS may also ask once whether TartUI
may accept incoming connections.

### Microphone prompt

TartUI itself never uses the microphone, and the preview captures images only. The
prompt comes from tart: a VM started with **Allow suspend** off gets the Mac's
microphone as its audio input, and macOS asks the app that launched tart. Turn on
**Disable audio** in the VM's Run options (`--no-audio`) to stop it.

### Screen preview

A running VM's page shows a thumbnail of its tart window, captured with
ScreenCaptureKit. To keep it light it takes one small still (at most 960 px wide)
per second while TartUI is frontmost, one every 3 s otherwise, and none while the
page is closed or TartUI's window is hidden. It needs Screen Recording permission,
which TartUI asks for only when you click **Allow…**. Turn it off in Settings or
from the preview's context menu.

## Requirements

- Apple Silicon Mac, macOS 14 Sonoma or later
- Xcode 15.3+ (Swift 5.10)
- tart: `brew install cirruslabs/cli/tart`
- For Softnet network isolation: `brew install cirruslabs/cli/softnet`

## Build and run

```sh
swift run TartUI          # quick dev run
swift test                # TartKit unit tests
./scripts/bundle.sh       # builds build/TartUI.app (ad-hoc signed)
```

Or open `Package.swift` in Xcode and press Run.

The app icon has two sources. `Resources/AppIcon.icon` is an Icon Composer
document with layered artwork, giving the Liquid Glass icon on macOS 26 and
later (open it in Icon Composer, which ships with Xcode 26+).
`Resources/AppIcon.svg` is the flat version used for the classic `.icns`.
After editing either one, run `./scripts/make_icon.sh` to regenerate
`Resources/Assets.car`, `AppIcon.icns` and `AppIcon.png`.

## Releasing

Push a version tag and GitHub Actions builds the app, packages it as a DMG and
attaches it (plus a SHA-256 checksum) to a GitHub Release:

```sh
git tag v0.2.0
git push origin v0.2.0
```

The tag (minus the leading `v`) becomes `CFBundleShortVersionString`. Tags with
a suffix such as `v0.2.0-beta.1` are published as pre-releases. You can also
re-run a release for an existing tag from the Actions tab (Release, Run workflow).

To build a DMG locally: `./scripts/bundle.sh && ./scripts/make_dmg.sh 0.2.0`.

Signing and notarization are optional. Without secrets the app is ad-hoc signed,
so on first launch users need to right-click the app and choose Open (or run
`xattr -dr com.apple.quarantine /Applications/TartUI.app`). To ship a signed and
notarized DMG, add these repository secrets:

| Secret | Value |
| --- | --- |
| `MACOS_CERTIFICATE` | base64 of a Developer ID Application `.p12` |
| `MACOS_CERTIFICATE_PASSWORD` | password of that `.p12` |
| `MACOS_SIGNING_IDENTITY` | e.g. `Developer ID Application: Your Name (TEAMID)` |
| `APPLE_ID` | Apple ID email used for notarization |
| `APPLE_APP_PASSWORD` | app-specific password for that Apple ID |
| `APPLE_TEAM_ID` | your 10-character team ID |

## Roadmap

- [ ] Menu bar extra with quick start/stop
- [ ] Rename VM inline from the sidebar
- [ ] Image browser for ghcr.io/cirruslabs with tags
- [ ] Export / import (`tart export`, `tart import`)
- [ ] Notifications when long jobs finish
- [x] App icon
- [ ] Proper Xcode project for notarized releases
