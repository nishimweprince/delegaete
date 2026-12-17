#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${DELEGAETE_SIGN_IDENTITY:?Set the Developer ID Application identity}"
: "${DELEGAETE_NOTARY_PROFILE:?Set the notarytool Keychain profile}"
: "${DELEGAETE_TEAM_ID:?Set the Developer ID application Team ID}"
[[ "$DELEGAETE_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]
release_commit="$(git rev-parse --verify HEAD)"
scripts/prepare-resources.sh
mkdir -p artifacts
archive="$PWD/artifacts/Delegaete.xcarchive"
xcodebuild -project apps/macos/Delegaete.xcodeproj -scheme Delegaete -configuration Release \
  -destination 'platform=macOS,arch=arm64' -archivePath "$archive" -onlyUsePackageVersionsFromResolvedFile \
  CODE_SIGNING_ALLOWED=NO archive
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
(cd artifacts && shasum -a 256 Delegaete-arm64.dmg > Delegaete-arm64.dmg.sha256)
release_version="$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")"
python3 - "$release_commit" "$release_version" <<'PY'
import hashlib
import json
from pathlib import Path
import subprocess
import sys

def sha256(path):
    checksum = hashlib.sha256()
    with Path(path).open("rb") as payload:
        for block in iter(lambda: payload.read(1024 * 1024), b""):
            checksum.update(block)
    return checksum.hexdigest()

paths = [
    "artifacts/Delegaete-arm64.dmg",
    "packages/DelegaeteKit/Package.resolved",
    "apps/companion/pnpm-lock.yaml",
    "packages/DelegaeteKit/Sources/WhisperBridge/native/CMakeLists.txt",
    "packages/DelegaeteKit/Sources/WhisperBridge/LocalModels.swift",
]
report = {
    "version": sys.argv[2],
    "commit": sys.argv[1],
    "architecture": "arm64",
    "minimumMacOS": "15.5",
    "xcode": subprocess.check_output(["xcodebuild", "-version"], text=True).strip(),
    "sha256": {path: sha256(path) for path in paths},
}
Path("artifacts/release-manifest.json").write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
PY
git archive --format=tar.gz --prefix="delegaete-$release_version/" \
  --output="artifacts/Delegaete-$release_version-source.tar.gz" "$release_commit"
