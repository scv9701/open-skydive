import Foundation
import XCTest
@testable import SkydiveKit

/// Live-mode stand-in for the core: the test pushes events with `emit` (or lets `react` answer
/// host messages) and inspects everything the host sent.
final class LiveFakeCore: AgentTransport, @unchecked Sendable {
    let events: AsyncStream<AgentEvent>
    private let cont: AsyncStream<AgentEvent>.Continuation
    private let lock = NSLock()
    private var _sent: [HostMessage] = []
    /// Called for every host message (outside the lock); may emit events in response.
    var react: (@Sendable (HostMessage, LiveFakeCore) -> Void)?

    init() {
        var c: AsyncStream<AgentEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        cont = c
    }

    var sent: [HostMessage] { lock.withLock { _sent } }
    var results: [ActionResult] {
        sent.compactMap { if case .actionResult(let r) = $0 { return r }; return nil }
    }
    var observations: [Observation] {
        sent.compactMap { if case .observation(let o) = $0 { return o }; return nil }
    }

    func emit(_ events: AgentEvent...) { for e in events { cont.yield(e) } }
    func exit() { cont.finish() }

    func send(_ message: HostMessage) throws {
        lock.withLock { _sent.append(message) }
        react?(message, self)
    }
}

/// Simulated desktop with a fixed settle time and an optional per-action delay.
final class LiveTestDesktop: Desktop, @unchecked Sendable {
    let inner = SimulatedDesktop()
    private let lock = NSLock()
    private var _performed: [Action] = []
    private var _settleRequests: [UInt64] = []
    var performed: [Action] { lock.withLock { _performed } }
    var settleRequests: [UInt64] { lock.withLock { _settleRequests } }
    let delayNs: UInt64
    let settleResult: UInt64

    init(delayMs: UInt64 = 0, settleResult: UInt64 = 0) {
        delayNs = delayMs * 1_000_000
        self.settleResult = settleResult
    }

    func observe() async -> Observation {
        var o = await inner.observe()
        o.regions = [[0, 0, 40, 40]]
        return o
    }

    func perform(_ action: Action) async -> ActionOutcome {
        lock.withLock { _performed.append(action) }
        if delayNs > 0 { try? await Task.sleep(nanoseconds: delayNs) }
        return await inner.perform(action)
    }

    func waitForSettle(maxMs: UInt64) async -> UInt64 {
        lock.withLock { _settleRequests.append(maxMs) }
        return min(settleResult, maxMs)
    }
}

final class LiveEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [LiveEvent] = []
    func add(_ e: LiveEvent) { lock.withLock { events.append(e) } }
    var all: [LiveEvent] { lock.withLock { events } }
    var states: [String] { all.compactMap { if case .state(let s) = $0 { return s }; return nil } }
    var dropped: [String] { all.compactMap { if case .actionDropped(let id, _, _, _) = $0 { return id }; return nil } }
    var exited: Bool { all.contains { if case .agentExited = $0 { return true }; return false } }
    var finished: Bool { all.contains { if case .finished = $0 { return true }; return false } }
    var withdrawn: [String] { all.compactMap { if case .confirmWithdrawn(let id) = $0 { return id }; return nil } }
}

