#!/usr/bin/env python3
"""
Convert official Qwen/Qwen3-ASR-0.6B (Apache 2.0) to 100% Apple Neural Engine
CoreML (.mlmodelc, macOS 15+) with full 151,936-token vocabulary (zero Turkish
pruning) using the exact same runtime contract as Qwen3-ASR 1.7B ANE:

  <output_dir>/
    AudioEncoder8s.mlmodelc        (INT8 per-channel, 18 layers, [1,128,800] -> [104,1024])
    Qwen3DecoderPart0of2.mlmodelc  (4-bit uniform LUT, layers 0..13, decode+prefill)
    Qwen3DecoderPart1of2.mlmodelc  (4-bit LUT layers 14..27 + 6-bit LUT full 151,936 lm_head)
    qwen3-embed.bin                (INT8 full 151,936 x 1024, ~149 MB)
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
from typing import Dict

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

try:
    import coremltools as ct
    import coremltools.optimize as cto
except ImportError as exc:
    raise SystemExit(f"coremltools 9.0+ is required: {exc}")

from huggingface_hub import snapshot_download
from safetensors import safe_open

HF_BASE_REPO = "Qwen/Qwen3-ASR-0.6B"

# Audio Encoder (Qwen3-ASR-0.6B)
AUDIO_D_MODEL = 896
AUDIO_HEADS = 14
AUDIO_HEAD_DIM = AUDIO_D_MODEL // AUDIO_HEADS  # 64
AUDIO_FFN_DIM = 3584
AUDIO_LAYERS = 18
AUDIO_OUT_DIM = 1024
AUDIO_CHUNKS = 8          # 8 x 100 mel frames = 800 frames (8.0s)
AUDIO_CHUNK_FRAMES = 100
AUDIO_CHUNK_TOKENS = 13   # 100 -> 50 -> 25 -> 13
AUDIO_TOTAL_TOKENS = AUDIO_CHUNKS * AUDIO_CHUNK_TOKENS  # 104

# Text Decoder (Qwen3-ASR-0.6B)
HIDDEN_SIZE = 1024
INTERMEDIATE_SIZE = 3072
NUM_HEADS = 16
NUM_KV_HEADS = 8
HEAD_DIM = 128
ATTN_DIM = NUM_HEADS * HEAD_DIM  # 2048 (note: 2x hidden_size on 0.6B!)
KV_DIM = NUM_KV_HEADS * HEAD_DIM # 1024
KV_MAX_LEN = 320
VOCAB_SIZE = 151936
HEAD_HALF = VOCAB_SIZE // 2      # 75968 (divisible by 16)
RMS_NORM_EPS = 1e-6
PART0_LAYERS = 14
PART1_LAYERS = 14


class WeightLoader:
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
# 1. AudioEncoder8s (18 layers, [1, 128, 800] + key_mask [1,1,1,104] -> [104, 1024])
# ---------------------------------------------------------------------------

def build_sinusoidal_pos(length: int, channels: int, max_timescale: float = 10000.0) -> torch.Tensor:
    half = channels // 2
    log_timescale_increment = math.log(max_timescale) / (half - 1)
    inv_timescales = torch.exp(-log_timescale_increment * torch.arange(half, dtype=torch.float32))
    scaled = torch.arange(length, dtype=torch.float32)[:, None] * inv_timescales[None, :]
    return torch.cat([torch.sin(scaled), torch.cos(scaled)], dim=1)  # [length, channels]


class AudioEncoderLayer(nn.Module):
    def __init__(self, weights: WeightLoader, idx: int) -> None:
        super().__init__()
        p = f"thinker.audio_tower.layers.{idx}"
        self.n1 = nn.LayerNorm(AUDIO_D_MODEL, eps=1e-5)
        self.q = nn.Linear(AUDIO_D_MODEL, AUDIO_D_MODEL, bias=True)
        self.k = nn.Linear(AUDIO_D_MODEL, AUDIO_D_MODEL, bias=True)
        self.v = nn.Linear(AUDIO_D_MODEL, AUDIO_D_MODEL, bias=True)
        self.o = nn.Linear(AUDIO_D_MODEL, AUDIO_D_MODEL, bias=True)
        self.n2 = nn.LayerNorm(AUDIO_D_MODEL, eps=1e-5)
        self.fc1 = nn.Linear(AUDIO_D_MODEL, AUDIO_FFN_DIM, bias=True)
        self.fc2 = nn.Linear(AUDIO_FFN_DIM, AUDIO_D_MODEL, bias=True)

        with torch.no_grad():
            self.n1.weight.copy_(weights.get(f"{p}.self_attn_layer_norm.weight").float())
            self.n1.bias.copy_(weights.get(f"{p}.self_attn_layer_norm.bias").float())
            self.q.weight.copy_(weights.get(f"{p}.self_attn.q_proj.weight").float())
            self.q.bias.copy_(weights.get(f"{p}.self_attn.q_proj.bias").float())
            self.k.weight.copy_(weights.get(f"{p}.self_attn.k_proj.weight").float())
            self.k.bias.copy_(weights.get(f"{p}.self_attn.k_proj.bias").float())
            self.v.weight.copy_(weights.get(f"{p}.self_attn.v_proj.weight").float())
            self.v.bias.copy_(weights.get(f"{p}.self_attn.v_proj.bias").float())
            self.o.weight.copy_(weights.get(f"{p}.self_attn.out_proj.weight").float())
            self.o.bias.copy_(weights.get(f"{p}.self_attn.out_proj.bias").float())
            self.n2.weight.copy_(weights.get(f"{p}.final_layer_norm.weight").float())
            self.n2.bias.copy_(weights.get(f"{p}.final_layer_norm.bias").float())
            self.fc1.weight.copy_(weights.get(f"{p}.fc1.weight").float())
            self.fc1.bias.copy_(weights.get(f"{p}.fc1.bias").float())
            self.fc2.weight.copy_(weights.get(f"{p}.fc2.weight").float())
            self.fc2.bias.copy_(weights.get(f"{p}.fc2.bias").float())

    def forward(self, x: torch.Tensor, key_mask: torch.Tensor) -> torch.Tensor:
        h = self.n1(x)
        q = (self.q(h) * (1.0 / math.sqrt(AUDIO_HEAD_DIM))).view(1, AUDIO_TOTAL_TOKENS, AUDIO_HEADS, AUDIO_HEAD_DIM).transpose(1, 2)
        k = self.k(h).view(1, AUDIO_TOTAL_TOKENS, AUDIO_HEADS, AUDIO_HEAD_DIM).transpose(1, 2)
        v = self.v(h).view(1, AUDIO_TOTAL_TOKENS, AUDIO_HEADS, AUDIO_HEAD_DIM).transpose(1, 2)
        scores = torch.matmul(q, k.transpose(-2, -1)) + key_mask
        probs = torch.softmax(scores, dim=-1)
        attn = torch.matmul(probs, v).transpose(1, 2).reshape(1, AUDIO_TOTAL_TOKENS, AUDIO_D_MODEL)
        x = x + self.o(attn)
        x = x + self.fc2(F.gelu(self.fc1(self.n2(x))))
        return x


class AudioEncoder8sModel(nn.Module):
    def __init__(self, weights: WeightLoader) -> None:
        super().__init__()
        self.c1 = nn.Conv2d(1, 480, kernel_size=3, stride=2, padding=1, bias=True)
        self.c2 = nn.Conv2d(480, 480, kernel_size=3, stride=2, padding=1, bias=True)
        self.c3 = nn.Conv2d(480, 480, kernel_size=3, stride=2, padding=1, bias=True)
        self.conv_out = nn.Linear(480 * 16, AUDIO_D_MODEL, bias=False)
        self.register_buffer("pos", build_sinusoidal_pos(AUDIO_CHUNK_TOKENS, AUDIO_D_MODEL).unsqueeze(0))  # [1, 13, 896]
        self.layers = nn.ModuleList([AudioEncoderLayer(weights, i) for i in range(AUDIO_LAYERS)])
        self.ln_post = nn.LayerNorm(AUDIO_D_MODEL, eps=1e-5)
        self.proj1 = nn.Linear(AUDIO_D_MODEL, AUDIO_D_MODEL, bias=True)
        self.proj2 = nn.Linear(AUDIO_D_MODEL, AUDIO_OUT_DIM, bias=True)

        with torch.no_grad():
            self.c1.weight.copy_(weights.get("thinker.audio_tower.conv2d1.weight").float())
            self.c1.bias.copy_(weights.get("thinker.audio_tower.conv2d1.bias").float())
            self.c2.weight.copy_(weights.get("thinker.audio_tower.conv2d2.weight").float())
            self.c2.bias.copy_(weights.get("thinker.audio_tower.conv2d2.bias").float())
            self.c3.weight.copy_(weights.get("thinker.audio_tower.conv2d3.weight").float())
            self.c3.bias.copy_(weights.get("thinker.audio_tower.conv2d3.bias").float())
            self.conv_out.weight.copy_(weights.get("thinker.audio_tower.conv_out.weight").float())
            self.ln_post.weight.copy_(weights.get("thinker.audio_tower.ln_post.weight").float())
            self.ln_post.bias.copy_(weights.get("thinker.audio_tower.ln_post.bias").float())
            self.proj1.weight.copy_(weights.get("thinker.audio_tower.proj1.weight").float())
            self.proj1.bias.copy_(weights.get("thinker.audio_tower.proj1.bias").float())
            self.proj2.weight.copy_(weights.get("thinker.audio_tower.proj2.weight").float())
            self.proj2.bias.copy_(weights.get("thinker.audio_tower.proj2.bias").float())

    def forward(self, mel: torch.Tensor, key_mask: torch.Tensor) -> torch.Tensor:
        # mel: [1, 128, 800] -> 8 chunks of [1, 128, 100]
        x = mel.reshape(128, AUDIO_CHUNKS, AUDIO_CHUNK_FRAMES).transpose(0, 1).unsqueeze(1)  # [8, 1, 128, 100]
        x = F.gelu(self.c1(x))
        x = F.gelu(self.c2(x))
        x = F.gelu(self.c3(x))  # [8, 480, 16, 13]
        x = x.permute(0, 3, 1, 2).reshape(AUDIO_CHUNKS, AUDIO_CHUNK_TOKENS, 480 * 16)
        x = self.conv_out(x) + self.pos  # [8, 13, 896]
        x = x.reshape(1, AUDIO_TOTAL_TOKENS, AUDIO_D_MODEL)
        for layer in self.layers:
            x = layer(x, key_mask)
        x = self.ln_post(x)
        x = self.proj2(F.gelu(self.proj1(x)))
        return x.squeeze(0)  # [104, 1024]


# ---------------------------------------------------------------------------
# 2. Decoder Part0of2 (layers 0..13) & Part1of2 (layers 14..27 + full lm_head)
# ---------------------------------------------------------------------------

def fp16_safe_rmsnorm(x: torch.Tensor, weight: torch.Tensor, eps: float = RMS_NORM_EPS) -> torch.Tensor:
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


class Qwen3DecoderLayer(nn.Module):
    def __init__(self, weights: WeightLoader, global_layer_idx: int) -> None:
        super().__init__()
        p = f"thinker.model.layers.{global_layer_idx}"
        self.register_buffer("in_norm_w", weights.get(f"{p}.input_layernorm.weight").float())
        self.register_buffer("post_norm_w", weights.get(f"{p}.post_attention_layernorm.weight").float())
        self.register_buffer("q_norm_w", weights.get(f"{p}.self_attn.q_norm.weight").float())
        self.register_buffer("k_norm_w", weights.get(f"{p}.self_attn.k_norm.weight").float())

        self.q_proj = nn.Linear(HIDDEN_SIZE, ATTN_DIM, bias=False)
        self.k_proj = nn.Linear(HIDDEN_SIZE, KV_DIM, bias=False)
        self.v_proj = nn.Linear(HIDDEN_SIZE, KV_DIM, bias=False)
        self.o_proj = nn.Linear(ATTN_DIM, HIDDEN_SIZE, bias=False)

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

        k_rep = k_all.unsqueeze(2).expand(1, NUM_KV_HEADS, 2, KV_MAX_LEN, HEAD_DIM).reshape(1, NUM_HEADS, KV_MAX_LEN, HEAD_DIM)
        v_rep = v_all.unsqueeze(2).expand(1, NUM_KV_HEADS, 2, KV_MAX_LEN, HEAD_DIM).reshape(1, NUM_HEADS, KV_MAX_LEN, HEAD_DIM)

        scores = torch.matmul(q, k_rep.transpose(-2, -1)) * (1.0 / math.sqrt(HEAD_DIM))
        scores = scores + mask
        probs = torch.softmax(scores, dim=-1)
        attn = torch.matmul(probs, v_rep).transpose(1, 2).reshape(1, seq_len, ATTN_DIM)

        h = h + self.o_proj(attn)

        post = fp16_safe_rmsnorm(h, self.post_norm_w)
        ffn_mid = F.silu(self.gate_proj(post)) * (self.up_proj(post) * (1.0 / 64.0))
        h = h + (self.down_proj(ffn_mid) * 64.0)
        return h


class Qwen3Part0Model(nn.Module):
    def __init__(self, weights: WeightLoader, seq_len: int) -> None:
        super().__init__()
        self.seq_len = seq_len
        self.layers = nn.ModuleList([Qwen3DecoderLayer(weights, i) for i in range(PART0_LAYERS)])
        self.register_buffer("k_cache", torch.zeros(PART0_LAYERS, 1, NUM_KV_HEADS, KV_MAX_LEN, HEAD_DIM))
        self.register_buffer("v_cache", torch.zeros(PART0_LAYERS, 1, NUM_KV_HEADS, KV_MAX_LEN, HEAD_DIM))

    def forward(self, x: torch.Tensor, cos: torch.Tensor, sin: torch.Tensor, mask: torch.Tensor, pos: torch.Tensor) -> torch.Tensor:
        h = x
        for i, layer in enumerate(self.layers):
            h = layer(h, cos, sin, mask, pos, self.k_cache, self.v_cache, i, self.seq_len)
        return h


class Qwen3Part1Model(nn.Module):
    def __init__(self, weights: WeightLoader, seq_len: int) -> None:
        super().__init__()
        self.seq_len = seq_len
        self.layers = nn.ModuleList([Qwen3DecoderLayer(weights, PART0_LAYERS + i) for i in range(PART1_LAYERS)])
        self.register_buffer("final_norm_w", weights.get("thinker.model.norm.weight").float())

        try:
            lm_w = weights.get("thinker.lm_head.weight").float()
        except KeyError:
            lm_w = weights.get("thinker.model.embed_tokens.weight").float()
        assert lm_w.shape == (VOCAB_SIZE, HIDDEN_SIZE), f"Unexpected lm_head shape: {lm_w.shape}"

        self.head0 = nn.Linear(HIDDEN_SIZE, HEAD_HALF, bias=False)
        self.head1 = nn.Linear(HIDDEN_SIZE, HEAD_HALF, bias=False)
        with torch.no_grad():
            self.head0.weight.copy_(lm_w[:HEAD_HALF])
            self.head1.weight.copy_(lm_w[HEAD_HALF:])

        self.register_buffer("k_cache", torch.zeros(PART1_LAYERS, 1, NUM_KV_HEADS, KV_MAX_LEN, HEAD_DIM))
        self.register_buffer("v_cache", torch.zeros(PART1_LAYERS, 1, NUM_KV_HEADS, KV_MAX_LEN, HEAD_DIM))

    def forward(self, x: torch.Tensor, cos: torch.Tensor, sin: torch.Tensor, mask: torch.Tensor, pos: torch.Tensor) -> torch.Tensor:
        h = x
        for i, layer in enumerate(self.layers):
            h = layer(h, cos, sin, mask, pos, self.k_cache, self.v_cache, i, self.seq_len)
        h_last = h[:, -1:, :] if self.seq_len > 1 else h
        normed = fp16_safe_rmsnorm(h_last, self.final_norm_w)
        logits0 = self.head0(normed)
        logits1 = self.head1(normed)
        val0, idx0 = logits0.max(dim=-1)
        val1, idx1 = logits1.max(dim=-1)
        return torch.where(val1 > val0, idx1 + HEAD_HALF, idx0).to(torch.int32)


# ---------------------------------------------------------------------------
# Helpers: Embed Export, Quantization, Compilation
# ---------------------------------------------------------------------------

def compile_mlpackage_no_xcode(mlpackage_path: Path, output_mlmodelc: Path) -> None:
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


def build_embed_bin(weights: WeightLoader, out_path: Path) -> None:
    print("[2/5] Building full 151,936-token INT8 qwen3-embed.bin (hidden=1024)...")
    t0 = time.perf_counter()
    embed = weights.get("thinker.model.embed_tokens.weight").float().numpy()
    assert embed.shape == (VOCAB_SIZE, HIDDEN_SIZE)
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
    print(f"      Wrote {out_path.name} ({out_path.stat().st_size / (1024*1024):.1f} MB) in {time.perf_counter()-t0:.2f}s")


def palettize_linears(mlmodel: ct.models.MLModel, nbits_default: int = 4, head_nbits: int = 6) -> ct.models.MLModel:
    """Native ANE uniform LUT palettization keyed by unique const op names."""
    prog = mlmodel._mil_program
    assert prog is not None
    default_consts = set()
    head_consts = set()
    for fn in prog.functions.values():
        for op in fn.operations:
            if op.op_type != "linear":
                continue
            w_var = op.inputs["weight"]
            if w_var.op is None or w_var.op.op_type != "const":
                continue
            w_const_name = w_var.op.name
            scope = op.scopes.get("torchscript", []) if hasattr(op, "scopes") and isinstance(op.scopes, dict) else []
            haystack = "/".join(str(s) for s in scope) + " " + op.name + " " + w_var.name
            if "head0" in haystack or "head1" in haystack:
                head_consts.add(w_const_name)
            else:
                default_consts.add(w_const_name)

    op_cfgs = {}
    lut_def = cto.coreml.OpPalettizerConfig(mode="uniform", nbits=nbits_default, granularity="per_grouped_channel", group_size=16)
    lut_head = cto.coreml.OpPalettizerConfig(mode="uniform", nbits=head_nbits, granularity="per_grouped_channel", group_size=16)
    for n in sorted(default_consts):
        op_cfgs[n] = lut_def
    for n in sorted(head_consts):
        op_cfgs[n] = lut_head
    print(f"      Palettizing {len(default_consts)} layer weights ({nbits_default}-bit LUT) + {len(head_consts)} head weights ({head_nbits}-bit LUT)...")
    return cto.coreml.palettize_weights(mlmodel, config=cto.coreml.OptimizationConfig(global_config=None, op_name_configs=op_cfgs))


def build_audio_encoder(weights: WeightLoader, cache_dir: Path, output_dir: Path) -> None:
    print("[3/5] Converting AudioEncoder8s (18 layers, INT8 per-channel, ANE)...")
    t0 = time.perf_counter()
    model = AudioEncoder8sModel(weights).eval()
    ex_mel = torch.randn(1, 128, AUDIO_CHUNKS * AUDIO_CHUNK_FRAMES, dtype=torch.float32) * 0.1
    ex_mask = torch.zeros(1, 1, 1, AUDIO_TOTAL_TOKENS, dtype=torch.float32)
    with torch.no_grad():
        traced = torch.jit.trace(model, (ex_mel, ex_mask), strict=False)

    ml = ct.convert(
        traced,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS15,
        compute_precision=ct.precision.FLOAT16,
        inputs=[
            ct.TensorType(name="mel", shape=(1, 128, 800), dtype=np.float16),
            ct.TensorType(name="key_mask", shape=(1, 1, 1, 104), dtype=np.float16),
        ],
        outputs=[
            ct.TensorType(name="audio", dtype=np.float16),
        ],
    )
    # INT8 per-channel quantization on all conv & linear weights
    prog = ml._mil_program
    q_consts = set()
    for fn in prog.functions.values():
        for op in fn.operations:
            if op.op_type in ("linear", "conv"):
                w_var = op.inputs["weight"]
                if w_var.op is not None and w_var.op.op_type == "const":
                    q_consts.add(w_var.op.name)
    int8_cfg = cto.coreml.OpLinearQuantizerConfig(mode="linear_symmetric", dtype="int8", granularity="per_channel")
    ml = cto.coreml.linear_quantize_weights(
        ml,
        config=cto.coreml.OptimizationConfig(global_config=None, op_name_configs={n: int8_cfg for n in sorted(q_consts)}),
    )
    pkg = cache_dir / "AudioEncoder8s.mlpackage"
    if pkg.exists():
        shutil.rmtree(pkg)
    ml.save(str(pkg))
    del ml, model
    out_c = output_dir / "AudioEncoder8s.mlmodelc"
    compile_mlpackage_no_xcode(pkg, out_c)
    shutil.rmtree(pkg)
    w_mb = (out_c / "weights" / "weight.bin").stat().st_size / (1024 * 1024)
    print(f"      Compiled AudioEncoder8s.mlmodelc ({w_mb:.1f} MB) in {time.perf_counter()-t0:.1f}s")


def trace_decoder_single(model: nn.Module, seq_len: int, num_layers: int, output_name: str, output_dtype) -> ct.models.MLModel:
    model.eval()
    ex_x = torch.randn(1, seq_len, HIDDEN_SIZE, dtype=torch.float32) * 0.1
    ex_cos = torch.ones(1, 1, seq_len, HEAD_DIM, dtype=torch.float32)
    ex_sin = torch.zeros(1, 1, seq_len, HEAD_DIM, dtype=torch.float32)
    ex_mask = torch.zeros(1, 1, seq_len, KV_MAX_LEN, dtype=torch.float32)
    ex_pos = torch.tensor([7], dtype=torch.int32)
    with torch.no_grad():
        traced = torch.jit.trace(model, (ex_x, ex_cos, ex_sin, ex_mask, ex_pos), strict=False)
    return ct.convert(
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
        outputs=[ct.TensorType(name=output_name, dtype=output_dtype)],
        states=[
            ct.StateType(wrapped_type=ct.TensorType(shape=(num_layers, 1, NUM_KV_HEADS, KV_MAX_LEN, HEAD_DIM), dtype=np.float16), name="k_cache"),
            ct.StateType(wrapped_type=ct.TensorType(shape=(num_layers, 1, NUM_KV_HEADS, KV_MAX_LEN, HEAD_DIM), dtype=np.float16), name="v_cache"),
        ],
    )


def build_decoder_part(
    part_name: str,
    model: nn.Module,
    num_layers: int,
    output_name: str,
    output_dtype,
    nbits_layers: int,
    head_nbits: int,
    cache_dir: Path,
    output_dir: Path,
) -> None:
    t0 = time.perf_counter()
    dec_pkg = cache_dir / f"{part_name}_decode.mlpackage"
    pre_pkg = cache_dir / f"{part_name}_prefill.mlpackage"
    merged_pkg = cache_dir / f"{part_name}_merged.mlpackage"
    for p in (dec_pkg, pre_pkg, merged_pkg):
        if p.exists():
            shutil.rmtree(p)

    model.seq_len = 1
    ml_dec = trace_decoder_single(model, 1, num_layers, output_name, output_dtype)
    ml_dec = palettize_linears(ml_dec, nbits_default=nbits_layers, head_nbits=head_nbits)
    ml_dec.save(str(dec_pkg))
    del ml_dec

    model.seq_len = 64
    ml_pre = trace_decoder_single(model, 64, num_layers, output_name, output_dtype)
    ml_pre = palettize_linears(ml_pre, nbits_default=nbits_layers, head_nbits=head_nbits)
    ml_pre.save(str(pre_pkg))
    del ml_pre

    desc = ct.utils.MultiFunctionDescriptor()
    desc.add_function(str(dec_pkg), src_function_name="main", target_function_name="decode")
    desc.add_function(str(pre_pkg), src_function_name="main", target_function_name="prefill")
    desc.default_function_name = "decode"
    ct.utils.save_multifunction(desc, str(merged_pkg))
    shutil.rmtree(dec_pkg)
    shutil.rmtree(pre_pkg)

    out_c = output_dir / f"{part_name}.mlmodelc"
    compile_mlpackage_no_xcode(merged_pkg, out_c)
    shutil.rmtree(merged_pkg)

    mil_text = (out_c / "model.mil").read_text(encoding="utf-8", errors="replace")
    assert "func decode" in mil_text and "func prefill" in mil_text
    assert "slice_update" in mil_text
    w_mb = (out_c / "weights" / "weight.bin").stat().st_size / (1024 * 1024)
    print(f"      Compiled {part_name}.mlmodelc ({w_mb:.1f} MB deduplicated) in {time.perf_counter()-t0:.1f}s")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--output-dir", default=os.path.expanduser("~/.voice_typing/stt/qwen3-asr-0.6b-ane"))
    parser.add_argument("--cache-dir", default="/tmp/vt-qwen3-06b-convert")
    parser.add_argument("--skip-encoder", action="store_true")
    args = parser.parse_args()

    out_dir = Path(args.output_dir)
    cache_dir = Path(args.cache_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    cache_dir.mkdir(parents=True, exist_ok=True)

    print("[1/5] Downloading Qwen/Qwen3-ASR-0.6B weights + tokenizer...")
    base_dir = Path(
        snapshot_download(
            repo_id=HF_BASE_REPO,
            allow_patterns=["config.json", "vocab.json", "merges.txt", "model.safetensors", "model.safetensors.index.json", "model-*.safetensors"],
        )
    )
    shutil.copy2(base_dir / "vocab.json", out_dir / "vocab.json")
    shutil.copy2(base_dir / "merges.txt", out_dir / "merges.txt")

    weights = WeightLoader(base_dir)
    try:
        if not (args.skip_encoder and (out_dir / "qwen3-embed.bin").exists()):
            build_embed_bin(weights, out_dir / "qwen3-embed.bin")
        if not (args.skip_encoder and (out_dir / "AudioEncoder8s.mlmodelc").exists()):
            build_audio_encoder(weights, cache_dir, out_dir)

        print("[4/5] Converting Qwen3DecoderPart0of2 (layers 0..13, 6-bit LUT, decode+prefill)...")
        p0 = Qwen3Part0Model(weights, seq_len=1).eval()
        build_decoder_part("Qwen3DecoderPart0of2", p0, PART0_LAYERS, "h", np.float16, nbits_layers=6, head_nbits=6, cache_dir=cache_dir, output_dir=out_dir)
        del p0

        print("[5/5] Converting Qwen3DecoderPart1of2 (layers 14..27 6-bit LUT + full 151,936 lm_head 6-bit LUT)...")
        p1 = Qwen3Part1Model(weights, seq_len=1).eval()
        build_decoder_part("Qwen3DecoderPart1of2", p1, PART1_LAYERS, "token", np.int32, nbits_layers=6, head_nbits=6, cache_dir=cache_dir, output_dir=out_dir)
        del p1
    finally:
        weights.close()

    ready = {
        "model_id": "local/qwen3-asr-0.6b-ane-tr",
        "source_repo": HF_BASE_REPO,
        "hidden_size": HIDDEN_SIZE,
        "vocab_size": VOCAB_SIZE,
        "kv_max_len": KV_MAX_LEN,
        "quantization": {
            "encoder": "int8_per_channel",
            "decoder_layers": "6bit_uniform_lut_g16",
            "lm_head": "6bit_uniform_lut_g16",
            "embeddings": "int8_rowwise",
        },
    }
    ready_path = out_dir / "ready.json"
    ready_path.write_text(json.dumps(ready, indent=2) + "\n", encoding="utf-8")
    os.chmod(ready_path, 0o600)
    print(f"DONE: Qwen3-ASR-0.6B ANE bundle ready at {out_dir}")


if __name__ == "__main__":
    main()
