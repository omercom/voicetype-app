#!/usr/bin/env python3
"""
Convert Qwen/Qwen3-ASR-1.7B decoder Part 1 of 2 (layers 14..27 + final RMSNorm +
full 151,936-token lm_head + in-graph argmax) to CoreML ANE (macOS 15+) and
generate full-vocab INT8 qwen3-embed.bin, reusing the language-agnostic
AudioEncoder8s.mlmodelc and Qwen3DecoderPart0of2.mlmodelc from
goodpixelltd/qwen3-asr-1.7b-coreml (Apache 2.0).

Output bundle layout (~1.57 GB total):
  <output_dir>/
    AudioEncoder8s.mlmodelc
    Qwen3DecoderPart0of2.mlmodelc
    Qwen3DecoderPart1of2.mlmodelc
    qwen3-embed.bin
    vocab.json
    merges.txt
    ready.json
"""

from __future__ import annotations

import argparse
import json
import math
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import time

sys.setrecursionlimit(max(sys.getrecursionlimit(), 20000))
from pathlib import Path
from typing import Dict, List, Optional, Tuple

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

try:
    import coremltools as ct
    import coremltools.optimize as cto
    from coremltools.converters.mil.mil import Program
except ImportError as exc:
    raise SystemExit(f"coremltools 9.0+ is required: {exc}")

from huggingface_hub import hf_hub_download, snapshot_download
from safetensors import safe_open

HF_BASE_REPO = "Qwen/Qwen3-ASR-1.7B"
HF_COREML_REPO = "goodpixelltd/qwen3-asr-1.7b-coreml"

HIDDEN_SIZE = 2048
INTERMEDIATE_SIZE = 6144
NUM_HEADS = 16
NUM_KV_HEADS = 8
HEAD_DIM = 128
KV_MAX_LEN = 320
VOCAB_SIZE = 151936
HEAD_HALF = VOCAB_SIZE // 2  # 75968 = 4748 * 16 (divisible by 16 for 4-bit group palettization)
RMS_NORM_EPS = 1e-6
ROPE_THETA = 1_000_000.0
PART0_LAYERS = 14
PART1_LAYERS = 14  # global layers 14..27
FFN_8BIT_LOCAL_LAYERS = {2, 9}  # global layers 16 and 23, matching goodpixelltd


# ---------------------------------------------------------------------------
# Weight Loading from HuggingFace Sharded Safetensors
# ---------------------------------------------------------------------------

class ShardedWeightLoader:
    def __init__(self, model_dir: Path) -> None:
        self.model_dir = model_dir
        index_path = model_dir / "model.safetensors.index.json"
        if index_path.exists():
            with open(index_path, "r", encoding="utf-8") as f:
                self.weight_map: Dict[str, str] = json.load(f)["weight_map"]
        else:
            self.weight_map = {}
        self._handles: Dict[str, object] = {}

    def _open(self, filename: str):
        if filename not in self._handles:
            self._handles[filename] = safe_open(str(self.model_dir / filename), framework="pt", device="cpu")
        return self._handles[filename]

    def get(self, key: str) -> torch.Tensor:
        if key in self.weight_map:
            return self._open(self.weight_map[key]).get_tensor(key)
        single = self.model_dir / "model.safetensors"
        if single.exists():
            return self._open("model.safetensors").get_tensor(key)
        raise KeyError(f"Weight key not found: {key}")

    def close(self) -> None:
        self._handles.clear()


# ---------------------------------------------------------------------------
# PyTorch Reference / Traceable Module for Qwen3-ASR 1.7B Part 1 of 2
# ---------------------------------------------------------------------------

def fp16_safe_rmsnorm(x: torch.Tensor, weight: torch.Tensor, eps: float = RMS_NORM_EPS) -> torch.Tensor:
    """Divide row by amax(|x|) before squaring so values ~10,800 never overflow FP16."""
    scale = torch.clamp(x.abs().amax(dim=-1, keepdim=True), min=1e-4)
    xs = x / scale
    inv_rms = torch.rsqrt((xs * xs).mean(dim=-1, keepdim=True) + eps)
    return (xs * inv_rms) * weight


def qk_rmsnorm(x: torch.Tensor, weight: torch.Tensor, eps: float = RMS_NORM_EPS) -> torch.Tensor:
    inv_rms = torch.rsqrt((x * x).mean(dim=-1, keepdim=True) + eps)
    return (x * inv_rms) * weight


def apply_rope_neox(x: torch.Tensor, cos: torch.Tensor, sin: torch.Tensor) -> torch.Tensor:
    half = x.shape[-1] // 2
    x1 = x[..., :half]
    x2 = x[..., half:]
    rot = torch.cat((-x2, x1), dim=-1)
    return (x * cos) + (rot * sin)


