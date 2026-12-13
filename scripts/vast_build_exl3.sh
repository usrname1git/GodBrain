#!/usr/bin/env bash
# Turnkey Vast.ai (80-96 GB GPU) pipeline:
#   sft-chat.jsonl -> 4-bit QLoRA SFT -> BF16 merge -> ExLlamaV3 EXL3 (>=3.0bpw) -> optional private HF upload.
#
# Example on a rented RTX PRO 6000 (96 GB) or A100/H100 (80 GB):
#   bash vast_build_exl3.sh \
#     --base-model MubitLabs/Mubit-Qwen4-35B-A3B-CodeSec-REAP-25pct \
#     --dataset sft-chat.jsonl \
#     --bpw 3.85 --head-bits 5 --mtp-bits 4 \
#     --out-dir ./out-godbrain-cpp-exl3 \
#     --hf-repo usrname1git/GodBrain-Qwen4-CodeSec-3.85bpw-EXL3
set -euo pipefail

BASE_MODEL=""
DATASET="sft-chat.jsonl"
BPW="3.75"
HEAD_BITS="5"
MTP_BITS="4"
EPOCHS="3"
OUT_DIR="./out-specialist"
HF_REPO=""
SKIP_TRAIN="0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --base-model) BASE_MODEL="$2"; shift 2 ;;
    --dataset)    DATASET="$2"; shift 2 ;;
    --bpw)        BPW="$2"; shift 2 ;;
    --head-bits)  HEAD_BITS="$2"; shift 2 ;;
    --mtp-bits)   MTP_BITS="$2"; shift 2 ;;
    --epochs)     EPOCHS="$2"; shift 2 ;;
    --out-dir)    OUT_DIR="$2"; shift 2 ;;
    --hf-repo)    HF_REPO="$2"; shift 2 ;;
    --skip-train) SKIP_TRAIN="1"; shift 1 ;;
    -h|--help)
      sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "Unknown flag: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$BASE_MODEL" ]]; then
  echo "ERROR: --base-model is required (e.g. MubitLabs/Mubit-Qwen4-35B-A3B-CodeSec-REAP-25pct or Qwen/Qwen3.8-27B)" >&2
  exit 2
fi

# Enforce >= 3.0 bpw floor (sub-3bpw falls off a steep coding quality cliff)
python3 - "$BPW" <<'PY'
import sys
b = float(sys.argv[1])
if b < 3.0 or b > 8.0:
    raise SystemExit(f"ERROR: --bpw must be in [3.0, 8.0] (got {b}). Sub-3bpw is refused by policy.")
PY

echo "=== 1. Check GPU & disk headroom ==="
nvidia-smi --query-gpu=name,memory.total,memory.free --format=csv
df -h .

echo "=== 2. Install training + ExLlamaV3 quantization deps ==="
python3 -m pip install --upgrade pip >/dev/null
python3 -m pip install -q \
  transformers datasets peft trl bitsandbytes accelerate huggingface_hub safetensors \
  exllamav3

WORK_TRAIN="${OUT_DIR}/train"
WORK_CONV="${OUT_DIR}/conv-work"
EXL3_DIR="${OUT_DIR}/exl3-${BPW}bpw"
mkdir -p "$OUT_DIR" "$WORK_CONV" "$EXL3_DIR"

if [[ "$SKIP_TRAIN" == "1" ]]; then
  echo "=== 3. --skip-train set: downloading BF16 base directly for EXL3 quantization ==="
  MERGED_DIR="${OUT_DIR}/base-bf16"
  hf download "$BASE_MODEL" --local-dir "$MERGED_DIR"
else
  if [[ ! -f "$DATASET" ]]; then
    echo "ERROR: Dataset not found: $DATASET" >&2
    exit 2
  fi
  echo "=== 3a. Validate dataset (dry-run) ==="
  python3 "${SCRIPT_DIR}/train_qlora_specialist.py" \
    --dataset "$DATASET" \
    --base-model "$BASE_MODEL" \
    --preset vast-a100-80gb \
    --epochs "$EPOCHS" \
    --output-dir "$WORK_TRAIN" \
    --merge \
    --dry-run

  echo "=== 3b. Run QLoRA SFT + BF16 merge ==="
  python3 "${SCRIPT_DIR}/train_qlora_specialist.py" \
    --dataset "$DATASET" \
    --base-model "$BASE_MODEL" \
    --preset vast-a100-80gb \
    --epochs "$EPOCHS" \
    --output-dir "$WORK_TRAIN" \
    --merge
  MERGED_DIR="${WORK_TRAIN}/merged-bf16"
fi

echo "=== 4. Quantize merged BF16 -> EXL3 (${BPW} bpw, head=${HEAD_BITS}, mtp=${MTP_BITS}) ==="
python3 -m exllamav3.conversion.convert_model \
  -i "$MERGED_DIR" \
  -w "$WORK_CONV" \
  -o "$EXL3_DIR" \
  -b "$BPW" \
  -hb "$HEAD_BITS" \
  -mb "$MTP_BITS"

echo "=== 5. Write SHA-256 build receipt ==="
python3 - "$EXL3_DIR" "$BASE_MODEL" "$BPW" "$HEAD_BITS" "$MTP_BITS" <<'PY'
import hashlib, json, os, sys, time
out_dir, base, bpw, hb, mb = sys.argv[1:6]
files = {}
for name in sorted(os.listdir(out_dir)):
    p = os.path.join(out_dir, name)
    if not os.path.isfile(p):
        continue
    h = hashlib.sha256()
    with open(p, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    files[name] = {"bytes": os.path.getsize(p), "sha256": h.hexdigest()}
receipt = {
    "built_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "base_model": base,
    "format": "exl3",
    "bpw": float(bpw),
    "head_bits": float(hb),
    "mtp_bits": float(mb),
    "files": files,
}
with open(os.path.join(out_dir, "build-receipt.json"), "w", encoding="utf-8") as fh:
    json.dump(receipt, fh, indent=2)
print(f"Receipt written ({len(files)} files).")
PY

if [[ -n "$HF_REPO" ]]; then
  echo "=== 6. Upload EXL3 folder to private Hugging Face repo: $HF_REPO ==="
  hf repos create "$HF_REPO" --type model --private --exist-ok
  hf upload "$HF_REPO" "$EXL3_DIR" . --commit-message "Upload ${BPW}bpw EXL3 specialist build"
  echo "UPLOAD COMPLETE. You can now destroy this Vast.ai rental and run locally:"
  echo "  hf download ${HF_REPO} --local-dir C:\\nvme\\$(basename "$HF_REPO")"
else
  echo "DONE. EXL3 model is ready at: $EXL3_DIR"
  echo "Copy it to C:\\nvme\\ via scp/rsync or upload with: hf upload <user/repo> \"$EXL3_DIR\" . --private"
fi
