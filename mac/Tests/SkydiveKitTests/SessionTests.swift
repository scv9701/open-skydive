import Foundation
import XCTest
@testable import SkydiveKit

final class SimulatedDesktopTests: XCTestCase {
    func testInitialObservationMatchesProtocolTable() async {
        let d = SimulatedDesktop()
        let o = await d.observe()
        XCTAssertEqual(o.app, "Notes")
        XCTAssertEqual(o.ui.map(\.id), ["e1", "e2", "e3", "e4", "e5"])
        XCTAssertEqual(o.ui.map(\.role), ["window", "textfield", "button", "button", "statictext"])
        XCTAssertEqual(o.ui.map(\.label), ["Untitled note", "Note body", "Save", "Delete note", "status"])
        XCTAssertEqual(o.ui[1].value, "")
        XCTAssertEqual(o.ui[4].value, "unsaved")
        XCTAssertNil(o.ui[0].value)
    }

    func testTypeSaveDeleteFlow() async {
        let d = SimulatedDesktop()
        // type without focus fails
        var r = await d.perform(.typeText("x"))
        XCTAssertFalse(r.ok)

        r = await d.perform(.click("e2")); XCTAssertTrue(r.ok)
        r = await d.perform(.typeText("안녕 ")); XCTAssertTrue(r.ok)
        r = await d.perform(.typeText("Skydive")); XCTAssertTrue(r.ok)
        var o = await d.observe()
        XCTAssertEqual(o.ui[1].value, "안녕 Skydive")
        XCTAssertEqual(o.ui[4].value, "unsaved")

        r = await d.perform(.click("e3")); XCTAssertTrue(r.ok)
        o = await d.observe()
        XCTAssertEqual(o.ui[4].value, "saved")

        // typing again sets unsaved; cmd+s saves
        _ = await d.perform(.typeText("!"))
        o = await d.observe(); XCTAssertEqual(o.ui[4].value, "unsaved")
        r = await d.perform(.key("cmd+s")); XCTAssertTrue(r.ok)
        o = await d.observe(); XCTAssertEqual(o.ui[4].value, "saved")

        r = await d.perform(.click("e4")); XCTAssertTrue(r.ok)
        o = await d.observe()
        XCTAssertEqual(o.ui[1].value, "")
        XCTAssertEqual(o.ui[4].value, "deleted")
    }

    func testUnknownTargetFails() async {
        let d = SimulatedDesktop()
        let r = await d.perform(.click("e99"))
        XCTAssertFalse(r.ok)
        XCTAssertNotNil(r.error)
        let s = await d.perform(.scroll("e42", dy: 3))
        XCTAssertFalse(s.ok)
        let u = await d.perform(Action(.unknown(name: "drag")))
        XCTAssertFalse(u.ok)
    }
}

/// In-process stand-in for `skydive-agent` that implements the mock-LLM policy from PROTOCOL.md
/// on top of the real message flow. Records everything the host sends.
final class FakeAgent: AgentTransport, @unchecked Sendable {
    let events: AsyncStream<AgentEvent>
    private let cont: AsyncStream<AgentEvent>.Continuation
    private let lock = NSLock()
    private(set) var sent: [HostMessage] = []
    private var task = ""
    private var seq: UInt64 = 0
    private var step: UInt32 = 0
    private var pending = Set<String>()
    private var deleteDone = false

    init() {
        var c: AsyncStream<AgentEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        cont = c
        cont.yield(.ready(model: "fake", baseURL: "memory://"))
    }

    var sentSnapshot: [HostMessage] { lock.lock(); defer { lock.unlock() }; return sent }

    func send(_ message: HostMessage) throws {
        lock.lock(); defer { lock.unlock() }
        sent.append(message)
        switch message {
        case .start(let t):
            task = t
            requestObservation()
        case .observation(let o):
            XCTAssertEqual(o.seq, seq, "observation must echo request seq")
            plan(o)
        case .actionResult(let r):
            pending.remove(r.id)
            if pending.isEmpty { requestObservation() }
        case .confirm(let id, let approved):
            // Like the real core: an approved action is re-emitted as `action` with the same id.
            if approved {
                cont.yield(.action(id: id, step: step, action: Action(.click(target: "e4"), irreversible: true)))
            } else {
                pending.remove(id); deleteDone = true
                if pending.isEmpty { requestObservation() }
            }
        case .interrupt, .reset, .shutdown, .utterance, .userActivity:
            break
        }
    }

