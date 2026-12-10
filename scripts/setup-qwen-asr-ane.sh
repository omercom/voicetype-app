#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="${HOME}/.voice_typing/stt/qwen3-asr-1.7b-ane"
CACHE_DIR="/tmp/vt-qwen3-17b-convert"
VENV_DIR="/tmp/vt-qwen3-convert-venv"
KEEP_CACHE=0
VERIFY_AUDIO="${ROOT_DIR}/experiments/benchmark/samples/03_teknik_hibrit_terimler.mp3"

for arg in "$@"; do
  case "$arg" in
    --keep-cache) KEEP_CACHE=1 ;;
    --no-verify) VERIFY_AUDIO="" ;;
  esac
done

if ! command -v uv >/dev/null 2>&1; then
  echo "uv is required to run Qwen3-ASR 1.7B ANE conversion." >&2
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

EXTRA_ARGS=()
if [[ -n "${VERIFY_AUDIO}" && -f "${VERIFY_AUDIO}" ]]; then
  EXTRA_ARGS+=(--verify-audio "${VERIFY_AUDIO}")
fi

"${VENV_DIR}/bin/python" "${SCRIPT_DIR}/convert-qwen3-asr-1.7b-ane.py" \
  --output-dir "${OUT_DIR}" \
  --cache-dir "${CACHE_DIR}" \
  "${EXTRA_ARGS[@]}"

chmod -R u+rwX "${OUT_DIR}"
echo "[setup] Qwen3-ASR 1.7B Türkçe ANE hazır: ${OUT_DIR}"

if [[ "${KEEP_CACHE}" -eq 0 ]]; then
  echo "[setup] Cleaning temporary conversion cache (${CACHE_DIR})..."
  rm -rf "${CACHE_DIR}"
fi
