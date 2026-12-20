import Foundation

/// Shell scripts that set up things inside a guest over SSH: the clipboard agent,
/// and proxy settings for `HostProxyServer`.
///
/// Scripts are POSIX sh. They're run by `GuestSSH.run`, which sends the user's
/// password as the first line of stdin, so `as_root` can feed it to `sudo -S`
/// without it appearing in any command line.
public enum GuestScripts {
    /// Where `GuestSSH.upload` puts the guest agent archive before `macOSInstallClipboardAgent` runs.
    public static let agentArchiveGuestPath = "/tmp/tartui-guest-agent.tar.gz"
    public static let agentLabel = "org.cirruslabs.tart-guest-agent"
    public static let agentPlistPath = "/Library/LaunchAgents/org.cirruslabs.tart-guest-agent.plist"

    /// `as_root` gives sudo the password on stdin, then runs the command with stdin
    /// from /dev/null so it can never read the password (or the rest of this script,
    /// which `sh -s` is reading from the same stdin). Root files are written with
    /// `root_write`/`root_append`, which take their content on stdin (a heredoc).
    static let prelude = """
    set -e
    as_root() {
      if [ "$(id -u)" = 0 ]; then "$@" </dev/null; return; fi
      printf '%s\\n' "$TARTUI_PW" | sudo -S -p '' /bin/sh -c 'exec "$@" </dev/null' sh "$@"
    }
    root_write() { _t=$(mktemp /tmp/tartui.XXXXXX); cat > "$_t"; as_root /bin/sh -c 'cat "$1" > "$2"' sh "$_t" "$1"; rm -f "$_t"; }
    root_append() { _t=$(mktemp /tmp/tartui.XXXXXX); cat > "$_t"; as_root /bin/sh -c 'cat "$1" >> "$2"' sh "$_t" "$1"; rm -f "$_t"; }
    say() { printf 'TartUI: %s\\n' "$*"; }

    """

    // MARK: Clipboard

    /// Installs (or repairs) tart-guest-agent, which implements clipboard sharing for
    /// macOS guests over tart's SPICE agent port, and starts it in the GUI session.
    /// If the image already has a LaunchAgent for it (Cirrus Labs images do), that one
    /// is reused and only its binary is supplied when missing, so two agents never
    /// compete for the port.
    public static func macOSInstallClipboardAgent() -> String {
        prelude + """
        ARCHIVE=\(agentArchiveGuestPath)
        PLIST=\(agentPlistPath)
        LABEL=\(agentLabel)
        TMP=$(mktemp -d /tmp/tartui.XXXXXX)
        trap 'rm -rf "$TMP" "$ARCHIVE"' EXIT
        tar -xzf "$ARCHIVE" -C "$TMP"

        if [ -f "$PLIST" ]; then
          BIN=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$PLIST" 2>/dev/null || true)
          [ -n "$BIN" ] || BIN=/usr/local/bin/tart-guest-agent
          say "Found an existing agent configuration ($PLIST)."
        else
          BIN=/usr/local/bin/tart-guest-agent
        fi

        say "Installing $BIN"
        as_root mkdir -p "$(dirname "$BIN")"
        as_root install -m 0755 "$TMP/tart-guest-agent" "$BIN"
        as_root xattr -d com.apple.quarantine "$BIN" 2>/dev/null || true

        if [ ! -f "$PLIST" ]; then
          say "Writing $PLIST"
          cat > "$TMP/agent.plist" <<PLIST_EOF
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>$LABEL</string>
            <key>ProgramArguments</key>
            <array>
                <string>$BIN</string>
                <string>--run-agent</string>
            </array>
            <key>EnvironmentVariables</key>
            <dict>
                <key>PATH</key>
                <string>/bin:/usr/bin:/usr/sbin:/usr/local/bin:/opt/homebrew/bin</string>
            </dict>
            <key>WorkingDirectory</key>
            <string>/tmp</string>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <true/>
            <key>StandardOutPath</key>
            <string>/tmp/tart-guest-agent.log</string>
            <key>StandardErrorPath</key>
            <string>/tmp/tart-guest-agent.log</string>
        </dict>
        </plist>
        PLIST_EOF
          as_root install -m 0644 -o root -g wheel "$TMP/agent.plist" "$PLIST"
        fi

        # The agent must run in the logged-in user's GUI session to reach the pasteboard.
        GUI_UID=$(stat -f %u /dev/console 2>/dev/null || id -u)
        if [ "$GUI_UID" = "0" ]; then
          say "Nobody is logged in to the VM's desktop. Clipboard sharing starts after you log in."
          exit 0
        fi
        if as_root launchctl print "gui/$GUI_UID/$LABEL" >/dev/null 2>&1; then
          as_root launchctl kickstart -k "gui/$GUI_UID/$LABEL"
        else
          as_root launchctl bootstrap "gui/$GUI_UID" "$PLIST"
        fi
        sleep 1
        if as_root launchctl print "gui/$GUI_UID/$LABEL" 2>/dev/null | grep -q 'state = running'; then
          say "Clipboard agent is running. Copy and paste now work between your Mac and this VM."
        else
          say "The agent was installed but isn't running yet. Log out and back in to the VM, or see /tmp/tart-guest-agent.log."
        fi
        """
    }

