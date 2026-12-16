import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Anything that speaks the protocol from the host side: the real child process or a test fake.
public protocol AgentTransport: AnyObject, Sendable {
    /// Events from the core, in order. Finishes when the core's stdout closes.
    var events: AsyncStream<AgentEvent> { get }
    func send(_ message: HostMessage) throws
}

public enum BridgeError: Error, CustomStringConvertible {
    case notRunning
    case launchFailed(String)

    public var description: String {
        switch self {
        case .notRunning: return "skydive-agent is not running"
        case .launchFailed(let m): return "failed to launch skydive-agent: \(m)"
        }
    }
}

/// Spawns `skydive-agent` and talks NDJSON over its stdio.
/// Config and the API key go to the child via environment only (never argv, never a message).
public final class AgentBridge: AgentTransport, @unchecked Sendable {
    public let executableURL: URL
    public let events: AsyncStream<AgentEvent>

    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let continuation: AsyncStream<AgentEvent>.Continuation
    private let writeLock = NSLock()
    private let onStderr: @Sendable (String) -> Void
    private let onBadLine: @Sendable (String) -> Void

    /// - Parameters:
    ///   - environment: extra variables layered over the current process environment.
    ///   - onStderr: called for every stderr line of the child (free-form logs).
    ///   - onBadLine: called for stdout lines that are not valid protocol JSON.
    public init(executableURL: URL,
                arguments: [String] = [],
                environment: [String: String] = [:],
                onStderr: @escaping @Sendable (String) -> Void = { _ in },
                onBadLine: @escaping @Sendable (String) -> Void = { _ in }) {
        self.executableURL = executableURL
        self.onStderr = onStderr
        self.onBadLine = onBadLine
        var cont: AsyncStream<AgentEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .unbounded) { cont = $0 }
        continuation = cont

        process.executableURL = executableURL
        process.arguments = arguments
        var env = Self.inheritedEnvironment(ProcessInfo.processInfo.environment)
        for (k, v) in environment { env[k] = v }
        process.environment = env
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
    }

    /// What the child inherits from this process: an allowlist, so nothing like
    /// `DYLD_INSERT_LIBRARIES` reaches it. `SKYDIVE_*` settings pass through for the CLI (a shell
    /// the user controls); an .app takes its settings from its own defaults instead
    /// (`LLMConfig.resolve`), since anything can `launchctl setenv` them for every app.
    static func inheritedEnvironment(_ parent: [String: String],
                                     inApp: Bool = AgentLocator.runningInAppBundle) -> [String: String] {
        let keep: Set<String> = ["PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG",
                                 "LC_ALL", "LC_CTYPE", "LC_MESSAGES", "TERM", "NO_COLOR",
                                 "RUST_LOG", "RUST_BACKTRACE"]
        return parent.filter { k, _ in keep.contains(k) || (!inApp && k.hasPrefix("SKYDIVE_")) }
    }

    public func start() throws {
        // A dead child must surface as a write error, not kill the host.
        signal(SIGPIPE, SIG_IGN)
        do { try process.run() } catch { throw BridgeError.launchFailed("\(executableURL.path): \(error)") }

        let cont = continuation
        let badLine = onBadLine
        Self.readLines(stdoutPipe.fileHandleForReading, name: "skydive-agent.stdout") { line in
            do { cont.yield(try NDJSON.decode(AgentEvent.self, from: line)) } catch { badLine(line) }
        } onEOF: {
            cont.finish()
        }
        Self.readLines(stderrPipe.fileHandleForReading, name: "skydive-agent.stderr", onLine: onStderr, onEOF: {})
    }

    public var isRunning: Bool { process.isRunning }
    public var processIdentifier: Int32 { process.processIdentifier }

    public func send(_ message: HostMessage) throws {
        guard process.isRunning else { throw BridgeError.notRunning }
        let data = try NDJSON.line(message)
        writeLock.lock(); defer { writeLock.unlock() }
        try stdinPipe.fileHandleForWriting.write(contentsOf: data)
    }

    /// Sends `shutdown`, waits up to `timeout` for a clean exit, then terminates.
    public func shutdown(timeout: TimeInterval = 2) {
        try? send(.shutdown)
        try? stdinPipe.fileHandleForWriting.close()
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline { usleep(20_000) }
        if process.isRunning { process.terminate() }
    }

    public func terminate() {
        if process.isRunning { process.terminate() }
    }

    /// Blocking line reader on a dedicated thread (portable across Darwin and corelibs Foundation).
    private static func readLines(_ handle: FileHandle, name: String,
                                  onLine: @escaping @Sendable (String) -> Void,
                                  onEOF: @escaping @Sendable () -> Void) {
        let t = Thread {
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[buffer.startIndex..<nl]
                    buffer = Data(buffer[buffer.index(after: nl)...])
                    var line = String(decoding: lineData, as: UTF8.self)
                    if line.hasSuffix("\r") { line.removeLast() }
                    if !line.trimmingCharacters(in: .whitespaces).isEmpty { onLine(line) }
                }
            }
            if !buffer.isEmpty { onLine(String(decoding: buffer, as: UTF8.self)) }
            onEOF()
        }
        t.name = name
        t.start()
    }
}
