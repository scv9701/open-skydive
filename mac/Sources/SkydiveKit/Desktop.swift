import Foundation

/// Outcome of executing one UI action on a desktop.
public struct ActionOutcome: Equatable, Sendable {
    public var ok: Bool
    public var error: String?
    public init(ok: Bool, error: String? = nil) { self.ok = ok; self.error = error }
    public static let success = ActionOutcome(ok: true)
    public static func failure(_ msg: String) -> ActionOutcome { ActionOutcome(ok: false, error: msg) }
}

/// Something that can be observed and driven: the real macOS desktop or a simulator.
/// `wait`, `done` and `ask` are handled by `Session` and never reach `perform`.
public protocol Desktop: AnyObject, Sendable {
    /// Current UI. `seq` is filled in by the session.
    func observe() async -> Observation
    func perform(_ action: Action) async -> ActionOutcome
}

/// The simulated `Notes` app from PROTOCOL.md (mirrors the Rust `--sim` desktop).
public actor SimulatedDesktop: Desktop {
    public enum Status: String, Sendable { case unsaved, saved, deleted }

    public private(set) var text: String
    public private(set) var status: Status
    public private(set) var focused: String?

    public init(text: String = "", status: Status = .unsaved) {
        self.text = text
        self.status = status
    }

    public func observe() async -> Observation {
        Observation(app: "Notes", ui: elements())
    }

    public func elements() -> [Element] {
        [
            Element(id: "e1", role: "window", label: "Untitled note", frame: [0, 0, 600, 400]),
            Element(id: "e2", role: "textfield", label: "Note body", value: text, frame: [20, 40, 560, 280]),
            Element(id: "e3", role: "button", label: "Save", frame: [20, 340, 100, 32]),
            Element(id: "e4", role: "button", label: "Delete note", frame: [140, 340, 120, 32]),
            Element(id: "e5", role: "statictext", label: "status", value: status.rawValue, frame: [300, 346, 200, 20]),
        ]
    }

    public func perform(_ action: Action) async -> ActionOutcome {
        switch action.kind {
        case .click(let target): return click(target)
        case .typeText(let t):
            guard focused == "e2" else { return .failure("no focused text field (click e2 first)") }
            text += t
            status = .unsaved
            return .success
        case .key(let keys):
            let norm = keys.lowercased().replacingOccurrences(of: " ", with: "")
            if ["cmd+s", "command+s", "meta+s", "super+s"].contains(norm) { return click("e3") }
            return .failure("unsupported key combo in simulator: \(keys)")
        case .scroll(let target, _):
            if let t = target, !isKnown(t) { return .failure("unknown target \(t)") }
            return .success
        case .openApp(let name):
            let n = name.lowercased()
            return (n == "notes" || n == "메모") ? .success : .failure("app not available in simulator: \(name)")
        case .wait, .done, .ask:
            return .success
        case .unknown(let name):
            return .failure("unknown action \(name)")
        }
    }

    private func isKnown(_ id: String) -> Bool { ["e1", "e2", "e3", "e4", "e5"].contains(id) }

    private func click(_ target: String) -> ActionOutcome {
        switch target {
        case "e2": focused = "e2"
        case "e3": status = .saved
        case "e4": text = ""; status = .deleted
        case "e1", "e5": break
        default: return .failure("unknown target \(target)")
        }
        return .success
    }

    /// Human-readable final state, e.g. for the CLI summary.
    public func stateDescription() -> String {
        "Notes: text=\"\(text)\" status=\(status.rawValue) focused=\(focused ?? "-")"
    }
}
