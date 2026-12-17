#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test -f apps/companion/dist/index.html
test -f .build/whisper/libDelegaeteWhisper.dylib
test -f .build/notices/NOTICE
install -d "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Companion" "$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"
rsync -a --delete apps/companion/dist/ "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Companion/"
install -d "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Licenses"
rsync -a --delete .build/notices/ "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Licenses/"
library="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/libDelegaeteWhisper.dylib"
install -m 755 .build/whisper/libDelegaeteWhisper.dylib "$library"
if [[ "${CODE_SIGNING_ALLOWED:-NO}" = YES && -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
  codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" --options runtime "$library"
fi
