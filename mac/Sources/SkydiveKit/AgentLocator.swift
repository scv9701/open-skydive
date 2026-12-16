import Foundation

/// Finds the Rust `skydive-agent` binary.
/// Order: explicit path, `$SKYDIVE_AGENT_PATH`, next to the running executable (inside an .app
/// bundle: Contents/MacOS), the bundle's Resources, `<repo>/core/target/{release,debug}`, `$PATH`.
///
/// Inside an .app bundle only the bundle's own copy is used. The app holds Accessibility and
/// Screen Recording permission, and its child inherits them: an environment variable (which
/// `launchctl setenv` can plant for every app) must never choose the binary it runs.
public enum AgentLocator {
    public static var runningInAppBundle: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    public static func find(explicit: String? = nil,
                            environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let fm = FileManager.default
        if runningInAppBundle {
            let inBundle = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/skydive-agent")
            return fm.isExecutableFile(atPath: inBundle.path) ? inBundle : nil
        }
        if let p = explicit, !p.isEmpty { return URL(fileURLWithPath: p) }
        if let p = environment["SKYDIVE_AGENT_PATH"], !p.isEmpty { return URL(fileURLWithPath: p) }
        var candidates: [URL] = []
        if let exe = Bundle.main.executableURL {
            candidates.append(exe.deletingLastPathComponent().appendingPathComponent("skydive-agent"))
        }
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("skydive-agent"))
        }
        // <repo>/mac/Sources/SkydiveKit/AgentLocator.swift -> <repo>/core/target/...
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        for profile in ["debug", "release"] {
            candidates.append(repo.appendingPathComponent("core/target/\(profile)/skydive-agent"))
        }
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent("../core/target/debug/skydive-agent").standardized)
        for c in candidates where fm.isExecutableFile(atPath: c.path) { return c }
        for dir in (environment["PATH"] ?? "").split(separator: ":") {
            let p = URL(fileURLWithPath: String(dir)).appendingPathComponent("skydive-agent")
            if fm.isExecutableFile(atPath: p.path) { return p }
        }
        return nil
    }
}