    /// Installs spice-vdagent, the standard SPICE clipboard agent for Linux desktops.
    /// Pass the host proxy when the VM's own internet doesn't work (VPN on the host).
    public static func linuxInstallClipboardAgent(proxy: String? = nil) -> String {
        let proxyEnv = proxy.map { "http_proxy=\($0) https_proxy=\($0) HTTP_PROXY=\($0) HTTPS_PROXY=\($0)" } ?? ""
        return prelude + """
        PROXY_ENV="\(proxyEnv)"
        pkg() { as_root env $PROXY_ENV DEBIAN_FRONTEND=noninteractive "$@"; }  # PROXY_ENV is split on purpose
        if command -v apt-get >/dev/null 2>&1; then
          pkg apt-get update -q
          pkg apt-get install -y -q spice-vdagent
        elif command -v dnf >/dev/null 2>&1; then
          pkg dnf install -y spice-vdagent
        elif command -v zypper >/dev/null 2>&1; then
          pkg zypper --non-interactive install spice-vdagent
        elif command -v pacman >/dev/null 2>&1; then
          pkg pacman -S --noconfirm --needed spice-vdagent
        elif command -v apk >/dev/null 2>&1; then
          pkg apk add spice-vdagent
        else
          say "No supported package manager found. Install spice-vdagent with your distribution's tools."
          exit 1
        fi
        if command -v systemctl >/dev/null 2>&1; then
          as_root systemctl enable --now spice-vdagentd.socket 2>/dev/null \\
            || as_root systemctl enable --now spice-vdagentd 2>/dev/null || true
        fi
        say "spice-vdagent is installed. Log out and back in to the VM's desktop to start clipboard sharing."
        say "Clipboard sharing needs a graphical desktop session (GNOME, KDE, Xfce...); it doesn't apply to a console-only VM."
        """
    }

    // MARK: Route all traffic (tunnel)

    /// Where `GuestSSH.upload` puts the hev-socks5-tunnel binary before a tunnel script runs.
    public static let tunnelBinaryGuestPath = "/tmp/tartui-tunnel.bin"
    public static let tunnelLabel = "dev.tartui.tunnel"
    static let tunnelAddress = "198.18.0.1"

    /// The tunnel's YAML config, written by the start script at each start. `$GW` and
    /// `$PORT` are shell variables there: the gateway is looked up at start, since a
    /// VM's gateway (TartUI's proxy address) can change between launches.
    static func tunnelConfig(device: String, upScript: String) -> String {
        """
        tunnel:
          name: \(device)
          mtu: 8500
          ipv4: \(tunnelAddress)
          post-up-script: \(upScript)
        socks5:
          address: $GW
          port: $PORT
          udp: 'udp'
        misc:
          log-file: stderr
          log-level: warn
        """
    }

    /// Checks the internet through the tunnel and reports, without failing the script.
    static let tunnelCheck = """
    sleep 3
    if command -v curl >/dev/null 2>&1; then
      if curl -sS -m 15 -o /dev/null https://example.com 2>/dev/null; then
        say "All traffic now goes through your Mac. Internet works (https://example.com answered)."
      else
        say "The tunnel is running, but https://example.com didn't answer. Is \\"Share this Mac's internet through a proxy\\" still on for this VM?"
      fi
    else
      say "The tunnel is running. All traffic now goes through your Mac."
    fi
    """

