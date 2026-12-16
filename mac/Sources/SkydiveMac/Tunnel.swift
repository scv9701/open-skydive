// Optional SSH tunnel to a self-hosted LLM (same command as scripts/run-local-llm.sh).
#if os(macOS)
import Foundation
import SkydiveKit
#if canImport(Darwin)
import Darwin
#endif

public enum LLMTunnel {
    /// Port the default base URL uses (`http://127.0.0.1:30590/v1`).
    public static let localPort: UInt16 = 30590

    /// The SSH tunnel from `LocalSettings` (SKYDIVE_SSH_HOST + SKYDIVE_SSH_FORWARD, or the app's
    /// `SSHHost` / `SSHForward` defaults). Nil: no tunnel is ever opened.
    public static func configured(environment: [String: String] = ProcessInfo.processInfo.environment)
        -> (host: String, forward: String, localPort: UInt16)? {
        LocalSettings.sshTunnel(environment: environment)
    }

    /// True if something accepts TCP connections on 127.0.0.1:`port`.
    public static func isUp(port: UInt16 = localPort) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return r == 0
    }

    /// Whether a tunnel is configured and the base URL goes through its local port.
    public static func isNeeded(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let t = configured(environment: environment) else { return false }
        let base = LocalSettings.value(env: "SKYDIVE_LLM_BASE_URL", key: "LLMBaseURL", environment: environment)
            ?? "http://127.0.0.1:30590/v1"
        return base.contains("127.0.0.1:\(t.localPort)") || base.contains("localhost:\(t.localPort)")
    }

    /// Opens the tunnel if it is needed and down. Returns a human-readable status line.
    @discardableResult
    public static func ensure(environment: [String: String] = ProcessInfo.processInfo.environment) -> (ok: Bool, message: String) {
        guard isNeeded(environment: environment), let t = configured(environment: environment) else {
            return (true, "LLM: no SSH tunnel configured")
        }
        let (sshHost, forward, port) = t
        if isUp(port: port) { return (true, "LLM tunnel: up (127.0.0.1:\(port))") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-f", "-N", "-o", "ExitOnForwardFailure=yes", "-o", "BatchMode=yes",
                       "-o", "ConnectTimeout=5", "-L", forward, "--", sshHost]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch { return (false, "LLM tunnel: could not run ssh: \(error)") }
        p.waitUntilExit()
        let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        for _ in 0..<20 where !isUp(port: port) { usleep(100_000) }
        if isUp(port: port) { return (true, "LLM tunnel: opened (ssh -L \(forward) \(sshHost))") }
        return (false, "LLM tunnel: DOWN (ssh exit \(p.terminationStatus)\(msg.isEmpty ? "" : ": \(msg)")). Run: ssh -f -N -L \(forward) \(sshHost)")
    }
}
#endif
