#if os(macOS)
import XCTest
import SkydiveMac

/// The host blocklist must cover every app the core treats as sensitive
/// (core/crates/skydive-core/src/safety.rs, SENSITIVE_APPS).
final class BlocklistTests: XCTestCase {
    func testSensitiveAppsAreBlocked() {
        let bundleIds = [
            "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty",
            "org.alacritty", "com.github.wez.wezterm", "com.mitchellh.ghostty", "co.zeit.hyper",
            "com.apple.ScriptEditor2", "com.apple.Automator", "com.apple.shortcuts",
            "com.apple.keychainaccess", "com.apple.Passwords", "com.1password.1password",
            "com.bitwarden.desktop", "com.dashlane.dashlanephonefinal", "com.lastpass.LastPass",
            "com.apple.systempreferences", "com.apple.ActivityMonitor", "com.apple.Console",
            "com.apple.dt.Xcode", "com.microsoft.VSCode", "com.vscodium", "com.todesktop.230313mzl4w4u92",
            "dev.zed.Zed", "com.jetbrains.intellij", "com.jetbrains.pycharm", "com.jetbrains.rustrover",
            "com.google.android.studio", "com.google.android.studio-EAP", "com.sublimetext.4", "com.panic.Nova",
        ]
        for id in bundleIds { XCTAssertTrue(AXDesktop.isBlocked(bundleId: id), id) }
        for id in ["com.google.Chrome", "com.apple.Notes", "com.apple.TextEdit", "com.apple.finder"] {
            XCTAssertFalse(AXDesktop.isBlocked(bundleId: id), id)
        }
    }
}
#endif
