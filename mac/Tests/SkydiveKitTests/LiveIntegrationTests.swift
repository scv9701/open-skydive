import Foundation
import XCTest
@testable import SkydiveKit

/// Swift `LiveSession` against the real Rust core (`skydive-agent`) and the mock LLM, on the
/// simulated desktop: proves the two v0.3 implementations agree on the wire.
/// Opt-in: runs when `SKYDIVE_AGENT_PATH` and `SKYDIVE_LLM_BASE_URL` point at a built agent and a
/// running mock-llm (scripts/e2e.sh sets both); skipped otherwise.
final class LiveIntegrationTests: XCTestCase {
    func testSpokenCommandsFollowUpAndTakeoverAgainstRealCore() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let agentPath = env["SKYDIVE_AGENT_PATH"], env["SKYDIVE_LLM_BASE_URL"] != nil,
              FileManager.default.isExecutableFile(atPath: agentPath) else {
            throw XCTSkip("set SKYDIVE_AGENT_PATH and SKYDIVE_LLM_BASE_URL (scripts/e2e.sh does)")
        }
        // A key in the environment keeps LLMConfig away from the Keychain (which would put a
        // permission dialog on screen); the mock accepts any key.
        var childEnv = env
        if (childEnv["SKYDIVE_LLM_API_KEY"] ?? "").isEmpty { childEnv["SKYDIVE_LLM_API_KEY"] = "e2e-dummy-key" }
        let cfg = LLMConfig.resolve(environment: childEnv)
        let bridge = AgentBridge(executableURL: URL(fileURLWithPath: agentPath), environment: cfg.childEnvironment())
        try bridge.start()
        defer { bridge.shutdown(timeout: 2) }

        let desktop = SimulatedDesktop()
        let events = LiveLog()
        let session = LiveSession(transport: bridge, desktop: desktop, confirm: { _, _ in true },
                                  onEvent: { events.add($0) })
        session.start()

        func waitFinished(_ n: Int, _ what: String) async throws {
            for _ in 0..<200 where events.finished.count < n { try await Task.sleep(nanoseconds: 50_000_000) }
            XCTAssertGreaterThanOrEqual(events.finished.count, n, "\(what): \(events.finished)")
        }

        // 1) spoken (partial, then final) compound command
        try session.say("README", final: false)
        try session.say("README 열고 뒤로 가서 mac 폴더 열어줘", final: true)
        try await waitFinished(1, "first goal")
        XCTAssertEqual(events.finished.first?.ok, true)

        // 2) follow-up that only makes sense with the earlier context
        try session.say("뒤로 가서 docs 폴더 열어줘", final: true)
        try await waitFinished(2, "follow-up")
        XCTAssertEqual(events.finished.last?.ok, true, "\(events.finished)")
        let path = await desktop.path
        XCTAssertEqual(path, "/docs")

        // 3) the user grabs the mouse right after the first action of a new goal
        let executedBefore = events.executedCount
        try session.say("메모에 '중단' 라고 쓰고 저장해줘", final: true)
        for _ in 0..<200 where events.executedCount == executedBefore { try await Task.sleep(nanoseconds: 10_000_000) }
        try session.userActivity("mouse")
        try await waitFinished(3, "takeover")
        XCTAssertTrue(events.finished.last?.summary.hasPrefix("paused") ?? false, "\(events.finished)")
        for _ in 0..<100 where session.state != "paused" { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(session.state, "paused")
        let status = await desktop.status
        XCTAssertNotEqual(status, .saved, "the goal was stopped before Save")

        // the session lives on: a new command after the takeover works
        try session.say("메모에 '다시' 라고 쓰고 저장해줘", final: true)
        try await waitFinished(4, "after takeover")
        XCTAssertEqual(events.finished.last?.ok, true, "\(events.finished)")
        session.stop()
    }
}

final class LiveLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _finished: [(summary: String, ok: Bool)] = []
    private var _executed = 0
    func add(_ e: LiveEvent) {
        lock.withLock {
            switch e {
            case .finished(let s, _, let ok): _finished.append((s, ok))
            case .actionExecuted: _executed += 1
            default: break
            }
        }
    }
    var finished: [(summary: String, ok: Bool)] { lock.withLock { _finished } }
    var executedCount: Int { lock.withLock { _executed } }
}