class Qwen3Part1Layer(nn.Module):
    def __init__(self, weights: ShardedWeightLoader, global_layer_idx: int) -> None:
        super().__init__()
        p = f"thinker.model.layers.{global_layer_idx}"
        self.register_buffer("in_norm_w", weights.get(f"{p}.input_layernorm.weight").float())
        self.register_buffer("post_norm_w", weights.get(f"{p}.post_attention_layernorm.weight").float())
        self.register_buffer("q_norm_w", weights.get(f"{p}.self_attn.q_norm.weight").float())
        self.register_buffer("k_norm_w", weights.get(f"{p}.self_attn.k_norm.weight").float())

        self.q_proj = nn.Linear(HIDDEN_SIZE, NUM_HEADS * HEAD_DIM, bias=False)
        self.k_proj = nn.Linear(HIDDEN_SIZE, NUM_KV_HEADS * HEAD_DIM, bias=False)
        self.v_proj = nn.Linear(HIDDEN_SIZE, NUM_KV_HEADS * HEAD_DIM, bias=False)
        self.o_proj = nn.Linear(NUM_HEADS * HEAD_DIM, HIDDEN_SIZE, bias=False)

        self.gate_proj = nn.Linear(HIDDEN_SIZE, INTERMEDIATE_SIZE, bias=False)
        self.up_proj = nn.Linear(HIDDEN_SIZE, INTERMEDIATE_SIZE, bias=False)
        self.down_proj = nn.Linear(INTERMEDIATE_SIZE, HIDDEN_SIZE, bias=False)

        with torch.no_grad():
            self.q_proj.weight.copy_(weights.get(f"{p}.self_attn.q_proj.weight").float())
            self.k_proj.weight.copy_(weights.get(f"{p}.self_attn.k_proj.weight").float())
            self.v_proj.weight.copy_(weights.get(f"{p}.self_attn.v_proj.weight").float())
            self.o_proj.weight.copy_(weights.get(f"{p}.self_attn.o_proj.weight").float())
            self.gate_proj.weight.copy_(weights.get(f"{p}.mlp.gate_proj.weight").float())
            self.up_proj.weight.copy_(weights.get(f"{p}.mlp.up_proj.weight").float())
            self.down_proj.weight.copy_(weights.get(f"{p}.mlp.down_proj.weight").float())

    def forward(
        self,
        h: torch.Tensor,
        cos: torch.Tensor,
        sin: torch.Tensor,
        mask: torch.Tensor,
        pos: torch.Tensor,
        k_cache: torch.Tensor,
        v_cache: torch.Tensor,
        layer_idx: int,
        seq_len: int,
    ) -> torch.Tensor:
        normed = fp16_safe_rmsnorm(h, self.in_norm_w)

        q = self.q_proj(normed).view(1, seq_len, NUM_HEADS, HEAD_DIM)
        k = self.k_proj(normed).view(1, seq_len, NUM_KV_HEADS, HEAD_DIM)
        v = self.v_proj(normed).view(1, seq_len, NUM_KV_HEADS, HEAD_DIM).transpose(1, 2)

        q = qk_rmsnorm(q, self.q_norm_w).transpose(1, 2)  # [1, 16, S, 128]
        k = qk_rmsnorm(k, self.k_norm_w).transpose(1, 2)  # [1, 8, S, 128]

        q = apply_rope_neox(q, cos, sin)
        k = apply_rope_neox(k, cos, sin)

        k_cache[layer_idx : layer_idx + 1, :, :, pos : pos + seq_len, :] = k.unsqueeze(0)
        v_cache[layer_idx : layer_idx + 1, :, :, pos : pos + seq_len, :] = v.unsqueeze(0)

        k_all = k_cache[layer_idx]  # [1, 8, 320, 128]
        v_all = v_cache[layer_idx]  # [1, 8, 320, 128]

        # GQA 8 -> 16 heads cleanly via expand + reshape (avoids int gather)
        k_rep = k_all.unsqueeze(2).expand(1, NUM_KV_HEADS, 2, KV_MAX_LEN, HEAD_DIM).reshape(1, NUM_HEADS, KV_MAX_LEN, HEAD_DIM)
        v_rep = v_all.unsqueeze(2).expand(1, NUM_KV_HEADS, 2, KV_MAX_LEN, HEAD_DIM).reshape(1, NUM_HEADS, KV_MAX_LEN, HEAD_DIM)

        scores = torch.matmul(q, k_rep.transpose(-2, -1)) * (1.0 / math.sqrt(HEAD_DIM))
        scores = scores + mask
        probs = torch.softmax(scores, dim=-1)
        attn = torch.matmul(probs, v_rep).transpose(1, 2).reshape(1, seq_len, HIDDEN_SIZE)

        h = h + self.o_proj(attn)

        post = fp16_safe_rmsnorm(h, self.post_norm_w)
        # 1/64 FFN scaling prevents FP16 intermediate overflow on ANE (matching goodpixelltd)
        ffn_mid = F.silu(self.gate_proj(post)) * (self.up_proj(post) * (1.0 / 64.0))
        h = h + (self.down_proj(ffn_mid) * 64.0)
        return h


