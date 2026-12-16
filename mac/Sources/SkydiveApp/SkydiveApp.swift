// Floating HUD for open-skydive (macOS only). On other platforms this target just prints a notice.
//
// Voice: click the mic button or press ⌥Space anywhere, say the command (Korean by default),
// and it runs when you stop talking (~1.2 s of silence). Speaking while a task runs sends the
// transcript as a mid-task correction (`interrupt`).
//
// Multi-turn: one skydive-agent process (and one Session) stays alive across commands, so the
// core remembers the conversation and follow-ups ("그다음 mac 폴더 열어줘") work. "New conversation"
// sends `reset`; Stop terminates the agent (the next command starts a fresh one); quitting shuts
// it down.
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
    @Published var correction = ""
    @Published var log: [String] = []
    @Published var running = false
    @Published var listening = false
    @Published var heard = ""
    @Published var status = ""

    private var bridge: AgentBridge?
    private var session: Session?
    private var runner: Task<Void, Never>?
    /// Bumped on every run / Stop so a finished old runner never clears the state of a newer one.
    private var runID = 0
    /// Speech end of the current command, for the "end of speech -> first action" measurement.
    private var runSpeechEnd: Date?
    private var firstActionSeen = false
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

    private static func writeLog(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let data = Data("\(stamp) \(line)\n".utf8)
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: logURL)
        }
    }

    // MARK: Startup

    func onLaunch() {
        append("open-skydive \(Bundle.main.bundleIdentifier ?? "(no bundle)")")
        refreshStatus(promptAX: true)
        append(status)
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
        let key = LLMConfig.resolve().apiKeySource ?? "missing"
        let tunnel = LLMTunnel.isNeeded() ? (LLMTunnel.isUp() ? "up" : "down") : "n/a"
        status = "Accessibility: \(ax ? "ok" : "NOT allowed")  ·  API key: \(key)  ·  tunnel: \(tunnel)  ·  speech: \(voice.supportsOnDevice ? "on-device" : "server") ko-KR"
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
            do {
                try voice.listen(onPartial: { text in
                    Task { @MainActor in self.heard = text }
                }, onFinal: { result in
                    Task { @MainActor in self.voiceFinished(result) }
                })
                listening = true
                NSSound(named: "Tink")?.play()
                append(running ? "listening (correction)..." : "listening...")
            } catch {
                append("voice: \(error)")
            }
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
        if running {
            correction = text
            sendCorrection()
        } else {
            task = text
            self.speechEnd = speechEnd
            run()
        }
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

    func run() {
        guard !running, !task.isEmpty else { return }
        guard AXDesktop.isTrusted(prompt: true) else {
            append(AXDesktop.permissionHelp)
            return
        }
        guard let agent = AgentLocator.find() else {
            append("skydive-agent not found: set SKYDIVE_AGENT_PATH or build core/")
            return
        }
        running = true
        let tunnel = LLMTunnel.ensure()
        append(tunnel.message)
        refreshStatus()
        guard tunnel.ok else { running = false; finishIfAsked(); return }

        // Act on the app the user was in, not on this HUD.
        let me = ProcessInfo.processInfo.processIdentifier
        if let app = targetApp, !app.isTerminated, NSWorkspace.shared.frontmostApplication?.processIdentifier == me {
            app.activate()
            append("target app: \(app.localizedName ?? "?")")
        }

        guard let session = ensureSession(agent: agent) else {
            running = false
            finishIfAsked()
            return
        }
        runSpeechEnd = speechEnd
        speechEnd = nil
        firstActionSeen = false
        runID += 1
        let myRun = runID
        let taskText = task
        append("task: \(taskText)")
        runner = Task { [weak self] in
            var agentGone = false
            do {
                let r = try await session.run(task: taskText)
                self?.post("finished ok=\(r.ok): \(r.summary) (\(r.elapsedMs) ms)")
            } catch is CancellationError {
                // Stop was pressed; stop() already logged it.
            } catch {
                // After Stop the agent is killed on purpose: its broken pipe is not news.
                if !Task.isCancelled { self?.post("error: \(error)") }
                if case SessionError.agentExited = error { agentGone = true }
            }
            await MainActor.run {
                guard let self, self.runID == myRun else { return }
                if agentGone { self.dropAgent() }
                self.running = false
                self.finishIfAsked()
            }
        }
    }

    /// The long-lived agent + session; created on the first command and again after the agent died
    /// or was stopped. Keeping it alive is what gives the core its conversation memory.
    private func ensureSession(agent: URL) -> Session? {
        if let session, let bridge, bridge.isRunning { return session }
        dropAgent()
        let config = LLMConfig.resolve()
        let keySource = config.apiKeySource ?? "none"
        let bridge = AgentBridge(executableURL: agent,
                                 environment: config.childEnvironment(),
                                 onStderr: { [weak self] in self?.post("agent| \($0)") })
        let confirm: Session.ConfirmHandler = { action, reason in
            await MainActor.run {
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "Allow irreversible action?"
                alert.informativeText = "\(action.compactDescription)\n\n\(reason)"
                alert.addButton(withTitle: "Allow")
                alert.addButton(withTitle: "Deny")
                return alert.runModal() == .alertFirstButtonReturn
            }
        }
        let session = Session(transport: bridge, desktop: AXDesktop(), confirm: confirm) { [weak self] ev in
            switch ev {
            case .observed(let seq, let app, let n, let at, _):
                self?.post("[\(at) ms] observe #\(seq) \(app) (\(n) elements)")
            case .actionExecuted(_, let step, let action, let outcome, let at, _):
                let now = Date()
                let line = "[\(at) ms] step \(step): \(action.compactDescription) \(outcome.ok ? "ok" : "FAIL \(outcome.error ?? "")")"
                guard let model = self else { return }
                Task { @MainActor in
                    if !model.firstActionSeen {
                        model.firstActionSeen = true
                        if let end = model.runSpeechEnd {
                            model.append("end of speech -> first action: \(Int(now.timeIntervalSince(end) * 1000)) ms")
                        }
                    }
                    model.append(line)
                }
            case .metrics(let m):
                self?.post("  ttft \(m.ttftMs) ms, first action \(m.firstActionMs.map(String.init) ?? "-") ms, total \(m.totalMs) ms")
            case .log(let level, let message) where level != "debug": self?.post("  \(message)")
            case .ready(let model, _): self?.post("ready (\(model), key: \(keySource))")
            default: break
            }
        }
        do {
            try bridge.start()
        } catch {
            append("\(error)")
            return nil
        }
        append("agent started (pid \(bridge.processIdentifier)) — new conversation")
        self.bridge = bridge
        self.session = session
        return session
    }

    /// Forgets the agent without waiting (used when it died or before replacing it).
    private func dropAgent() {
        bridge?.terminate()
        bridge = nil
        session = nil
    }

    /// Clean shutdown, e.g. on app quit.
    func shutdownAgent() {
        runner?.cancel()
        bridge?.shutdown(timeout: 1)
        bridge = nil
        session = nil
    }

    /// Makes the core forget the conversation; the next command starts fresh.
    func newConversation() {
        guard !running else { return }
        if let session, let bridge, bridge.isRunning {
            do { try session.reset() } catch { append("reset failed: \(error)"); return }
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

    /// Stop = terminate the agent; the next command starts a new agent (and a new conversation).
    func stop() {
        runID += 1
        runner?.cancel()
        dropAgent()
        running = false
        append("stopped (agent terminated; the next command starts a new conversation)")
    }

    func sendCorrection() {
        guard running, !correction.isEmpty, let session else { return }
        do {
            try session.interrupt(correction)
            append("interrupt: \(correction)")
            correction = ""
        } catch {
            append("interrupt failed: \(error)")
        }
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
                TextField("Task, e.g. TextEdit 새 문서에 '안녕' 이라고 써줘", text: $model.task)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.run() }
                if model.running {
                    Button("Stop") { model.stop() }.keyboardShortcut(".", modifiers: .command)
                } else {
                    Button("Run") { model.run() }.keyboardShortcut(.return, modifiers: .command)
                        .disabled(model.task.isEmpty)
                }
            }
            if model.listening || !model.heard.isEmpty {
                Text(model.listening ? "🎙 \(model.heard.isEmpty ? "듣고 있어요…" : model.heard)" : "heard: \(model.heard)")
                    .font(.callout)
                    .foregroundColor(model.listening ? .red : .secondary)
                    .lineLimit(2)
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
                TextField("Correction (interrupt) — or just speak while it runs", text: $model.correction)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.sendCorrection() }
                Button("Send") { model.sendCorrection() }.disabled(!model.running)
            }
            HStack {
                Text(model.status).font(.caption2).foregroundColor(.secondary)
                Spacer()
                Button("New conversation") { model.newConversation() }
                    .disabled(model.running)
                    .help("Forget earlier commands (sends reset to the agent)")
            }
        }
        .padding(12)
        .frame(minWidth: 520, minHeight: 300)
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
