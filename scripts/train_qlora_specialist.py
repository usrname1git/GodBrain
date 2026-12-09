#!/usr/bin/env python3
"""
Layer 3: QLoRA SFT trainer for GodBrain Systems & C++ Specialist models.
Supports --dry-run (stdlib only, validates JSONL dataset & prints exact config) and live 4-bit QLoRA
training with either:
  - --preset rtx4080-16gb  (local 16GB VRAM: 7B-14B dense coder, r=16, seq=4096, grad_ckpt=True)
  - --preset vast-a100-80gb (rented 80GB VRAM: 27B-35B model, r=32, seq=8192, optional --merge)

Never runs automatically from Watch/Heal. Invoke explicitly when ready to train weights.
"""
import argparse
import json
import sys
from pathlib import Path

PRESETS = {
    "rtx4080-16gb": {
        "lora_r": 16,
        "lora_alpha": 32,
        "max_seq_len": 4096,
        "batch_size": 1,
        "grad_accum": 8,
        "lr": 2e-4,
        "epochs": 3,
        "bf16": True,
        "recommended_base": "Qwen/Qwen2.5-Coder-14B-Instruct",
        "notes": "Fits 16GB RTX 4080 SUPER via 4-bit NF4 QLoRA + gradient checkpointing (stop :8888 first).",
    },
    "vast-a100-80gb": {
        "lora_r": 32,
        "lora_alpha": 64,
        "max_seq_len": 8192,
        "batch_size": 2,
        "grad_accum": 8,
        "lr": 1.5e-4,
        "epochs": 3,
        "bf16": True,
        "recommended_base": "Qwen/Qwen3-32B",
        "notes": "Fits single A100/H100 80GB (~$1.50-2/hr on Vast.ai); pass --merge then quantize merged FP16 to EXL3 3.5-4.0bpw.",
    },
}


def load_and_validate_dataset(dataset_path: Path):
    if not dataset_path.is_file():
        raise FileNotFoundError(f"Dataset not found: {dataset_path}")
    rows = []
    by_track = {}
    total_chars = 0
    with dataset_path.open("r", encoding="utf-8") as fh:
        for lineno, line in enumerate(fh, 1):
            line = line.strip()
            if not line:
                continue
            row = json.loads(line)
            msgs = row.get("messages")
            if not isinstance(msgs, list) or len(msgs) < 2:
                raise ValueError(f"{dataset_path}:{lineno}: missing valid 'messages' array")
            for m in msgs:
                if not isinstance(m, dict) or m.get("role") not in ("system", "user", "assistant") or not isinstance(m.get("content"), str):
                    raise ValueError(f"{dataset_path}:{lineno}: invalid message entry")
                total_chars += len(m["content"])
            tr = row.get("track", "unknown")
            by_track[tr] = by_track.get(tr, 0) + 1
            rows.append(row)
    if not rows:
        raise ValueError(f"Dataset {dataset_path} is empty")
    return rows, by_track, total_chars