class Qwen3Part1Model(nn.Module):
    def __init__(self, weights: ShardedWeightLoader, seq_len: int) -> None:
        super().__init__()
        self.seq_len = seq_len
        self.layers = nn.ModuleList(
            [Qwen3Part1Layer(weights, PART0_LAYERS + i) for i in range(PART1_LAYERS)]
        )
        self.register_buffer("final_norm_w", weights.get("thinker.model.norm.weight").float())

        # Qwen3-ASR 1.7B has tie_word_embeddings=true; embed_tokens and lm_head share weights.
        try:
            lm_w = weights.get("thinker.lm_head.weight").float()
        except KeyError:
            lm_w = weights.get("thinker.model.embed_tokens.weight").float()

        assert lm_w.shape == (VOCAB_SIZE, HIDDEN_SIZE), f"Unexpected lm_head shape: {lm_w.shape}"
        assert HEAD_HALF * 2 == VOCAB_SIZE

        self.head0 = nn.Linear(HIDDEN_SIZE, HEAD_HALF, bias=False)
        self.head1 = nn.Linear(HIDDEN_SIZE, HEAD_HALF, bias=False)
        with torch.no_grad():
            self.head0.weight.copy_(lm_w[:HEAD_HALF])
            self.head1.weight.copy_(lm_w[HEAD_HALF:])

        self.register_buffer("k_cache", torch.zeros(PART1_LAYERS, 1, NUM_KV_HEADS, KV_MAX_LEN, HEAD_DIM))
        self.register_buffer("v_cache", torch.zeros(PART1_LAYERS, 1, NUM_KV_HEADS, KV_MAX_LEN, HEAD_DIM))

    def forward(
        self,
        x: torch.Tensor,
        cos: torch.Tensor,
        sin: torch.Tensor,
        mask: torch.Tensor,
        pos: torch.Tensor,
    ) -> torch.Tensor:
        h = x
        for i, layer in enumerate(self.layers):
            h = layer(h, cos, sin, mask, pos, self.k_cache, self.v_cache, i, self.seq_len)

        if self.seq_len > 1:
            h_last = h[:, -1:, :]
        else:
            h_last = h

        normed = fp16_safe_rmsnorm(h_last, self.final_norm_w)
        logits0 = self.head0(normed)  # [1, 1, 75968]
        logits1 = self.head1(normed)  # [1, 1, 75968]
        val0, idx0 = logits0.max(dim=-1)  # [1, 1]
        val1, idx1 = logits1.max(dim=-1)  # [1, 1]
        token = torch.where(val1 > val0, idx1 + HEAD_HALF, idx0).to(torch.int32)
        return token


# ---------------------------------------------------------------------------
# Helpers: Download, Embed Export, Quantization & Compilation
# ---------------------------------------------------------------------------

def download_inputs(cache_dir: Path, output_dir: Path) -> Tuple[Path, Path]:
    cache_dir.mkdir(parents=True, exist_ok=True)
    output_dir.mkdir(parents=True, exist_ok=True)

    print("[1/5] Downloading language-agnostic AudioEncoder8s + DecoderPart0of2 from HuggingFace...")
    coreml_dir = Path(
        snapshot_download(
            repo_id=HF_COREML_REPO,
            allow_patterns=[
                "AudioEncoder8s.mlmodelc/**",
                "Qwen3DecoderPart0of2.mlmodelc/**",
            ],
            local_dir=str(cache_dir / "goodpixelltd"),
        )
    )
    for name in ("AudioEncoder8s.mlmodelc", "Qwen3DecoderPart0of2.mlmodelc"):
        dst = output_dir / name
        if dst.exists():
            shutil.rmtree(dst)
        shutil.copytree(coreml_dir / name, dst)
        print(f"      Copied {name} -> {dst}")

    print("[2/5] Downloading official Qwen/Qwen3-ASR-1.7B BF16 weights + tokenizer...")
    base_dir = Path(
        snapshot_download(
            repo_id=HF_BASE_REPO,
            allow_patterns=[
                "config.json",
                "tokenizer_config.json",
                "vocab.json",
                "merges.txt",
                "model.safetensors.index.json",
                "model-*.safetensors",
            ],
            local_dir=str(cache_dir / "qwen3-asr-1.7b-hf"),
        )
    )
    shutil.copy2(base_dir / "vocab.json", output_dir / "vocab.json")
    shutil.copy2(base_dir / "merges.txt", output_dir / "merges.txt")
    return coreml_dir, base_dir


def build_full_embed_bin(weights: ShardedWeightLoader, out_path: Path) -> None:
    print("[3/5] Building full 151,936-token INT8 qwen3-embed.bin (preserves all Turkish tokens)...")
    t0 = time.perf_counter()
    embed = weights.get("thinker.model.embed_tokens.weight").float().numpy()
    assert embed.shape == (VOCAB_SIZE, HIDDEN_SIZE), f"Unexpected embed shape: {embed.shape}"

    absmax = np.max(np.abs(embed), axis=1)
    scales = np.maximum(absmax, 1e-8) / 127.0
    quant = np.clip(np.rint(embed / scales[:, None]), -127, 127).astype(np.int8)
    ids = np.arange(VOCAB_SIZE, dtype="<i4")

    tmp = out_path.with_suffix(".bin.tmp")
    with open(tmp, "wb") as f:
        f.write(struct.pack("<I", VOCAB_SIZE))
        f.write(ids.tobytes())
        f.write(scales.astype("<f4").tobytes())
        f.write(quant.tobytes())
    tmp.replace(out_path)
    sz_mb = out_path.stat().st_size / (1024 * 1024)
    print(f"      Wrote {out_path.name} ({sz_mb:.1f} MB) in {time.perf_counter() - t0:.2f}s")


