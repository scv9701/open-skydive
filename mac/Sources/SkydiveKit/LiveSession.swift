import Foundation

/// What a live session reports (for console / HUD rendering).
public enum LiveEvent: Sendable {
    case ready(model: String, baseURL: String)
    /// The core's live state changed: `"idle"`, `"acting"` or `"paused"`.
    case state(String)
    /// `settledMs` is set when the core asked to wait for the screen to settle first;
    /// `regions` is the number of changed screen regions the observation carried (nil: unknown).
    case observed(seq: UInt64, app: String, elements: Int, regions: Int?, settledMs: UInt64?,
                  atMs: UInt64, tookMs: UInt64)
    case actionExecuted(id: String, step: UInt32, action: Action, outcome: ActionOutcome, atMs: UInt64, tookMs: UInt64)
    /// An action that arrived after the user took over (or after Stop) and was not executed.
    case actionDropped(id: String, step: UInt32, action: Action, reason: String)
    case confirmRequested(id: String, action: Action, reason: String)
    case confirmAnswered(id: String, approved: Bool)
    /// A confirm dialog that is still open must be closed without an answer: the user took over,
    /// re-planned with a new utterance, or the core left "acting". Its answer is never sent.
    case confirmWithdrawn(id: String)
    case metrics(Metrics)
    case log(level: String, message: String)
    /// A goal ended (`done` / `ask` / stuck / max steps). The session keeps running.
    case finished(summary: String, steps: UInt32, ok: Bool)
    case error(message: String)
    case unknownMessage(type: String)
    /// The core's event stream ended (process exited). The session is over.
    case agentExited
}

/// Live mode (LIVE.md, protocol v0.3): one long-running pump over the agent's events for the
/// lifetime of the agent process, instead of one `run` per task.
///
/// The host never waits for a goal to finish: it sends `utterance`s whenever the user speaks or
/// types (`say`), and real user input or Stop as `user_activity`; the core decides when to act.
/// The pump answers `request_observation` (waiting for the screen to settle first when asked),
/// executes actions in arrival order, routes `confirm_request` through the confirm handler and
/// forwards everything else to `onEvent`.
///
/// Takeover rule: once the host has sent `user_activity` while the core acts, any `action` that
/// arrives is answered `ok=false, "paused by user"` without touching the desktop, until the core
/// confirms with a `state` other than `"acting"`. Actions the core dispatched before it saw the
/// pause would otherwise fight the user for the mouse. After `stop()` nothing is executed at all.
///
/// Confirmations: a dialog may stay open for a long time, so the pump keeps reading while it is
/// up. Actions and observation requests that arrive meanwhile are held back (the core may not
/// expect them to overtake the gated action) and handled in order once the dialog is answered.
/// A takeover, a new final utterance, Stop, or a `state` that leaves "acting" withdraws the
/// dialog (`confirmWithdrawn`) and its answer is never sent: a pending confirm must never be
/// approvable after the user took over or changed their mind.
///
/// `Session` stays for the CLI and the v0.2 per-task loop; both can use the same transports.
public final class LiveSession: @unchecked Sendable {
    public typealias ConfirmHandler = @Sendable (_ action: Action, _ reason: String) async -> Bool

    /// Answer for an action that arrives while the user has control.
    public static let pausedError = "paused by user"
    /// Settle budget when the core asks for `settle` without `max_wait_ms` (LIVE.md §2.4).
    public static let defaultSettleMs: UInt64 = 3000

    /// What the pump consumes: the agent's events merged with confirm-dialog completions, so a
    /// `state` event can be seen while a dialog is open.
    private enum Input {
        case agent(AgentEvent)
        case confirmDone(id: String, approved: Bool)
        /// A pending confirm was withdrawn from outside the pump: release held events.
        case drain
        case agentEnded
    }

    private let transport: AgentTransport
    private let desktop: Desktop
    private let confirm: ConfirmHandler
    private let onEvent: @Sendable (LiveEvent) -> Void
    private let inputs: AsyncStream<Input>
    private let inputSink: AsyncStream<Input>.Continuation

    private let lock = NSLock()
    private var pump: Task<Void, Never>?
    private var forwarder: Task<Void, Never>?
    private var stopped = false
    /// Set by `userActivity`, cleared by the core's next non-"acting" `state`.
    private var userInControl = false
    /// A final utterance was sent and no `state` arrived since: the core is about to act.
    private var utteranceSinceLastState = false
    private var lastUtteranceWasFinal = true
    private var currentState = "idle"
    private var clockStartNs = DispatchTime.now().uptimeNanoseconds
    /// The confirm dialog currently open (at most one: the core waits for its answer).
    private var pendingConfirm: (id: String, task: Task<Void, Never>)?
    /// Results of actions already executed, keyed by id, so a re-sent id is answered instead of
    /// run twice. Live-mode ids (`t{call}a{n}`) are unique for the agent's lifetime.
    private var executed: [String: ActionResult] = [:]
    /// Pump-only: events that arrived while a confirm dialog was open.
    private var held: [AgentEvent] = []

