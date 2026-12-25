#!/bin/bash
# Build UT4-Hub-Installer.dmg: "Install UT4.app" (AppleScript applet wrapping docs/install.command) + README.txt.
# macOS only; standard tools only (osacompile, PlistBuddy, sips, iconutil, codesign, hdiutil).
#
#   installer/mac/build-dmg.sh [out-dir]        (default out-dir: ./out)
#
# Signing: there is no Apple Developer ID, so the app is signed ad-hoc (codesign -s -) and not notarized.
# Users approve it once (Privacy & Security > Open Anyway / right-click > Open; see README.txt).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
OUT="${1:-$ROOT/out}"; mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"
CMD="$ROOT/docs/install.command"
APPNAME="Install UT4"
DMG="$OUT/UT4-Hub-Installer.dmg"
VERSION="1.0.$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 0)"

[ -s "$CMD" ] || { echo "missing $CMD" >&2; exit 1; }
work="$(mktemp -d "${TMPDIR:-/tmp}/ut4-dmg.XXXXXX")"; trap 'rm -rf "$work"' EXIT
stage="$work/stage"; mkdir -p "$stage"
app="$stage/$APPNAME.app"

# 1. the applet (Mach-O stub is universal, so an Intel Mac can open it and get the "needs Apple Silicon" message)
osacompile -o "$app" "$HERE/main.applescript"
res="$app/Contents/Resources"
install -m 755 "$HERE/launcher.sh" "$res/launcher.sh"
install -m 644 "$CMD" "$res/install-bundled.command"

# 2. Info.plist
pl="$app/Contents/Info.plist"
pb() { /usr/libexec/PlistBuddy -c "$1" "$pl" >/dev/null 2>&1 || true; }
setkey() { /usr/libexec/PlistBuddy -c "Set :$1 $3" "$pl" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :$1 $2 $3" "$pl"; }
setkey CFBundleIdentifier string io.github.ut4-hub.installer
setkey CFBundleName string "$APPNAME"
setkey CFBundleDisplayName string "$APPNAME"
setkey CFBundleShortVersionString string "$VERSION"
setkey CFBundleVersion string "$VERSION"
setkey LSMinimumSystemVersion string 11.0
setkey NSHumanReadableCopyright string "Unofficial community build - github.com/ut4-hub/ut4-install"

# 3. icon from the site logo (optional nicety; keep the default applet icon if anything fails)
make_icon() {
  local logo="$ROOT/docs/og-logo.jpg" iconset="$work/applet.iconset" s
  [ -s "$logo" ] || return 1
  mkdir -p "$iconset"
  for s in 16 32 128 256 512; do
    sips -s format png -z $s $s "$logo" --out "$iconset/icon_${s}x${s}.png" >/dev/null || return 1
    sips -s format png -z $((s*2)) $((s*2)) "$logo" --out "$iconset/icon_${s}x${s}@2x.png" >/dev/null || return 1
  done
  iconutil -c icns "$iconset" -o "$work/applet.icns"
}
if make_icon; then
  cp "$work/applet.icns" "$res/applet.icns"
  rm -f "$res/Assets.car"; pb "Delete :CFBundleIconName"   # else the stock icon in Assets.car wins
else echo "warning: icon generation failed; keeping the default icon" >&2; fi

# 4. ad-hoc sign (no Developer ID) and verify
xattr -cr "$app"
codesign --force --deep --sign - --identifier io.github.ut4-hub.installer "$app"
codesign --verify --deep --strict "$app"
codesign -dv "$app" 2>&1 | grep -E 'Identifier|Signature|Format' || true

# 5. disk image
cp "$HERE/README.txt" "$stage/README.txt"
rm -f "$DMG"
hdiutil create -quiet -volname "UT4 Hub Installer" -srcfolder "$stage" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$DMG"
hdiutil verify -quiet "$DMG"
( cd "$OUT" && shasum -a 256 "$(basename "$DMG")" | tee "$(basename "$DMG").sha256" )
echo "built $DMG"
