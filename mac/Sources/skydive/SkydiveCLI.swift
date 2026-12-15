import Foundation
import SkydiveKit
#if os(macOS)
import SkydiveMac
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

struct Options {
    var task: String?
    var sim = false
    var yes = false
    var agentPath: String?
    var screenshot = false
}

let usage = """
usage: skydive --task "..." [--sim] [--yes] [--agent-path PATH] [--screenshot]

  --task TEXT        what to do (required)
  --sim              use the simulated Notes desktop (default on non-macOS)
  --yes              auto-approve irreversible actions (otherwise prompt y/N)
  --agent-path PATH  skydive-agent binary (default: $SKYDIVE_AGENT_PATH,
                     ../core/target/debug/skydive-agent, then PATH)
  --screenshot       attach a screenshot to observations (macOS 14+, Screen Recording)

LLM config is read by the core from SKYDIVE_LLM_* env vars; the API key comes from
SKYDIVE_LLM_API_KEY or (macOS) the Keychain and is passed to the core via env only.
"""

func parseArgs(_ args: [String]) -> Options {
    var o = Options()
    var i = 1
    func value() -> String {
        i += 1
        guard i < args.count else { fail("missing value for \(args[i - 1])") }
        return args[i]
    }
    while i < args.count {
        let a = args[i]
        switch a {
        case "--task", "-t": o.task = value()
        case "--sim": o.sim = true
        case "--yes", "-y": o.yes = true
        case "--agent-path": o.agentPath = value()
        case "--screenshot": o.screenshot = true
        case "--help", "-h": print(usage); exit(0)
        default:
            if a.hasPrefix("--task=") { o.task = String(a.dropFirst(7)) }
            else if a.hasPrefix("--agent-path=") { o.agentPath = String(a.dropFirst(13)) }
            else { fail("unknown argument \(a)") }
        }
        i += 1
    }
    #if !os(macOS)
    o.sim = true
    #endif
    return o
}

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("skydive: \(msg)\n\n\(usage)\n".utf8))
    exit(2)
}

// MARK: - Console styling

let useColor = isatty(STDOUT_FILENO) != 0 && ProcessInfo.processInfo.environment["NO_COLOR"] == nil
func c(_ code: String, _ s: String) -> String { useColor ? "\u{1B}[\(code)m\(s)\u{1B}[0m" : s }
func dim(_ s: String) -> String { c("2", s) }
func bold(_ s: String) -> String { c("1", s) }
func green(_ s: String) -> String { c("32", s) }
func red(_ s: String) -> String { c("31", s) }
func yellow(_ s: String) -> String { c("33", s) }
func cyan(_ s: String) -> String { c("36", s) }
func ts(_ ms: UInt64) -> String {
    let s = String(ms)
    return dim("[" + String(repeating: " ", count: max(0, 6 - s.count)) + s + " ms]")
}

let printLock = NSLock()
func out(_ s: String) {
    printLock.lock(); defer { printLock.unlock() }
    print(s)
    fflush(stdout)
}

/// Blocking y/N prompt on the terminal (stdin is ours; the agent has its own pipe).
func askYesNo(_ prompt: String) -> Bool {
    printLock.lock()
    print(prompt, terminator: "")
    fflush(stdout)
    printLock.unlock()
    let answer = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
    if isatty(STDIN_FILENO) == 0 { out(answer) } // echo piped answers so the transcript stays readable
    return answer == "y" || answer == "yes"
}

// MARK: - Agent path

func resolveAgentPath(_ explicit: String?) -> URL? {
    let fm = FileManager.default
    if let p = explicit { return URL(fileURLWithPath: p) }
    if let p = ProcessInfo.processInfo.environment["SKYDIVE_AGENT_PATH"], !p.isEmpty {
        return URL(fileURLWithPath: p)
    }
    // <package dir>/../core/target/debug/skydive-agent; package dir derived from this source file.
    let packageDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    var candidates = [packageDir.appendingPathComponent("../core/target/debug/skydive-agent").standardized]
    let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
    candidates.append(cwd.appendingPathComponent("../core/target/debug/skydive-agent").standardized)
    for c in candidates where fm.isExecutableFile(atPath: c.path) { return c }
    for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
        let p = URL(fileURLWithPath: String(dir)).appendingPathComponent("skydive-agent")
        if fm.isExecutableFile(atPath: p.path) { return p }
    }
    return nil
}

// MARK: - Main