    /// Installs hev-socks5-tunnel as a systemd service that sends all of the VM's IPv4
    /// traffic, except its own subnet (gateway, DNS), into TartUI's SOCKS5 proxy.
    /// Routes are 0.0.0.0/1 + 128.0.0.0/1 on the tunnel, more specific than the default
    /// route, so removing the tunnel restores normal networking by itself.
    public static func linuxInstallTunnel(port: UInt16) -> String {
        prelude + """
        command -v systemctl >/dev/null 2>&1 || { say "This needs systemd, which this VM doesn't use."; exit 1; }
        command -v ip >/dev/null 2>&1 || { say "This needs the ip command (iproute2)."; exit 1; }
        say "Installing the tunnel (hev-socks5-tunnel)"
        as_root mkdir -p /usr/local/bin /usr/local/libexec
        as_root install -m 0755 \(tunnelBinaryGuestPath) /usr/local/bin/tartui-tunnel
        rm -f \(tunnelBinaryGuestPath)

        root_write /usr/local/libexec/tartui-tunnel-up <<'UP_EOF'
        #!/bin/sh
        # Called by the tunnel with its device name once it's up.
        ip route replace 0.0.0.0/1 dev "$1"
        ip route replace 128.0.0.0/1 dev "$1"
        UP_EOF

        root_write /usr/local/libexec/tartui-tunnel-start <<'START_EOF'
        #!/bin/sh
        # Started by systemd: find the gateway (where TartUI's proxy listens), then run the tunnel.
        PORT=\(port)
        while :; do
          GW=$(ip -4 route show default 2>/dev/null | awk '{print $3; exit}')
          [ -n "$GW" ] && break
          sleep 1
        done
        mkdir -p /run/tartui
        cat > /run/tartui/tunnel.yml <<EOF
        \(tunnelConfig(device: "tartui0", upScript: "/usr/local/libexec/tartui-tunnel-up"))
        EOF
        exec /usr/local/bin/tartui-tunnel /run/tartui/tunnel.yml
        START_EOF
        as_root chmod 0755 /usr/local/libexec/tartui-tunnel-up /usr/local/libexec/tartui-tunnel-start

        root_write /etc/systemd/system/tartui-tunnel.service <<'UNIT_EOF'
        [Unit]
        Description=TartUI: send all traffic through the host's proxy
        Wants=network-online.target
        After=network-online.target

        [Service]
        ExecStart=/bin/sh /usr/local/libexec/tartui-tunnel-start
        Restart=always
        RestartSec=2

        [Install]
        WantedBy=multi-user.target
        UNIT_EOF
        as_root systemctl daemon-reload
        as_root systemctl enable tartui-tunnel.service
        as_root systemctl restart tartui-tunnel.service
        sleep 1
        as_root systemctl is-active --quiet tartui-tunnel.service || { say "The tunnel didn't start. See: journalctl -u tartui-tunnel"; exit 1; }
        \(tunnelCheck)
        """
    }

    public static func linuxRemoveTunnel() -> String {
        prelude + """
        if [ -f /etc/systemd/system/tartui-tunnel.service ]; then
          as_root systemctl disable --now tartui-tunnel.service 2>/dev/null || true
          as_root rm -f /etc/systemd/system/tartui-tunnel.service
          as_root systemctl daemon-reload 2>/dev/null || true
          say "Tunnel removed: traffic goes out directly again."
        fi
        as_root rm -f /usr/local/bin/tartui-tunnel /usr/local/libexec/tartui-tunnel-up /usr/local/libexec/tartui-tunnel-start
        """
    }