    public init(transport: AgentTransport,
                desktop: Desktop,
                confirm: @escaping ConfirmHandler,
                onEvent: @escaping @Sendable (LiveEvent) -> Void = { _ in }) {
        self.transport = transport
        self.desktop = desktop
        self.confirm = confirm
        self.onEvent = onEvent
        var sink: AsyncStream<Input>.Continuation!
        inputs = AsyncStream(bufferingPolicy: .unbounded) { sink = $0 }
        inputSink = sink
    }

    // MARK: Public API

    /// Last live state the core reported (`"idle"` until it says otherwise).
    public var state: String { lock.withLock { currentState } }

    /// True after a takeover until the core reports a state other than `"acting"`; actions
    /// arriving in between are dropped. Hosts use it to avoid re-sending the same takeover.
    public var userHasControl: Bool { lock.withLock { userInControl } }

    /// True from `start()` until `stop()` or the agent exits.
    public var isRunning: Bool { lock.withLock { pump != nil && !stopped } }

    /// Milliseconds since the current utterance started (for log timestamps).
    public var elapsedMs: UInt64 {
        (DispatchTime.now().uptimeNanoseconds - lock.withLock { clockStartNs }) / 1_000_000
    }

    /// Starts the pump. Call once; the transport's event stream must have no other consumer.
    public func start() {
        lock.withLock {
            guard pump == nil, !stopped else { return }
            let events = transport.events
            let sink = inputSink
            forwarder = Task {
                for await e in events { sink.yield(.agent(e)) }
                sink.yield(.agentEnded)
            }
            pump = Task { [weak self] in await self?.runPump() }
        }
    }

    /// User speech or a typed command. Call with `final: false` once when speech starts (the
    /// core warms its cache with it), then `final: true` with the full text. Typed commands are
    /// just `final: true`. A final utterance while acting is a correction: it withdraws an open
    /// confirm dialog, since the core re-plans and will not wait for that answer.
    public func say(_ text: String, final isFinal: Bool) throws {
        lock.withLock {
            // A new utterance restarts the log clock; the final of a spoken one does not, so
            // timings stay relative to when the user started talking.
            if lastUtteranceWasFinal { clockStartNs = DispatchTime.now().uptimeNanoseconds }
            lastUtteranceWasFinal = isFinal
            if isFinal { utteranceSinceLastState = true }
        }
        if isFinal { withdrawConfirm() }
        try transport.send(.utterance(text: text, final: isFinal))
    }

    /// Real user input (`"mouse"`, `"keyboard"`) or the Stop button (`"stop"`): the core pauses,
    /// and from now on incoming actions are dropped until it confirms it stopped acting.
    ///
    /// The drop rule only arms while the core acts (or is about to, after a final utterance):
    /// an idle core ignores `user_activity` and sends no `state`, so arming it then would drop
    /// the actions of the next command too.
    public func userActivity(_ kind: String) throws {
        lock.withLock {
            if currentState == "acting" || utteranceSinceLastState { userInControl = true }
        }
        withdrawConfirm()
        try transport.send(.userActivity(kind: kind))
    }

    /// Makes the core forget its timeline (a new conversation).
    public func reset() throws {
        lock.withLock { executed.removeAll() }
        try transport.send(.reset)
    }

    /// Ends the pump; no action is executed after this returns. Does not stop the agent process
    /// (the transport belongs to the caller).
    public func stop() {
        withdrawConfirm()
        let tasks: [Task<Void, Never>] = lock.withLock {
            stopped = true
            return [pump, forwarder].compactMap { $0 }
        }
        tasks.forEach { $0.cancel() }
        inputSink.finish()
    }

    // MARK: Pump

    private var mustDrop: String? {
        lock.withLock {
            if stopped { return "stopped" }
            if userInControl { return Self.pausedError }
            return nil
        }
    }

    private var confirmPending: Bool { lock.withLock { pendingConfirm != nil } }

    /// Closes the open confirm dialog (if any) without answering it. Callable from any thread.
    private func withdrawConfirm() {
        let withdrawn: (id: String, task: Task<Void, Never>)? = lock.withLock {
            defer { pendingConfirm = nil }
            return pendingConfirm
        }
        guard let withdrawn else { return }
        withdrawn.task.cancel()
        onEvent(.confirmWithdrawn(id: withdrawn.id))
        inputSink.yield(.drain)
    }

    private func runPump() async {
        for await input in inputs {
            if lock.withLock({ stopped }) || Task.isCancelled { return }
            do {
                switch input {
                case .agent(let event):
                    try await receive(event)
                case .confirmDone(let id, let approved):
                    let current = lock.withLock { () -> Bool in
                        guard pendingConfirm?.id == id else { return false }
                        pendingConfirm = nil
                        return true
                    }
                    guard current else { continue } // withdrawn meanwhile: never answered
                    onEvent(.confirmAnswered(id: id, approved: approved))
                    // Approved: the core re-emits the gated action as a regular `action`.
                    try transport.send(.confirm(id: id, approved: approved))
                    try await drainHeld()
                case .drain:
                    try await drainHeld()
                case .agentEnded:
                    lock.withLock { pump = nil }
                    if !lock.withLock({ stopped }) { onEvent(.agentExited) }
                    return
                }
            } catch {
                // The agent's stdin is gone (it exited); the stream ends right after.
                onEvent(.log(level: "warn", message: "send failed: \(error)"))
            }
        }
    }

