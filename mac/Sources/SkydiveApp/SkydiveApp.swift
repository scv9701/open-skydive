// Floating HUD for open-skydive (macOS only). On other platforms this target just prints a notice.
//
// Live mode (docs/LIVE.md, protocol v0.3): one skydive-agent process and one LiveSession stay
// alive for the whole app session. Every command is an `utterance`; the core keeps a single
// timeline, so follow-ups ("그다음 mac 폴더 열어줘") work and a new command while the agent acts
// simply re-plans (that is the interrupt).
//
// Voice: click the mic button or press ⌥Space anywhere and speak (Korean by default). The first
// partial transcript is sent at once as `utterance{final:false}` so the core can prefill the
// screen while you are still talking; the full transcript follows as `final:true` when you stop
// (~1.2 s of silence). Typed commands are sent as `final:true`.
//
// Taking back control: Stop, or simply moving the mouse / typing in another app while the agent
// acts, sends `user_activity`; the agent pauses but keeps its context. "New conversation" sends
// `reset`. Quitting shuts the agent down.
//
// Screen watching (optional, needs Screen Recording): a 4 fps capture of the main display gives
// observations their changed regions and lets the host wait until a page has settled.
//
// Launch arguments (for testing the bundled app with `open -a ... --args ...`):
//   --task TEXT        run this task right away
//   --voice-file PATH  transcribe this audio file and run it as the task
//   --quit-when-done   quit after that task finishes
// A task from launch arguments only runs after the user confirms it in an alert.
// Everything shown in the log is also appended to ~/Library/Logs/OpenSkydive.log.
#if os(macOS)
import AppKit
import Carbon.HIToolbox
import SwiftUI
import SkydiveKit
import SkydiveMac

@MainActor
final class HUDModel: ObservableObject {
    @Published var task = ""
    @Published var log: [String] = []
    /// The core's live state: idle · acting · paused.
    @Published var liveState = "idle"
    @Published var listening = false
    @Published var heard = ""
    @Published var status = ""
    @Published var screenWatching = false

    var acting: Bool { liveState == "acting" }

    private var bridge: AgentBridge?
    private var live: LiveSession?
    /// One desktop for the app's lifetime, so element ids stay stable across agent restarts too.
    /// The app trusts only its own defaults, not its environment (see `AgentLocator`).
    private static let appEnvironment: [String: String] = [:]
    private let desktop = AXDesktop(screenshots: UserDefaults.standard.bool(forKey: "SendScreenshot"))
    private var watcher: ScreenWatcher?
    private var inputMonitor: InputMonitor?
    private let confirmDialog = ConfirmDialog()
    /// Speech end of the current command, for the "end of speech -> first action" measurement.
    private var runSpeechEnd: Date?
    private var firstActionSeen = true
    /// Whether this utterance's `final:false` warm-up was already sent (once per utterance).
    private var partialSent = false
    private let voice = VoiceInput()
    private var voiceReady = false
    /// The app the user was working in before the HUD came to the front; tasks act on it.
    private var targetApp: NSRunningApplication?
    private var speechEnd: Date?
    private var quitWhenDone = false
    private static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/OpenSkydive.log")