    private func requestObservation() {
        seq += 1
        cont.yield(.requestObservation(seq: seq))
    }

    private func plan(_ o: Observation) {
        step += 1
        let status = o.ui.first { $0.label == "status" }?.value ?? ""
        let wantsDelete = task.contains("delete") || task.contains("삭제")
        if wantsDelete && status != "deleted" && !deleteDone {
            let id = "s\(step)a1"
            pending.insert(id)
            cont.yield(.confirmRequest(id: id, action: Action(.click(target: "e4"), irreversible: true),
                                       reason: "irreversible: Delete note"))
            return
        }
        if status == "saved" || status == "deleted" || deleteDone {
            cont.yield(.metrics(Metrics(step: step, ttftMs: 5, totalMs: 10, actions: 1)))
            cont.yield(.finished(summary: "note is \(status)", steps: step, ok: true))
            cont.finish()
            return
        }
        let actions: [Action] = [.click("e2"), .typeText("안녕 Skydive"), .click("e3")]
        for (i, a) in actions.enumerated() {
            let id = "s\(step)a\(i + 1)"
            pending.insert(id)
            cont.yield(.action(id: id, step: step, action: a))
        }
        cont.yield(.metrics(Metrics(step: step, ttftMs: 5, firstActionMs: 7, totalMs: 20, actions: 3)))
    }
}

final class SessionTests: XCTestCase {
    func testWriteAndSaveTask() async throws {
        let agent = FakeAgent()
        let desktop = SimulatedDesktop()
        let events = EventLog()
        let session = Session(transport: agent, desktop: desktop, confirm: { _, _ in
            XCTFail("no confirmation expected"); return false
        }, onEvent: { events.add($0) })

        let r = try await session.run(task: "메모에 '안녕 Skydive' 라고 쓰고 저장해줘")
        XCTAssertTrue(r.ok)
        XCTAssertEqual(r.steps, 2)
        XCTAssertEqual(r.actionsExecuted, 3)
        XCTAssertEqual(r.actionsFailed, 0)
        XCTAssertEqual(r.metrics.count, 2)
        let text = await desktop.text
        let status = await desktop.status
        XCTAssertEqual(text, "안녕 Skydive")
        XCTAssertEqual(status, .saved)

        // Host sent: start, observation(1), 3 results, observation(2)
        let types = agent.sentSnapshot.map(\.type)
        XCTAssertEqual(types, ["start", "observation", "action_result", "action_result", "action_result", "observation"])
        XCTAssertEqual(events.count { if case .actionExecuted = $0 { return true }; return false }, 3)
    }

    func testConfirmApprovedExecutesDelete() async throws {
        let agent = FakeAgent()
        let desktop = SimulatedDesktop(text: "old", status: .saved)
        let asked = EventLog()
        let session = Session(transport: agent, desktop: desktop, confirm: { action, reason in
            asked.add(.log(level: "confirm", message: "\(action.compactDescription) | \(reason)"))
            return true
        })
        let r = try await session.run(task: "delete the note")
        XCTAssertTrue(r.ok)
        XCTAssertEqual(asked.all.count, 1)
        let status = await desktop.status
        XCTAssertEqual(status, .deleted)
        let sent = agent.sentSnapshot
        XCTAssertTrue(sent.contains(.confirm(id: "s1a1", approved: true)))
        XCTAssertTrue(sent.contains(.actionResult(ActionResult(id: "s1a1", ok: true))))
    }

    func testConfirmDeniedDoesNotExecute() async throws {
        let agent = FakeAgent()
        let desktop = SimulatedDesktop(text: "keep me", status: .saved)
        let session = Session(transport: agent, desktop: desktop, confirm: { _, _ in false })
        _ = try await session.run(task: "delete the note")
        let text = await desktop.text
        XCTAssertEqual(text, "keep me")
        XCTAssertTrue(agent.sentSnapshot.contains(.confirm(id: "s1a1", approved: false)))
        XCTAssertFalse(agent.sentSnapshot.contains { if case .actionResult = $0 { return true }; return false })
    }

