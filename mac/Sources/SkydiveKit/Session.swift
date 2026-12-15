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

    public var description: String {
        switch self {
        case .agentError(let m): return "agent error: \(m)"
        case .agentExited: return "skydive-agent exited before finishing the task"
        }
    }
}

/// Drives one task against a `Desktop`:
/// answers `request_observation`, executes each `action` the moment it arrives (pipelined with the
/// LLM stream on the core side), gates `confirm_request` through `confirm`, and returns on
/// `finished` (or throws on `error` / agent exit). Actions are executed in arrival order; an id
/// that was already executed is answered with its earlier result instead of running again.
public final class Session: @unchecked Sendable {
    public typealias ConfirmHandler = @Sendable (_ action: Action, _ reason: String) async -> Bool

    private let transport: AgentTransport
    private let desktop: Desktop
    private let confirm: ConfirmHandler
    private let onEvent: @Sendable (SessionEvent) -> Void
    private let startNs = DispatchTime.now().uptimeNanoseconds
    /// Results of actions already executed, keyed by id, so a repeated id is never executed twice.
    private var executed: [String: ActionResult] = [:]

    public init(transport: AgentTransport,
                desktop: Desktop,
                confirm: @escaping ConfirmHandler,
                onEvent: @escaping @Sendable (SessionEvent) -> Void = { _ in }) {
        self.transport = transport
        self.desktop = desktop
        self.confirm = confirm
        self.onEvent = onEvent
    }

    public var elapsedMs: UInt64 { (DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000 }

    /// User correction mid-task. Safe to call from any thread while `run` is in progress.
    public func interrupt(_ text: String) throws {
        try transport.send(.interrupt(text: text))
    }

    public func run(task: String) async throws -> SessionResult {
        var metrics: [Metrics] = []
        var executedCount = 0, failedCount = 0

        try transport.send(.start(task: task))

        for await event in transport.events {
            switch event {
            case .ready(let model, let baseURL):
                onEvent(.ready(model: model, baseURL: baseURL))

            case .requestObservation(let seq):
                let t0 = elapsedMs
                var obs = await desktop.observe()
                obs.seq = seq
                try transport.send(.observation(obs))
                onEvent(.observed(seq: seq, app: obs.app, elements: obs.ui.count, atMs: t0, tookMs: elapsedMs - t0))

            case .action(let id, let step, let action):
                let r = await execute(id: id, step: step, action: action)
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
                return SessionResult(summary: summary, steps: steps, ok: ok, metrics: metrics,
                                     actionsExecuted: executedCount, actionsFailed: failedCount,
                                     elapsedMs: elapsedMs)

            case .error(let message):
                throw SessionError.agentError(message)

            case .unknown(let type):
                onEvent(.unknownMessage(type: type))
            }
        }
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
            outcome = await desktop.perform(action)
        }
        let result = ActionResult(id: id, ok: outcome.ok, error: outcome.error)
        executed[id] = result
        onEvent(.actionExecuted(id: id, step: step, action: action, outcome: outcome, atMs: t0, tookMs: elapsedMs - t0))
        return (result, true)
    }
}