    init() {
        let me = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != me {
            targetApp = front
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != me else { return }
            MainActor.assumeIsolated { self?.targetApp = app }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdownAgent() }
        }
    }

    func append(_ line: String) {
        log.append(line)
        if log.count > 500 { log.removeFirst(log.count - 500) }
        Self.writeLog(line)
    }

    nonisolated func post(_ line: String) {
        Task { @MainActor in self.append(line) }
    }

    /// The log file keeps timings and outcomes, not what was typed: text the agent types can be a
    /// password or a private message. Owner-only, rotated at 5 MB (one previous file kept).
    private static func writeLog(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let data = Data("\(stamp) \(redactTyped(line))\n".utf8)
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: logURL.path))?[.size] as? Int, size > 5_000_000 {
            let old = logURL.appendingPathExtension("1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: logURL, to: old)
        }
        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logURL.path)
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        }
    }

    /// How an action appears in the log: typed text only as its length (it can be a password).
    nonisolated static func loggable(_ action: Action) -> String {
        if case .typeText(let t) = action.kind { return "type (\(t.count) chars)" }
        return action.compactDescription
    }

    /// Backstop for any other line that quotes typed text: `type "secret"` -> `type (6 chars)`. Greedy to the line's last quote: typed text is not
    /// escaped in log lines, so a quote inside it must not end the match early.
    static func redactTyped(_ line: String) -> String {
        guard let re = try? NSRegularExpression(pattern: #"type "(.*)""#, options: .dotMatchesLineSeparators)
        else { return line }
        var out = line
        for m in re.matches(in: line, range: NSRange(line.startIndex..., in: line)).reversed() {
            guard let whole = Range(m.range, in: line), let body = Range(m.range(at: 1), in: line) else { continue }
            out.replaceSubrange(whole, with: "type (\(line[body].count) chars)")
        }
        return out
    }

    // MARK: Startup

    func onLaunch() {
        append("open-skydive \(Bundle.main.bundleIdentifier ?? "(no bundle)") — live mode")
        refreshStatus(promptAX: true)
        append(status)
        startInputMonitor()
        Task { await startScreenWatching() }
        let args = CommandLine.arguments
        func arg(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        quitWhenDone = args.contains("--quit-when-done")
        if let path = arg("--voice-file") {
            Task { await self.runVoiceFile(path) }
        } else if let t = arg("--task") {
            task = t
            if confirmLaunchTask(t) { run() } else { append("launch task not confirmed; press Run to start it") }
        }
    }

    func refreshStatus(promptAX: Bool = false) {
        let ax = AXDesktop.isTrusted(prompt: promptAX)
        let llm = LLMConfig.resolve(environment: Self.appEnvironment)
        let key = llm.apiKeySource ?? "missing"
        let endpoint = URL(string: llm.baseURL ?? "http://127.0.0.1:30590/v1").map { "\($0.host ?? "?"):\($0.port.map(String.init) ?? "")" } ?? "?"
        let tunnel = LLMTunnel.configured(environment: Self.appEnvironment).map { LLMTunnel.isNeeded(environment: Self.appEnvironment) ? (LLMTunnel.isUp(port: $0.localPort) ? "up" : "down") : "n/a" } ?? "n/a"
        let screen = screenWatching ? "watching" : (ScreenWatcher.hasPermission ? "off" : "not allowed?")
        status = "Accessibility: \(ax ? "ok" : "NOT allowed")  ·  LLM: \(endpoint)  ·  API key: \(key)  ·  tunnel: \(tunnel)  ·  screen: \(screen)  ·  speech: \(voice.supportsOnDevice ? "on-device" : "server") ko-KR"
    }

    // MARK: Perception

    /// Starts the screen watcher if Screen Recording is already allowed. Never prompts: the
    /// system dialog only comes from the explicit "Enable screen watching" button.
    func startScreenWatching(probe: Bool = false) async {
        guard !screenWatching, probe || ScreenWatcher.hasPermission else { refreshStatus(); return }
        let w = watcher ?? ScreenWatcher()
        watcher = w
        if await w.start(probe: probe) {
            desktop.watcher = w
            screenWatching = true
            append("screen watching on (\(w.fps) fps, changed regions + settle)")
        } else if probe {
            append("Screen Recording is not allowed yet (\(w.error ?? "capture failed")): System Settings > Privacy & Security > Screen Recording, enable Open Skydive, then press this button again")
        } else {
            append("screen watching failed: \(w.error ?? "unknown error")")
        }
        refreshStatus()
    }

    /// The "Enable screen watching" button: asks for Screen Recording if the preflight says it is
    /// missing, then tries to capture anyway (the preflight can be stale on recent macOS).
    func enableScreenWatching() {
        if !ScreenWatcher.hasPermission { ScreenWatcher.requestPermission() }
        Task { await startScreenWatching(probe: true) }
    }

    /// Real mouse/keyboard use in other apps while the agent acts takes control back.
    private func startInputMonitor() {
        let monitor = InputMonitor { [weak self] kind in
            MainActor.assumeIsolated { self?.userTookOver(kind) }
        }
        monitor.start()
        inputMonitor = monitor
    }

    private func userTookOver(_ kind: String) {
        // The session's state is updated by the pump the moment the core reports it; the
        // published `liveState` follows a main-queue hop later.
        guard let live, live.state == "acting", !live.userHasControl else { return }
        do {
            try live.userActivity(kind)
            append("user took over (\(kind)) — pausing the agent")
        } catch {
            append("user_activity failed: \(error)")
        }
    }

    // MARK: Voice

    private func ensureVoice() async -> Bool {
        if voiceReady { return true }
        do {
            try await VoiceInput.requestAuthorization()
            voiceReady = true
            return true
        } catch {
            append("voice: \(error)")
            return false
        }
    }

    func toggleListening() {
        if listening { voice.stop(); return }
        Task {
            guard await ensureVoice() else { return }
            heard = ""
            partialSent = false
            do {
                try voice.listen(onPartial: { text in
                    Task { @MainActor in self.heardPartial(text) }
                }, onFinal: { result in
                    Task { @MainActor in self.voiceFinished(result) }
                })
                listening = true
                NSSound(named: "Tink")?.play()
                append(acting ? "listening (a new command re-plans the current one)..." : "listening...")
            } catch {
                append("voice: \(error)")
            }
        }
    }

    /// First words of an utterance: let the core start observing and prefilling now.
    private func heardPartial(_ text: String) {
        heard = text
        guard !partialSent else { return }
        partialSent = true
        guard let live = prepareLive() else { return }
        do {
            try live.say(text, final: false)
            append("speech started: warm-up sent")
        } catch {
            append("utterance failed: \(error)")
        }
    }

    private func voiceFinished(_ result: Result<String, Error>) {
        listening = false
        switch result {
        case .failure(let e):
            append("voice: \(e)")
        case .success(let text):
            let end = voice.lastSpeechAt ?? Date()
            append("heard: \(text)  (final \(Int(Date().timeIntervalSince(end) * 1000)) ms after last word)")
            handleSpoken(text, speechEnd: end)
        }
    }

    private func handleSpoken(_ text: String, speechEnd: Date) {
        heard = text
        task = text
        self.speechEnd = speechEnd
        run()
    }

    func runVoiceFile(_ path: String) async {
        do {
            try await VoiceInput.requestSpeechAuthorization()
            let t0 = Date()
            let text = try await voice.transcribe(file: URL(fileURLWithPath: path))
            append("heard (file): \(text)  (\(Int(Date().timeIntervalSince(t0) * 1000)) ms to transcribe)")
            guard confirmLaunchTask(text) else {
                task = text
                append("launch task not confirmed; press Run to start it")
                return
            }
            handleSpoken(text, speechEnd: Date())
        } catch {
            append("voice file: \(error)")
            if quitWhenDone { NSApp.terminate(nil) }
        }
    }

    /// Tasks that arrive through launch arguments could come from any local process; since this
    /// app holds Accessibility permission, a person must confirm them before anything runs.
    private func confirmLaunchTask(_ text: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Run this task?"
        alert.informativeText = "Open Skydive was launched with a task:\n\n\(text)"
        alert.addButton(withTitle: "Run")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: Run

    /// Sends the command in the text field as a final utterance. While the agent acts this is
    /// the correction: the core cancels its stream and re-plans with the new words.
    func run() {
        let text = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard let live = prepareLive() else { finishIfAsked(); return }

        // Act on the app the user was in, not on this HUD.
        let me = ProcessInfo.processInfo.processIdentifier
        if let app = targetApp, !app.isTerminated, NSWorkspace.shared.frontmostApplication?.processIdentifier == me {
            app.activate()
            append("target app: \(app.localizedName ?? "?")")
        }

        runSpeechEnd = speechEnd
        speechEnd = nil
        firstActionSeen = false
        append("say: \(text)")
        do {
            try live.say(text, final: true)
            task = ""
        } catch {
            append("utterance failed: \(error)")
            dropAgent()
        }
    }

    /// Checks permissions and the tunnel, then returns the live session, starting the agent if
    /// it is not running. Nil (with the reason logged) if something is missing.
    private func prepareLive() -> LiveSession? {
        if let live, let bridge, bridge.isRunning, live.isRunning { return live }
        guard AXDesktop.isTrusted(prompt: true) else {
            append(AXDesktop.permissionHelp)
            return nil
        }
        guard let agent = AgentLocator.find() else {
            append(AgentLocator.runningInAppBundle ? "skydive-agent is missing from the app bundle: rebuild with scripts/build-app.sh" : "skydive-agent not found: set SKYDIVE_AGENT_PATH or build core/")
            return nil
        }
        let tunnel = LLMTunnel.ensure(environment: Self.appEnvironment)
        append(tunnel.message)
        refreshStatus()
        guard tunnel.ok else { return nil }
        return startAgent(agent)
    }

    /// The long-lived agent + live session. Keeping it alive is what gives the core its timeline.
    private func startAgent(_ agent: URL) -> LiveSession? {
        dropAgent()
        var config = LLMConfig.resolve(environment: Self.appEnvironment)
        // Crops of changed regions only reach the model when screenshots are on.
        if UserDefaults.standard.bool(forKey: "SendScreenshot") { config.sendScreenshot = true }
        let keySource = config.apiKeySource ?? "none"
        let bridge = AgentBridge(executableURL: agent,
                                 environment: config.childEnvironment(),
                                 onStderr: { [weak self] in self?.post("agent| \($0)") })
        let dialog = confirmDialog
        let confirm: LiveSession.ConfirmHandler = { action, reason in
            // Withdrawn before the alert came up: do not show it at all.
            await MainActor.run { Task.isCancelled ? false : dialog.ask(action: action, reason: reason) }
        }
        let live = LiveSession(transport: bridge, desktop: desktop, confirm: confirm) { [weak self] ev in
            if case .confirmWithdrawn = ev { dialog.withdraw() }
            self?.handle(ev, keySource: keySource)
        }
        do {
            try bridge.start()
        } catch {
            append("\(error)")
            return nil
        }
        live.start()
        append("agent started (pid \(bridge.processIdentifier)) — new conversation")
        self.bridge = bridge
        self.live = live
        return live
    }

    /// Renders live-session events. Called on the session's pump task, so it hops to main.
    nonisolated private func handle(_ ev: LiveEvent, keySource: String) {
        switch ev {
        case .state(let s):
            Task { @MainActor in
                guard s != self.liveState else { return }
                self.liveState = s
                self.append("state: \(s)")
            }
        case .observed(let seq, let app, let n, let regions, let settled, let at, _):
            var line = "[\(at) ms] observe #\(seq) \(app) (\(n) elements)"
            if let settled { line += ", settled_ms \(settled)" }
            if let regions { line += ", \(regions) changed region\(regions == 1 ? "" : "s")" }
            post(line)
        case .actionExecuted(_, let step, let action, let outcome, let at, _):
            let now = Date()
            let line = "[\(at) ms] step \(step): \(Self.loggable(action)) \(outcome.ok ? "ok" : "FAIL \(outcome.error ?? "")")"
            Task { @MainActor in
                if !self.firstActionSeen {
                    self.firstActionSeen = true
                    if let end = self.runSpeechEnd {
                        self.append("end of speech -> first action: \(Int(now.timeIntervalSince(end) * 1000)) ms")
                    }
                }
                self.append(line)
            }
        case .confirmWithdrawn(let id):
            post("confirm \(id) withdrawn (the agent no longer waits for it)")
        case .actionDropped(_, let step, let action, let reason):
            post("step \(step): \(Self.loggable(action)) DROPPED (\(reason))")
        case .metrics(let m):
            post("  ttft \(m.ttftMs) ms, first action \(m.firstActionMs.map(String.init) ?? "-") ms, total \(m.totalMs) ms")
        case .log(let level, let message) where level != "debug":
            post("  \(message)")
        case .ready(let model, _):
            post("ready (\(model), key: \(keySource))")
        case .finished(let summary, let steps, let ok):
            Task { @MainActor in
                self.append("finished ok=\(ok): \(summary) (\(steps) steps)")
                self.finishIfAsked()
            }
        case .error(let message):
            post("error: \(message)")
        case .agentExited:
            Task { @MainActor in
                self.append("agent exited (the next command starts a new one)")
                self.dropAgent()
                self.finishIfAsked()
            }
        default:
            break
        }
    }

    /// Forgets the agent without waiting (used when it died or before replacing it).
    private func dropAgent() {
        live?.stop()
        bridge?.terminate()
        bridge = nil
        live = nil
        liveState = "idle"
    }

    /// Clean shutdown, e.g. on app quit.
    func shutdownAgent() {
        live?.stop()
        bridge?.shutdown(timeout: 1)
        bridge = nil
        live = nil
        inputMonitor?.stop()
        watcher?.stop()
    }

    /// Makes the core forget the timeline; the next command starts fresh.
    func newConversation() {
        guard !acting else { return }
        if let live, let bridge, bridge.isRunning {
            do { try live.reset() } catch { append("reset failed: \(error)"); return }
        }
        log.removeAll()
        heard = ""
        task = ""
        append("— new conversation —")
    }

    private func finishIfAsked() {
        guard quitWhenDone else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
    }

    /// Stop = pause the agent (`user_activity` "stop"). The agent and its context stay alive, so
    /// the next command can refer to what happened before.
    func stop() {
        guard let live else { return }
        do {
            try live.userActivity("stop")
            append("stopped (agent paused; context kept)")
        } catch {
            append("stop failed: \(error)")
            dropAgent()
        }
    }
}

// MARK: - Confirm dialog

/// The "Allow irreversible action?" alert, which the live session can withdraw while it is open
/// (the user took over, re-planned, or the core stopped acting): an answer given after that
/// must not be possible, so the dialog is closed instead of left to be clicked.
final class ConfirmDialog: @unchecked Sendable {
    private let lock = NSLock()
    private var window: NSWindow?

    @MainActor
    func ask(action: Action, reason: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Allow irreversible action?"
        alert.informativeText = "\(action.compactDescription)\n\n\(reason)"
        // Deny is the default (Return/Escape): a keystroke meant for another app must never
        // approve an irreversible action.
        alert.addButton(withTitle: "Deny")
        alert.addButton(withTitle: "Allow")
        alert.buttons.last?.keyEquivalent = ""
        lock.withLock { window = alert.window }
        defer { lock.withLock { window = nil } }
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Aborts the open alert (its `ask` returns false). Callable from any thread. `runModal`
    /// runs inside a main-queue job, which blocks other main-queue/main-actor work until it
    /// returns, so the abort goes through the run loop in common modes, which the modal loop
    /// does service.
    func withdraw() {
        let main = CFRunLoopGetMain()
        CFRunLoopPerformBlock(main, CFRunLoopMode.commonModes.rawValue) { [self] in
            MainActor.assumeIsolated {
                guard let w = lock.withLock({ window }), NSApp.modalWindow === w else { return }
                NSApp.abortModal()
            }
        }
        CFRunLoopWakeUp(main)
    }
}

// MARK: - Global hotkey (⌥Space), Carbon: needs no extra permission

final class HotKey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private static var action: (() -> Void)?

    init(keyCode: UInt32 = UInt32(kVK_Space), modifiers: UInt32 = UInt32(optionKey), action: @escaping () -> Void) {
        HotKey.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { HotKey.action?() }
            return noErr
        }, 1, &spec, nil, &handler)
        let id = EventHotKeyID(signature: OSType(0x534B5944), id: 1) // 'SKYD'
        RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref)
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }
}


