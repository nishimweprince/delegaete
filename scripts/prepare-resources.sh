#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
pnpm --dir apps/companion build
cmake -S packages/DelegaeteKit/Sources/WhisperBridge/native -B .build/whisper -DCMAKE_BUILD_TYPE=Release
cmake --build .build/whisper --config Release --parallel "${DELEGAETE_BUILD_JOBS:-5}"
if [[ ! -d packages/DelegaeteKit/.build/checkouts ]]; then
  swift package --package-path packages/DelegaeteKit resolve
fi
python3 scripts/collect-notices.py
