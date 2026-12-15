import Foundation
import XCTest
@testable import SkydiveKit

final class AgentBridgeTests: XCTestCase {
    /// Spawns a tiny shell "agent": it reads `start`, emits events (one using an env var),
    /// writes to stderr, waits for the observation, then finishes.
    func testRealProcessPipesAndEnvironment() async throws {
        let script = #"""
        read start
        printf '{"type":"ready","model":"%s","base_url":"x"}\n' "$SKYDIVE_LLM_MODEL"
        echo "hello from stderr" >&2
        echo 'not json'
        printf '{"type":"request_observation","seq":1}\n'
        read obs
        case "$obs" in *'"seq":1'*) ok=true;; *) ok=false;; esac
        printf '{"type":"finished","summary":"%s","steps":1,"ok":%s}\n' "${#SKYDIVE_LLM_API_KEY}" "$ok"
        read shutdown
        """#
        let stderrLines = EventLog()
        let badLines = EventLog()
        var cfg = LLMConfig.resolve(environment: ["SKYDIVE_LLM_API_KEY": "abcd"])
        cfg.model = "test-model"
        let bridge = AgentBridge(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                                 environment: cfg.childEnvironment(),
                                 onStderr: { stderrLines.add(.log(level: "stderr", message: $0)) },
                                 onBadLine: { badLines.add(.log(level: "bad", message: $0)) })
        try bridge.start()
        let events = EventLog()
        let session = Session(transport: bridge, desktop: SimulatedDesktop(), confirm: { _, _ in false },
                              onEvent: { events.add($0) })
        let r = try await session.run(task: "t")
        XCTAssertTrue(r.ok, "agent saw an observation with seq 1")
        XCTAssertEqual(r.summary, "4", "API key reached the child via env (length only)")
        guard case .ready(let model, _)? = events.all.first else { return XCTFail("no ready event") }
        XCTAssertEqual(model, "test-model")
        bridge.shutdown(timeout: 2)
        XCTAssertFalse(bridge.isRunning)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(badLines.all.count, 1)
        XCTAssertTrue(stderrLines.all.contains { if case .log(_, "hello from stderr") = $0 { return true }; return false })
    }
}