    /// Installs hev-socks5-tunnel as a LaunchDaemon on a macOS guest (device utun99).
    public static func macOSInstallTunnel(port: UInt16) -> String {
        let plist = "/Library/LaunchDaemons/\(tunnelLabel).plist"
        return prelude + """
        say "Installing the tunnel (hev-socks5-tunnel)"
        as_root mkdir -p /usr/local/bin /usr/local/libexec
        as_root install -m 0755 \(tunnelBinaryGuestPath) /usr/local/bin/tartui-tunnel
        as_root xattr -d com.apple.quarantine /usr/local/bin/tartui-tunnel 2>/dev/null || true
        rm -f \(tunnelBinaryGuestPath)

        root_write /usr/local/libexec/tartui-tunnel-up <<'UP_EOF'
        #!/bin/sh
        # Called by the tunnel with its device name once it's up.
        /sbin/route -q -n delete -net 0.0.0.0/1 >/dev/null 2>&1
        /sbin/route -q -n delete -net 128.0.0.0/1 >/dev/null 2>&1
        /sbin/route -q -n add -net 0.0.0.0/1 -interface "$1"
        /sbin/route -q -n add -net 128.0.0.0/1 -interface "$1"
        UP_EOF

        root_write /usr/local/libexec/tartui-tunnel-start <<'START_EOF'
        #!/bin/sh
        # Started by launchd: find the gateway (where TartUI's proxy listens), then run the tunnel.
        PORT=\(port)
        while :; do
          GW=$(/usr/sbin/netstat -rn -f inet 2>/dev/null | awk '$1 == "default" && $2 ~ /^[0-9.]+$/ { print $2; exit }')
          [ -n "$GW" ] && break
          sleep 1
        done
        mkdir -p /var/run/tartui
        cat > /var/run/tartui/tunnel.yml <<EOF
        \(tunnelConfig(device: "utun99", upScript: "/usr/local/libexec/tartui-tunnel-up"))
        EOF
        exec /usr/local/bin/tartui-tunnel /var/run/tartui/tunnel.yml
        START_EOF
        as_root chmod 0755 /usr/local/libexec/tartui-tunnel-up /usr/local/libexec/tartui-tunnel-start

        root_write \(plist) <<'PLIST_EOF'
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(tunnelLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>/bin/sh</string>
                <string>/usr/local/libexec/tartui-tunnel-start</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <true/>
            <key>StandardErrorPath</key>
            <string>/var/log/tartui-tunnel.log</string>
        </dict>
        </plist>
        PLIST_EOF
        as_root chown root:wheel \(plist)
        as_root chmod 0644 \(plist)
        as_root launchctl bootout system/\(tunnelLabel) 2>/dev/null || true
        as_root launchctl bootstrap system \(plist)
        sleep 2
        as_root launchctl print system/\(tunnelLabel) 2>/dev/null | grep -q 'state = running' \\
          || { say "The tunnel didn't start. See /var/log/tartui-tunnel.log in the VM."; exit 1; }
        \(tunnelCheck)
        """
    }

    public static func macOSRemoveTunnel() -> String {
        let plist = "/Library/LaunchDaemons/\(tunnelLabel).plist"
        return prelude + """
        if [ -f \(plist) ]; then
          as_root launchctl bootout system/\(tunnelLabel) 2>/dev/null || true
          as_root rm -f \(plist)
          say "Tunnel removed: traffic goes out directly again."
        fi
        as_root rm -f /usr/local/bin/tartui-tunnel /usr/local/libexec/tartui-tunnel-up /usr/local/libexec/tartui-tunnel-start
        """
    }

    // MARK: Proxy

    static let markerBegin = "# >>> TartUI proxy >>>"
    static let markerEnd = "# <<< TartUI proxy <<<"

    static func noProxy(gateway: String) -> String {
        "localhost,127.0.0.1,::1,.local,\(gateway)"
    }

    /// Points a macOS guest at the host proxy: system HTTP/HTTPS/SOCKS proxies for
    /// every network service (used by Safari and most apps) and proxy variables for
    /// command-line tools (curl, git, brew) in /etc/zshenv and /etc/profile.
    public static func macOSConfigureProxy(gateway: String, port: UInt16) -> String {
        let url = "http://\(gateway):\(port)"
        return prelude + """
        HOST=\(gateway)
        PORT=\(port)
        networksetup -listallnetworkservices | tail -n +2 | sed 's/^\\*//' | while IFS= read -r SVC; do
          [ -n "$SVC" ] || continue
          say "Setting proxy for network service: $SVC"
          as_root networksetup -setwebproxy "$SVC" "$HOST" "$PORT" off
          as_root networksetup -setsecurewebproxy "$SVC" "$HOST" "$PORT" off
          as_root networksetup -setsocksfirewallproxy "$SVC" "$HOST" "$PORT" off
          as_root networksetup -setproxybypassdomains "$SVC" localhost 127.0.0.1 "*.local" 169.254/16
        done
        \(shellProfileBlock(files: ["/etc/zshenv", "/etc/profile"], url: url, gateway: gateway))
        say "Proxy set to \(url). Open a new terminal window for command-line tools to pick it up."
        """
    }

