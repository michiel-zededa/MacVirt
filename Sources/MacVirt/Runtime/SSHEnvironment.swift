// SPDX-License-Identifier: GPL-2.0-or-later
// Makes qemu+ssh:// connections behave like `ssh <host>` in the user's terminal:
// host aliases come from ~/.ssh/config, and ssh authenticates through the same
// SSH agent the login shell uses.

import Darwin
import Foundation

enum SSHEnvironment {
    /// Call (off the main thread) before spawning ssh. Apps started from Finder
    /// only get launchd's SSH_AUTH_SOCK, not one the user exports in their shell
    /// profile (1Password, Secretive, gpg-agent, a custom ssh-agent …). Runs once.
    static func prepare() { _ = importedAgent }

    private static let importedAgent: Void = {
        guard let sock = loginShellAgentSocket(), isSocket(sock) else { return }
        setenv("SSH_AUTH_SOCK", sock, 1)
    }()

    private static func isSocket(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK
    }

    /// SSH_AUTH_SOCK as seen by an interactive login shell (reads .zprofile and .zshrc).
    private static func loginShellAgentSocket() -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let marker = "__MACVIRT_SSH_AUTH_SOCK__"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = ["-ilc", "printf '\\n\(marker)%s\(marker)\\n' \"$SSH_AUTH_SOCK\""]
        let out = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }

        // A shell profile that waits for input must not block the connection.
        let watchdog = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: watchdog)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        watchdog.cancel()

        guard let text = String(data: data, encoding: .utf8),
              let start = text.range(of: marker),
              let end = text.range(of: marker, range: start.upperBound ..< text.endIndex) else { return nil }
        let value = String(text[start.upperBound ..< end.lowerBound])
        return value.isEmpty ? nil : (value as NSString).expandingTildeInPath
    }

    // MARK: Connection sharing

    /// Options shared with Resources/ssh-mux.sh: one authenticated ssh session
    /// per host, kept for 10 minutes after its last user.
    static var multiplexOptions: [String] {
        let dir = BundledRuntime.baseDir.appendingPathComponent("ssh")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return ["-o", "ControlMaster=auto", "-o", "ControlPath=\(dir.path)/%C", "-o", "ControlPersist=600"]
    }

    /// The URI to open for a saved qemu+ssh:// URI: with sharing, libvirt runs
    /// ssh through the bundled wrapper so its session becomes the master.
    static func libvirtURI(_ uri: String, shareSession: Bool) -> String {
        guard shareSession, isSSH(uri), !uri.contains("command="),
              let wrapper = Bundle.main.url(forResource: "ssh-mux", withExtension: "sh") else { return uri }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+;")
        let value = wrapper.path.addingPercentEncoding(withAllowedCharacters: allowed) ?? wrapper.path
        return uri + (uri.contains("?") ? "&" : "?") + "command=" + value
    }

    static func isSSH(_ uri: String) -> Bool {
        guard let scheme = uri.split(separator: ":", maxSplits: 1).first else { return false }
        return scheme.hasSuffix("+ssh")
    }

    // MARK: ~/.ssh/config

    /// Concrete host aliases from ~/.ssh/config and its Include files
    /// (patterns with wildcards or negations are skipped).
    static func configHosts() -> [String] {
        let sshDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        var hosts: [String] = []
        var seen = Set<String>()
        var visited = Set<String>()

        func parse(_ path: String, depth: Int) {
            guard depth < 8, visited.insert(path).inserted,
                  let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
            for raw in text.split(whereSeparator: \.isNewline) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty, !line.hasPrefix("#") else { continue }
                // "Keyword value" or "Keyword=value"
                let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
                guard parts.count == 2 else { continue }
                let keyword = parts[0].lowercased()
                let values = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t="))
                    .split(whereSeparator: { $0 == " " || $0 == "\t" }).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
                switch keyword {
                case "host":
                    for h in values where !h.contains(where: { "*?!".contains($0) }) && seen.insert(h).inserted {
                        hosts.append(h)
                    }
                case "include":
                    for pattern in values {
                        var full = (pattern as NSString).expandingTildeInPath
                        if !full.hasPrefix("/") { full = sshDir.appendingPathComponent(full).path }
                        for match in glob(full) { parse(match, depth: depth + 1) }
                    }
                default: break
                }
            }
        }

        parse(sshDir.appendingPathComponent("config").path, depth: 0)
        return hosts
    }

    private static func glob(_ pattern: String) -> [String] {
        var g = glob_t()
        defer { globfree(&g) }
        guard Darwin.glob(pattern, 0, nil, &g) == 0 else { return [] }
        return (0 ..< Int(g.gl_pathc)).compactMap { g.gl_pathv[$0].flatMap { String(cString: $0) } }.sorted()
    }
}
