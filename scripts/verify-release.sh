#!/bin/bash
set -euo pipefail
dmg="${1:?Supply the notarized DMG path}"
xcrun stapler validate "$dmg"
spctl --assess --type open --context context:primary-signature -vv "$dmg"
mount="$(mktemp -d -t delegaete-check)"
trap 'hdiutil detach "$mount" >/dev/null 2>&1 || true; rmdir "$mount"' EXIT
hdiutil attach -readonly -nobrowse -mountpoint "$mount" "$dmg"
app="$mount/Delegaete.app"
codesign --verify --deep --strict "$app"
spctl --assess --type execute -vv "$app"
test "$(lipo -archs "$app/Contents/MacOS/Delegaete")" = arm64
test -f "$app/Contents/Resources/Companion/index.html"
test -f "$app/Contents/Resources/Licenses/NOTICE"
test -f "$app/Contents/Frameworks/libDelegaeteWhisper.dylib"
