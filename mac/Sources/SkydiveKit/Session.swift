import Foundation

/// Things a session reports while it runs (for console / HUD rendering).
public enum SessionEvent: Sendable {
    case ready(model: String, baseURL: String)
    case observed(seq: UInt64, app: String, elements: Int, atMs: UInt64, tookMs: UInt64)
    case actionExecuted(id: String, step: UInt32, action: Action, outcome: ActionOutcome, atMs: UInt64, tookMs: UInt64)
    case confirmRequested(id: String, action: Action, reason: String)
    case confirmAnswered(id: String, approved: Bool)
    case metrics(Metrics)
    case log(level: String, message: String)
    case unknownMessage(type: String)
}

public struct SessionResult: Sendable {
    public var summary: String
    public var steps: UInt32
    public var ok: Bool
    public var metrics: [Metrics]
    public var actionsExecuted: Int
    public var actionsFailed: Int
    public var elapsedMs: UInt64
}

public enum SessionError: Error, CustomStringConvertible {
    case agentError(String)
    case agentExited
    /// `run` was called while another `run` on the same session was still in progress.
    case alreadyRunning

    public var description: String {
        switch self {
        case .agentError(let m): return "agent error: \(m)"
        case .agentExited: return "skydive-agent exited before finishing the task"
        case .alreadyRunning: return "a task is already running on this session (send an interrupt instead)"
        }
    }
}

/// Drives tasks against a `Desktop` over one long-lived agent connection:
/// answers `request_observation`, executes each `action` the moment it arrives (pipelined with the
/// LLM stream on the core side), gates `confirm_request` through `confirm`, and returns on
/// `finished` (or throws on `error` / agent exit). Actions are executed in arrival order; an id
/// that was already executed in the current task is answered with its earlier result instead of
/// running again.
///
/// Multi-turn (PROTOCOL v0.2): the core keeps one conversation per process, so call `run(task:)`
/// again on the same session (same transport) for follow-up commands. Runs must not overlap:
/// a second `run` while one is in progress throws `SessionError.alreadyRunning` — send
/// `interrupt` for mid-task corrections instead. `reset()` makes the core forget the conversation.
public final class Session: @unchecked Sendable {
    public typealias ConfirmHandler = @Sendable (_ action: Action, _ reason: String) async -> Bool

    private let transport: AgentTransport
    private let desktop: Desktop
    private let confirm: ConfirmHandler
    private let onEvent: @Sendable (SessionEvent) -> Void
    /// The single consumer of `transport.events`; an AsyncStream must not be iterated by more
    /// than one loop, so every run continues from where the previous one stopped.
    private var iterator: AsyncStream<AgentEvent>.AsyncIterator
    private let lock = NSLock()
    private var isRunning = false
    private var runStartNs = DispatchTime.now().uptimeNanoseconds
    /// Results of actions already executed in the current task, keyed by id (ids restart per task).
    private var executed: [String: ActionResult] = [:]

    public init(transport: AgentTransport,
                desktop: Desktop,
                confirm: @escaping ConfirmHandler,
                onEvent: @escaping @Sendable (SessionEvent) -> Void = { _ in }) {
        self.transport = transport
        self.desktop = desktop
        self.confirm = confirm
        self.onEvent = onEvent
        self.iterator = transport.events.makeAsyncIterator()
    }

    /// Milliseconds since the current (or last) run started.
    public var elapsedMs: UInt64 {
        (DispatchTime.now().uptimeNanoseconds - lock.withLock { runStartNs }) / 1_000_000
    }

    /// True while `run` is in progress.
    public var running: Bool { lock.withLock { isRunning } }

    /// User correction mid-task. Safe to call from any thread while `run` is in progress.
    public func interrupt(_ text: String) throws {
        try transport.send(.interrupt(text: text))
    }

    /// Asks the core to forget the conversation; the next `run` starts fresh. Call while idle.
    public func reset() throws {
        try transport.send(.reset)
    }