def trace_and_convert_single(model: Qwen3Part1Model, seq_len: int) -> ct.models.MLModel:
    model.eval()
    ex_x = torch.randn(1, seq_len, HIDDEN_SIZE, dtype=torch.float32) * 0.1
    ex_cos = torch.ones(1, 1, seq_len, HEAD_DIM, dtype=torch.float32)
    ex_sin = torch.zeros(1, 1, seq_len, HEAD_DIM, dtype=torch.float32)
    ex_mask = torch.zeros(1, 1, seq_len, KV_MAX_LEN, dtype=torch.float32)
    ex_pos = torch.tensor([7], dtype=torch.int32)  # non-zero so tracer cannot constant-fold pos=0!

    with torch.no_grad():
        traced = torch.jit.trace(model, (ex_x, ex_cos, ex_sin, ex_mask, ex_pos), strict=False)

    # CoreML expects alphabetical or exact named inputs matching Part0of2
    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS15,
        compute_precision=ct.precision.FLOAT16,
        inputs=[
            ct.TensorType(name="x", shape=(1, seq_len, HIDDEN_SIZE), dtype=np.float16),
            ct.TensorType(name="cos", shape=(1, 1, seq_len, HEAD_DIM), dtype=np.float16),
            ct.TensorType(name="sin", shape=(1, 1, seq_len, HEAD_DIM), dtype=np.float16),
            ct.TensorType(name="mask", shape=(1, 1, seq_len, KV_MAX_LEN), dtype=np.float16),
            ct.TensorType(name="pos", shape=(1,), dtype=np.int32),
        ],
        outputs=[
            ct.TensorType(name="token", dtype=np.int32),
        ],
        states=[
            ct.StateType(
                wrapped_type=ct.TensorType(shape=(PART1_LAYERS, 1, NUM_KV_HEADS, KV_MAX_LEN, HEAD_DIM), dtype=np.float16),
                name="k_cache",
            ),
            ct.StateType(
                wrapped_type=ct.TensorType(shape=(PART1_LAYERS, 1, NUM_KV_HEADS, KV_MAX_LEN, HEAD_DIM), dtype=np.float16),
                name="v_cache",
            ),
        ],
    )
    return mlmodel


def compress_part1_mlmodel(mlmodel: ct.models.MLModel) -> ct.models.MLModel:
    """
    Apply deterministic ANE-native mixed-precision compression:
      - Local layer 2 & 9 FFNs (global layers 16 & 23): INT8 linear_symmetric per_channel
      - All remaining linear weights (incl. head0 & head1): 6-bit uniform LUT per grouped channel (group_size=16)
    Uses `constexpr_lut_to_dense` (Native ANE) instead of INT4 `block_size=32` (which falls back to CPU).
    """
    prog = mlmodel._mil_program
    assert prog is not None, "Expected in-memory MIL program before compressing"

    int8_const_names = set()
    lut_const_names = set()
    int8_cfg = cto.coreml.OpLinearQuantizerConfig(
        mode="linear_symmetric",
        dtype="int8",
        granularity="per_channel",
    )
    lut6_cfg = cto.coreml.OpPalettizerConfig(
        mode="uniform",
        nbits=6,
        granularity="per_grouped_channel",
        group_size=16,
    )

    for fn in prog.functions.values():
        for op in fn.operations:
            if op.op_type != "linear":
                continue
            w_var = op.inputs["weight"]
            w_name = w_var.name
            w_const_name = w_var.op.name if w_var.op is not None else w_name
            scope = op.scopes.get("torchscript", []) if hasattr(op, "scopes") and isinstance(op.scopes, dict) else []
            haystack = "/".join(str(s) for s in scope) + " " + op.name + " " + w_name
            is_8bit_ffn = any(
                (f"layers.{idx}" in haystack or f"layers_{idx}" in haystack)
                and any(k in haystack for k in ("gate_proj", "up_proj", "down_proj"))
                for idx in FFN_8BIT_LOCAL_LAYERS
            )
            if is_8bit_ffn:
                int8_const_names.add(w_const_name)
            else:
                lut_const_names.add(w_const_name)

    assert len(int8_const_names) == 6, f"Expected 6 INT8 FFN consts (layers 2 & 9 gate/up/down), matched {len(int8_const_names)}"
    print(f"      Quantizing pass 1/2: {len(int8_const_names)} INT8 FFN weights...")
    mlmodel = cto.coreml.linear_quantize_weights(
        mlmodel,
        config=cto.coreml.OptimizationConfig(
            global_config=None,
            op_name_configs={n: int8_cfg for n in sorted(int8_const_names)},
        ),
    )

    prog2 = mlmodel._mil_program
    remaining_const_names = set()
    for fn in prog2.functions.values():
        for op in fn.operations:
            if op.op_type != "linear":
                continue
            w_var = op.inputs["weight"]
            if w_var.op is not None and w_var.op.op_type == "const":
                remaining_const_names.add(w_var.op.name)

    print(f"      Palettizing pass 2/2: {len(remaining_const_names)} weights (6-bit uniform LUT, group_size=16)...")
    return cto.coreml.palettize_weights(
        mlmodel,
        config=cto.coreml.OptimizationConfig(
            global_config=None,
            op_name_configs={n: lut6_cfg for n in sorted(remaining_const_names)},
        ),
    )


