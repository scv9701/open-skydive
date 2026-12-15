import Foundation
import XCTest
@testable import SkydiveKit

final class ProtocolTests: XCTestCase {
    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T, file: StaticString = #filePath, line: UInt = #line) throws {
        let data = try NDJSON.line(value)
        XCTAssertEqual(data.last, 0x0A, file: file, line: line)
        XCTAssertEqual(data.filter { $0 == 0x0A }.count, 1, "exactly one newline per message", file: file, line: line)
        let back = try JSONDecoder().decode(T.self, from: data)
        XCTAssertEqual(back, value, file: file, line: line)
    }

    // MARK: Actions (the exact lines from PROTOCOL.md)

    func testDecodeAllProtocolActions() throws {
        let cases: [(String, Action)] = [
            (#"{"action":"click","target":"e3"}"#, .click("e3")),
            (#"{"action":"type","text":"hello"}"#, .typeText("hello")),
            (#"{"action":"key","keys":"cmd+s"}"#, .key("cmd+s")),
            (#"{"action":"scroll","target":"e1","dy":-5}"#, .scroll("e1", dy: -5)),
            (#"{"action":"open_app","name":"Notes"}"#, .openApp("Notes")),
            (#"{"action":"wait","ms":300}"#, .wait(300)),
            (#"{"action":"done","summary":"saved the note"}"#, .done("saved the note")),
            (#"{"action":"ask","question":"which file?"}"#, .ask("which file?")),
        ]
        for (json, expected) in cases {
            let a = try NDJSON.decode(Action.self, from: json)
            XCTAssertEqual(a, expected, json)
            try roundTrip(a)
            // Re-encoding yields the same JSON object as the spec line.
            let reencoded = try object(try NDJSON.encoder().encode(a))
            let original = try object(Data(json.utf8))
            XCTAssertEqual(NSDictionary(dictionary: reencoded), NSDictionary(dictionary: original), json)
        }
    }

    func testIrreversibleAndUnknownActions() throws {
        let a = try NDJSON.decode(Action.self, from: #"{"action":"click","target":"e4","irreversible":true}"#)
        XCTAssertEqual(a.kind, .click(target: "e4"))
        XCTAssertEqual(a.irreversible, true)
        XCTAssertEqual(try object(try NDJSON.encoder().encode(a))["irreversible"] as? Bool, true)

        let u = try NDJSON.decode(Action.self, from: #"{"action":"drag","from":"e1"}"#)
        XCTAssertEqual(u.kind, .unknown(name: "drag"))
        XCTAssertEqual(u.name, "drag")
    }

    // MARK: Host -> Core

    func testHostMessagesEncodeWithSnakeCaseKeys() throws {
        let obs = Observation(seq: 7, app: "Notes",
                              ui: [Element(id: "e3", role: "button", label: "Save", frame: [1, 2, 3, 4], enabled: true)],
                              screenshotPngB64: "iVBORw0=", note: "hi")
        let o = try object(try NDJSON.encoder().encode(HostMessage.observation(obs)))
        XCTAssertEqual(o["type"] as? String, "observation")
        XCTAssertEqual((o["seq"] as? NSNumber)?.intValue, 7)
        XCTAssertEqual(o["app"] as? String, "Notes")
        XCTAssertEqual(o["screenshot_png_b64"] as? String, "iVBORw0=")
        XCTAssertEqual(o["note"] as? String, "hi")
        let ui = try XCTUnwrap(o["ui"] as? [[String: Any]])
        XCTAssertEqual(ui.first?["id"] as? String, "e3")
        XCTAssertEqual((ui.first?["frame"] as? [NSNumber])?.map(\.doubleValue), [1, 2, 3, 4])
        XCTAssertNil(ui.first?["value"], "nil optionals are omitted")

        let r = try object(try NDJSON.encoder().encode(HostMessage.actionResult(ActionResult(id: "a1", ok: false, error: "boom"))))
        XCTAssertEqual(r["type"] as? String, "action_result")
        XCTAssertEqual(r["error"] as? String, "boom")

        let s = try object(try NDJSON.encoder().encode(HostMessage.shutdown))
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s["type"] as? String, "shutdown")
    }

    func testHostMessagesRoundTrip() throws {
        try roundTrip(HostMessage.start(task: "메모에 '안녕 Skydive' 라고 쓰고 저장해줘"))
        try roundTrip(HostMessage.observation(Observation(seq: 1, app: "Notes",
                                                          ui: [Element(id: "e2", role: "textfield", label: "Note body", value: "a\nb")])))
        try roundTrip(HostMessage.actionResult(ActionResult(id: "s1a2", ok: true)))
        try roundTrip(HostMessage.confirm(id: "s1a1", approved: false))
        try roundTrip(HostMessage.interrupt(text: "no, write it in English"))
        try roundTrip(HostMessage.reset)
        try roundTrip(HostMessage.shutdown)
    }

    func testResetMessage() throws {
        let data = try NDJSON.line(HostMessage.reset)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "{\"type\":\"reset\"}\n")
        XCTAssertEqual(try NDJSON.decode(HostMessage.self, from: #"{"type":"reset"}"#), .reset)
        XCTAssertEqual(HostMessage.reset.type, "reset")
    }

    // MARK: Core -> Host

    func testDecodeCoreEvents() throws {
        let lines: [(String, AgentEvent)] = [
            (#"{"type":"ready","model":"qwen4-35b-a3b","base_url":"http://127.0.0.1:30590/v1"}"#,
             .ready(model: "qwen4-35b-a3b", baseURL: "http://127.0.0.1:30590/v1")),
            (#"{"type":"request_observation","seq":1}"#, .requestObservation(seq: 1)),
            (#"{"type":"action","id":"a1","step":1,"action":{"action":"click","target":"e2"}}"#,
             .action(id: "a1", step: 1, action: .click("e2"))),
            (#"{"type":"confirm_request","id":"a9","action":{"action":"click","target":"e4","irreversible":true},"reason":"irreversible: Delete note"}"#,
             .confirmRequest(id: "a9", action: Action(.click(target: "e4"), irreversible: true), reason: "irreversible: Delete note")),
            (#"{"type":"metrics","step":1,"ttft_ms":120,"first_action_ms":180,"total_ms":600,"actions":3}"#,
             .metrics(Metrics(step: 1, ttftMs: 120, firstActionMs: 180, totalMs: 600, actions: 3))),
            (#"{"type":"metrics","step":2,"ttft_ms":90,"total_ms":200,"actions":0}"#,
             .metrics(Metrics(step: 2, ttftMs: 90, firstActionMs: nil, totalMs: 200, actions: 0))),
            (#"{"type":"log","level":"info","message":"planning"}"#, .log(level: "info", message: "planning")),
            (#"{"type":"finished","summary":"saved","steps":2,"ok":true}"#, .finished(summary: "saved", steps: 2, ok: true)),
            (#"{"type":"error","message":"LLM unreachable"}"#, .error(message: "LLM unreachable")),
            (#"{"type":"something_new","x":1}"#, .unknown(type: "something_new")),
        ]
        for (json, expected) in lines {
            let ev = try NDJSON.decode(AgentEvent.self, from: json)
            XCTAssertEqual(ev, expected, json)
            if case .unknown = ev { continue }
            try roundTrip(ev)
            let reencoded = try object(try NDJSON.encoder().encode(ev))
            XCTAssertEqual(NSDictionary(dictionary: reencoded), NSDictionary(dictionary: try object(Data(json.utf8))), json)
        }
    }

    // MARK: Config

    func testLLMConfigNeverPrintsKey() {
        let c = LLMConfig.resolve(environment: ["SKYDIVE_LLM_API_KEY": "sk-secret-123"])
        XCTAssertTrue(c.hasAPIKey)
        XCTAssertEqual(c.apiKeySource, "env")
        XCTAssertEqual(c.childEnvironment()["SKYDIVE_LLM_API_KEY"], "sk-secret-123")
        XCTAssertFalse(String(describing: c).contains("sk-secret-123"))
        XCTAssertFalse(String(reflecting: c).contains("sk-secret-123"))
        var dumped = ""
        dump(c, to: &dumped)
        XCTAssertFalse(dumped.contains("sk-secret-123"))
    }
}