@main
struct SkydiveCLI {
    static func main() async {
        let opts = parseArgs(CommandLine.arguments)
        guard let task = opts.task, !task.isEmpty else { fail("--task is required") }
        guard let agentURL = resolveAgentPath(opts.agentPath) else {
            fail("skydive-agent not found (build core/ with `cargo build`, or pass --agent-path / SKYDIVE_AGENT_PATH)")
        }

        // Desktop
        let desktop: Desktop
        let sim: SimulatedDesktop?
        if opts.sim {
            let s = SimulatedDesktop()
            desktop = s; sim = s
        } else {
            #if os(macOS)
            if !AXDesktop.isTrusted(prompt: true) {
                FileHandle.standardError.write(Data((AXDesktop.permissionHelp + "\n").utf8))
                exit(1)
            }
            desktop = AXDesktop(screenshots: opts.screenshot)
            sim = nil
            #else
            fail("the real desktop is only available on macOS; use --sim")
            #endif
        }

        let config = LLMConfig.resolve()
        out(bold("open-skydive") + dim("  task: ") + task)
        out(dim("  desktop: \(opts.sim ? "simulated Notes" : "macOS accessibility")  agent: \(agentURL.path)"))
        out(dim("  api key: \(config.apiKeySource.map { "from \($0)" } ?? "not set (fine for mock-llm)")"))

        let bridge = AgentBridge(
            executableURL: agentURL,
            environment: config.childEnvironment(),
            onStderr: { line in out(dim("  agent| \(line)")) },
            onBadLine: { line in out(yellow("  ? unparsed agent line: \(line.prefix(200))")) })
        do { try bridge.start() } catch { fail("\(error)") }

        let autoYes = opts.yes
        let confirm: Session.ConfirmHandler = { action, reason in
            if autoYes {
                out(yellow("  ! auto-approved (--yes): \(action.compactDescription)  reason: \(reason)"))
                return true
            }
            return askYesNo(yellow("  ! confirm irreversible action: \(action.compactDescription)\n    reason: \(reason)\n    approve? [y/N] "))
        }

        let session = Session(transport: bridge, desktop: desktop, confirm: confirm) { ev in
            switch ev {
            case .ready(let model, let baseURL):
                out("\(ts(0)) \(cyan("ready")) model=\(model) base_url=\(baseURL)")
            case .observed(let seq, let app, let n, let at, let took):
                out("\(ts(at)) \(cyan("observe")) #\(seq) app=\(app) elements=\(n) \(dim("(\(took) ms)"))")
            case .actionExecuted(_, let step, let action, let outcome, let at, let took):
                let status = outcome.ok ? green("ok") : red("FAIL \(outcome.error ?? "")")
                out("\(ts(at)) \(bold("-> step \(step)")) \(action.compactDescription)  \(status) \(dim("(\(took) ms)"))")
            case .confirmRequested(let id, _, _):
                out(dim("         confirm_request \(id)"))
            case .confirmAnswered(let id, let approved):
                out("         confirm \(id): \(approved ? green("approved") : red("denied"))")
            case .metrics(let m):
                let first = m.firstActionMs.map { "\($0)" } ?? "-"
                out(dim("         metrics step=\(m.step) ttft=\(m.ttftMs)ms first_action=\(first)ms total=\(m.totalMs)ms actions=\(m.actions)"))
            case .log(let level, let message):
                let body = message.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: "\n                ")
                out(dim("         [\(level)] \(body)"))
            case .unknownMessage(let type):
                out(yellow("         (ignored unknown message type \(type))"))
            }
        }

        var exitCode: Int32 = 0
        do {
            let r = try await session.run(task: task)
            out("")
            out(bold("finished") + "  ok=\(r.ok ? green("true") : red("false"))  steps=\(r.steps)  actions=\(r.actionsExecuted) (failed \(r.actionsFailed))  wall=\(r.elapsedMs) ms")
            out("  summary: \(r.summary)")
            if !r.metrics.isEmpty {
                let ttfts = r.metrics.map(\.ttftMs)
                let firsts = r.metrics.compactMap(\.firstActionMs)
                let avgTTFT = ttfts.reduce(0, +) / UInt64(ttfts.count)
                let avgFirst = firsts.isEmpty ? "-" : String(firsts.reduce(0, +) / UInt64(firsts.count))
                out("  llm turns: \(r.metrics.count)  avg ttft: \(avgTTFT) ms  avg first action: \(avgFirst) ms")
            }
            if !r.ok { exitCode = 1 }
        } catch {
            out(red("error: \(error)"))
            exitCode = 1
        }
        if let sim {
            out("  final UI: " + (await sim.stateDescription()))
        }
        bridge.shutdown()
        exit(exitCode)
    }
}
