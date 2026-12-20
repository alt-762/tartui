import XCTest
@testable import TartKit

final class GuestToolsTests: XCTestCase {
    /// Every script must at least parse as POSIX sh.
    func testScriptsAreValidShell() throws {
        let scripts = [
            "macOSInstallClipboardAgent": GuestScripts.macOSInstallClipboardAgent(),
            "linuxInstallClipboardAgent": GuestScripts.linuxInstallClipboardAgent(proxy: "http://10.0.0.1:3128"),
            "linuxInstallClipboardAgent-noproxy": GuestScripts.linuxInstallClipboardAgent(),
            "macOSConfigureProxy": GuestScripts.macOSConfigureProxy(gateway: "10.0.0.1", port: 3128),
            "macOSRemoveProxy": GuestScripts.macOSRemoveProxy(),
            "linuxConfigureProxy": GuestScripts.linuxConfigureProxy(gateway: "10.0.0.1", port: 3128),
            "linuxRemoveProxy": GuestScripts.linuxRemoveProxy(),
            "linuxInstallTunnel": GuestScripts.linuxInstallTunnel(port: 3128),
            "linuxRemoveTunnel": GuestScripts.linuxRemoveTunnel(),
            "macOSInstallTunnel": GuestScripts.macOSInstallTunnel(port: 3128),
            "macOSRemoveTunnel": GuestScripts.macOSRemoveTunnel(),
        ]
        for (name, script) in scripts {
            let result = try syncRun("/bin/sh", ["-n"], stdin: script)
            XCTAssertEqual(result.code, 0, "\(name): \(result.err)")
        }
    }

    func testHeredocTerminatorsStartAtColumnZero() {
        for script in [GuestScripts.macOSInstallClipboardAgent(),
                       GuestScripts.linuxConfigureProxy(gateway: "10.0.0.1", port: 3128),
                       GuestScripts.macOSConfigureProxy(gateway: "10.0.0.1", port: 3128),
                       GuestScripts.linuxInstallTunnel(port: 3128),
                       GuestScripts.macOSInstallTunnel(port: 3128)] {
            let lines = script.components(separatedBy: "\n")
            for marker in ["PLIST_EOF", "ENV_EOF", "SH_EOF", "APT_EOF", "PROFILE_EOF", "UP_EOF", "START_EOF", "UNIT_EOF", "EOF"]
            where script.contains("<<\(marker)") || script.contains("<<'\(marker)'") {
                XCTAssertTrue(lines.contains(marker), "\(marker) terminator must be alone at column 0")
            }
        }
    }

    /// The scripts the tunnel service runs are written with quoted heredocs, so the
    /// gateway is looked up when the service starts, not baked in at install time.
    func testTunnelLooksUpGatewayAtStart() {
        for script in [GuestScripts.linuxInstallTunnel(port: 4242), GuestScripts.macOSInstallTunnel(port: 4242)] {
            XCTAssertTrue(script.contains("root_write /usr/local/libexec/tartui-tunnel-start <<'START_EOF'"))
            XCTAssertTrue(script.contains("PORT=4242"))
            XCTAssertTrue(script.contains("  address: $GW\n  port: $PORT"))
            XCTAssertTrue(script.contains("0.0.0.0/1") && script.contains("128.0.0.0/1"))
        }
    }

    func testRootCommandsNeverSeeThePassword() {
        // as_root must not hand sudo's stdin (the password) to the command it runs.
        XCTAssertTrue(GuestScripts.prelude.contains(#"exec "$@" </dev/null"#))
        XCTAssertFalse(GuestScripts.linuxConfigureProxy(gateway: "10.0.0.1", port: 1).contains("as_root sh -c 'cat"))
    }

    func testProxyScriptsUseEndpoint() {
        let mac = GuestScripts.macOSConfigureProxy(gateway: "10.0.0.1", port: 8899)
        XCTAssertTrue(mac.contains("networksetup -setsecurewebproxy \"$SVC\" \"$HOST\" \"$PORT\""))
        XCTAssertTrue(mac.contains("HOST=10.0.0.1"))
        XCTAssertTrue(mac.contains("https_proxy=http://10.0.0.1:8899"))
        let linux = GuestScripts.linuxConfigureProxy(gateway: "10.0.0.1", port: 8899)
        XCTAssertTrue(linux.contains(#"Acquire::https::Proxy "http://10.0.0.1:8899";"#))
        XCTAssertTrue(linux.contains("no_proxy=localhost,127.0.0.1,::1,.local,10.0.0.1"))
    }

    func testSSHInvocation() {
        let ssh = GuestSSH(host: "10.0.0.2", user: "admin", password: "p w")
        XCTAssertEqual(ssh.sshArguments.last, "admin@10.0.0.2")
        XCTAssertTrue(ssh.sshArguments.contains("StrictHostKeyChecking=no"))
        XCTAssertEqual(String(decoding: ssh.scriptInput("echo hi"), as: UTF8.self), "p w\necho hi\n")
    }

    /// Runs the remote command locally: the first stdin line must become TARTUI_PW
    /// and the rest must run as the script.
    func testRemoteCommandSplitsPasswordAndScript() throws {
        let result = try syncRun("/bin/sh", ["-c", GuestSSH.remoteCommand],
                                 stdin: "s3cret pass\nprintf '[%s]' \"$TARTUI_PW\"\nread -r x || echo no-stdin-left\n")
        XCTAssertEqual(result.code, 0, result.err)
        XCTAssertEqual(result.out, "[s3cret pass]no-stdin-left\n")
    }

    /// The prelude's root helpers, run as a normal user with a fake sudo that checks
    /// the password arrives on its stdin and that the command gets none of it.
    func testAsRootPassesPasswordOnlyToSudo() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tartui-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeSudo = dir.appendingPathComponent("sudo")
        try Data("""
        #!/bin/sh
        # usage: sudo -S -p '' cmd...
        shift 3
        IFS= read -r pw
        [ "$pw" = "pw" ] || { echo "bad password: $pw" >&2; exit 1; }
        exec "$@"
        """.utf8).write(to: fakeSudo)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSudo.path)
        let target = dir.appendingPathComponent("out.txt").path

        let script = GuestScripts.prelude
            .replacingOccurrences(of: #"if [ "$(id -u)" = 0 ]; then "$@" </dev/null; return; fi"#, with: ":")
            + """
            as_root /bin/sh -c 'cat > "$1"' sh \(target)
            printf 'hello\\n' | root_append \(target)
            say done
            """
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = dir.path + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        env["TARTUI_PW"] = "pw"
        let result = try syncRun("/bin/sh", ["-c", script], stdin: "", environment: env)
        XCTAssertEqual(result.code, 0, result.err)
        XCTAssertEqual(result.out, "TartUI: done\n")
        XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8), "hello\n")
    }

    private func syncRun(_ exe: String, _ args: [String], stdin: String, environment: [String: String]? = nil) throws -> (code: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if let environment { p.environment = environment }
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        try p.run()
        inPipe.fileHandleForWriting.write(Data(stdin.utf8))
        try inPipe.fileHandleForWriting.close()
        let out = outPipe.fileHandleForReading.readDataToEndOfFile()
        let err = errPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: out, as: UTF8.self), String(decoding: err, as: UTF8.self))
    }
}