    /// Routes one agent event: held back while a confirm dialog is open (except the ones that
    /// must be seen now), handled otherwise.
    private func receive(_ event: AgentEvent) async throws {
        guard confirmPending else { return try await handle(event) }
        switch event {
        case .action, .requestObservation, .confirmRequest:
            held.append(event)
        case .state(let s) where s != "acting":
            // The goal ended or the user took over: the open dialog is moot. Events that came
            // before this state are handled first, under the rules that applied when they came.
            withdrawConfirm()
            try await drainHeld()
            try await handle(event)
        default:
            try await handle(event)
        }
    }

    private func drainHeld() async throws {
        while !held.isEmpty, !confirmPending {
            try await handle(held.removeFirst())
        }
    }

    private func handle(_ event: AgentEvent) async throws {
        switch event {
        case .ready(let model, let baseURL):
            onEvent(.ready(model: model, baseURL: baseURL))

        case .state(let s):
            lock.withLock {
                currentState = s
                utteranceSinceLastState = false
                // The core has seen the takeover (or was not acting): later actions are new.
                if s != "acting" { userInControl = false }
            }
            onEvent(.state(s))

        case .requestObservation(let seq, let settle, let maxWaitMs):
            let t0 = elapsedMs
            var settledMs: UInt64?
            if settle {
                settledMs = await desktop.waitForSettle(maxMs: maxWaitMs ?? Self.defaultSettleMs)
            }
            var obs = await desktop.observe()
            obs.seq = seq
            obs.settledMs = settledMs
            try transport.send(.observation(obs))
            onEvent(.observed(seq: seq, app: obs.app, elements: obs.ui.count, regions: obs.regions?.count,
                              settledMs: settledMs, atMs: t0, tookMs: elapsedMs - t0))

        case .action(let id, let step, let action):
            if let reason = mustDrop {
                onEvent(.actionDropped(id: id, step: step, action: action, reason: reason))
                if reason == "stopped" { return }
                try transport.send(.actionResult(ActionResult(id: id, ok: false, error: reason)))
                return
            }
            let result = await execute(id: id, step: step, action: action)
            if lock.withLock({ stopped }) { return }
            try transport.send(.actionResult(result))

        case .confirmRequest(let id, let action, let reason):
            // Never put up a dialog for an action the user has already taken control from.
            if mustDrop != nil {
                try transport.send(.confirm(id: id, approved: false))
                onEvent(.confirmAnswered(id: id, approved: false))
                return
            }
            onEvent(.confirmRequested(id: id, action: action, reason: reason))
            let confirm = self.confirm
            let sink = inputSink
            lock.withLock {
                pendingConfirm = (id, Task {
                    let approved = await confirm(action, reason)
                    sink.yield(.confirmDone(id: id, approved: approved))
                })
            }

        case .metrics(let m):
            onEvent(.metrics(m))

        case .log(let level, let message):
            onEvent(.log(level: level, message: message))

        case .finished(let summary, let steps, let ok):
            onEvent(.finished(summary: summary, steps: steps, ok: ok))

        case .error(let message):
            onEvent(.error(message: message))

        case .unknown(let type):
            onEvent(.unknownMessage(type: type))
        }
    }

    private func execute(id: String, step: UInt32, action: Action) async -> ActionResult {
        if let prior = lock.withLock({ executed[id] }) { return prior }
        let t0 = elapsedMs
        let outcome: ActionOutcome
        switch action.kind {
        case .wait(let ms):
            outcome = await interruptibleWait(ms: ms)
        case .done, .ask:
            outcome = .success // terminal markers; the core ends the goal
        default:
            outcome = await desktop.perform(action)
        }
        let result = ActionResult(id: id, ok: outcome.ok, error: outcome.error)
        lock.withLock {
            if executed.count >= 10_000 { executed.removeAll() } // bound a very long session
            executed[id] = result
        }
        onEvent(.actionExecuted(id: id, step: step, action: action, outcome: outcome, atMs: t0, tookMs: elapsedMs - t0))
        return result
    }

    /// `wait` in short slices so a takeover or Stop ends it early instead of after up to 10 s.
    private func interruptibleWait(ms: Int) async -> ActionOutcome {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, min(ms, 10_000))) * 1_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if let reason = mustDrop { return .failure(reason) }
            let left = deadline - DispatchTime.now().uptimeNanoseconds
            try? await Task.sleep(nanoseconds: min(left, 50_000_000))
        }
        return .success
    }
}
