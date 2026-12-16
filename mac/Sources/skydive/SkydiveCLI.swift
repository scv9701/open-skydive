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
    /// Run in order on the same agent process (multi-turn follow-ups).
    var tasks: [String] = []
    var interactive = false
    var sim = false
    var yes = false
    var agentPath: String?
    var screenshot = false
    var voice = false
    var voiceFile: String?
    var locale = "ko-KR"
    /// Print what the agent would see of the frontmost app (JSON) and exit.
    var observe = false
}

let usage = """
usage: skydive (--task "..." [--task "..."]... | --voice | --voice-file PATH | --interactive)
               [--sim] [--yes] [--agent-path PATH] [--screenshot]

  --task TEXT        what to do; repeat for follow-ups, run in order in one conversation
  --interactive, -i  after the --task(s), read more commands from stdin, one per line, in the
                     same conversation (empty line or EOF ends; `/reset` forgets the conversation)
  --voice            (macOS) listen on the microphone once and run what was said
  --voice-file PATH  (macOS) transcribe an audio file and run it (testing)
  --locale ID        speech locale (default ko-KR)
  --sim              use the simulated Notes desktop (default on non-macOS)
  --yes              auto-approve irreversible actions (otherwise prompt y/N)
  --agent-path PATH  skydive-agent binary (default: $SKYDIVE_AGENT_PATH,
                     ../core/target/debug/skydive-agent, then PATH)
  --observe          (macOS) print the observation of the frontmost app as JSON and exit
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
        case "--task", "-t": o.tasks.append(value())
        case "--interactive", "-i": o.interactive = true
        case "--sim": o.sim = true
        case "--yes", "-y": o.yes = true
        case "--agent-path": o.agentPath = value()
        case "--screenshot": o.screenshot = true
        case "--voice": o.voice = true
        case "--voice-file": o.voiceFile = value()
        case "--locale": o.locale = value()
        case "--observe": o.observe = true
        case "--help", "-h": print(usage); exit(0)
        default:
            if a.hasPrefix("--task=") { o.tasks.append(String(a.dropFirst(7))) }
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

func resolveAgentPath(_ explicit: String?) -> URL? { AgentLocator.find(explicit: explicit) }

// MARK: - Main

@main
struct SkydiveCLI {
    static func main() async {
        let opts = parseArgs(CommandLine.arguments)
        #if os(macOS)
        if opts.observe {
            let obs = await AXDesktop(screenshots: false).observe()
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
            print(String(decoding: (try? enc.encode(HostMessage.observation(obs))) ?? Data(), as: UTF8.self))
            exit(0)
        }
        #endif
        var speechEnd: Date?
        var tasks = opts.tasks.filter { !$0.isEmpty }
        #if os(macOS)
        if opts.voice || opts.voiceFile != nil {
            do {
                let (spoken, end) = try await voiceTask(opts)
                speechEnd = end
                tasks.insert(spoken, at: 0) // first, so "end of speech -> first action" is measured on it
            } catch {
                out(red("voice: \(error)"))
                exit(1)
            }
        }
        #endif
        guard !tasks.isEmpty || opts.interactive else {
            fail("--task (or --voice / --voice-file / --interactive) is required")
        }
        let speechEndAt = speechEnd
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
        out(bold("open-skydive") + dim("  tasks: \(tasks.count)\(opts.interactive ? " + interactive" : "")"))
        out(dim("  desktop: \(opts.sim ? "simulated (Notes + Browser)" : "macOS accessibility")  agent: \(agentURL.path)"))
        out(dim("  api key: \(config.apiKeySource.map { "from \($0)" } ?? "not set (fine for mock-llm)")"))

        // One agent process for every task: the core keeps the conversation per process.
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

        let firstActionLogged = OnceFlag()
        let session = Session(transport: bridge, desktop: desktop, confirm: confirm) { ev in
            switch ev {
            case .ready(let model, let baseURL):
                out("\(ts(0)) \(cyan("ready")) model=\(model) base_url=\(baseURL)")
            case .observed(let seq, let app, let n, let at, let took):
                out("\(ts(at)) \(cyan("observe")) #\(seq) app=\(app) elements=\(n) \(dim("(\(took) ms)"))")
            case .actionExecuted(_, let step, let action, let outcome, let at, let took):
                if let end = speechEndAt, firstActionLogged.set() {
                    out(cyan("         end of speech -> first action: \(Int(Date().timeIntervalSince(end) * 1000)) ms"))
                }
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
        var summaries: [String] = []
        var turn = 0

        /// Runs one task; returns false if the agent is gone and nothing more can run.
        func runOne(_ task: String) async -> Bool {
            turn += 1
            out("")
            out(bold("[\(turn)] task: ") + task)
            do {
                let r = try await session.run(task: task)
                out(bold("[\(turn)] finished") + "  ok=\(r.ok ? green("true") : red("false"))  steps=\(r.steps)  actions=\(r.actionsExecuted) (failed \(r.actionsFailed))  wall=\(r.elapsedMs) ms")
                out("  summary: \(r.summary)")
                if !r.metrics.isEmpty {
                    let ttfts = r.metrics.map(\.ttftMs)
                    let firsts = r.metrics.compactMap(\.firstActionMs)
                    let avgTTFT = ttfts.reduce(0, +) / UInt64(ttfts.count)
                    let avgFirst = firsts.isEmpty ? "-" : String(firsts.reduce(0, +) / UInt64(firsts.count))
                    out("  llm turns: \(r.metrics.count)  avg ttft: \(avgTTFT) ms  avg first action: \(avgFirst) ms")
                }
                if let sim { out(dim("  UI: " + (await sim.stateDescription()))) }
                summaries.append("[\(turn)] \(r.ok ? "ok    " : "FAILED") \(task) => \(r.summary)")
                if !r.ok { exitCode = 1 }
                return true
            } catch {
                out(red("error: \(error)"))
                summaries.append("[\(turn)] ERROR  \(task) => \(error)")
                exitCode = 1
                if case SessionError.agentExited = error { return false }
                return true
            }
        }

        var alive = true
        for task in tasks where alive {
            alive = await runOne(task)
        }
        if opts.interactive && alive {
            let tty = isatty(STDIN_FILENO) != 0
            out(dim("\n  interactive: one command per line, same conversation; /reset forgets it; empty line or EOF quits"))
            while alive {
                if tty { printLock.withLock { print(bold("> "), terminator: ""); fflush(stdout) } }
                guard let raw = readLine() else { break }
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty { break }
                if !tty { out(bold("> ") + line) }
                if line == "/reset" {
                    do { try session.reset(); out(dim("  conversation reset")) } catch { out(red("reset failed: \(error)")) }
                    continue
                }
                alive = await runOne(line)
            }
        }

        out("")
        out(bold("summary") + dim("  (\(summaries.count) task\(summaries.count == 1 ? "" : "s") on one agent process)"))
        for line in summaries { out("  " + line) }
        if let sim {
            out("  final UI: " + (await sim.stateDescription()))
        }
        bridge.shutdown()
        exit(exitCode)
    }
}

#if os(macOS)
/// Gets the task from the microphone or an audio file. Returns the text and when speech ended.
func voiceTask(_ opts: Options) async throws -> (String, Date) {
    let voice = VoiceInput(locale: Locale(identifier: opts.locale))
    if let path = opts.voiceFile {
        try await VoiceInput.requestSpeechAuthorization()
        out(dim("  voice: transcribing \(path) (\(opts.locale), on-device: \(voice.supportsOnDevice))"))
        let t0 = Date()
        let text = try await voice.transcribe(file: URL(fileURLWithPath: path))
        out(cyan("  heard: ") + text + dim("  (\(Int(Date().timeIntervalSince(t0) * 1000)) ms)"))
        return (text, Date())
    }
    try await VoiceInput.requestAuthorization()
    out(bold("  listening... ") + dim("(\(opts.locale), on-device: \(voice.supportsOnDevice); stops after \(voice.silenceTimeout)s of silence)"))
    let text: String = try await withCheckedThrowingContinuation { c in
        do {
            try voice.listen(onPartial: { partial in
                printLock.withLock { print("\r\u{1B}[2K  … \(partial)", terminator: ""); fflush(stdout) }
            }, onFinal: { c.resume(with: $0) })
        } catch { c.resume(throwing: error) }
    }
    let end = voice.lastSpeechAt ?? Date()
    out("\r\u{1B}[2K" + cyan("  heard: ") + text + dim("  (final \(Int(Date().timeIntervalSince(end) * 1000)) ms after last word)"))
    return (text, end)
}
#endif