    public static func macOSRemoveProxy() -> String {
        prelude + """
        networksetup -listallnetworkservices | tail -n +2 | sed 's/^\\*//' | while IFS= read -r SVC; do
          [ -n "$SVC" ] || continue
          as_root networksetup -setwebproxystate "$SVC" off
          as_root networksetup -setsecurewebproxystate "$SVC" off
          as_root networksetup -setsocksfirewallproxystate "$SVC" off
        done
        \(removeProfileBlock(files: ["/etc/zshenv", "/etc/profile"]))
        say "Proxy settings removed."
        """
    }

    /// Points a Linux guest at the host proxy: /etc/environment (read at login),
    /// a profile.d script for shells, apt's proxy, and GNOME's proxy if present.
    public static func linuxConfigureProxy(gateway: String, port: UInt16) -> String {
        let url = "http://\(gateway):\(port)"
        let noProxy = noProxy(gateway: gateway)
        return prelude + """
        \(removeProfileBlock(files: ["/etc/environment"]))
        root_append /etc/environment <<ENV_EOF
        \(markerBegin)
        http_proxy=\(url)
        https_proxy=\(url)
        HTTP_PROXY=\(url)
        HTTPS_PROXY=\(url)
        no_proxy=\(noProxy)
        NO_PROXY=\(noProxy)
        \(markerEnd)
        ENV_EOF
        root_write /etc/profile.d/tartui-proxy.sh <<SH_EOF
        export http_proxy=\(url) https_proxy=\(url) HTTP_PROXY=\(url) HTTPS_PROXY=\(url)
        export no_proxy=\(noProxy) NO_PROXY=\(noProxy)
        SH_EOF
        if [ -d /etc/apt/apt.conf.d ]; then
          root_write /etc/apt/apt.conf.d/95tartui-proxy <<APT_EOF
        Acquire::http::Proxy "\(url)";
        Acquire::https::Proxy "\(url)";
        APT_EOF
        fi
        if [ -f /etc/dnf/dnf.conf ]; then
          as_root sed -i '/^proxy=/d' /etc/dnf/dnf.conf
          echo "proxy=\(url)" | root_append /etc/dnf/dnf.conf
        fi
        if command -v gsettings >/dev/null 2>&1; then
          gsettings set org.gnome.system.proxy mode manual 2>/dev/null || true
          gsettings set org.gnome.system.proxy.http host '\(gateway)' 2>/dev/null || true
          gsettings set org.gnome.system.proxy.http port \(port) 2>/dev/null || true
          gsettings set org.gnome.system.proxy.https host '\(gateway)' 2>/dev/null || true
          gsettings set org.gnome.system.proxy.https port \(port) 2>/dev/null || true
          gsettings set org.gnome.system.proxy.socks host '\(gateway)' 2>/dev/null || true
          gsettings set org.gnome.system.proxy.socks port \(port) 2>/dev/null || true
        fi
        say "Proxy set to \(url). Log out and back in (or open a new shell) for every program to pick it up."
        """
    }

    public static func linuxRemoveProxy() -> String {
        prelude + """
        \(removeProfileBlock(files: ["/etc/environment"]))
        as_root rm -f /etc/profile.d/tartui-proxy.sh /etc/apt/apt.conf.d/95tartui-proxy
        if [ -f /etc/dnf/dnf.conf ]; then as_root sed -i '/^proxy=/d' /etc/dnf/dnf.conf; fi
        if command -v gsettings >/dev/null 2>&1; then
          gsettings set org.gnome.system.proxy mode none 2>/dev/null || true
        fi
        say "Proxy settings removed."
        """
    }

