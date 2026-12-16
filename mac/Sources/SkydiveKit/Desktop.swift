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
    /// Waits until the screen stops changing (a page finished loading, an animation ended), at
    /// most `maxMs`; returns how long it waited. Answers `request_observation{settle:true}` so
    /// the model does not have to guess `wait` durations (LIVE.md §2.4).
    func waitForSettle(maxMs: UInt64) async -> UInt64
}

extension Desktop {
    /// Desktops that cannot tell whether the screen is still changing (e.g. the simulator, whose
    /// actions take effect immediately) are always settled.
    public func waitForSettle(maxMs: UInt64) async -> UInt64 { 0 }
}

/// The simulated desktop from PROTOCOL.md (mirrors the Rust `--sim` desktop): two apps, `Notes`
/// (frontmost at start) and `Browser` (a fake file browser of this repo); `open_app` switches.
public actor SimulatedDesktop: Desktop {
    public enum Status: String, Sendable { case unsaved, saved, deleted }
    public enum App: String, Sendable { case notes = "Notes", browser = "Browser" }

    // Notes
    public private(set) var text: String
    public private(set) var status: Status
    public private(set) var focused: String?

    // Browser
    public private(set) var frontApp: App = .notes
    public private(set) var path = "/"
    public private(set) var backStack: [String] = []
    /// Navigation generation: +1 on every successful link click or Back; element ids are
    /// `e{20*gen + i}`, so ids from an earlier page go stale.
    public private(set) var gen = 0

    /// Folder contents of the fake repo tree. Names containing a `.` are files.
    public static let tree: [String: [String]] = [
        "/": ["README.md", "core", "mac", "docs", "scripts"],
        "/core": ["Cargo.toml", "crates", "README.md"],
        "/mac": ["Package.swift", "README.md", "Sources"],
        "/docs": ["ARCHITECTURE.md", "PROTOCOL.md", "RESEARCH.md"],
        "/scripts": ["e2e.sh", "run-local-llm.sh", "build-app.sh"],
        "/core/crates": [],
        "/mac/Sources": [],
    ]

    public init(text: String = "", status: Status = .unsaved) {
        self.text = text
        self.status = status
    }

    public func observe() async -> Observation {
        Observation(app: frontApp.rawValue, ui: elements())
    }

    /// Elements of the frontmost app.
    public func elements() -> [Element] {
        frontApp == .notes ? notesElements() : browserElements()
    }

    public func notesElements() -> [Element] {
        [
            Element(id: "e1", role: "window", label: "Untitled note", frame: [0, 0, 600, 400]),
            Element(id: "e2", role: "textfield", label: "Note body", value: text, frame: [20, 40, 560, 280]),
            Element(id: "e3", role: "button", label: "Save", frame: [20, 340, 100, 32]),
            Element(id: "e4", role: "button", label: "Delete note", frame: [140, 340, 120, 32]),
            Element(id: "e5", role: "statictext", label: "status", value: status.rawValue, frame: [300, 346, 200, 20]),
        ]
    }

    public func browserElements() -> [Element] {
        func id(_ i: Int) -> String { "e\(20 * gen + i)" }
        var els = [
            Element(id: id(1), role: "window", label: "open-skydive — \(path)", frame: [0, 0, 800, 600]),
            Element(id: id(2), role: "button", label: "Back", frame: [10, 10, 60, 28]),
            Element(id: id(3), role: "statictext", label: "path", value: path, frame: [80, 14, 700, 20]),
        ]
        if let entries = Self.tree[path] {
            for (k, name) in entries.enumerated() {
                els.append(Element(id: id(4 + k), role: "link", label: name,
                                   frame: [20, Double(50 + 24 * k), 400, 20]))
            }
        } else {
            els.append(Element(id: id(4), role: "statictext", label: "content",
                               value: "# \(Self.name(of: path))", frame: [20, 50, 760, 500]))
        }
        return els
    }

    public func perform(_ action: Action) async -> ActionOutcome {
        if case .openApp(let name) = action.kind { return openApp(name) }
        switch action.kind {
        case .wait, .done, .ask: return .success
        case .unknown(let name): return .failure("unknown action \(name)")
        default: break
        }
        return frontApp == .notes ? performNotes(action) : performBrowser(action)
    }

    private func openApp(_ name: String) -> ActionOutcome {
        switch name.lowercased() {
        case "notes", "메모": frontApp = .notes
        case "browser": frontApp = .browser
        default: return .failure("app not available in simulator: \(name)")
        }
        return .success
    }

    // MARK: Notes

    private func performNotes(_ action: Action) -> ActionOutcome {
        switch action.kind {
        case .click(let target): return clickNotes(target)
        case .typeText(let t):
            guard focused == "e2" else { return .failure("no focused text field (click e2 first)") }
            text += t
            status = .unsaved
            return .success
        case .key(let keys):
            if ["cmd+s", "command+s", "meta+s", "super+s"].contains(Self.normKeys(keys)) { return clickNotes("e3") }
            return .failure("unsupported key combo in simulator: \(keys)")
        case .scroll(let target, _):
            if let t = target, !["e1", "e2", "e3", "e4", "e5"].contains(t) { return .failure("unknown target \(t)") }
            return .success
        default:
            return .success
        }
    }

    private func clickNotes(_ target: String) -> ActionOutcome {
        switch target {
        case "e2": focused = "e2"
        case "e3": status = .saved
        case "e4": text = ""; status = .deleted
        case "e1", "e5": break
        default: return .failure("unknown target \(target)")
        }
        return .success
    }

    // MARK: Browser

    private func performBrowser(_ action: Action) -> ActionOutcome {
        switch action.kind {
        case .click(let target):
            guard let el = browserElements().first(where: { $0.id == target }) else {
                return .failure("unknown target \(target)")
            }
            switch el.role {
            case "link":
                backStack.append(path)
                path = Self.join(path, el.label)
                gen += 1
                return .success
            case "button" where el.label == "Back":
                return back()
            default:
                return .success
            }
        case .typeText:
            return .failure("no text field in Browser")
        case .key(let keys):
            if ["cmd+[", "command+[", "meta+[", "super+["].contains(Self.normKeys(keys)) { return back() }
            return .failure("unsupported key combo in simulator: \(keys)")
        case .scroll:
            return .success
        default:
            return .success
        }
    }

    private func back() -> ActionOutcome {
        guard let prev = backStack.popLast() else { return .failure("no history") }
        path = prev
        gen += 1
        return .success
    }

    private static func join(_ dir: String, _ name: String) -> String {
        dir == "/" ? "/" + name : dir + "/" + name
    }

    private static func name(of path: String) -> String {
        String(path.split(separator: "/").last ?? "")
    }

    private static func normKeys(_ keys: String) -> String {
        keys.lowercased().replacingOccurrences(of: " ", with: "")
    }

    /// Human-readable final state of both apps, e.g. for the CLI summary.
    public func stateDescription() -> String {
        let back = backStack.isEmpty ? "[]" : "[" + backStack.joined(separator: ", ") + "]"
        return "front=\(frontApp.rawValue) | Notes: text=\"\(text)\" status=\(status.rawValue) focused=\(focused ?? "-")"
            + " | Browser: path=\(path) back=\(back) gen=\(gen)"
    }
}
