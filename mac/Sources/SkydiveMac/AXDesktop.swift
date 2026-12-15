// macOS desktop driver: Accessibility (AX) tree for observation, AXPress / CGEvent for actions.
// Compiles to an empty module on other platforms.
#if os(macOS)
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SkydiveKit
#if canImport(ScreenCaptureKit)
import ScreenCaptureKit
#endif

public final class AXDesktop: Desktop, @unchecked Sendable {
    /// Max elements reported per observation.
    public var maxElements: Int
    /// Max tree depth walked below the focused window.
    public var maxDepth: Int
    /// Attach a PNG screenshot (macOS 14+, needs Screen Recording permission).
    public var screenshots: Bool

    private let lock = NSLock()
    private var elementMap: [String: AXUIElement] = [:]
    private var frameMap: [String: CGRect] = [:]

    public init(maxElements: Int = 200, maxDepth: Int = 25, screenshots: Bool = false) {
        self.maxElements = maxElements
        self.maxDepth = maxDepth
        self.screenshots = screenshots
    }

    // MARK: Permissions

    /// `AXIsProcessTrusted`, optionally showing the system prompt.
    public static func isTrusted(prompt: Bool = false) -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public static let permissionHelp = """
    skydive needs Accessibility permission to read and control other apps.
      System Settings > Privacy & Security > Accessibility: enable the app that runs skydive
      (Terminal / iTerm / Xcode, or SkydiveApp), then restart it.
      Optional for --screenshot: Privacy & Security > Screen Recording.
    """

    // MARK: Observe

    public func observe() async -> Observation {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return Observation(app: "", ui: [], note: "no frontmost application")
        }
        let appName = app.localizedName ?? app.bundleIdentifier ?? "pid \(app.processIdentifier)"
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        _ = AXUIElementSetMessagingTimeout(axApp, 0.5)

        var root = axApp
        if let win = Self.elementAttr(axApp, "AXFocusedWindow") ?? Self.elementAttr(axApp, "AXMainWindow") {
            root = win
        }

        var elements: [Element] = []
        var map: [String: AXUIElement] = [:]
        var frames: [String: CGRect] = [:]
        var visited = 0
        // Iterative DFS, preserving visual (child) order.
        var stack: [(AXUIElement, Int)] = [(root, 0)]
        while let item = stack.popLast(), elements.count < maxElements, visited < 3000 {
            let (el, depth) = item
            visited += 1
            let rawRole = Self.stringAttr(el, "AXRole") ?? "AXUnknown"
            let role = Self.compactRole(rawRole)
            let label = Self.label(of: el)
            let value = Self.valueString(el)
            let frame = Self.frame(of: el)

            if Self.isInteresting(role: role, label: label, value: value) {
                let id = "e\(elements.count + 1)"
                var e = Element(id: id, role: role, label: label, value: value)
                if let f = frame {
                    e.frame = [f.origin.x, f.origin.y, f.size.width, f.size.height].map { (Double($0) * 10).rounded() / 10 }
                    frames[id] = f
                }
                if let enabled = Self.boolAttr(el, "AXEnabled"), !enabled { e.enabled = false }
                elements.append(e)
                map[id] = el
            }
            if depth < maxDepth, let children = Self.children(el) {
                for child in children.reversed() { stack.append((child, depth + 1)) }
            }
        }

        lock.lock(); elementMap = map; frameMap = frames; lock.unlock()

