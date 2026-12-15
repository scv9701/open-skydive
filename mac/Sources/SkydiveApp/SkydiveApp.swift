// Floating HUD for open-skydive (macOS only). On other platforms this target just prints a notice.
#if os(macOS)
import AppKit
import SwiftUI
import SkydiveKit
import SkydiveMac

@MainActor
final class HUDModel: ObservableObject {
    @Published var task = ""
    @Published var correction = ""
    @Published var log: [String] = []
    @Published var running = false

    private var bridge: AgentBridge?
    private var session: Session?
    private var runner: Task<Void, Never>?

    func append(_ line: String) {
        log.append(line)
        if log.count > 500 { log.removeFirst(log.count - 500) }
    }

    nonisolated func post(_ line: String) {
        Task { @MainActor in self.append(line) }
    }

    func run() {
        guard !running, !task.isEmpty else { return }
        guard AXDesktop.isTrusted(prompt: true) else {
            append(AXDesktop.permissionHelp)
            return
        }
        guard let agent = Self.agentURL() else {
            append("skydive-agent not found: set SKYDIVE_AGENT_PATH or build core/")
            return
        }
        log.removeAll()
        running = true

        let bridge = AgentBridge(executableURL: agent,
                                 environment: LLMConfig.resolve().childEnvironment(),
                                 onStderr: { [weak self] in self?.post("agent| \($0)") })
        let confirm: Session.ConfirmHandler = { action, reason in
            await MainActor.run {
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
            case .actionExecuted(_, let step, let action, let outcome, let at, _):
                self?.post("[\(at) ms] step \(step): \(action.compactDescription) \(outcome.ok ? "ok" : "FAIL \(outcome.error ?? "")")")
            case .metrics(let m):
                self?.post("  ttft \(m.ttftMs) ms, first action \(m.firstActionMs.map(String.init) ?? "-") ms, total \(m.totalMs) ms")
            case .log(_, let message): self?.post("  \(message)")
            case .ready(let model, _): self?.post("ready (\(model))")
            default: break
            }
        }
        self.bridge = bridge
        self.session = session
        let taskText = task
        runner = Task { [weak self] in
            do {
                try bridge.start()
                let r = try await session.run(task: taskText)
                self?.post("finished ok=\(r.ok): \(r.summary) (\(r.elapsedMs) ms)")
            } catch {
                self?.post("error: \(error)")
            }
            bridge.shutdown()
            await MainActor.run { self?.running = false }
        }
    }

    func stop() {
        bridge?.terminate()
        runner?.cancel()
        running = false
        append("stopped")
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

    static func agentURL() -> URL? {
        if let p = ProcessInfo.processInfo.environment["SKYDIVE_AGENT_PATH"], !p.isEmpty {
            return URL(fileURLWithPath: p)
        }
        let packageDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dev = packageDir.appendingPathComponent("../core/target/debug/skydive-agent").standardized
        return FileManager.default.isExecutableFile(atPath: dev.path) ? dev : nil
    }
}

struct HUDView: View {
    @ObservedObject var model: HUDModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Task, e.g. write a note and save it", text: $model.task)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.run() }
                if model.running {
                    Button("Stop") { model.stop() }.keyboardShortcut(".", modifiers: .command)
                } else {
                    Button("Run") { model.run() }.keyboardShortcut(.return, modifiers: .command)
                        .disabled(model.task.isEmpty)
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
                TextField("Correction (interrupt)", text: $model.correction)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.sendCorrection() }
                Button("Send") { model.sendCorrection() }.disabled(!model.running)
            }
        }
        .padding(12)
        .frame(minWidth: 460, minHeight: 280)
        .onAppear {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            for w in NSApp.windows { w.level = .floating }
        }
    }
}

@main
struct SkydiveApp: App {
    @StateObject private var model = HUDModel()

    var body: some Scene {
        WindowGroup("open-skydive") {
            HUDView(model: model)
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