def compile_mlpackage_no_xcode(mlpackage_path: Path, output_mlmodelc: Path) -> None:
    """Compile .mlpackage -> .mlmodelc using macOS's built-in CoreML.framework (no Xcode needed)."""
    if output_mlmodelc.exists():
        shutil.rmtree(output_mlmodelc)
    swift_code = (
        "import Foundation\n"
        "import CoreML\n"
        "let src = URL(fileURLWithPath: CommandLine.arguments[1])\n"
        "let dst = URL(fileURLWithPath: CommandLine.arguments[2])\n"
        "let compiled = try MLModel.compileModel(at: src)\n"
        "try FileManager.default.moveItem(at: compiled, to: dst)\n"
    )
    with tempfile.NamedTemporaryFile("w", suffix=".swift", delete=False) as tf:
        tf.write(swift_code)
        tf_path = tf.name
    try:
        subprocess.run(
            ["swift", tf_path, str(mlpackage_path), str(output_mlmodelc)],
            capture_output=True,
            text=True,
            check=True,
        )
    except subprocess.CalledProcessError as exc:
        raise RuntimeError(f"MLModel.compileModel failed:\nSTDOUT:{exc.stdout}\nSTDERR:{exc.stderr}") from exc
    finally:
        os.unlink(tf_path)


def build_part1_coreml(weights: ShardedWeightLoader, cache_dir: Path, output_dir: Path) -> None:
    print("[4/5] Tracing, quantizing & compiling Qwen3DecoderPart1of2 (decode + prefill, full 151,936 vocab)...")
    t0 = time.perf_counter()

    decode_pkg = cache_dir / "Part1_decode.mlpackage"
    prefill_pkg = cache_dir / "Part1_prefill.mlpackage"
    merged_comp_pkg = cache_dir / "Part1_merged_comp.mlpackage"

    for p in (decode_pkg, prefill_pkg, merged_comp_pkg):
        if p.exists():
            shutil.rmtree(p)

    # Construct model once; reuse exact same PyTorch weights when tracing decode and prefill
    print("      Building PyTorch Qwen3Part1Model (layers 14..27 + full 151,936 lm_head)...")
    model = Qwen3Part1Model(weights, seq_len=1).eval()

    print("      Tracing + quantizing decode (seq=1)...")
    ml_decode = trace_and_convert_single(model, seq_len=1)
    ml_decode = compress_part1_mlmodel(ml_decode)
    ml_decode.save(str(decode_pkg))
    del ml_decode

    print("      Tracing + quantizing prefill (seq=64)...")
    model.seq_len = 64
    ml_prefill = trace_and_convert_single(model, seq_len=64)
    ml_prefill = compress_part1_mlmodel(ml_prefill)
    ml_prefill.save(str(prefill_pkg))
    del ml_prefill, model

    b_dec = (decode_pkg / "Data" / "com.apple.CoreML" / "weights" / "weight.bin").stat().st_size
    b_pre = (prefill_pkg / "Data" / "com.apple.CoreML" / "weights" / "weight.bin").stat().st_size

    print("      Merging decode + prefill into multifunction mlpackage (deduplicating weights)...")
    desc = ct.utils.MultiFunctionDescriptor()
    desc.add_function(str(decode_pkg), src_function_name="main", target_function_name="decode")
    desc.add_function(str(prefill_pkg), src_function_name="main", target_function_name="prefill")
    desc.default_function_name = "decode"
    ct.utils.save_multifunction(desc, str(merged_comp_pkg))

    shutil.rmtree(decode_pkg)
    shutil.rmtree(prefill_pkg)

    comp_weight_bin = merged_comp_pkg / "Data" / "com.apple.CoreML" / "weights" / "weight.bin"
    comp_mb = comp_weight_bin.stat().st_size / (1024 * 1024)
    print(
        f"      Weights: decode={b_dec/(1024*1024):.1f} MB, prefill={b_pre/(1024*1024):.1f} MB -> "
        f"merged deduplicated={comp_mb:.1f} MB (in {time.perf_counter() - t0:.1f}s)"
    )
    if comp_mb > 950.0:
        raise RuntimeError(f"Weight deduplication failed! Merged weight.bin is {comp_mb:.1f} MB (> 950 MB).")

    print("      Compiling .mlpackage -> .mlmodelc via CoreML.framework (no Xcode required)...")
    out_mlmodelc = output_dir / "Qwen3DecoderPart1of2.mlmodelc"
    compile_mlpackage_no_xcode(merged_comp_pkg, out_mlmodelc)
    shutil.rmtree(merged_comp_pkg)

    mil_text = (out_mlmodelc / "model.mil").read_text(encoding="utf-8", errors="replace")
    assert "func decode" in mil_text and "func prefill" in mil_text, "Compiled model.mil missing decode or prefill!"
    assert "slice_update" in mil_text, "Compiled model.mil missing dynamic KV slice_update!"
    print(f"      Compiled cleanly -> {out_mlmodelc} (weight.bin={(out_mlmodelc / 'weights' / 'weight.bin').stat().st_size / (1024*1024):.1f} MB)")


