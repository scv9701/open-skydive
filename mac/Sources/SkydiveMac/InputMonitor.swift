// Notices when the person uses the mouse or keyboard while the agent acts, so the agent can
// step back ("moving the mouse takes back control", docs/LIVE.md §2.4). macOS only.
#if os(macOS)
import AppKit
import CoreGraphics
import SkydiveKit

/// Global monitor for real user input in other apps. Events this process posts itself (the
/// executor's clicks and keystrokes, tagged with `AXDesktop.syntheticEventTag`) are ignored.
/// Global monitors never see events aimed at this app, so using the HUD does not count.
///
/// Reports `"mouse"` (button down, scroll, or a move of more than `moveThreshold` points) or
/// `"keyboard"` (key down), at most once per `debounceMs`. Keyboard events need Accessibility
/// permission, which the app already holds to drive other apps.
///
/// Use from the main thread (NSEvent calls the handler there).
public final class InputMonitor {
    public let debounceMs: UInt64
    public let moveThreshold: Double
    private let onActivity: (String) -> Void
    private var monitor: Any?
    /// Reference point for "the mouse moved": where it was at the last report or the last
    /// executor move, so slow drift still adds up and our own moves never count.
    private var anchor: CGPoint?
    private var lastReportMs: UInt64?

    public init(debounceMs: UInt64 = 500, moveThreshold: Double = 8, onActivity: @escaping (String) -> Void) {
        self.debounceMs = debounceMs
        self.moveThreshold = moveThreshold
        self.onActivity = onActivity
    }

    public var isRunning: Bool { monitor != nil }

    public func start() {
        guard monitor == nil else { return }
        anchor = NSEvent.mouseLocation
        monitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown, .mouseMoved]
        ) { [weak self] event in
            self?.handle(event)
        }
    }

    public func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    deinit { stop() }

    private func handle(_ event: NSEvent) {
        let synthetic = event.cgEvent?.getIntegerValueField(.eventSourceUserData) == AXDesktop.syntheticEventTag
        if event.type == .mouseMoved {
            let p = NSEvent.mouseLocation
            if synthetic { anchor = p; return }
            guard let a = anchor else { anchor = p; return }
            guard hypot(p.x - a.x, p.y - a.y) > moveThreshold else { return }
            anchor = p
            report("mouse")
            return
        }
        if synthetic { return }
        if event.type == .keyDown { report("keyboard") } else { report("mouse") }
    }

    private func report(_ kind: String) {
        let now = FrameDiffer.monotonicMs()
        if let last = lastReportMs, now - last < debounceMs { return }
        lastReportMs = now
        onActivity(kind)
    }
}
#endif
