#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
for tool in swift pnpm cmake; do command -v "$tool" >/dev/null; done
test "$(uname -m)" = arm64
pnpm --dir apps/companion install --frozen-lockfile
swift package --package-path packages/DelegaeteKit resolve