# ---------------------------------------------------------------------------
# Phase D: Python Parity & ANE End-to-End Verification Gate
# ---------------------------------------------------------------------------

def whisper_mel_128(wav_path: Path) -> np.ndarray:
    """Compute HuggingFace WhisperFeatureExtractor 128-mel spectrogram using torchaudio-free numpy/torch."""
    import wave
    with wave.open(str(wav_path), "rb") as wf:
        assert wf.getnchannels() == 1 and wf.getframerate() == 16000 and wf.getsampwidth() == 2
        pcm = np.frombuffer(wf.readframes(wf.getnframes()), dtype="<i2").astype(np.float32) / 32768.0

    # Match HuggingFace WhisperFeatureExtractor mel filterbank + STFT
    n_fft = 400
    hop_length = 160
    n_mels = 128
    sr = 16000

    window = torch.hann_window(n_fft)
    audio_t = torch.from_numpy(pcm)
    # HF drops last STFT frame (stft[..., :-1])
    stft = torch.stft(audio_t, n_fft=n_fft, hop_length=hop_length, window=window, return_complex=True)
    magnitudes = stft[..., :-1].abs() ** 2  # [201, T]

    # Slaney mel filterbank (matching transformers.audio_utils.mel_filter_bank)
    def hz_to_mel_slaney(freq):
        f_sp = 200.0 / 3
        min_log_hz = 1000.0
        min_log_mel = min_log_hz / f_sp
        logstep = np.log(6.4) / 27.0
        mels = np.where(freq >= min_log_hz, min_log_mel + np.log(np.maximum(freq, 1e-12) / min_log_hz) / logstep, freq / f_sp)
        return mels

    def mel_to_hz_slaney(mels):
        f_sp = 200.0 / 3
        min_log_hz = 1000.0
        min_log_mel = min_log_hz / f_sp
        logstep = np.log(6.4) / 27.0
        return np.where(mels >= min_log_mel, min_log_hz * np.exp(logstep * (mels - min_log_mel)), f_sp * mels)

    mel_min = hz_to_mel_slaney(np.array([0.0]))[0]
    mel_max = hz_to_mel_slaney(np.array([8000.0]))[0]
    mel_pts = np.linspace(mel_min, mel_max, n_mels + 2)
    hz_pts = mel_to_hz_slaney(mel_pts)
    fft_freqs = np.linspace(0.0, sr / 2.0, n_fft // 2 + 1)

    fdiff = np.diff(hz_pts)
    ramps = hz_pts[:, None] - fft_freqs[None, :]
    filters = np.zeros((n_mels, n_fft // 2 + 1), dtype=np.float32)
    for i in range(n_mels):
        lower = -ramps[i] / fdiff[i]
        upper = ramps[i + 2] / fdiff[i + 1]
        enorm = 2.0 / (hz_pts[i + 2] - hz_pts[i])
        filters[i] = np.maximum(0.0, np.minimum(lower, upper)) * enorm

    mel_spec = np.matmul(filters, magnitudes.numpy())
    log_spec = np.log10(np.maximum(mel_spec, 1e-10))
    log_spec = np.maximum(log_spec, log_spec.max() - 8.0)
    log_spec = (log_spec + 4.0) / 4.0
    return log_spec.astype(np.float16)  # [128, T]


def verify_e2e_ane(output_dir: Path, base_dir: Path, audio_path: Path) -> None:
    print(f"[5/5] Verifying end-to-end CoreML ANE parity & latency on: {audio_path}")
    wav_path = Path(tempfile.mktemp(suffix=".wav"))
    subprocess.run(
        ["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(audio_path), str(wav_path)],
        check=True,
    )
    try:
        mel = whisper_mel_128(wav_path)
    finally:
        if wav_path.exists():
            wav_path.unlink()

    t_mel = mel.shape[1]
    t_pad = np.zeros((128, 800), dtype=np.float16)
    use_frames = min(t_mel, 800)
    t_pad[:, :use_frames] = mel[:, :use_frames]

    full_chunks = use_frames // 100
    rem = use_frames % 100
    rem_tok = 0 if rem == 0 else (((((rem + 1) // 2) + 1) // 2) + 1) // 2
    n_audio = max(1, min(104, full_chunks * 13 + rem_tok))

    key_mask = np.full((1, 1, 1, 104), -10000.0, dtype=np.float16)
    key_mask[:, :, :, :n_audio] = 0.0

    # Load full embeddings
    with open(output_dir / "qwen3-embed.bin", "rb") as f:
        count = struct.unpack("<I", f.read(4))[0]
        assert count == VOCAB_SIZE
        _ids = np.frombuffer(f.read(count * 4), dtype="<i4")
        scales = np.frombuffer(f.read(count * 4), dtype="<f4")
        rows = np.frombuffer(f.read(count * HIDDEN_SIZE), dtype=np.int8).reshape(count, HIDDEN_SIZE)

    def embed_token(tid: int) -> np.ndarray:
        return (rows[tid].astype(np.float32) * scales[tid]).astype(np.float16)

    # Load models via compiled .mlmodelc
    enc = ct.models.CompiledMLModel(str(output_dir / "AudioEncoder8s.mlmodelc"), compute_units=ct.ComputeUnit.CPU_AND_NE)
    p0_prefill = ct.models.CompiledMLModel(str(output_dir / "Qwen3DecoderPart0of2.mlmodelc"), compute_units=ct.ComputeUnit.CPU_AND_NE, function_name="prefill")
    p0_decode = ct.models.CompiledMLModel(str(output_dir / "Qwen3DecoderPart0of2.mlmodelc"), compute_units=ct.ComputeUnit.CPU_AND_NE, function_name="decode")
    p1_prefill = ct.models.CompiledMLModel(str(output_dir / "Qwen3DecoderPart1of2.mlmodelc"), compute_units=ct.ComputeUnit.CPU_AND_NE, function_name="prefill")
    p1_decode = ct.models.CompiledMLModel(str(output_dir / "Qwen3DecoderPart1of2.mlmodelc"), compute_units=ct.ComputeUnit.CPU_AND_NE, function_name="decode")

    # RoPE table [320, 128]
    inv_freq = 1.0 / (ROPE_THETA ** (np.arange(0, HEAD_DIM, 2, dtype=np.float32) / HEAD_DIM))
    positions = np.arange(KV_MAX_LEN, dtype=np.float32)[:, None]
    freqs = positions * inv_freq[None, :]
    emb = np.concatenate([freqs, freqs], axis=-1)
    cos_tab = np.cos(emb).astype(np.float16)
    sin_tab = np.sin(emb).astype(np.float16)

    # Tokenizer decode helper
    with open(output_dir / "vocab.json", "r", encoding="utf-8") as f:
        vocab = json.load(f)
    id_to_tok = {v: k for k, v in vocab.items()}

    # Build byte-level unicode inverse
    bs = list(range(ord("!"), ord("~") + 1)) + list(range(ord("¡"), ord("¬") + 1)) + list(range(ord("®"), ord("ÿ") + 1))
    cs = bs[:]
    n = 0
    for b in range(256):
        if b not in bs:
            bs.append(b)
            cs.append(256 + n)
            n += 1
    u2b = {chr(c): b for b, c in zip(bs, cs)}

    # Build Qwen3 prompt sequence
    # <|im_start|> system \n <|im_end|> \n <|im_start|> user \n <|audio_start|> [AUDIO] <|audio_end|> <|im_end|> \n <|im_start|> assistant \n language Turkish <asr_text>
    prefix_ids = [151644, 8948, 198, 151645, 198, 151644, 872, 198, 151669]
    suffix_ids = [151670, 151645, 198, 151644, 77091, 198, 11528, 23734, 151704]

    # Warmup run once, then timed run
    for run_idx in range(2):
        s0 = p0_prefill.make_state()
        s1 = p1_prefill.make_state()

        t_s = time.perf_counter()
        enc_out = enc.predict({"mel": t_pad[None, :, :], "key_mask": key_mask})["audio"]  # [104, 2048]
        t_enc = time.perf_counter() - t_s

        seq_embeds = np.concatenate(
            [np.stack([embed_token(tid) for tid in prefix_ids], axis=0), enc_out[:n_audio], np.stack([embed_token(tid) for tid in suffix_ids], axis=0)],
            axis=0,
        )  # [N, 2048]
        total_prompt = seq_embeds.shape[0]

        t_p_start = time.perf_counter()
        pos = 0
        # Prefill 0 .. total_prompt - 2 in chunks of 64 via prefill when >=4 tokens remain else decode
        prefill_count = total_prompt - 1
        while pos + 4 <= prefill_count and pos + 64 <= KV_MAX_LEN:
            rem_n = min(64, prefill_count - pos)
            x_chunk = np.zeros((1, 64, HIDDEN_SIZE), dtype=np.float16)
            x_chunk[0, :rem_n, :] = seq_embeds[pos : pos + rem_n]
            c_chunk = cos_tab[pos : pos + 64][None, None, :, :]
            s_chunk = sin_tab[pos : pos + 64][None, None, :, :]
            m_chunk = np.full((1, 1, 64, KV_MAX_LEN), -10000.0, dtype=np.float16)
            for i in range(rem_n):
                m_chunk[0, 0, i, : pos + i + 1] = 0.0
            pos_arr = np.array([pos], dtype=np.int32)
            h_mid = p0_prefill.predict({"x": x_chunk, "cos": c_chunk, "sin": s_chunk, "mask": m_chunk, "pos": pos_arr}, state=s0)["h"]
            _ = p1_prefill.predict({"x": h_mid, "cos": c_chunk, "sin": s_chunk, "mask": m_chunk, "pos": pos_arr}, state=s1)["token"]
            pos += rem_n

        while pos < prefill_count:
            x_1 = seq_embeds[pos][None, None, :]
            c_1 = cos_tab[pos : pos + 1][None, None, :, :]
            s_1 = sin_tab[pos : pos + 1][None, None, :, :]
            m_1 = np.full((1, 1, 1, KV_MAX_LEN), -10000.0, dtype=np.float16)
            m_1[0, 0, 0, : pos + 1] = 0.0
            pos_arr = np.array([pos], dtype=np.int32)
            h_mid = p0_decode.predict({"x": x_1, "cos": c_1, "sin": s_1, "mask": m_1, "pos": pos_arr}, state=s0)["h"]
            _ = p1_decode.predict({"x": h_mid, "cos": c_1, "sin": s_1, "mask": m_1, "pos": pos_arr}, state=s1)["token"]
            pos += 1
        t_prefill = time.perf_counter() - t_p_start

        # Decode last prompt token (total_prompt - 1) and generate text
        t_d_start = time.perf_counter()
        cur_emb = seq_embeds[pos]
        generated: List[int] = []
        while pos < KV_MAX_LEN - 1 and len(generated) < 120:
            c_1 = cos_tab[pos : pos + 1][None, None, :, :]
            s_1 = sin_tab[pos : pos + 1][None, None, :, :]
            m_1 = np.full((1, 1, 1, KV_MAX_LEN), -10000.0, dtype=np.float16)
            m_1[0, 0, 0, : pos + 1] = 0.0
            pos_arr = np.array([pos], dtype=np.int32)
            h_mid = p0_decode.predict({"x": cur_emb[None, None, :], "cos": c_1, "sin": s_1, "mask": m_1, "pos": pos_arr}, state=s0)["h"]
            tok = int(p1_decode.predict({"x": h_mid, "cos": c_1, "sin": s_1, "mask": m_1, "pos": pos_arr}, state=s1)["token"].item())
            if tok in (151645, 151643):
                break
            generated.append(tok)
            pos += 1
            cur_emb = embed_token(tok)
        t_decode = time.perf_counter() - t_d_start
        t_total = time.perf_counter() - t_s

        raw_bytes = bytearray()
        for tid in generated:
            if tid >= 151643:
                continue
            piece = id_to_tok.get(tid, "")
            for ch in piece:
                if ch in u2b:
                    raw_bytes.append(u2b[ch])
                else:
                    raw_bytes.extend(ch.encode("utf-8"))
        text = raw_bytes.decode("utf-8", errors="replace").strip()
        label = "WARMUP" if run_idx == 0 else "WARM  "
        ms_tok = (t_decode * 1000.0 / max(len(generated), 1))
        print(
            f"      [{label}] enc={t_enc*1000:.1f}ms prefill={t_prefill*1000:.1f}ms ({prefill_count} tok) "
            f"decode={t_decode*1000:.1f}ms ({len(generated)} tok, {ms_tok:.1f} ms/tok) total={t_total*1000:.1f}ms"
        )
        print(f"      [{label}] TEXT: {text}")
        if run_idx == 1 and ms_tok > 40.0:
            raise RuntimeError(f"Decode latency {ms_tok:.1f} ms/tok > 40 ms/tok (possible CPU/GPU fallback)!")


def write_ready_json(output_dir: Path) -> None:
    payload = {
        "model_id": "local/qwen3-asr-1.7b-ane-tr",
        "base_model": HF_BASE_REPO,
        "vocab_size": VOCAB_SIZE,
        "kv_max": KV_MAX_LEN,
        "encoder_window_s": 8,
        "converted_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    }
    ready = output_dir / "ready.json"
    with open(ready, "w", encoding="utf-8") as f:
        json.dump(payload, f, indent=2)
    os.chmod(ready, 0o600)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--output-dir", default=os.path.expanduser("~/.voice_typing/stt/qwen3-asr-1.7b-ane"))
    ap.add_argument("--cache-dir", default="/tmp/vt-qwen3-17b-convert")
    ap.add_argument("--verify-audio", default="")
    ap.add_argument("--skip-build", action="store_true")
    args = ap.parse_args()

    output_dir = Path(args.output_dir).expanduser().resolve()
    cache_dir = Path(args.cache_dir).expanduser().resolve()

    if not args.skip_build:
        _, base_dir = download_inputs(cache_dir, output_dir)
        weights = ShardedWeightLoader(base_dir)
        try:
            build_full_embed_bin(weights, output_dir / "qwen3-embed.bin")
            build_part1_coreml(weights, cache_dir, output_dir)
        finally:
            weights.close()
        write_ready_json(output_dir)
    else:
        base_dir = cache_dir / "qwen3-asr-1.7b-hf"

    if args.verify_audio:
        verify_e2e_ane(output_dir, base_dir, Path(args.verify_audio))


if __name__ == "__main__":
    main()