        var obs = Observation(app: appName, ui: elements)
        if elements.count >= maxElements { obs.note = "truncated to \(maxElements) elements" }
        if screenshots { obs.screenshotPngB64 = await Self.screenshotPNGBase64() }
        return obs
    }

    // MARK: Perform

    public func perform(_ action: Action) async -> ActionOutcome {
        switch action.kind {
        case .click(let target):
            guard let el = element(target) else { return .failure("unknown target \(target)") }
            if AXUIElementPerformAction(el, "AXPress" as CFString) == .success { return .success }
            // Text fields etc. often have no AXPress: focus + real click at the center.
            _ = AXUIElementSetAttributeValue(el, "AXFocused" as CFString, kCFBooleanTrue)
            guard let f = frame(target) ?? Self.frame(of: el) else {
                return .failure("AXPress failed and \(target) has no frame")
            }
            Self.click(at: CGPoint(x: f.midX, y: f.midY))
            return .success

        case .typeText(let text):
            Self.typeUnicode(text)
            return .success

        case .key(let keys):
            guard let (code, flags) = Self.parseKeyCombo(keys) else { return .failure("cannot parse key combo \(keys)") }
            Self.pressKey(code, flags: flags)
            return .success

        case .scroll(let target, let dy):
            if let t = target {
                guard let f = frame(t) else { return .failure("unknown target \(t)") }
                Self.moveMouse(to: CGPoint(x: f.midX, y: f.midY))
            }
            // Protocol: positive dy scrolls content down (towards the end); CG wheel is the opposite.
            let src = CGEventSource(stateID: .hidSystemState)
            let ev = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 1,
                             wheel1: Int32(clamping: -dy), wheel2: 0, wheel3: 0)
            ev?.post(tap: .cghidEventTap)
            return .success

        case .openApp(let name):
            return await Self.openApp(named: name)

        case .wait, .done, .ask:
            return .success

        case .unknown(let n):
            return .failure("unsupported action \(n)")
        }
    }

    private func element(_ id: String) -> AXUIElement? {
        lock.lock(); defer { lock.unlock() }
        return elementMap[id]
    }

    private func frame(_ id: String) -> CGRect? {
        lock.lock(); defer { lock.unlock() }
        return frameMap[id]
    }

    // MARK: AX helpers

    static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success else { return nil }
        return value
    }

    static func stringAttr(_ el: AXUIElement, _ name: String) -> String? {
        guard let s = attr(el, name) as? String, !s.isEmpty else { return nil }
        return s
    }

    static func boolAttr(_ el: AXUIElement, _ name: String) -> Bool? {
        (attr(el, name) as? NSNumber)?.boolValue
    }

    static func elementAttr(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = attr(el, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func children(_ el: AXUIElement) -> [AXUIElement]? {
        attr(el, "AXChildren") as? [AXUIElement]
    }

    static func frame(of el: AXUIElement) -> CGRect? {
        guard let p = attr(el, "AXPosition"), CFGetTypeID(p) == AXValueGetTypeID(),
              let s = attr(el, "AXSize"), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    static func label(of el: AXUIElement) -> String {
        let s = stringAttr(el, "AXTitle") ?? stringAttr(el, "AXDescription")
            ?? stringAttr(el, "AXPlaceholderValue") ?? stringAttr(el, "AXHelp") ?? ""
        return truncate(s, 80)
    }

    static func valueString(_ el: AXUIElement) -> String? {
        guard let v = attr(el, "AXValue") else { return nil }
        if let s = v as? String { return s.isEmpty ? nil : truncate(s, 200) }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    /// "AXButton" -> "button", "AXTextField" -> "textfield".
    static func compactRole(_ role: String) -> String {
        (role.hasPrefix("AX") ? String(role.dropFirst(2)) : role).lowercased()
    }

    static let actionableRoles: Set<String> = [
        "button", "textfield", "textarea", "checkbox", "radiobutton", "popupbutton", "menubutton",
        "combobox", "link", "menuitem", "slider", "tab", "searchfield", "incrementor", "disclosuretriangle",
        "window", "sheet", "dialog", "cell", "row",
    ]

    static func isInteresting(role: String, label: String, value: String?) -> Bool {
        actionableRoles.contains(role) || !label.isEmpty || (value != nil && role == "statictext")
    }

    static func truncate(_ s: String, _ n: Int) -> String {
        s.count <= n ? s : String(s.prefix(n)) + "…"
    }

    // MARK: CGEvent helpers

    static func moveMouse(to p: CGPoint) {
        let src = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }

    static func click(at p: CGPoint) {
        let src = CGEventSource(stateID: .hidSystemState)
        moveMouse(to: p)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(10_000)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }

    /// Types arbitrary Unicode (incl. Hangul) independent of the keyboard layout.
    static func typeUnicode(_ text: String) {
        let src = CGEventSource(stateID: .hidSystemState)
        let units = Array(text.utf16)
        var i = 0
        while i < units.count {
            let chunk = Array(units[i..<min(i + 16, units.count)])
            for keyDown in [true, false] {
                guard let ev = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: keyDown) else { continue }
                ev.flags = []
                ev.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                ev.post(tap: .cghidEventTap)
            }
            usleep(3_000)
            i += 16
        }
    }

    static func pressKey(_ code: CGKeyCode, flags: CGEventFlags) {
        let src = CGEventSource(stateID: .hidSystemState)
        for keyDown in [true, false] {
            guard let ev = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: keyDown) else { continue }
            ev.flags = flags
            ev.post(tap: .cghidEventTap)
        }
    }

    /// "cmd+shift+s" -> (kVK_ANSI_S, [.maskCommand, .maskShift]).
    static func parseKeyCombo(_ combo: String) -> (CGKeyCode, CGEventFlags)? {
        let parts = combo.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let keyName = parts.last, !keyName.isEmpty else { return nil }
        var flags: CGEventFlags = []
        for m in parts.dropLast() {
            switch m {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "opt", "option": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default: return nil
            }
        }
        guard let code = keyCodes[keyName] else { return nil }
        return (code, flags)
    }

    /// US-ANSI virtual key codes (Carbon kVK_*).
    static let keyCodes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
        "m": 46, ".": 47, "`": 50,
        "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
        "escape": 53, "esc": 53, "forwarddelete": 117, "home": 115, "end": 119,
        "pageup": 116, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
    ]

    // MARK: Apps

    static func openApp(named name: String) async -> ActionOutcome {
        let lower = name.lowercased()
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.localizedName?.lowercased() == lower
        }) {
            running.activate(options: [.activateIgnoringOtherApps])
            try? await Task.sleep(nanoseconds: 300_000_000)
            return .success
        }
        let fm = FileManager.default
        let dirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                    NSHomeDirectory() + "/Applications"]
        guard let url = dirs.map({ URL(fileURLWithPath: $0).appendingPathComponent("\(name).app") })
            .first(where: { fm.fileExists(atPath: $0.path) }) else {
            return .failure("application not found: \(name)")
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let error: String? = await withCheckedContinuation { cont in
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, err in
                cont.resume(returning: err.map { "\($0.localizedDescription)" })
            }
        }
        if let error { return .failure(error) }
        try? await Task.sleep(nanoseconds: 800_000_000) // let the window appear
        return .success
    }

    // MARK: Screenshot

    static func screenshotPNGBase64() async -> String? {
        #if canImport(ScreenCaptureKit)
        if #available(macOS 14.0, *) {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first else { return nil }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let cfg = SCStreamConfiguration()
                cfg.width = display.width
                cfg.height = display.height
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                let rep = NSBitmapImageRep(cgImage: image)
                return rep.representation(using: .png, properties: [:])?.base64EncodedString()
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }
}
#endif