// MARK: - View

struct HUDView: View {
    @ObservedObject var model: HUDModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    model.toggleListening()
                } label: {
                    Image(systemName: model.listening ? "mic.fill" : "mic")
                        .foregroundColor(model.listening ? .red : .primary)
                        .frame(width: 18)
                }
                .help("Speak a command (⌥Space)")
                TextField(model.acting ? "Correction — or just speak" : "Task, e.g. TextEdit 새 문서에 '안녕' 이라고 써줘",
                          text: $model.task)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.run() }
                Button(model.acting ? "Send" : "Run") { model.run() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.task.isEmpty)
                    .help(model.acting ? "Re-plan the current command with this text" : "Run this command")
                if model.acting {
                    Button("Stop") { model.stop() }.keyboardShortcut(".", modifiers: .command)
                        .help("Pause the agent; it keeps the conversation (moving the mouse does the same)")
                }
            }
            HStack(spacing: 6) {
                Circle().fill(stateColor).frame(width: 8, height: 8)
                Text(model.liveState).font(.caption.monospaced())
                if model.listening || !model.heard.isEmpty {
                    Text(model.listening ? "🎙 \(model.heard.isEmpty ? "듣고 있어요…" : model.heard)" : "heard: \(model.heard)")
                        .font(.callout)
                        .foregroundColor(model.listening ? .red : .secondary)
                        .lineLimit(2)
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(model.log.enumerated()), id: \.offset) { i, line in
                            Text(line).font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled).id(i)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.log.count) { n in
                    if n > 0 { proxy.scrollTo(n - 1, anchor: .bottom) }
                }
            }
            .frame(minHeight: 160)
            HStack {
                Text(model.status).font(.caption2).foregroundColor(.secondary)
                Spacer()
                if !model.screenWatching {
                    Button("Enable screen watching") { model.enableScreenWatching() }
                        .help("Asks for Screen Recording: lets observations carry changed regions and wait for pages to settle")
                }
                Button("New conversation") { model.newConversation() }
                    .disabled(model.acting)
                    .help("Forget earlier commands (sends reset to the agent)")
            }
        }
        .padding(12)
        .frame(minWidth: 520, minHeight: 300)
    }

    private var stateColor: Color {
        switch model.liveState {
        case "acting": return .green
        case "paused": return .orange
        default: return .secondary
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct SkydiveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = HUDModel()
    @State private var hotKey: HotKey?

    var body: some Scene {
        WindowGroup("open-skydive") {
            HUDView(model: model)
                .onAppear {
                    NSApp.setActivationPolicy(.regular)
                    for w in NSApp.windows { w.level = .floating }
                    if hotKey == nil { hotKey = HotKey { model.toggleListening() } }
                    model.onLaunch()
                }
        }
    }
}
#else
@main
enum SkydiveAppUnsupported {
    static func main() {
        print("SkydiveApp is macOS-only. Use `swift run skydive --sim --task ...` on this platform.")
    }
}
#endif
