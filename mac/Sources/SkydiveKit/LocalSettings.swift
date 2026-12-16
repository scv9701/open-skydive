import Foundation

/// Per-machine settings that must not live in the repository (LLM host, SSH alias, Keychain item).
/// Read from the environment first, then from the app's defaults domain, so the CLI (shell env)
/// and the HUD app (launched from Finder, no shell env) see the same values:
///
///     defaults write dev.falconeyes.openskydive SSHHost my-gpu-box
///
/// Nothing here has a default that points at a particular network.
public enum LocalSettings {
    public static let defaultsDomain = "dev.falconeyes.openskydive"

    /// The app's own domain is `.standard` inside the app: `UserDefaults(suiteName:)` returns nil
    /// for the running app's bundle id. Elsewhere (CLI, tests) the suite reads the same plist.
    static var defaults: UserDefaults? {
        Bundle.main.bundleIdentifier == defaultsDomain ? .standard : UserDefaults(suiteName: defaultsDomain)
    }

    public static func value(env: String, key: String,
                             environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let v = environment[env]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { return v }
        if let v = defaults?.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { return v }
        return nil
    }

    /// Keychain generic-password item holding the LLM API key.
    public static func keychainItem(environment: [String: String] = ProcessInfo.processInfo.environment)
        -> (service: String, account: String) {
        (value(env: "SKYDIVE_KEYCHAIN_SERVICE", key: "KeychainService", environment: environment) ?? "open-skydive",
         value(env: "SKYDIVE_KEYCHAIN_ACCOUNT", key: "KeychainAccount", environment: environment) ?? "llm-api-key")
    }

    /// Optional SSH tunnel to the LLM server: (ssh host alias, `-L` forward spec, local port).
    /// Nil unless both are set and valid. The host must be a plain alias or user@host (no ssh
    /// options), and the forward must bind on loopback.
    public static func sshTunnel(environment: [String: String] = ProcessInfo.processInfo.environment)
        -> (host: String, forward: String, localPort: UInt16)? {
        guard let host = value(env: "SKYDIVE_SSH_HOST", key: "SSHHost", environment: environment),
              let forward = value(env: "SKYDIVE_SSH_FORWARD", key: "SSHForward", environment: environment)
        else { return nil }
        return validTunnel(host: host, forward: forward)
    }

    static func validTunnel(host: String, forward: String) -> (host: String, forward: String, localPort: UInt16)? {
        let hostOK = !host.hasPrefix("-") && host.range(of: #"^[A-Za-z0-9._@-]{1,253}$"#, options: .regularExpression) != nil
        let parts = forward.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard hostOK, parts.count == 4, ["127.0.0.1", "localhost"].contains(parts[0]),
              let port = UInt16(parts[1]), port > 0,
              parts[2].range(of: #"^[A-Za-z0-9.-]{1,253}$"#, options: .regularExpression) != nil,
              let remote = UInt16(parts[3]), remote > 0 else { return nil }
        return (host, forward, port)
    }
}