/// A confirm "dialog" the test answers by hand; notices when its task is cancelled.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var answer: Bool?
    private var cancelled = false
    var wasCancelled: Bool { lock.withLock { cancelled } }
    func open(_ approved: Bool) { lock.withLock { answer = approved } }
    func wait() async -> Bool {
        while true {
            if Task.isCancelled { lock.withLock { cancelled = true } }
            if let a = lock.withLock({ answer }) { return a }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

/// Polls `condition` until it holds or `timeout` passes.
func eventually(timeout: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return condition()
}

final class LiveSessionTests: XCTestCase {
    private func make(_ core: LiveFakeCore, _ desktop: Desktop, confirm: @escaping LiveSession.ConfirmHandler = { _, _ in false })
        -> (LiveSession, LiveEventLog) {
        let log = LiveEventLog()
        let s = LiveSession(transport: core, desktop: desktop, confirm: confirm, onEvent: { log.add($0) })
        s.start()
        return (s, log)
    }

    /// The happy path: partial + final utterance, settled observation, pipelined actions in order,
    /// `finished` while the session keeps running, and state forwarding.
    func testUtteranceObservationActionsAndFinish() async throws {
        let core = LiveFakeCore()
        let desktop = LiveTestDesktop(settleResult: 180)
        core.react = { msg, core in
            switch msg {
            case .utterance(_, true):
                core.emit(.state("acting"), .requestObservation(seq: 1, settle: true, maxWaitMs: 2000))
            case .observation(let o) where o.seq == 1:
                core.emit(.action(id: "s1a1", step: 1, action: .click("e2")),
                          .action(id: "s1a2", step: 1, action: .typeText("안녕")),
                          .action(id: "s1a3", step: 1, action: .click("e3")),
                          .metrics(Metrics(step: 1, ttftMs: 104, firstActionMs: 150, totalMs: 300, actions: 3)))
            case .actionResult(let r) where r.id == "s1a3":
                core.emit(.requestObservation(seq: 2))
            case .observation(let o) where o.seq == 2:
                core.emit(.finished(summary: "saved", steps: 2, ok: true), .state("idle"))
            default: break
            }
        }
        let (session, log) = make(core, desktop)
        core.emit(.ready(model: "fake", baseURL: "memory://"))
        try session.say("메모에", final: false)
        try session.say("메모에 '안녕' 이라고 쓰고 저장해줘", final: true)

        let finished = await eventually { log.finished && log.states.last == "idle" }
        XCTAssertTrue(finished)
        XCTAssertEqual(core.sent.map(\.type), ["utterance", "utterance", "observation",
                                                "action_result", "action_result", "action_result", "observation"])
        XCTAssertEqual(core.sent.first, .utterance(text: "메모에", final: false))
        XCTAssertEqual(core.results.map(\.id), ["s1a1", "s1a2", "s1a3"])
        XCTAssertTrue(core.results.allSatisfy(\.ok))
        let obs = core.observations
        XCTAssertEqual(obs.map(\.seq), [1, 2])
        XCTAssertEqual(obs[0].settledMs, 180, "settle:true waits and reports how long")
        XCTAssertNil(obs[1].settledMs, "no settle requested")
        XCTAssertEqual(obs[0].regions, [[0, 0, 40, 40]])
        XCTAssertEqual(desktop.settleRequests, [2000])
        XCTAssertEqual(log.states, ["acting", "idle"])
        let text = await desktop.inner.text
        let status = await desktop.inner.status
        XCTAssertEqual(text, "안녕")
        XCTAssertEqual(status, .saved)
        XCTAssertTrue(session.isRunning, "a finished goal does not end the session")
        XCTAssertEqual(session.state, "idle")
        session.stop()
    }

    func testSettleWithoutMaxWaitUsesDefault() async throws {
        let core = LiveFakeCore()
        let desktop = LiveTestDesktop(settleResult: 50)
        let (session, _) = make(core, desktop)
        core.emit(.requestObservation(seq: 7, settle: true))
        let answered = await eventually { core.observations.count == 1 }
        XCTAssertTrue(answered)
        XCTAssertEqual(desktop.settleRequests, [LiveSession.defaultSettleMs])
        XCTAssertEqual(core.observations.first?.settledMs, 50)
        session.stop()
    }

    /// After `user_activity`, queued and later actions are answered "paused by user" without
    /// running, until the core reports a non-acting state; then actions run again.
    func testUserActivityDropsActionsUntilCoreLeavesActing() async throws {
        let core = LiveFakeCore()
        let desktop = LiveTestDesktop(delayMs: 150)
        let (session, log) = make(core, desktop)
        core.emit(.state("acting"),
                  .action(id: "s1a1", step: 1, action: .click("e2")),
                  .action(id: "s1a2", step: 1, action: .typeText("x")),
                  .action(id: "s1a3", step: 1, action: .click("e3")))
        let started = await eventually { desktop.performed.count == 1 }
        XCTAssertTrue(started)
        try session.userActivity("mouse") // while s1a1 is in progress

        let answered = await eventually { core.results.count == 3 }
        XCTAssertTrue(answered)
        XCTAssertEqual(desktop.performed, [.click("e2")], "nothing after the takeover touches the desktop")
        XCTAssertEqual(core.results, [ActionResult(id: "s1a1", ok: true),
                                      ActionResult(id: "s1a2", ok: false, error: "paused by user"),
                                      ActionResult(id: "s1a3", ok: false, error: "paused by user")])
        XCTAssertEqual(log.dropped, ["s1a2", "s1a3"])
        XCTAssertTrue(core.sent.contains(.userActivity(kind: "mouse")))
        XCTAssertTrue(session.userHasControl)

        // The core has not acknowledged yet (still "acting"): keep dropping.
        core.emit(.state("acting"), .action(id: "s1a4", step: 1, action: .click("e3")))
        let dropped4 = await eventually { core.results.count == 4 }
        XCTAssertTrue(dropped4)
        XCTAssertEqual(core.results.last?.ok, false)

        // Core paused; the next utterance starts a new goal whose actions run again.
        core.emit(.state("paused"))
        let paused = await eventually { session.state == "paused" }
        XCTAssertTrue(paused)
        XCTAssertFalse(session.userHasControl)
        try session.say("저장해줘", final: true)
        core.emit(.state("acting"), .action(id: "s2a1", step: 2, action: .click("e3")))
        let ran = await eventually { core.results.count == 5 }
        XCTAssertTrue(ran)
        XCTAssertEqual(core.results.last, ActionResult(id: "s2a1", ok: true))
        XCTAssertEqual(desktop.performed, [.click("e2"), .click("e3")])
        let status = await desktop.inner.status
        XCTAssertEqual(status, .saved)
        session.stop()
    }

    func testConfirmWhileUserHasControlIsDeclinedWithoutAsking() async throws {
        let core = LiveFakeCore()
        let (session, _) = make(core, LiveTestDesktop(), confirm: { _, _ in
            XCTFail("must not ask while the user has control"); return true
        })
        core.emit(.state("acting"))
        let acting = await eventually { session.state == "acting" }
        XCTAssertTrue(acting)
        try session.userActivity("keyboard")
        core.emit(.confirmRequest(id: "s3a1", action: Action(.click(target: "e4"), irreversible: true), reason: "delete"))
        let answered = await eventually { core.sent.contains(.confirm(id: "s3a1", approved: false)) }
        XCTAssertTrue(answered)
        session.stop()
    }

    func testConfirmApprovedThenActionRuns() async throws {
        let core = LiveFakeCore()
        let desktop = LiveTestDesktop()
        core.react = { msg, core in
            if case .confirm(let id, true) = msg {
                core.emit(.action(id: id, step: 1, action: Action(.click(target: "e4"), irreversible: true)))
            }
        }
        let (session, _) = make(core, desktop, confirm: { _, _ in true })
        core.emit(.state("acting"),
                  .confirmRequest(id: "s1a1", action: Action(.click(target: "e4"), irreversible: true), reason: "delete"))
        let ran = await eventually { core.results.count == 1 }
        XCTAssertTrue(ran)
        XCTAssertEqual(core.results.first, ActionResult(id: "s1a1", ok: true))
        let status = await desktop.inner.status
        XCTAssertEqual(status, .deleted)
        session.stop()
    }

    /// Stop ends the pump: actions the core already queued never run, and none are answered.
    func testNoActionAfterStop() async throws {
        let core = LiveFakeCore()
        let desktop = LiveTestDesktop(delayMs: 150)
        let (session, log) = make(core, desktop)
        core.emit(.action(id: "a1", step: 1, action: .click("e2")),
                  .action(id: "a2", step: 1, action: .typeText("x")),
                  .action(id: "a3", step: 1, action: .click("e3")))
        let started = await eventually { desktop.performed.count == 1 }
        XCTAssertTrue(started)
        session.stop()
        XCTAssertFalse(session.isRunning)
        core.emit(.action(id: "a4", step: 1, action: .click("e3")))
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(desktop.performed, [.click("e2")])
        XCTAssertTrue(core.results.isEmpty, "no results after Stop: \(core.results)")
        XCTAssertFalse(log.exited, "stop is not an agent exit")
    }

    /// A long `wait` ends early when the user takes over.
    func testWaitIsInterruptedByUserActivity() async throws {
        let core = LiveFakeCore()
        let (session, _) = make(core, LiveTestDesktop())
        core.emit(.state("acting"), .action(id: "w1", step: 1, action: .wait(5_000)))
        let acting = await eventually { session.state == "acting" }
        XCTAssertTrue(acting)
        try? await Task.sleep(nanoseconds: 100_000_000)
        let t0 = Date()
        try session.userActivity("mouse")
        let answered = await eventually { core.results.count == 1 }
        XCTAssertTrue(answered)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1)
        XCTAssertEqual(core.results.first, ActionResult(id: "w1", ok: false, error: "paused by user"))
        session.stop()
    }

    func testAgentExitIsReportedAndResetIsSent() async throws {
        let core = LiveFakeCore()
        let (session, log) = make(core, LiveTestDesktop())
        try session.reset()
        XCTAssertEqual(core.sent, [.reset])
        core.emit(.error(message: "LLM unreachable"), .log(level: "info", message: "bye"))
        core.exit()
        let exited = await eventually { log.exited }
        XCTAssertTrue(exited)
        XCTAssertFalse(session.isRunning)
        XCTAssertTrue(log.all.contains { if case .error("LLM unreachable") = $0 { return true }; return false })
    }

    /// Live ids (`t{call}a{n}`) are unique for the agent's lifetime, so a repeated id is
    /// answered with its earlier result even across goals; `reset` starts over.
    func testDuplicateActionIdAnsweredWithoutRerun() async throws {
        let core = LiveFakeCore()
        let desktop = LiveTestDesktop()
        let (session, _) = make(core, desktop)
        core.emit(.state("acting"),
                  .action(id: "t1a1", step: 1, action: .click("e2")),
                  .action(id: "t1a2", step: 1, action: .typeText("x")),
                  .action(id: "t1a2", step: 1, action: .typeText("x")))
        let answered = await eventually { core.results.count == 3 }
        XCTAssertTrue(answered)
        XCTAssertEqual(desktop.performed.count, 2)
        XCTAssertEqual(core.results[2], ActionResult(id: "t1a2", ok: true))
        core.emit(.state("idle"), .state("acting"), .action(id: "t1a2", step: 1, action: .typeText("y")))
        let again = await eventually { core.results.count == 4 }
        XCTAssertTrue(again)
        XCTAssertEqual(desktop.performed.count, 2)
        try session.reset()
        core.emit(.action(id: "t1a2", step: 1, action: .typeText("z")))
        let afterReset = await eventually { core.results.count == 5 }
        XCTAssertTrue(afterReset)
        XCTAssertEqual(desktop.performed.count, 3)
        session.stop()
    }

    // MARK: Takeover edge cases

    /// An idle core ignores `user_activity` and sends no `state`; arming the drop rule then
    /// would swallow the next command's actions.
    func testUserActivityWhileIdleDoesNotDropNextGoal() async throws {
        let core = LiveFakeCore()
        let desktop = LiveTestDesktop()
        let (session, _) = make(core, desktop)
        core.emit(.state("idle"))
        let idle = await eventually { session.state == "idle" }
        XCTAssertTrue(idle)
        try session.userActivity("stop")
        XCTAssertFalse(session.userHasControl)
        try session.say("저장해줘", final: true)
        core.emit(.state("acting"), .action(id: "t1a1", step: 1, action: .click("e3")))
        let ran = await eventually { core.results.count == 1 }
        XCTAssertTrue(ran)
        XCTAssertEqual(core.results.first, ActionResult(id: "t1a1", ok: true))
        session.stop()
    }

    /// A takeover right after a command, before the core's "acting" arrived, still arms the rule.
    func testUserActivityRightAfterUtteranceArmsDropRule() async throws {
        let core = LiveFakeCore()
        let desktop = LiveTestDesktop()
        let (session, _) = make(core, desktop)
        try session.say("뉴스를 눌러줘", final: true)
        try session.userActivity("mouse")
        XCTAssertTrue(session.userHasControl)
        core.emit(.state("acting"), .action(id: "t1a1", step: 1, action: .click("e3")))
        let answered = await eventually { core.results.count == 1 }
        XCTAssertTrue(answered)
        XCTAssertEqual(core.results.first, ActionResult(id: "t1a1", ok: false, error: "paused by user"))
        XCTAssertTrue(desktop.performed.isEmpty)
        session.stop()
    }

    // MARK: Confirm withdrawal

    /// While a dialog is open, later actions wait for it (in order), and `state` events still
    /// get through.
    func testActionsAfterConfirmWaitForTheAnswer() async throws {
        let core = LiveFakeCore()
        let desktop = LiveTestDesktop()
        let gate = Gate()
        core.react = { msg, core in
            if case .confirm(let id, true) = msg {
                core.emit(.action(id: id, step: 1, action: Action(.click(target: "e4"), irreversible: true)))
            }
        }
        let (session, log) = make(core, desktop, confirm: { _, _ in await gate.wait() })
        core.emit(.state("acting"),
                  .confirmRequest(id: "t1a1", action: Action(.click(target: "e4"), irreversible: true), reason: "delete"),
                  .action(id: "t1a2", step: 1, action: .click("e2")),
                  .log(level: "info", message: "still streaming"))
        let logged = await eventually {
            log.all.contains { if case .log(_, "still streaming") = $0 { return true }; return false }
        }
        XCTAssertTrue(logged, "the pump keeps reading while the dialog is open")
        XCTAssertTrue(desktop.performed.isEmpty, "held until the confirm is answered")
        gate.open(true)
        let done = await eventually { core.results.count == 2 }
        XCTAssertTrue(done)
        XCTAssertEqual(core.sent.filter { $0.type == "confirm" }, [.confirm(id: "t1a1", approved: true)])
        XCTAssertEqual(core.results.map(\.id), ["t1a2", "t1a1"], "held action first, then the re-emitted gated one")
        session.stop()
    }

    /// The core leaves "acting" while the dialog is open: the dialog is withdrawn and its answer
    /// is never sent, even if the user clicks Allow afterwards.
    func testConfirmWithdrawnWhenStateLeavesActing() async throws {
        let core = LiveFakeCore()
        let gate = Gate()
        let (session, log) = make(core, LiveTestDesktop(), confirm: { _, _ in await gate.wait() })
        core.emit(.state("acting"),
                  .confirmRequest(id: "t2a1", action: Action(.click(target: "e4"), irreversible: true), reason: "delete"))
        let asked = await eventually { log.all.contains { if case .confirmRequested = $0 { return true }; return false } }
        XCTAssertTrue(asked)
        core.emit(.state("paused"))
        let withdrawn = await eventually { log.withdrawn == ["t2a1"] }
        XCTAssertTrue(withdrawn)
        XCTAssertTrue(gate.wasCancelled, "the dialog task is cancelled so the host can close it")
        gate.open(true) // a late click
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(core.sent.contains { $0.type == "confirm" }, "\(core.sent)")
        XCTAssertEqual(session.state, "paused")
        session.stop()
    }

    func testConfirmWithdrawnOnTakeoverAndOnNewUtterance() async throws {
        for trigger in ["user_activity", "utterance"] {
            let core = LiveFakeCore()
            let gate = Gate()
            let desktop = LiveTestDesktop()
            let (session, log) = make(core, desktop, confirm: { _, _ in await gate.wait() })
            core.emit(.state("acting"),
                      .confirmRequest(id: "t3a1", action: Action(.click(target: "e4"), irreversible: true), reason: "delete"),
                      .action(id: "t3a2", step: 1, action: .click("e3")))
            let asked = await eventually { log.all.contains { if case .confirmRequested = $0 { return true }; return false } }
            XCTAssertTrue(asked, trigger)
            if trigger == "user_activity" { try session.userActivity("mouse") } else { try session.say("아니 취소해", final: true) }
            let withdrawn = await eventually { log.withdrawn == ["t3a1"] }
            XCTAssertTrue(withdrawn, trigger)
            gate.open(true)
            // The held action is released after the withdrawal: dropped after a takeover, run
            // after a correction (the core decides what to do with its result).
            let released = await eventually { core.results.count == 1 }
            XCTAssertTrue(released, trigger)
            if trigger == "user_activity" {
                XCTAssertEqual(core.results.first, ActionResult(id: "t3a2", ok: false, error: "paused by user"))
                XCTAssertTrue(desktop.performed.isEmpty)
            } else {
                XCTAssertEqual(core.results.first, ActionResult(id: "t3a2", ok: true))
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertFalse(core.sent.contains { $0.type == "confirm" }, "\(trigger): \(core.sent)")
            session.stop()
        }
    }
}
