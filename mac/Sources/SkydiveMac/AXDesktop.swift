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
    /// Attach images: with a running `watcher`, JPEG crops of the largest changed regions;
    /// otherwise a full-screen PNG (macOS 14+). Both need Screen Recording permission.
    public var screenshots: Bool

    /// Tag on every CGEvent this desktop posts (`eventSourceUserData`), so `InputMonitor` can tell
    /// the executor's input from the user's.
    public static let syntheticEventTag: Int64 = 0x5D1E

    private let lock = NSLock()
    private var elementMap: [String: AXUIElement] = [:]
    private var frameMap: [String: CGRect] = [:]
    /// Ids of elements inside web content (below an AXWebArea) in the last observation.
    private var webIds: Set<String> = []
    private var _watcher: ScreenWatcher?

    // Stable ids (LIVE.md §2.4): an element keeps its id for as long as the app keeps the
    // AXUIElement (CF equality), so the core can diff observations by id. Ids are never reused
    // within one app; everything is dropped when the observed app changes.
    private var idPid: pid_t?
    private var idByElement: [AXUIElement: String] = [:]
    private var elementById: [String: AXUIElement] = [:]
    private var nextId = 1
    /// Above this many remembered elements, those not in the current observation are forgotten
    /// (long sessions in one browser tab would otherwise grow without bound).
    static let maxRememberedIds = 5000

    public init(maxElements: Int = 200, maxDepth: Int = 25, screenshots: Bool = false) {
        self.maxElements = maxElements
        self.maxDepth = maxDepth
        self.screenshots = screenshots
    }

    /// Screen watcher for changed regions, crops and settle detection. Optional: without one
    /// (no Screen Recording permission) observations carry no regions and settling falls back
    /// to polling the AX tree.
    public var watcher: ScreenWatcher? {
        get { lock.withLock { _watcher } }
        set { lock.withLock { _watcher = newValue } }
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

    /// The app actions go to: the frontmost app with a normal window, never this process (the
    /// HUD). Remembered so that clicking the HUD (e.g. Stop) does not make it the target.
    private var targetPid: pid_t?

    /// Front-most regular app by on-screen window order (layer 0), skipping this process.
    /// Window order is read fresh from the window server, unlike
    /// `NSWorkspace.frontmostApplication`, which lags behind activations made from a background
    /// thread. Needs no Screen Recording permission (only owner pid and layer are read).
    static func frontmostAppPid() -> pid_t? {
        let me = ProcessInfo.processInfo.processIdentifier
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        if let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] {
            for w in list {
                guard (w[kCGWindowLayer as String] as? Int) == 0,
                      let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                      pid != me,
                      let app = NSRunningApplication(processIdentifier: pid),
                      app.activationPolicy == .regular else { continue }
                return pid
            }
        }
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != me {
            return app.processIdentifier
        }
        return nil
    }

    private func currentTarget() -> NSRunningApplication? {
        if let pid = Self.frontmostAppPid(), let app = NSRunningApplication(processIdentifier: pid) {
            lock.withLock { targetPid = pid }
            return app
        }
        let remembered = lock.withLock { targetPid }
        return remembered.flatMap { NSRunningApplication(processIdentifier: $0) }.flatMap { $0.isTerminated ? nil : $0 }
    }

    static let debugWalk = ProcessInfo.processInfo.environment["SKYDIVE_AX_DEBUG"] != nil

    /// Pids whose web content we already asked to expose.
    private var webExposed: Set<pid_t> = []

    /// Chromium (Chrome, Edge, Arc, Electron apps) builds the accessibility tree of web pages
    /// only when an assistive technology asks: without this a page is just the browser chrome,
    /// so "click 뉴스" had nothing to click. `AXManualAccessibility` is Chromium's switch for it;
    /// Chrome answers "attribute unsupported" yet turns the tree on, so the result is ignored
    /// (other apps really ignore it). The tree is built asynchronously: the first time for an
    /// app, poll until its window has more than a handful of elements (at most ~1.5 s).
    private func exposeWebContent(_ axApp: AXUIElement, pid: pid_t) async {
        let err = AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let first = lock.withLock { webExposed.insert(pid).inserted }
        if Self.debugWalk { FileHandle.standardError.write(Data("manual a11y set: \(err.rawValue) first=\(first) chromium=\(NSRunningApplication(processIdentifier: pid).map(Self.isChromium) ?? false)\n".utf8)) }
        guard first, let app = NSRunningApplication(processIdentifier: pid), Self.isChromium(app) else { return }
        for _ in 0..<15 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            let has = Self.hasWebArea(axApp)
            if Self.debugWalk { FileHandle.standardError.write(Data("web area: \(has)\n".utf8)) }
            if has { return }
        }
    }

    /// Chromium-based apps ship the Chromium framework (Electron, Chrome, Edge, Brave, Arc...).
    static func isChromium(_ app: NSRunningApplication) -> Bool {
        if let id = app.bundleIdentifier,
           ["com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser.Browser",
            "com.vivaldi.Vivaldi", "com.operasoftware.Opera"].contains(where: { id.hasPrefix($0) }) { return true }
        guard let url = app.bundleURL?.appendingPathComponent("Contents/Frameworks") else { return false }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return names.contains { $0.contains("Electron Framework") || $0.contains("Chromium") || $0.contains("Framework.framework") && $0.contains("Chrome") }
    }

    /// True once the focused window has an AXWebArea within a few levels (bounded walk).
    static func hasWebArea(_ axApp: AXUIElement) -> Bool {
        guard let win = elementAttr(axApp, "AXFocusedWindow") ?? elementAttr(axApp, "AXMainWindow") else { return false }
        var queue: [(AXUIElement, Int)] = [(win, 0)]
        var seen = 0
        while !queue.isEmpty, seen < 400 {
            let (el, d) = queue.removeFirst()
            seen += 1
            if stringAttr(el, "AXRole") == "AXWebArea" { return true }
            if d < 12 { queue.append(contentsOf: (children(el) ?? []).map { ($0, d + 1) }) }
        }
        return false
    }

    /// Apps the agent never reads or acts in: terminals and script runners (typed text runs
    /// code), password stores and Keychain (secrets would go to the LLM), and System Settings.
    /// Matched by bundle id prefix. The core also asks before `open_app` of such an app.
    public static let blockedBundleIds = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.", "net.kovidgoyal.kitty",
        "org.alacritty", "io.alacritty", "com.github.wez.wezterm", "com.mitchellh.ghostty",
        "co.zeit.hyper", "com.apple.ScriptEditor", "com.apple.Automator", "com.apple.shortcuts",
        "com.apple.keychainaccess", "com.apple.Passwords", "com.1password.", "com.agilebits.",
        "com.bitwarden.", "com.lastpass.", "com.dashlane.", "com.apple.systempreferences",
        "com.apple.SystemPreferences", "com.apple.Settings", "com.apple.ActivityMonitor",
        "com.apple.SecurityAgent", "com.apple.loginwindow", "com.apple.Console",
        // Editors and IDEs run code and open terminals.
        "com.apple.dt.Xcode", "com.microsoft.VSCode", "com.vscodium", "com.todesktop.230313mzl4w4u92",
        "dev.zed.Zed", "com.jetbrains.", "com.google.android.studio", "com.sublimetext.",
        "com.panic.Nova",
    ]

    public static func isBlocked(_ app: NSRunningApplication?) -> Bool {
        isBlocked(bundleId: app?.bundleIdentifier)
    }

    public static func isBlocked(bundleId: String?) -> Bool {
        guard let id = bundleId else { return false }
        return blockedBundleIds.contains { id.hasPrefix($0) }
    }

    public func observe() async -> Observation {
        guard let app = currentTarget() else {
            return Observation(app: "", ui: [], note: "no frontmost application")
        }
        let appName = app.localizedName ?? app.bundleIdentifier ?? "pid \(app.processIdentifier)"
        if Self.isBlocked(app) {
            lock.withLock { elementMap = [:]; frameMap = [:]; webIds = [] }
            return Observation(app: appName, ui: [],
                               note: "\(appName) is blocked for the agent (it can run commands or holds secrets); ask the user to do this step")
        }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        _ = AXUIElementSetMessagingTimeout(axApp, 1.0) // Chromium builds a page's tree lazily: first queries can be slow
        await exposeWebContent(axApp, pid: app.processIdentifier)

        var root = axApp
        if let win = Self.elementAttr(axApp, "AXFocusedWindow") ?? Self.elementAttr(axApp, "AXMainWindow") {
            root = win
        }
        let visible = Self.frame(of: root).map(Self.rounded)

        struct Found { var element: Element; var ax: AXUIElement; var frame: CGRect? }
        var found: [Found] = []
        var candidates: [ElementBudget.Candidate] = []
        var visited = 0
        var skippedOffscreen = 0
        // Iterative DFS, preserving visual (child) order. `inWeb`: below an AXWebArea;
        // `labeledParent`: the label of the enclosing link/button, whose own text children
        // would only repeat it.
        var stack: [(el: AXUIElement, depth: Int, inWeb: Bool, labeledParent: String?)] = [(root, 0, false, nil)]
        while let item = stack.popLast(), found.count < maxElements * 3, visited < 4000 {
            visited += 1
            let el = item.el
            let rawRole = Self.stringAttr(el, "AXRole") ?? "AXUnknown"
            let role = Self.compactRole(rawRole)
            let frame = Self.frame(of: el)
            let rect = frame.map(Self.rounded)
            if Self.debugWalk { FileHandle.standardError.write(Data("\(String(repeating: " ", count: item.depth))\(rawRole) \(rect.map { "\($0)" } ?? "-") kids=\(Self.children(el)?.count ?? -1)\n".utf8)) }
            if item.depth > 0, !ElementBudget.isOnScreen(rect, visible: visible) {
                skippedOffscreen += 1
                continue // scrolled out of view: neither it nor its children are clickable now
            }
            var label = Self.label(of: el)
            let value = Self.valueString(el)
            if label.isEmpty, Self.textBearingRoles.contains(role) {
                label = ElementBudget.derivedLabel(fromTexts: Self.descendantTexts(el, depth: 3))
            }
            let repeatsParent = role == "statictext" && item.labeledParent.map { parent in
                let text = (value ?? label).trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty || parent.contains(text)
            } == true

            if !repeatsParent, Self.isInteresting(role: role, label: label, value: value) {
                var e = Element(id: "", role: role, label: label, value: value)
                e.frame = rect
                if let enabled = Self.boolAttr(el, "AXEnabled"), !enabled { e.enabled = false }
                found.append(Found(element: e, ax: el, frame: frame))
                candidates.append(.init(inWeb: item.inWeb))
            }
            if item.depth < maxDepth, let children = Self.children(el) {
                let inWeb = item.inWeb || role == "webarea"
                let labeledParent = Self.textBearingRoles.contains(role) && !label.isEmpty ? label : item.labeledParent
                for child in children.reversed() {
                    stack.append((child, item.depth + 1, inWeb, labeledParent))
                }
            }
        }

        let keep = ElementBudget.select(candidates, max: maxElements)
        var elements: [Element] = []
        var map: [String: AXUIElement] = [:]
        var frames: [String: CGRect] = [:]
        var web: Set<String> = []
        lock.withLock {
            if idPid != app.processIdentifier {
                idPid = app.processIdentifier
                idByElement = [:]
                elementById = [:]
                nextId = 1
            }
            for i in keep {
                let ax = found[i].ax
                let id: String
                if let known = idByElement[ax] {
                    id = known
                } else {
                    id = "e\(nextId)"
                    nextId += 1
                    idByElement[ax] = id
                    elementById[id] = ax
                }
                guard map[id] == nil else { continue } // same element reached twice in the walk
                var e = found[i].element
                e.id = id
                map[id] = ax
                if let f = found[i].frame { frames[id] = f }
                if candidates[i].inWeb { web.insert(id) }
                elements.append(e)
            }
            if idByElement.count > Self.maxRememberedIds {
                idByElement = idByElement.filter { map[$0.value] != nil }
                elementById = map
            }
            elementMap = map
            frameMap = frames
            webIds = web
        }

        var obs = Observation(app: appName, ui: elements)
        var notes: [String] = []
        if found.count > keep.count {
            notes.append("showing \(keep.count) of \(found.count)+ elements (page content first)")
        }
        if skippedOffscreen > 0 { notes.append("elements scrolled out of view are hidden; scroll to reach them") }
        if !notes.isEmpty { obs.note = notes.joined(separator: "; ") }
        if let watcher, watcher.isRunning {
            let regions = watcher.takeDirty()
            obs.regions = regions
            if screenshots {
                // Only what changed, largest first: a 256×128 crop costs ~100 tokens against
                // ~1k for a full frame (LIVE.md §1).
                let largest = regions.sorted { $0[2] * $0[3] > $1[2] * $1[3] }.prefix(3)
                obs.crops = largest.compactMap { r in watcher.crop(r).map { Crop(rect: r, jpegB64: $0) } }
            }
        } else if screenshots {
            obs.screenshotPngB64 = await Self.screenshotPNGBase64()
        }
        return obs
    }

    // MARK: Settle

    /// Waits for the screen to stop changing, at most `maxMs`. Uses the screen watcher when it
    /// runs; otherwise reads a cheap signature of the target window's AX tree every 120 ms until
    /// two consecutive reads match (no Screen Recording permission needed).
    public func waitForSettle(maxMs: UInt64) async -> UInt64 {
        if let watcher, watcher.isRunning { return await watcher.waitForSettle(maxMs: maxMs) }
        let start = FrameDiffer.monotonicMs()
        func elapsed() -> UInt64 { FrameDiffer.monotonicMs() - start }
        var last = treeSignature()
        while elapsed() < maxMs {
            let pause = min(120, maxMs - elapsed())
            try? await Task.sleep(nanoseconds: pause * 1_000_000)
            let sig = treeSignature()
            if sig == last { break }
            last = sig
        }
        return elapsed()
    }

    /// Hash of roles, labels and values over (a bounded part of) the target window's tree, plus
    /// the node count. Equal across two reads = nothing visible in the tree changed in between.
    private func treeSignature() -> Int {
        guard let app = currentTarget() else { return 0 }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        _ = AXUIElementSetMessagingTimeout(axApp, 0.25)
        let root = Self.elementAttr(axApp, "AXFocusedWindow") ?? Self.elementAttr(axApp, "AXMainWindow") ?? axApp
        var hasher = Hasher()
        var count = 0
        var stack: [(AXUIElement, Int)] = [(root, 0)]
        while let (el, depth) = stack.popLast(), count < 1500 {
            count += 1
            hasher.combine(Self.stringAttr(el, "AXRole"))
            hasher.combine(Self.stringAttr(el, "AXTitle"))
            hasher.combine(Self.valueString(el))
            if depth < maxDepth, let children = Self.children(el) {
                for c in children.reversed() { stack.append((c, depth + 1)) }
            }
        }
        hasher.combine(count)
        return hasher.finalize()
    }

    /// Roles whose name browsers expose as child static texts.
    static let textBearingRoles: Set<String> = ["link", "button", "menuitem", "tab", "cell", "radiobutton", "checkbox"]

    /// Static-text values below `el`, in order, at most `depth` levels down.
    static func descendantTexts(_ el: AXUIElement, depth: Int) -> [String] {
        guard depth > 0, let children = children(el) else { return [] }
        var out: [String] = []
        for c in children.prefix(8) {
            if stringAttr(c, "AXRole") == "AXStaticText" {
                if let v = stringAttr(c, "AXValue") ?? stringAttr(c, "AXTitle") { out.append(v) }
            } else {
                out += descendantTexts(c, depth: depth - 1)
            }
            if out.count >= 4 { break }
        }
        return out
    }

    static func rounded(_ f: CGRect) -> [Double] {
        [f.origin.x, f.origin.y, f.size.width, f.size.height].map { (Double($0) * 10).rounded() / 10 }
    }

    // MARK: Perform

    public func perform(_ action: Action) async -> ActionOutcome {
        switch action.kind {
        case .wait, .done, .ask, .openApp: break
        default:
            // Never type, press keys or click into a blocked app, whatever the model was told.
            if Self.isBlocked(currentTarget()) { return .failure("the frontmost app is blocked for the agent") }
        }
        switch action.kind {
        case .click(let target):
            guard let el = element(target) else { return .failure("unknown target \(target)") }
            // Web content: a real click. AXPress is not a user gesture to the page, so a link that
            // opens a new tab (Naver's 뉴스) "succeeded" and did nothing. Only when a hit test at
            // the element's current center finds this very element (see verifiedClickPoint).
            if lock.withLock({ webIds.contains(target) }), let p = Self.verifiedClickPoint(for: el) {
                Self.click(at: p)
                return .success
            }
            if AXUIElementPerformAction(el, "AXPress" as CFString) == .success { return .success }
            // Text fields etc. often have no AXPress: focus + real click at the center.
            let focused = AXUIElementSetAttributeValue(el, "AXFocused" as CFString, kCFBooleanTrue) == .success
            // A coordinate click only where a hit test finds this element: an overlay or another
            // window must never receive it.
            if let p = Self.verifiedClickPoint(for: el) {
                Self.click(at: p)
                return .success
            }
            return focused ? .success : .failure("\(target) cannot be pressed and is covered or off-screen")

        case .typeText(let text):
            await focusTargetIfNeeded()
            Self.typeText(text)
            return .success

        case .key(let keys):
            guard let (code, flags) = Self.parseKeyCombo(keys) else { return .failure("cannot parse key combo \(keys)") }
            await focusTargetIfNeeded()
            Self.pressKey(code, flags: flags)
            return .success

        case .scroll(let target, let dy):
            if let t = target {
                guard let f = frame(t) ?? element(t).flatMap(Self.frame(of:)) else { return .failure("unknown target \(t)") }
                Self.moveMouse(to: CGPoint(x: f.midX, y: f.midY))
            }
            // Protocol: positive dy scrolls content down (towards the end); CG wheel is the opposite.
            let src = CGEventSource(stateID: .hidSystemState)
            Self.post(CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 1,
                              wheel1: Int32(clamping: -dy), wheel2: 0, wheel3: 0))
            return .success

        case .openApp(let name):
            let (outcome, pid) = await Self.openApp(named: name)
            if let pid { lock.withLock { targetPid = pid } }
            return outcome

        case .wait, .done, .ask:
            return .success

        case .unknown(let n):
            return .failure("unsupported action \(n)")
        }
    }

    /// Keystrokes go to whichever app is active. If that is this process (the user just clicked
    /// the HUD), hand focus back to the target app first.
    private func focusTargetIfNeeded() async {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier,
              let pid = lock.withLock({ targetPid }),
              let app = NSRunningApplication(processIdentifier: pid) else { return }
        await Self.activate(app)
    }

    /// Elements of the latest observation first; with stable ids, an element seen earlier that
    /// the app still has is valid too.
    private func element(_ id: String) -> AXUIElement? {
        lock.lock(); defer { lock.unlock() }
        // Only ids of the latest observation: an element seen on an earlier screen (scrolled away,
        // in a closed panel) must not be pressable by id. `elementById` only keeps ids stable.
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

    /// Posts `ev` tagged as ours, so the input monitor does not mistake it for the user.
    static func post(_ ev: CGEvent?) {
        guard let ev else { return }
        ev.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        ev.post(tap: .cghidEventTap)
    }

    /// Where a real click on `el` would land on `el` itself, or nil (then AXPress is used).
    /// The frame is read live, not taken from the observation: the page may have scrolled or an
    /// overlay may have appeared since, and a coordinate click must never hit something the model
    /// did not choose. Checks that no other window is on top there, and that the accessibility
    /// hit test at that point returns `el` or one of its descendants.
    static func verifiedClickPoint(for el: AXUIElement) -> CGPoint? {
        guard let f = frame(of: el), f.width >= 1, f.height >= 1, let pid = pid(of: el) else { return nil }
        let p = CGPoint(x: f.midX, y: f.midY)
        guard topWindowOwner(at: p) == pid else { return nil }
        let app = AXUIElementCreateApplication(pid)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &hit) == .success,
              var node = hit else { return nil }
        for _ in 0..<12 {
            if CFEqual(node, el) { return p }
            guard let parent = elementAttr(node, "AXParent") else { return nil }
            node = parent
        }
        return nil
    }

    static func pid(of el: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(el, &pid) == .success ? pid : nil
    }

    /// Owner of the topmost window containing `p` (screen points, top-left origin). Floating
    /// windows (layer > 0, like this HUD) count: a real click there would hit them instead.
    static func topWindowOwner(at p: CGPoint) -> pid_t? {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            guard let layer = w[kCGWindowLayer as String] as? Int, (0..<20).contains(layer),
                  let alpha = w[kCGWindowAlpha as String] as? Double, alpha > 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b), r.contains(p) else { continue }
            return (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
        }
        return nil
    }

    static func moveMouse(to p: CGPoint) {
        let src = CGEventSource(stateID: .hidSystemState)
        post(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
    }

    static func click(at p: CGPoint) {
        let src = CGEventSource(stateID: .hidSystemState)
        moveMouse(to: p)
        post(CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left))
        usleep(10_000)
        post(CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left))
    }

    /// Types text; `\n` and `\t` become real Return / Tab key presses. Posted as a Unicode
    /// string they are just characters, so "url\n" filled the address bar without submitting it.
    static func typeText(_ text: String) {
        var run = ""
        for ch in text {
            switch ch {
            case "\n", "\r", "\r\n":
                if !run.isEmpty { typeUnicode(run); run = "" }
                usleep(20_000)
                pressKey(36, flags: []) // kVK_Return
            case "\t":
                if !run.isEmpty { typeUnicode(run); run = "" }
                pressKey(48, flags: []) // kVK_Tab
            default:
                run.append(ch)
            }
        }
        if !run.isEmpty { typeUnicode(run) }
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
                post(ev)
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
            post(ev)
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

    /// Brings `app` to the front. `activate(options:)` is only a request since macOS 14 and is
    /// ignored when this process is not active (it was: "open_app Chrome" left System Settings in
    /// front three times), so go through Launch Services like a Dock click, then wait until its
    /// window is actually front-most.
    static func activate(_ app: NSRunningApplication) async {
        if let url = app.bundleURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: config)
        } else {
            app.activate()
        }
        await waitUntilFront(app.processIdentifier)
    }

    static func waitUntilFront(_ pid: pid_t, timeout: TimeInterval = 2) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, frontmostAppPid() != pid {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Opens or activates the app; returns its pid on success.
    static func openApp(named name: String) async -> (ActionOutcome, pid_t?) {
        // An app name, not a path: "../../Downloads/Evil" must not launch an arbitrary bundle.
        guard !name.isEmpty, name.count <= 100, !name.contains("/"), !name.contains(".."),
              !name.contains(":"), !name.hasPrefix("~") else {
            return (.failure("not an application name: \(name)"), nil)
        }
        let lower = name.lowercased()
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.localizedName?.lowercased() == lower && $0.activationPolicy == .regular
        }) {
            if isBlocked(running) { return (.failure("\(name) is blocked for the agent"), nil) }
            await activate(running)
            return (.success, running.processIdentifier)
        }
        let fm = FileManager.default
        let dirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                    NSHomeDirectory() + "/Applications"]
        guard let url = dirs.map({ URL(fileURLWithPath: $0).appendingPathComponent("\(name).app") })
            .first(where: { fm.fileExists(atPath: $0.path) }) else {
            return (.failure("application not found: \(name)"), nil)
        }
        if let id = Bundle(url: url)?.bundleIdentifier, blockedBundleIds.contains(where: { id.hasPrefix($0) }) {
            return (.failure("\(name) is blocked for the agent"), nil)
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        do {
            let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
            await waitUntilFront(app.processIdentifier, timeout: 5) // let the window appear
            return (.success, app.processIdentifier)
        } catch {
            return (.failure(error.localizedDescription), nil)
        }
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
