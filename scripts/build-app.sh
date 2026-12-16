#!/usr/bin/env bash
# Build "Open Skydive.app" (SwiftUI HUD + voice input + bundled Rust core) into dist/.
# A real bundle is needed for the Microphone / Speech Recognition prompts (usage strings in
# Info.plist) and gives the app its own Accessibility entry in System Settings.
# Usage: scripts/build-app.sh [--install]   (--install copies it to ~/Applications)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/Open Skydive.app"
BUNDLE_ID="dev.falconeyes.openskydive"

echo "== building Rust core (release)"
(cd "$ROOT/core" && cargo build --release -p skydive-agent --quiet)
echo "== building Swift app (release)"
(cd "$ROOT/mac" && swift build -c release --product SkydiveApp)
BIN="$(cd "$ROOT/mac" && swift build -c release --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/SkydiveApp" "$APP/Contents/MacOS/OpenSkydive"
cp "$ROOT/core/target/release/skydive-agent" "$APP/Contents/MacOS/skydive-agent"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>Open Skydive</string>
  <key>CFBundleDisplayName</key><string>Open Skydive</string>
  <key>CFBundleExecutable</key><string>OpenSkydive</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>Open Skydive listens to your spoken commands (e.g. "TextEdit 새 문서에 안녕 이라고 써줘").</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>Open Skydive turns your spoken command into text, on this Mac when possible.</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>Open Skydive opens and controls apps to carry out your commands.</string>
</dict>
</plist>
PLIST

# Signing. A real certificate (default: the first "Apple Development" identity in the keychain,
# override with SKYDIVE_SIGN_IDENTITY) gives a designated requirement that pins the certificate,
# so Microphone / Speech / Accessibility grants survive rebuilds and nothing else can claim them.
# Without one, fall back to ad-hoc signing (cdhash requirement): grants must be re-given after
# every rebuild. Never use an identifier-only requirement: any ad-hoc binary could claim it.
IDENTITY="${SKYDIVE_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
  | sed -n 's/.*"\(Apple Development: .*\)"$/\1/p' | head -1)}"
if [[ -n "$IDENTITY" ]]; then
  echo "== signing with: $IDENTITY"
  SIGN=(-s "$IDENTITY" --timestamp=none)
else
  echo "== no signing identity found: ad-hoc signature (permissions reset on each rebuild)"
  SIGN=(-s -)
fi
# Hardened runtime: no DYLD_* injection or unsigned libraries in a process that holds
# Accessibility / Screen Recording. The microphone then needs its entitlement (voice input).
ENT="$(mktemp -t skydive-ent).plist"
cat > "$ENT" <<'ENTPLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.device.audio-input</key>
  <true/>
</dict>
</plist>
ENTPLIST
codesign --force --options runtime "${SIGN[@]}" "$APP/Contents/MacOS/skydive-agent"
codesign --force --options runtime --entitlements "$ENT" "${SIGN[@]}" --identifier "$BUNDLE_ID" "$APP"
rm -f "$ENT"
codesign --verify --verbose=1 "$APP"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/Open Skydive.app"
  cp -R "$APP" "$HOME/Applications/"
  APP="$HOME/Applications/Open Skydive.app"
fi
echo "built: $APP"
echo "launch: open \"$APP\"   (voice: ⌥Space or the mic button)"
