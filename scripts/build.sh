#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/prepare-resources.sh
if ! xcodebuild -version >/dev/null 2>&1; then
  swift build --package-path apps/macos --jobs "${DELEGAETE_BUILD_JOBS:-5}"
  executable="$(swift build --package-path apps/macos --show-bin-path)/Delegaete"
  bundle="$PWD/.build/macos/Build/Products/Debug/Delegaete.app"
  install -d "$bundle/Contents/MacOS" "$bundle/Contents/Resources" "$bundle/Contents/Frameworks"
  install -m 755 "$executable" "$bundle/Contents/MacOS/Delegaete"
  install -m 644 apps/macos/Delegaete/Info.plist "$bundle/Contents/Info.plist"
  plutil -replace CFBundleExecutable -string Delegaete "$bundle/Contents/Info.plist"
  plutil -replace CFBundleIdentifier -string app.delegaete.macos "$bundle/Contents/Info.plist"
  plutil -replace CFBundleShortVersionString -string 0.1.0 "$bundle/Contents/Info.plist"
  plutil -replace CFBundleVersion -string 1 "$bundle/Contents/Info.plist"
  plutil -replace LSMinimumSystemVersion -string 15.5 "$bundle/Contents/Info.plist"
  TARGET_BUILD_DIR="$(dirname "$bundle")" \
    UNLOCALIZED_RESOURCES_FOLDER_PATH=Delegaete.app/Contents/Resources \
    FRAMEWORKS_FOLDER_PATH=Delegaete.app/Contents/Frameworks scripts/embed-app-resources.sh
  codesign --force --sign - "$bundle/Contents/Frameworks/libDelegaeteWhisper.dylib"
  codesign --force --sign - --entitlements apps/macos/Delegaete/Entitlements/Delegaete.entitlements "$bundle"
  codesign --verify --deep --strict "$bundle"
  printf '%s\n' "Ad hoc development app: $bundle"
  exit 0
fi
xcodebuild -project apps/macos/Delegaete.xcodeproj -scheme Delegaete -configuration Debug \
  -derivedDataPath .build/macos -destination 'platform=macOS,arch=arm64' \
  -onlyUsePackageVersionsFromResolvedFile build