def main():
    p = argparse.ArgumentParser(description="GodBrain QLoRA Specialist Trainer")
    p.add_argument("--dataset", required=True, help="Path to sft-chat.jsonl exported by export-training-data.mjs")
    p.add_argument("--preset", choices=sorted(PRESETS.keys()), default="rtx4080-16gb")
    p.add_argument("--base-model", default="", help="HuggingFace model ID or local FP16/BF16 weights directory")
    p.add_argument("--output-dir", default="./lora-godbrain-specialist")
    p.add_argument("--epochs", type=int, default=0, help="Override preset epoch count")
    p.add_argument("--merge", action="store_true", help="Merge LoRA adapter back into BF16 base weights for EXL3 quantization")
    p.add_argument("--dry-run", action="store_true", help="Validate dataset and print training plan without importing ML deps or touching GPU")
    args = p.parse_args()

    cfg = dict(PRESETS[args.preset])
    if args.epochs > 0:
        cfg["epochs"] = args.epochs
    base_model = args.base_model or cfg["recommended_base"]
    rows, by_track, total_chars = load_and_validate_dataset(Path(args.dataset))
    est_tokens = total_chars // 4

    summary = {
        "preset": args.preset,
        "base_model": base_model,
        "output_dir": args.output_dir,
        "examples": len(rows),
        "by_track": by_track,
        "estimated_tokens": est_tokens,
        "merge_after_train": bool(args.merge),
        "config": cfg,
    }
    if args.dry_run:
        print(json.dumps(summary, indent=2))
        return 0

    try:
        import torch
        from datasets import Dataset
        from peft import LoraConfig, get_peft_model, prepare_model_for_kbit_training
        from transformers import AutoModelForCausalLM, AutoTokenizer, BitsAndBytesConfig
        from trl import SFTConfig, SFTTrainer
    except ImportError as exc:
        print(
            f"Missing training dependency ({exc}). Install into a dedicated training venv (never the EXL3 inference venv):\n"
            f"  pip install torch transformers datasets peft trl bitsandbytes accelerate",
            file=sys.stderr,
        )
        return 2

    if not torch.cuda.is_available():
        print("CUDA GPU is required for live QLoRA training.", file=sys.stderr)
        return 2

    bnb = BitsAndBytesConfig(
        load_in_4bit=True,
        bnb_4bit_quant_type="nf4",
        bnb_4bit_compute_dtype=torch.bfloat16,
        bnb_4bit_use_double_quant=True,
    )
    tokenizer = AutoTokenizer.from_pretrained(base_model, trust_remote_code=True)
    if tokenizer.pad_token is None:
        tokenizer.pad_token = tokenizer.eos_token

    model = AutoModelForCausalLM.from_pretrained(
        base_model,
        quantization_config=bnb,
        device_map="auto",
        trust_remote_code=True,
    )
    model = prepare_model_for_kbit_training(model)
    lora = LoraConfig(
        r=cfg["lora_r"],
        lora_alpha=cfg["lora_alpha"],
        lora_dropout=0.05,
        bias="none",
        task_type="CAUSAL_LM",
        target_modules=["q_proj", "k_proj", "v_proj", "o_proj", "gate_proj", "up_proj", "down_proj"],
    )
    model = get_peft_model(model, lora)

    ds = Dataset.from_list([{"messages": r["messages"]} for r in rows])
    train_cfg = SFTConfig(
        output_dir=args.output_dir,
        num_train_epochs=cfg["epochs"],
        per_device_train_batch_size=cfg["batch_size"],
        gradient_accumulation_steps=cfg["grad_accum"],
        learning_rate=cfg["lr"],
        bf16=cfg["bf16"],
        gradient_checkpointing=True,
        logging_steps=5,
        save_strategy="epoch",
        max_length=cfg["max_seq_len"],
        optim="paged_adamw_8bit",
    )
    trainer = SFTTrainer(
        model=model,
        args=train_cfg,
        train_dataset=ds,
        processing_class=tokenizer,
    )
    trainer.train()
    adapter_dir = Path(args.output_dir) / "adapter"
    trainer.model.save_pretrained(str(adapter_dir))
    tokenizer.save_pretrained(str(adapter_dir))
    print(f"Saved LoRA adapter to {adapter_dir}")

    if args.merge:
        from peft import PeftModel
        del trainer, model
        torch.cuda.empty_cache()
        fp16_base = AutoModelForCausalLM.from_pretrained(
            base_model, torch_dtype=torch.bfloat16, device_map="cpu", trust_remote_code=True
        )
        merged = PeftModel.from_pretrained(fp16_base, str(adapter_dir)).merge_and_unload()
        merged_dir = Path(args.output_dir) / "merged-bf16"
        merged.save_pretrained(str(merged_dir), safe_serialization=True)
        tokenizer.save_pretrained(str(merged_dir))
        print(f"Merged BF16 checkpoint written to {merged_dir} (ready for ExLlamaV3 EXL3 quantization)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
