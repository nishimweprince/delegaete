#!/bin/bash
set -euo pipefail

if [[ "$(uname -m)" != arm64 ]]; then
  printf '%s\n' "Run MLX setup from an Apple Silicon terminal." >&2
  exit 1
fi
if ! command -v uv >/dev/null; then
  printf '%s\n' "Install uv from https://docs.astral.sh/uv/getting-started/installation/ and rerun this script." >&2
  exit 1
fi

runtime="${DELEGAETE_MLX_SETUP_DIRECTORY:-$HOME/Library/Application Support/Delegaete/MLX}"
umask 077
mkdir -p "$runtime"
uv venv --allow-existing --python 3.12 "$runtime/venv"
uv pip install --python "$runtime/venv/bin/python" 'mlx==0.31.2' 'mlx-lm==0.31.3' 'transformers==5.7.0'
"$runtime/venv/bin/python" - "$runtime/model" <<'PY'
import sys

from huggingface_hub import snapshot_download

snapshot_download(
    repo_id="mlx-community/Qwen2.5-1.5B-Instruct-4bit",
    revision="8b403126fc14f14cfc99bb4cfa72ecbc129ea677",
    local_dir=sys.argv[1],
    allow_patterns=["*.json", "*.safetensors", "merges.txt"],
    token=False,
)
PY
touch "$runtime/.ready"
printf 'Local MLX generation is ready in %s\n' "$runtime"
