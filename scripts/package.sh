#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
release_commit="$(git rev-parse --verify HEAD)"
if [[ $# -eq 1 && "${1:-}" == --source-only ]]; then
  python3 scripts/release-artifacts.py "$release_commit"
  exit 0
fi
if [[ $# -ne 0 ]]; then
  printf 'Usage: %s [--source-only]\n' "$0" >&2
  exit 2
fi

require_release_checkout() {
  if [[ "$(git rev-parse --verify HEAD)" != "$release_commit" ]] ||
     [[ -n "$(git status --porcelain --untracked-files=all)" ]]; then
    printf '%s\n' 'Package a clean checkout of the selected release commit.' >&2
    exit 1
  fi
}
require_release_checkout
: "${DELEGAETE_SIGN_IDENTITY:?Set the Developer ID Application identity}"
: "${DELEGAETE_NOTARY_PROFILE:?Set the notarytool Keychain profile}"
: "${DELEGAETE_TEAM_ID:?Set the Developer ID application Team ID}"
[[ "$DELEGAETE_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]
scripts/prepare-resources.sh
mkdir -p artifacts
archive="$PWD/artifacts/Delegaete.xcarchive"
xcodebuild -project apps/macos/Delegaete.xcodeproj -scheme Delegaete -configuration Release \
  -destination 'platform=macOS,arch=arm64' -archivePath "$archive" -onlyUsePackageVersionsFromResolvedFile \
  CODE_SIGNING_ALLOWED=NO archive
require_release_checkout
app="$archive/Products/Applications/Delegaete.app"
signing_entitlements="$(mktemp -t delegaete-entitlements)"
stage="$(mktemp -d -t delegaete-dmg)"
trap 'rm -f "$signing_entitlements"; rm -rf "$stage"' EXIT
python3 - "$signing_entitlements" "$DELEGAETE_TEAM_ID" <<'PY_SIGNING'
import plistlib
import sys

with open("apps/macos/Delegaete/Entitlements/Delegaete.entitlements", "rb") as template:
    entitlements = plistlib.load(template)
entitlements["com.apple.application-identifier"] = sys.argv[2] + ".app.delegaete.macos"
entitlements["com.apple.developer.team-identifier"] = sys.argv[2]
with open(sys.argv[1], "wb") as result:
    plistlib.dump(entitlements, result)
PY_SIGNING
if [[ -n "${DELEGAETE_PROVISIONING_PROFILE:-}" ]]; then
  install -m 644 "$DELEGAETE_PROVISIONING_PROFILE" "$app/Contents/embedded.provisionprofile"
fi
codesign --force --sign "$DELEGAETE_SIGN_IDENTITY" --options runtime --timestamp \
  "$app/Contents/Frameworks/libDelegaeteWhisper.dylib"
codesign --force --sign "$DELEGAETE_SIGN_IDENTITY" --options runtime --timestamp --entitlements "$signing_entitlements" "$app"
codesign --verify --deep --strict "$app"
ditto "$app" "$stage/Delegaete.app"
ln -s /Applications "$stage/Applications"
dmg="$PWD/artifacts/Delegaete-arm64.dmg"
hdiutil create -ov -volname Delegaete -srcfolder "$stage" -format UDZO "$dmg"
codesign --force --sign "$DELEGAETE_SIGN_IDENTITY" --timestamp "$dmg"
xcrun notarytool submit "$dmg" --keychain-profile "$DELEGAETE_NOTARY_PROFILE" --wait
xcrun stapler staple "$dmg"
scripts/verify-release.sh "$dmg"
python3 scripts/release-artifacts.py "$release_commit" --app "$app" --dmg "$dmg"