    func testErrorEventThrows() async {
        let t = ScriptedTransport(events: [.error(message: "LLM unreachable")])
        let session = Session(transport: t, desktop: SimulatedDesktop(), confirm: { _, _ in false })
        do {
            _ = try await session.run(task: "x")
            XCTFail("expected error")
        } catch SessionError.agentError(let m) {
            XCTAssertEqual(m, "LLM unreachable")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testAgentExitThrows() async {
        let t = ScriptedTransport(events: [.log(level: "info", message: "bye")])
        let session = Session(transport: t, desktop: SimulatedDesktop(), confirm: { _, _ in false })
        do {
            _ = try await session.run(task: "x")
            XCTFail("expected error")
        } catch SessionError.agentExited {
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testDuplicateActionIdIsNotExecutedTwice() async throws {
        let t = ScriptedTransport(events: [
            .action(id: "a1", step: 1, action: .click("e2")),
            .action(id: "a2", step: 1, action: .typeText("x")),
            .action(id: "a2", step: 1, action: .typeText("x")),
            .finished(summary: "ok", steps: 1, ok: true),
        ])
        let d = SimulatedDesktop()
        let r = try await Session(transport: t, desktop: d, confirm: { _, _ in false }).run(task: "x")
        XCTAssertEqual(r.actionsExecuted, 2)
        let text = await d.text
        XCTAssertEqual(text, "x")
        XCTAssertEqual(t.sent.filter { $0.type == "action_result" }.count, 3)
    }
}

/// Emits a fixed list of events, then finishes.
final class ScriptedTransport: AgentTransport, @unchecked Sendable {
    let events: AsyncStream<AgentEvent>
    private let lock = NSLock()
    private var _sent: [HostMessage] = []
    var sent: [HostMessage] { lock.lock(); defer { lock.unlock() }; return _sent }

    init(events list: [AgentEvent]) {
        events = AsyncStream { c in
            for e in list { c.yield(e) }
            c.finish()
        }
    }

    func send(_ message: HostMessage) throws {
        lock.lock(); _sent.append(message); lock.unlock()
    }
}

final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [SessionEvent] = []
    func add(_ e: SessionEvent) { lock.lock(); events.append(e); lock.unlock() }
    var all: [SessionEvent] { lock.lock(); defer { lock.unlock() }; return events }
    func count(where f: (SessionEvent) -> Bool) -> Int { all.filter(f).count }
}

/// Records performed actions; each takes `delay` (like a real click + UI settle).
final class SlowDesktop: Desktop, @unchecked Sendable {
    private let inner = SimulatedDesktop()
    private let lock = NSLock()
    private var _performed: [Action] = []
    var performed: [Action] { lock.withLock { _performed } }
    let delayNs: UInt64
    init(delayMs: UInt64) { delayNs = delayMs * 1_000_000 }
    func observe() async -> Observation { await inner.observe() }
    func perform(_ action: Action) async -> ActionOutcome {
        lock.withLock { _performed.append(action) }
        try? await Task.sleep(nanoseconds: delayNs)
        return await inner.perform(action)
    }
}

final class SessionCancelTests: XCTestCase {
    /// Stop mid-batch: actions the agent already sent must not run after the stop
    /// (seen live: "step 10: open_app Google Chrome" right after "stopped").
    func testCancelStopsQueuedActions() async {
        let agent = FakeAgent()
        let desktop = SlowDesktop(delayMs: 300)
        let session = Session(transport: agent, desktop: desktop, confirm: { _, _ in false })
        let run = Task { try await session.run(task: "메모에 '안녕 Skydive' 라고 쓰고 저장해줘") }
        try? await Task.sleep(nanoseconds: 100_000_000) // first click is in progress
        run.cancel()
        do {
            _ = try await run.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(desktop.performed.count, 1, "\(desktop.performed)")
        XCTAssertFalse(session.running)
    }
}