    public func run(task: String) async throws -> SessionResult {
        try lock.withLock {
            guard !isRunning else { throw SessionError.alreadyRunning }
            isRunning = true
            runStartNs = DispatchTime.now().uptimeNanoseconds
        }
        defer { lock.withLock { isRunning = false } }
        executed.removeAll()

        var metrics: [Metrics] = []
        var executedCount = 0, failedCount = 0
        var agentError: String?

        try transport.send(.start(task: task))

        while let event = await iterator.next() {
            // Stopped (the caller cancelled its task): nothing more may touch the desktop, even
            // actions the agent had already sent; they would run after the user pressed Stop.
            if Task.isCancelled { throw CancellationError() }
            switch event {
            case .ready(let model, let baseURL):
                onEvent(.ready(model: model, baseURL: baseURL))

            case .requestObservation(let seq, _, _):
                let t0 = elapsedMs
                var obs = await desktop.observe()
                obs.seq = seq
                try transport.send(.observation(obs))
                onEvent(.observed(seq: seq, app: obs.app, elements: obs.ui.count, atMs: t0, tookMs: elapsedMs - t0))

            case .action(let id, let step, let action):
                let r = await execute(id: id, step: step, action: action)
                if Task.isCancelled { throw CancellationError() }
                if r.fresh { executedCount += 1; if !r.result.ok { failedCount += 1 } }
                try transport.send(.actionResult(r.result))

            case .confirmRequest(let id, let action, let reason):
                onEvent(.confirmRequested(id: id, action: action, reason: reason))
                let approved = await confirm(action, reason)
                onEvent(.confirmAnswered(id: id, approved: approved))
                // Approved: the core then emits the gated action as a regular `action` with the
                // same id, which is executed below. Declined: nothing runs.
                try transport.send(.confirm(id: id, approved: approved))

            case .metrics(let m):
                metrics.append(m)
                onEvent(.metrics(m))

            case .log(let level, let message):
                onEvent(.log(level: level, message: message))

            case .finished(let summary, let steps, let ok):
                if let agentError { throw SessionError.agentError(agentError) }
                return SessionResult(summary: summary, steps: steps, ok: ok, metrics: metrics,
                                     actionsExecuted: executedCount, actionsFailed: failedCount,
                                     elapsedMs: elapsedMs)

            case .error(let message):
                // The core always follows `error` with `finished`; consume it here so the next run
                // does not see a stale `finished`.
                if agentError == nil { agentError = message }

            case .state:
                break // live-mode state (LIVE.md); the per-task loop does not use it

            case .unknown(let type):
                onEvent(.unknownMessage(type: type))
            }
        }
        if Task.isCancelled { throw CancellationError() }
        // Stream ended (agent exited). Prefer the error the agent reported, if any.
        if let agentError { throw SessionError.agentError(agentError) }
        throw SessionError.agentExited
    }

    private func execute(id: String, step: UInt32, action: Action) async -> (result: ActionResult, fresh: Bool) {
        if let prior = executed[id] { return (prior, false) }
        let t0 = elapsedMs
        let outcome: ActionOutcome
        switch action.kind {
        case .wait(let ms):
            try? await Task.sleep(nanoseconds: UInt64(max(0, min(ms, 10_000))) * 1_000_000)
            outcome = .success
        case .done, .ask:
            outcome = .success // terminal markers; the core ends the turn
        default:
            if Task.isCancelled { return (ActionResult(id: id, ok: false, error: "cancelled"), false) }
            outcome = await desktop.perform(action)
        }
        let result = ActionResult(id: id, ok: outcome.ok, error: outcome.error)
        executed[id] = result
        onEvent(.actionExecuted(id: id, step: step, action: action, outcome: outcome, atMs: t0, tookMs: elapsedMs - t0))
        return (result, true)
    }
}
