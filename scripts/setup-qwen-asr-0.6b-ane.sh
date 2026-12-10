#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${HOME}/.voice_typing/stt/qwen3-asr-0.6b-ane"
CACHE_DIR="/tmp/vt-qwen3-06b-convert"
VENV_DIR="/tmp/vt-qwen3-convert-venv"

if ! command -v uv >/dev/null 2>&1; then
  echo "uv is required to run Qwen3-ASR 0.6B ANE conversion." >&2
  exit 1
fi

if [[ ! -x "${VENV_DIR}/bin/python" ]]; then
  echo "[setup] Creating isolated conversion venv in ${VENV_DIR}..."
  uv venv --python 3.12 "${VENV_DIR}"
fi

echo "[setup] Installing torch, coremltools==9.0, safetensors, huggingface-hub, numpy..."
uv pip install --python "${VENV_DIR}/bin/python" \
  "torch>=2.5,<2.8" \
  "coremltools==9.0" \
  "safetensors>=0.4.5" \
  "huggingface-hub>=0.26" \
  "numpy>=1.26,<2.3"

"${VENV_DIR}/bin/python" "${SCRIPT_DIR}/convert-qwen3-asr-0.6b-ane.py" \
  --output-dir "${OUT_DIR}" \
  --cache-dir "${CACHE_DIR}"

chmod -R u+rwX "${OUT_DIR}"
rm -rf "${CACHE_DIR}"
echo "[setup] Qwen3-ASR 0.6B Türkçe ANE hazır: ${OUT_DIR}"
