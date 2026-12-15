import Foundation
import XCTest
@testable import SkydiveKit

/// Long-lived fake core: the stream never ends on its own. On every `start` it yields the
/// events scripted for that task (ids restart per task, like the real core).
final class PerTaskTransport: AgentTransport, @unchecked Sendable {
    let events: AsyncStream<AgentEvent>
    private let cont: AsyncStream<AgentEvent>.Continuation
    private let lock = NSLock()
    private var _sent: [HostMessage] = []
    private let scripts: [String: [AgentEvent]]
    var sent: [HostMessage] { lock.withLock { _sent } }

    init(scripts: [String: [AgentEvent]]) {
        self.scripts = scripts
        var c: AsyncStream<AgentEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        cont = c
        cont.yield(.ready(model: "fake", baseURL: "memory://"))
    }

    func yield(_ e: AgentEvent) { cont.yield(e) }
    func finish() { cont.finish() }

    func send(_ message: HostMessage) throws {
        lock.withLock { _sent.append(message) }
        if case .start(let task) = message {
            for e in scripts[task] ?? [] { cont.yield(e) }
        }
    }
}

final class MultiTurnSessionTests: XCTestCase {
    private let typeTask: [AgentEvent] = [
        .requestObservation(seq: 1),
        .action(id: "s1a1", step: 1, action: .click("e2")),
        .action(id: "s1a2", step: 1, action: .typeText("x")),
        .finished(summary: "typed", steps: 1, ok: true),
    ]

    func testSessionIsReusableAndIdsRestartPerTask() async throws {
        let t = PerTaskTransport(scripts: ["first": typeTask, "second": typeTask])
        let d = SimulatedDesktop()
        let readies = EventLog()
        let session = Session(transport: t, desktop: d, confirm: { _, _ in false }, onEvent: { readies.add($0) })

        let r1 = try await session.run(task: "first")
        XCTAssertEqual(r1.actionsExecuted, 2)
        let r2 = try await session.run(task: "second")
        // Same ids s1a1/s1a2 again: executed again, not answered from the previous task's cache.
        XCTAssertEqual(r2.actionsExecuted, 2)
        let text = await d.text
        XCTAssertEqual(text, "xx")
        XCTAssertFalse(session.running)

        let types = t.sent.map(\.type)
        XCTAssertEqual(types, ["start", "observation", "action_result", "action_result",
                               "start", "observation", "action_result", "action_result"])
        XCTAssertEqual(readies.count { if case .ready = $0 { return true }; return false }, 1)
    }

    func testErrorWaitsForFinishedSoNextRunIsClean() async throws {
        let t = PerTaskTransport(scripts: [
            "bad": [.log(level: "warn", message: "llm down"), .error(message: "LLM unreachable"),
                    .finished(summary: "gave up", steps: 0, ok: false)],
            "good": [.finished(summary: "fresh", steps: 1, ok: true)],
        ])
        let session = Session(transport: t, desktop: SimulatedDesktop(), confirm: { _, _ in false })
        do {
            _ = try await session.run(task: "bad")
            XCTFail("expected agentError")
        } catch SessionError.agentError(let m) {
            XCTAssertEqual(m, "LLM unreachable")
        }
        // The stale `finished` of the failed task was consumed; the next run sees its own.
        let r = try await session.run(task: "good")
        XCTAssertEqual(r.summary, "fresh")
        XCTAssertTrue(r.ok)
    }

