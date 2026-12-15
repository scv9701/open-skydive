// SSH tunnel to the local LLM (same command as scripts/run-local-llm.sh).
#if os(macOS)
import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum LLMTunnel {
    public static let localPort: UInt16 = 30590
    public static let forward = "127.0.0.1:30590:192.168.1.5:30590"
    public static let sshHost = "pgx"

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

    /// Whether the configured base URL goes through the tunnel (default config does).
    public static func isNeeded(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        let base = environment["SKYDIVE_LLM_BASE_URL"] ?? "http://127.0.0.1:30590/v1"
        return base.contains("127.0.0.1:\(localPort)") || base.contains("localhost:\(localPort)")
    }

    /// Opens the tunnel if it is needed and down. Returns a human-readable status line.
    @discardableResult
    public static func ensure(environment: [String: String] = ProcessInfo.processInfo.environment) -> (ok: Bool, message: String) {
        guard isNeeded(environment: environment) else { return (true, "LLM: custom base URL, no tunnel") }
        if isUp() { return (true, "LLM tunnel: up (127.0.0.1:\(localPort))") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-f", "-N", "-o", "ExitOnForwardFailure=yes", "-o", "BatchMode=yes",
                       "-o", "ConnectTimeout=5", "-L", forward, sshHost]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch { return (false, "LLM tunnel: could not run ssh: \(error)") }
        p.waitUntilExit()
        let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        for _ in 0..<20 where !isUp() { usleep(100_000) }
        if isUp() { return (true, "LLM tunnel: opened (ssh -L \(forward) \(sshHost))") }
        return (false, "LLM tunnel: DOWN (ssh exit \(p.terminationStatus)\(msg.isEmpty ? "" : ": \(msg)")). Run: ssh -f -N -L \(forward) \(sshHost)")
    }
}
#endif