    /// Appends proxy exports between markers to each shell startup file (replacing an earlier block).
    static func shellProfileBlock(files: [String], url: String, gateway: String) -> String {
        let noProxy = noProxy(gateway: gateway)
        var script = removeProfileBlock(files: files) + "\n"
        for file in files {
            script += """
            root_append \(file) <<PROFILE_EOF
            \(markerBegin)
            export http_proxy=\(url) https_proxy=\(url) HTTP_PROXY=\(url) HTTPS_PROXY=\(url) ALL_PROXY=\(url)
            export no_proxy=\(noProxy) NO_PROXY=\(noProxy)
            \(markerEnd)
            PROFILE_EOF

            """
        }
        return script
    }

    /// Deletes the marker block from each file, if present. Uses a temp file rather
    /// than `sed -i`, whose syntax differs between macOS and Linux.
    static func removeProfileBlock(files: [String]) -> String {
        files.map { file in
            """
            if [ -f \(file) ] && grep -q '\(markerBegin)' \(file); then
              as_root sh -c "sed '/\(markerBegin)/,/\(markerEnd)/d' \(file) > \(file).tartui && cat \(file).tartui > \(file) && rm -f \(file).tartui"
            fi
            """
        }.joined(separator: "\n")
    }
}

/// Runs commands in a guest over SSH with a password, without a terminal.
///
/// The password goes to ssh through `SSH_ASKPASS` (a throwaway script that prints an
/// environment variable), and to the remote script as the first line of stdin.
public struct GuestSSH: Sendable {
    public let host: String
    public let user: String
    public let password: String

    public init(host: String, user: String, password: String) {
        self.host = host
        self.user = user
        self.password = password
    }

    static let ssh = URL(fileURLWithPath: "/usr/bin/ssh")

    /// Options for a local, throwaway VM: host keys change whenever a VM is
    /// recreated or an IP is reused, so they aren't recorded or checked.
    public var sshArguments: [String] {
        [
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "LogLevel=ERROR",
            "-o", "ConnectTimeout=10",
            "-o", "NumberOfPasswordPrompts=1",
            "-o", "PreferredAuthentications=publickey,password,keyboard-interactive",
            "-T",
            "\(user)@\(host)",
        ]
    }

    /// The remote command: read the password line, then run the rest of stdin with sh.
    static let remoteCommand = "/bin/sh -c 'IFS= read -r TARTUI_PW; export TARTUI_PW; exec /bin/sh -s'"

    /// stdin for `run`: the password line followed by the script.
    public func scriptInput(_ script: String) -> Data {
        Data((password + "\n" + script + "\n").utf8)
    }

    /// Runs a script from `GuestScripts`, streaming its output.
    public func run(script: String) -> AsyncThrowingStream<String, Error> {
        withAskpass { env in
            ProcessRunner.stream(Self.ssh, arguments: sshArguments + [Self.remoteCommand], environment: env, stdin: .data(scriptInput(script)))
        }
    }

    /// Copies a local file to `remotePath` in the guest.
    public func upload(_ file: URL, to remotePath: String) -> AsyncThrowingStream<String, Error> {
        withAskpass { env in
            ProcessRunner.stream(Self.ssh, arguments: sshArguments + ["cat > \(Softnet.shellQuote(remotePath))"], environment: env, stdin: .file(file))
        }
    }

    /// Creates the askpass helper for one stream and removes it when the stream ends.
    private func withAskpass(_ body: ([String: String]) -> AsyncThrowingStream<String, Error>) -> AsyncThrowingStream<String, Error> {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tartui-askpass-\(UUID().uuidString)")
        let script = dir.appendingPathComponent("askpass")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data("#!/bin/sh\nprintf '%s\\n' \"$TARTUI_SSH_PASSWORD\"\n".utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        var env = ProcessInfo.processInfo.environment
        env["SSH_ASKPASS"] = script.path
        env["SSH_ASKPASS_REQUIRE"] = "force"
        env["TARTUI_SSH_PASSWORD"] = password
        env["DISPLAY"] = env["DISPLAY"] ?? ":0"
        let inner = body(env)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await line in inner { continuation.yield(line) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
                try? FileManager.default.removeItem(at: dir)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