    func testErrorThenStreamEndStillThrows() async {
        let t = PerTaskTransport(scripts: [:])
        let session = Session(transport: t, desktop: SimulatedDesktop(), confirm: { _, _ in false })
        t.yield(.error(message: "boom")) // agent dies without sending `finished`
        t.finish()
        do {
            _ = try await session.run(task: "x")
            XCTFail("expected error")
        } catch SessionError.agentError(let m) {
            XCTAssertEqual(m, "boom")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testConcurrentRunIsRejected() async throws {
        let t = PerTaskTransport(scripts: [:])
        let session = Session(transport: t, desktop: SimulatedDesktop(), confirm: { _, _ in false })
        let first = Task { try await session.run(task: "hang") }
        // Wait until the first run has sent `start`.
        for _ in 0..<200 where !t.sent.contains(.start(task: "hang")) { try await Task.sleep(nanoseconds: 5_000_000) }
        do {
            _ = try await session.run(task: "second")
            XCTFail("expected alreadyRunning")
        } catch SessionError.alreadyRunning {
        }
        t.yield(.finished(summary: "done", steps: 1, ok: true))
        let r = try await first.value
        XCTAssertEqual(r.summary, "done")
        XCTAssertFalse(t.sent.contains(.start(task: "second")))
    }

    func testResetSendsReset() throws {
        let t = PerTaskTransport(scripts: [:])
        let session = Session(transport: t, desktop: SimulatedDesktop(), confirm: { _, _ in false })
        try session.reset()
        XCTAssertEqual(t.sent, [.reset])
    }
}

final class SimulatedBrowserTests: XCTestCase {
    func testOpenAppSwitchesCaseInsensitively() async {
        let d = SimulatedDesktop()
        var o = await d.observe()
        XCTAssertEqual(o.app, "Notes")

        var r = await d.perform(.openApp("bRoWsEr")); XCTAssertTrue(r.ok)
        o = await d.observe()
        XCTAssertEqual(o.app, "Browser")
        XCTAssertEqual(o.ui.map(\.id), ["e1", "e2", "e3", "e4", "e5", "e6", "e7", "e8"])
        XCTAssertEqual(o.ui.map(\.role), ["window", "button", "statictext", "link", "link", "link", "link", "link"])
        XCTAssertEqual(o.ui.map(\.label), ["open-skydive — /", "Back", "path", "README.md", "core", "mac", "docs", "scripts"])
        XCTAssertEqual(o.ui[2].value, "/")

        r = await d.perform(.openApp("Finder")); XCTAssertFalse(r.ok)
        o = await d.observe(); XCTAssertEqual(o.app, "Browser")

        r = await d.perform(.openApp("NOTES")); XCTAssertTrue(r.ok)
        o = await d.observe()
        XCTAssertEqual(o.app, "Notes")
        XCTAssertEqual(o.ui.map(\.label), ["Untitled note", "Note body", "Save", "Delete note", "status"])
    }

    func testNavigationStaleIdsAndBack() async {
        let d = SimulatedDesktop()
        _ = await d.perform(.openApp("Browser"))

        // Back with empty history fails.
        var r = await d.perform(.click("e2"))
        XCTAssertFalse(r.ok); XCTAssertEqual(r.error, "no history")

        r = await d.perform(.click("e6")); XCTAssertTrue(r.ok) // mac
        var o = await d.observe()
        XCTAssertEqual(o.ui.map(\.id), ["e21", "e22", "e23", "e24", "e25", "e26"])
        XCTAssertEqual(o.ui[0].label, "open-skydive — /mac")
        XCTAssertEqual(o.ui[2].value, "/mac")
        XCTAssertEqual(o.ui.dropFirst(3).map(\.label), ["Package.swift", "README.md", "Sources"])

        // Ids from the previous page are stale now.
        r = await d.perform(.click("e6")); XCTAssertFalse(r.ok)
        r = await d.perform(.click("e4")); XCTAssertFalse(r.ok)

        r = await d.perform(.click("e25")); XCTAssertTrue(r.ok) // README.md (a file)
        o = await d.observe()
        XCTAssertEqual(o.ui.map(\.id), ["e41", "e42", "e43", "e44"])
        XCTAssertEqual(o.ui[2].value, "/mac/README.md")
        XCTAssertEqual(o.ui[3].role, "statictext")
        XCTAssertEqual(o.ui[3].label, "content")
        XCTAssertEqual(o.ui[3].value, "# README.md")

        r = await d.perform(.scroll("e44", dy: -3)); XCTAssertTrue(r.ok)
        r = await d.perform(.typeText("x")); XCTAssertFalse(r.ok)
        let genAfterScroll = await d.gen
        XCTAssertEqual(genAfterScroll, 2)

        r = await d.perform(.click("e42")); XCTAssertTrue(r.ok) // Back -> /mac
        o = await d.observe()
        XCTAssertEqual(o.ui[2].value, "/mac")
        XCTAssertEqual(o.ui.first?.id, "e61")

        r = await d.perform(.key("cmd+[")); XCTAssertTrue(r.ok) // Back -> /
        o = await d.observe()
        XCTAssertEqual(o.ui[2].value, "/")
        XCTAssertEqual(o.ui.first?.id, "e81")
        r = await d.perform(.key("cmd+[")); XCTAssertFalse(r.ok)

        // Empty folder.
        r = await d.perform(.click("e85")); XCTAssertTrue(r.ok) // core
        o = await d.observe()
        let crates = o.ui.first { $0.label == "crates" }!.id
        r = await d.perform(.click(crates)); XCTAssertTrue(r.ok)
        o = await d.observe()
        XCTAssertEqual(o.ui.count, 3)
        XCTAssertEqual(o.ui[2].value, "/core/crates")
        let back = await d.backStack
        XCTAssertEqual(back, ["/", "/core"])
    }

    func testNotesUnchangedWhileBrowserIsFront() async {
        let d = SimulatedDesktop(text: "keep", status: .saved)
        _ = await d.perform(.openApp("Browser"))
        _ = await d.perform(.click("e4")) // README.md link, not "Delete note"
        _ = await d.perform(.key("cmd+s")) // unsupported in Browser
        let text = await d.text, status = await d.status
        XCTAssertEqual(text, "keep"); XCTAssertEqual(status, .saved)
        let desc = await d.stateDescription()
        XCTAssertTrue(desc.contains("front=Browser"), desc)
        XCTAssertTrue(desc.contains("path=/README.md"), desc)
        XCTAssertTrue(desc.contains("status=saved"), desc)
    }
}
